"""Blinded local development ballots. No inference, network access or release authority."""

from __future__ import annotations

import hashlib
import io
import random
import wave
from collections import Counter
from collections.abc import Callable
from pathlib import Path
from typing import Any

from qc import multimodal, store
from qc.review_contract import MultimodalError, digest

RATERS = ("a", "b", "c")
BallotReader = Callable[[Path, dict], None]
CHOICES = ("acceptable", "objectionable", "uncertain")
FIDELITY = ("faithful", "mismatch", "uncertain")
SCHEMA = "vocello.qc.local-ballot/1"


def _template(packet: dict[str, Any], digest: str, slot: str) -> dict[str, Any]:
    items = [{"token": t["opaqueToken"], "audio": t["audioPath"], "vote": None} for t in packet["blindTasks"]]
    random.Random(f"{digest}/{slot}").shuffle(items)
    return {"schema": SCHEMA, "slot": slot, "packetSHA256": digest, "choices": list(CHOICES), "items": items}


def ballots(layout: store.Layout, session: str) -> dict[str, Any]:
    """Prepare separate shuffled manifests containing only the blind listening task."""
    packet, _, header = multimodal.validated_session(layout, session, kind="qc-run", partial=True)
    directory = multimodal.session_dir(layout, session) / "ballots"
    directory.mkdir(exist_ok=False)
    for slot in RATERS:
        store.write_json_atomic(directory / f"{slot}.json", _template(packet, header["packetSHA256"], slot))
    return {"raters": len(RATERS), "itemsPerRater": len(packet["blindTasks"]), "neverGates": True,
            "status": "NOT_ASSESSED"}


def _votes(template: dict[str, Any], ballot: dict[str, Any]) -> dict[str, str]:
    if (not isinstance(ballot, dict) or not isinstance(ballot.get("items"), list)
            or dict(ballot, items=[]) != dict(template, items=[])):
        raise MultimodalError("wrong ballot or session")
    expected = {row["token"]: row for row in template["items"]}
    votes = {}
    for row in ballot["items"]:
        if not isinstance(row, dict) or not isinstance(row.get("token"), str):
            raise MultimodalError("invalid ballot entry")
        token = row["token"]
        if (expected.get(token) != dict(row, vote=None) or token in votes
                or row.get("vote") not in template["choices"]):
            raise MultimodalError("duplicate, incomplete or mismatched vote")
        votes[token] = row["vote"]
    if set(votes) != set(expected):
        raise MultimodalError("incomplete ballot")
    return votes


def _agreement(tallies: list[Counter[str]]) -> dict:
    """Fleiss' kappa for three nominal responses, including uncertain as its own category."""
    total = 3 * len(tallies)
    marginals = sum(tallies, Counter())
    # Each item has three unordered listener pairs.
    observed = sum(n * (n - 1) // 2 for counts in tallies for n in counts.values()) / total
    expected = sum((n / total) ** 2 for n in marginals.values())
    return {"items": len(tallies), "votes": dict(marginals), "pairAgreement": observed,
            "fleissKappa": (observed - expected) / (1 - expected) if expected < 1 else None}


def _majority(labels: Counter[str]) -> str:
    label, count = labels.most_common(1)[0]
    return label if count >= 2 and label != "uncertain" else "unresolved"


def summarize(items: dict[str, Any], votes: list[dict[str, str]], *,
              blind_votes: list[dict[str, str]] | None = None) -> dict[str, Any]:
    """Compare two frozen ASR triage rules on identical, independently rated development items."""
    fidelity_pass = blind_votes is not None
    choices = FIDELITY if fidelity_pass else CHOICES
    missed = "abstainedMismatch" if fidelity_pass else "abstainedObjectionable"
    other = "abstainedFaithful" if fidelity_pass else "abstainedAcceptable"
    for answers, options in ((votes, choices), (blind_votes, CHOICES)):
        if answers is not None and (not items or len(answers) != 3
                                    or any(set(v) != set(items) or not set(v.values()) <= set(options) for v in answers)):
            raise MultimodalError("three complete ballots required")
    strata: dict[str, Any] = {}
    for token, meta in items.items():
        reason = meta["selection"]["reason"]
        group = ("controls" if reason in ("control", "blind-control") else
                 "surveillance" if reason.startswith("random-") and reason != "random-fill" else "focused-or-fill")
        bucket = strata.setdefault(group, {"ratings": Counter(), "bothHigh": Counter(), "eitherHigh": Counter(),
                                           "tallies": [], "additionalReviews": Counter()})
        labels = Counter(v[token] for v in votes)
        bucket["tallies"].append(labels)
        signal = (meta.get("screen") or {}).get("asr")
        consensus = _majority(labels)
        bucket["ratings"]["planned"] += 1
        bucket["ratings"]["nonunanimous"] += int(len(labels) > 1)
        if blind_votes is not None:
            first = _majority(Counter(v[token] for v in blind_votes))
            bucket.setdefault("blindByFidelity", Counter())[f"{first}/{consensus}"] += 1
        if signal == "split":
            bucket["additionalReviews"][consensus] += 1
        if consensus == "unresolved":
            bucket["ratings"]["unresolved"] += 1
            continue
        bad = consensus == choices[1]
        bucket["ratings"][consensus] += 1
        for rule in ("bothHigh", "eitherHigh"):
            if signal not in ("both-high", "split", "lower", "divergent"):
                bucket[rule][missed if bad else other] += 1
                continue
            flagged = signal == "both-high" or (rule == "eitherHigh" and signal == "split")
            bucket[rule][("tp" if bad else "fp") if flagged else ("fn" if bad else "tn")] += 1
    for bucket in strata.values():
        bucket["agreement"] = _agreement(bucket.pop("tallies"))
        bucket["additionalReviews"]["total"] = sum(bucket["additionalReviews"].values())
        for rule in ("bothHigh", "eitherHigh"):
            data = bucket[rule]
            bucket[rule] = {"counts": dict(data),
                            "precision": multimodal._ci_summary(data["tp"], data["tp"] + data["fp"]),
                            "recallIncludingAbstentions": multimodal._ci_summary(data["tp"], data["tp"] + data["fn"]
                                                                                 + data[missed])}
    return {"scope": "development-only", "neverGates": True, "independentQualification": "NOT_ASSESSED",
            "dimension": "script-fidelity" if fidelity_pass else "blind-acceptability",
            "raterIdentity": "unverified", "strata": strata}


def _blind_votes(directory: Path, packet: dict, header: dict) -> tuple[list[dict], list[str]]:
    votes, hashes = [], []
    for slot in RATERS:
        doc = store.read_json(directory / f"{slot}.json")
        votes.append(_votes(_template(packet, header["packetSHA256"], slot), doc))
        hashes.append(store.sha256_text(store.canonical_json(doc)))
    return votes, hashes


def evaluate(layout: store.Layout, session: str) -> dict[str, Any]:
    packet, key, header = multimodal.validated_session(layout, session, kind="qc-run", partial=True)
    directory = multimodal.session_dir(layout, session) / "ballots"
    votes, hashes = _blind_votes(directory, packet, header)
    return dict(summarize(key["items"], votes), ballotSHA256=hashes, packetSHA256=header["packetSHA256"])


def _native_wave(source: Path, expected: str) -> bytes:
    """Copy uncompressed sample bytes into an opaque WAV without ancillary metadata."""
    raw = source.read_bytes()
    if hashlib.sha256(raw).hexdigest() != expected:
        raise MultimodalError("changed fidelity source")
    target = io.BytesIO()
    try:
        with wave.open(io.BytesIO(raw), "rb") as src:
            params = src.getparams()
            frames = src.readframes(params.nframes)
        if (params.comptype != "NONE" or not frames or params.sampwidth not in (2, 3, 4)
                or len(frames) != params.nframes * params.nchannels * params.sampwidth):
            raise MultimodalError("unsupported or truncated fidelity source")
        with wave.open(target, "wb") as dest:
            dest.setparams(params)
            dest.writeframes(frames)
    except (wave.Error, EOFError) as error:
        raise MultimodalError("invalid local fidelity audio") from error
    return target.getvalue()


def _source_index(layout: store.Layout, key: dict) -> dict:
    manifests = key.get("runManifests")
    if not manifests or key["sourceRun"] not in manifests or len(manifests) > 2:
        raise MultimodalError("fidelity requires bound source manifests")
    result = {}
    for name, sha in manifests.items():
        path = layout.runs / name / "takes.json"
        if (not name or Path(name).name != name or name in (".", "..")
                or not path.resolve().is_relative_to(layout.runs.resolve()) or digest(path) != sha):
            raise MultimodalError("fidelity manifest drift")
        for take in store.read_json(path)["takes"]:
            identity = (name, take["token"])
            if identity in result:
                raise MultimodalError("duplicate fidelity source")
            result[identity] = take
    return result


def _fidelity_items(layout: store.Layout, directory: Path, packet: dict, key: dict, *, prepare: bool) -> list[dict]:
    sources = _source_index(layout, key)
    items = []
    for task in packet["auditTasks"]:
        token = task["opaqueToken"]
        meta = key["items"][token]
        take = sources[meta["sourceRun"], meta["takeToken"]]
        if (not isinstance(take.get("text"), str) or not take["text"].strip()
                or task["intendedText"] != take["text"] or task["language"] != take["language"]
                or meta["audioSHA256"] != take["audioSHA256"]):
            raise MultimodalError("missing or changed fidelity script or audio")
        src = multimodal.validate_audio_source(layout, take["audio"], take=take)
        data = _native_wave(src, meta["audioSHA256"])
        sha = hashlib.sha256(data).hexdigest()
        target = directory / "audio" / f"{token}.wav"
        if (target.parent != directory / "audio" or target.is_symlink()
                or target.resolve().parent != directory.resolve() / "audio"):
            raise MultimodalError("invalid fidelity destination")
        if prepare:
            with target.open("xb") as handle:
                handle.write(data)
        if digest(target) != sha:
            raise MultimodalError("changed native playback copy")
        items.append({"token": token, "audio": target.relative_to(layout.root).as_posix(),
                      "audioSHA256": sha, "language": take["language"],
                      "intendedText": take["text"], "vote": None})
    return items


def fidelity(layout: store.Layout, session: str, *, prepare: bool) -> dict[str, Any]:
    """Unblind the text only after validating three full blind ballots. No judge or external workflow."""
    packet, key, header = multimodal.validated_session(layout, session, kind="qc-run", partial=True)
    parent = multimodal.session_dir(layout, session) / "ballots"
    directory = parent / "fidelity"
    if (not directory.resolve().is_relative_to(layout.private.resolve())
            or parent.is_symlink() or directory.is_symlink()):
        raise MultimodalError("invalid fidelity ballot directory")
    blind_votes, blind_hashes = _blind_votes(parent, packet, header)
    if prepare:
        directory.mkdir(mode=0o700, exist_ok=False)
        (directory / "audio").mkdir(mode=0o700)
    items = _fidelity_items(layout, directory, packet, key, prepare=prepare)
    votes, hashes = [], []
    binding = {"packetSHA256": header["packetSHA256"], "blindBallotSHA256": blind_hashes}
    for slot in RATERS:
        shuffled = list(items)
        random.Random(f"{header['packetSHA256']}/fidelity/{slot}").shuffle(shuffled)
        template = {"schema": "vocello.qc.local-fidelity/1", **binding, "slot": slot,
                    "choices": list(FIDELITY), "items": shuffled}
        path = directory / f"{slot}.json"
        if prepare:
            store.write_json_atomic(path, template)
        else:
            doc = store.read_json(path)
            votes.append(_votes(template, doc))
            hashes.append(store.sha256_text(store.canonical_json(doc)))
    if prepare:
        return {"raters": len(RATERS), "itemsPerRater": len(items), "neverGates": True, "status": "NOT_ASSESSED"}
    return dict(summarize(key["items"], votes, blind_votes=blind_votes), **binding, ballotSHA256=hashes)
