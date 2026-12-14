"""Blinded local development ballots. No inference, network access or release authority."""

from __future__ import annotations

import random
from collections import Counter
from typing import Any

from qc import multimodal, store
from qc.review_contract import MultimodalError

RATERS = ("a", "b", "c")
CHOICES = ("acceptable", "objectionable", "uncertain")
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
    expected = {row["token"]: row["audio"] for row in template["items"]}
    votes = {}
    for row in ballot["items"]:
        if not isinstance(row, dict) or set(row) != {"token", "audio", "vote"}:
            raise MultimodalError("invalid ballot entry")
        token = row["token"]
        if token not in expected or expected[token] != row["audio"] or token in votes or row["vote"] not in CHOICES:
            raise MultimodalError("duplicate, incomplete or mismatched vote")
        votes[token] = row["vote"]
    if set(votes) != set(expected):
        raise MultimodalError("incomplete ballot")
    return votes


def summarize(items: dict[str, Any], votes: list[dict[str, str]]) -> dict[str, Any]:
    """Compare two frozen ASR triage rules on identical, independently rated development items."""
    if len(votes) != 3 or any(set(v) != set(items) for v in votes):
        raise MultimodalError("three complete ballots required")
    strata: dict[str, Any] = {}
    for token, meta in items.items():
        reason = meta["selection"]["reason"]
        group = ("controls" if reason in ("control", "blind-control") else
                 "surveillance" if reason.startswith("random-") and reason != "random-fill" else "focused-or-fill")
        bucket = strata.setdefault(group, {"ratings": Counter(), "bothHigh": Counter(), "eitherHigh": Counter()})
        labels = Counter(v[token] for v in votes)
        consensus, count = labels.most_common(1)[0]
        bucket["ratings"]["planned"] += 1
        bucket["ratings"]["nonunanimous"] += int(count < 3)
        if count < 2 or consensus == "uncertain":
            bucket["ratings"]["unresolved"] += 1
            continue
        bad = consensus == "objectionable"
        bucket["ratings"][consensus] += 1
        signal = (meta.get("screen") or {}).get("asr")
        for rule in ("bothHigh", "eitherHigh"):
            if signal not in ("both-high", "split", "lower", "divergent"):
                bucket[rule]["abstainedObjectionable" if bad else "abstainedAcceptable"] += 1
                continue
            flagged = signal == "both-high" or (rule == "eitherHigh" and signal == "split")
            bucket[rule][("tp" if bad else "fp") if flagged else ("fn" if bad else "tn")] += 1
    for bucket in strata.values():
        for rule in ("bothHigh", "eitherHigh"):
            data = bucket[rule]
            bucket[rule] = {"counts": dict(data),
                            "precision": multimodal._ci_summary(data["tp"], data["tp"] + data["fp"]),
                            "recallIncludingAbstentions": multimodal._ci_summary(data["tp"], data["tp"] + data["fn"]
                                                                                 + data["abstainedObjectionable"])}
    return {"scope": "development-only", "neverGates": True, "independentQualification": "NOT_ASSESSED",
            "raterIdentity": "unverified", "strata": strata}


def evaluate(layout: store.Layout, session: str) -> dict[str, Any]:
    packet, key, header = multimodal.validated_session(layout, session, kind="qc-run", partial=True)
    directory = multimodal.session_dir(layout, session) / "ballots"
    votes, hashes = [], []
    for slot in RATERS:
        doc = store.read_json(directory / f"{slot}.json")
        votes.append(_votes(_template(packet, header["packetSHA256"], slot), doc))
        hashes.append(store.sha256_text(store.canonical_json(doc)))
    return dict(summarize(key["items"], votes), ballotSHA256=hashes, packetSHA256=header["packetSHA256"])
