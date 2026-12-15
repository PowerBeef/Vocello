"""Private paired listening on verified Mac bridge renders. No model or network calls."""
from __future__ import annotations

from collections import Counter
import hashlib
import io
from pathlib import Path
import random
import secrets
import wave

import quality_screen as screen
from qc import bridge_analysis, multimodal, review_panel, runtime, store
from qc.review_contract import MultimodalError, digest

ARMS = ("stable", "candidate")
EXPECTED = {"japanese-repeat": 2, "whole": 8, "french-cross": 4, "french-same": 4}


def _hash(value: object) -> str:
    return store.sha256_text(store.canonical_json(value))


def _grams(text: str, language: str) -> set[tuple]:
    units = screen.normalized_units(text, language)
    return set(zip(units, units[1:], units[2:]))


def overlap(take: dict, texts: list[str | None]) -> dict:
    """Agreement away from the script can include equally valid alternative readings."""
    if len(texts) != 2 or any(not isinstance(t, str) or not t.strip() for t in texts):
        return {"unavailable": 1}
    language = take["language"]
    left, right = (_grams(t, language) for t in texts if isinstance(t, str))
    if not left or not right:
        return {"unavailable": 1}
    extra = (left & right) - _grams(take["text"], language)
    counts = {"assessed": 1, "sharedOutsideScript": int(bool(extra))}
    if take.get("referenceText"):
        ref = _grams(take["referenceText"], language) - _grams(take["text"], language)
        counts.update(referenceComparable=int(bool(ref)), sharedWithReference=int(bool(extra & ref)))
    return counts


def _sources(layout: store.Layout, original: str, followup: str) -> tuple[list, dict]:
    rows, counts = [], Counter()
    registry, identities = screen.scoring_identities(True)
    signals: dict = {}
    for name, later in ((original, False), (followup, True)):
        directory = multimodal.session_dir(layout, name)
        attempts, outcomes, takes, _ = bridge_analysis.verified_render(layout, directory)
        if (directory / "scores.json").is_symlink():
            raise MultimodalError("linked bridge scores")
        scores = {}
        for arm in ARMS:
            scores[arm], _, runners = screen.cached_scores(takes[arm], True)
            if runners != identities:
                raise MultimodalError("paired review evaluator changed")
        render = digest(directory / "render.json")
        bridge_analysis.verify_replay(store.read_json(directory / "scores.json"), render, identities, scores)
        indexed = {arm: {t["takeID"]: t for t in takes[arm]} for arm in ARMS}
        for item, result in zip(attempts, outcomes["stable"], strict=True):
            case = item["case"]
            if case.startswith(("french-cross-", "french-same-")):
                case = case.rsplit("-", 1)[0]
            if item["repeat"] or case not in EXPECTED:
                continue
            if later != (case == "whole"):
                raise MultimodalError("wrong bridge study order")
            counts[case] += 1
            key = result["takeID"]
            for arm in ARMS:
                take = indexed[arm].get(key)
                if not take or take.get("personal") or take.get("privacy") == "personal":
                    raise MultimodalError("paired review needs all original non-personal outputs")
                texts = []
                for model in screen.ASR_MODELS:
                    cached = store.read_result(layout, model, take["audioSHA256"],
                                               store.take_variant(registry[model], take), identities[model])
                    texts.append(((cached or {}).get("outputs") or {}).get("text"))
                stats = signals.setdefault(case, {}).setdefault(arm, Counter())
                stats.update(overlap(take, texts))
                if later and item["seedSet"] not in (42, 43):
                    continue
                rates = bridge_analysis._rates(scores[arm][key])
                signal = None
                if rates and all(isinstance(t, str) and t.strip() for t in texts):
                    signal = ("both-high" if min(rates) >= screen.GROSS_ERROR_RATE else
                              "split" if max(rates) >= screen.GROSS_ERROR_RATE else "lower")
                rows.append({"case": case, "pair": key, "arm": arm, "render": render, "asr": signal,
                             "take": take})
    if counts != EXPECTED or len(rows) != 24:
        raise MultimodalError("unexpected paired panel size")
    return rows, signals


def _copies(rows: list) -> tuple[list, float]:
    copies = []
    frames = 0
    for row in rows:
        take = row["take"]
        data = review_panel._native_wave(Path(take["audio"]), take["audioSHA256"])
        with wave.open(io.BytesIO(data)) as src:
            if src.getparams()[:3] != (1, 2, 24000):
                raise MultimodalError("mixed or unsupported bridge format")
            frames += src.getnframes()
        copies.append(data)
    return copies, round(frames / 24000, 3)


def _round(root: Path, items: dict, binding: dict, *, prepare: bool, fidelity: bool,
           reader: review_panel.BallotReader | None = None) -> tuple[list, list]:
    directory = root / ("fidelity" if fidelity else "blind")
    if directory.is_symlink():
        raise MultimodalError("linked ballot directory")
    if prepare:
        directory.mkdir(mode=0o700)
    votes, hashes = [], []
    for slot in review_panel.RATERS:
        prompts = []
        for token, row in sorted(items.items()):
            prompt = {"token": token, "audio": f"audio/{token}.wav", "vote": None}
            if fidelity:
                prompt.update(intendedText=row["take"]["text"], language=row["take"]["language"])
            prompts.append(prompt)
        random.Random(_hash(binding) + slot).shuffle(prompts)
        template = {"schema": "vocello.qc.bridge-ballot/1", "slot": slot, **binding, "items": prompts,
                    "choices": list(review_panel.FIDELITY if fidelity else review_panel.CHOICES)}
        path = directory / f"{slot}.json"
        if path.is_symlink():
            raise MultimodalError("linked ballot")
        if reader:
            reader(path, template)
        elif prepare:
            store.write_json_atomic(path, template)
        else:
            ballot = store.read_json(path)
            votes.append(review_panel._votes(template, ballot))
            hashes.append(_hash(ballot))
    return votes, hashes


def _paired(items: dict, votes: list) -> dict:
    pairs: dict = {}
    for token, row in sorted(items.items()):
        pair = pairs.setdefault((row["case"], row["pair"]), {})
        pair[row["arm"]] = review_panel._majority(Counter(v[token] for v in votes))
    groups: dict = {}
    for (case, _), pair in pairs.items():
        groups.setdefault(case, Counter())[f"{pair['stable']}/{pair['candidate']}"] += 1
    return groups


def _study(root: Path, rows: list, copies: list, step: str, *, reader: review_panel.BallotReader | None = None) -> dict:
    key = root / "key.json"
    audio = root / "audio"
    if root.is_symlink() or key.is_symlink() or audio.is_symlink():
        raise MultimodalError("linked local study")
    prepare = step == "blind" and reader is None
    if prepare:
        root.mkdir(mode=0o700, parents=True)
        audio.mkdir(mode=0o700)
    salt = secrets.token_hex(32) if prepare else store.read_json(key)["salt"]
    items, files = {}, {}
    for row, data in zip(rows, copies, strict=True):
        token = _hash([salt, row["pair"], row["arm"]])[:24]
        items[token], files[token] = row, data
    if len(items) != len(rows):
        raise MultimodalError("duplicate paired review item")
    manifest = {"salt": salt, "items": {token: {k: v for k, v in row.items() if k != "take"} |
                {"sourceSHA256": row["take"]["audioSHA256"], "textSHA256": store.sha256_text(row["take"]["text"])}
                for token, row in items.items()}}
    if prepare:
        store.write_json_atomic(key, manifest)
    if manifest != store.read_json(key):
        raise MultimodalError("bridge study changed")
    for token in sorted(files):
        path = audio / f"{token}.wav"
        if prepare:
            with path.open("xb") as handle:
                handle.write(files[token])
        if path.is_symlink() or digest(path) != hashlib.sha256(files[token]).hexdigest():
            raise MultimodalError("changed bridge playback copy")
    binding: dict = {"packetSHA256": _hash(manifest)}
    blind, hashes = _round(root, items, binding, prepare=prepare, fidelity=False,
                           reader=reader if step == "blind" else None)
    if step == "blind":
        return binding
    binding["blindBallotSHA256"] = hashes
    votes, second = _round(root, items, binding, prepare=step == "fidelity" and reader is None,
                           fidelity=True, reader=reader)
    if step == "fidelity":
        return binding
    meta = {k: {"selection": {"reason": "paired"}, "screen": {"asr": r["asr"]}} for k, r in items.items()}
    return {**binding, "fidelityBallotSHA256": second, "blindPairs": _paired(items, blind),
            "fidelityPairs": _paired(items, votes), "blind": review_panel.summarize(meta, blind),
            "fidelity": review_panel.summarize(meta, votes, blind_votes=blind)}


def run(layout: store.Layout, original: str, followup: str, step: str, session: str | None) -> dict:
    if step not in ("plan", "blind", "fidelity", "report") or (step == "plan") != (session is None):
        raise MultimodalError("supply a fresh session for blind and reuse it for fidelity and report only")
    try:
        with screen.screen_host("cache-only"), runtime.run_lock(layout):
            checkpoint = screen.git_value("rev-parse", "HEAD")
            if not checkpoint or screen.git_value("status", "--porcelain"):
                raise MultimodalError("paired review needs a clean committed checkpoint")
            rows, signals = _sources(layout, original, followup)
            copies, seconds = _copies(rows)
            result = {"status": "NOT_ASSESSED", "neverGates": True, "scope": "development-only",
                      "itemsPerRater": len(rows), "secondsPerPass": seconds, "raters": len(review_panel.RATERS),
                      "allFirstDrawTrigrams": signals, "step": step}
            if session is not None:
                root = layout.private / "bridge-panels" / multimodal.validate_session_name(session)
                if (root.parent.is_symlink() or root.is_symlink()
                        or not root.resolve().is_relative_to(layout.private.resolve())):
                    raise MultimodalError("invalid study directory")
                result.update(_study(root, rows, copies, step))
            if screen.git_value("rev-parse", "HEAD") != checkpoint or screen.git_value("status", "--porcelain"):
                raise MultimodalError("checkout changed during paired review")
            return result
    except (screen.ScreenError, runtime.RunnerError, runtime.LockBusy) as error:
        raise MultimodalError("paired bridge host or cache unavailable") from error
