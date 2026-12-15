"""Three separate private tasks for the Clone study. No playback, inference or external delivery."""

from __future__ import annotations

from collections import Counter
import hashlib
import io
from pathlib import Path
import random
import secrets
import wave

from qc import bridge_panel, clone_isolation, review_panel, store
from qc.speech_cache import check, identity

CHOICES = ("first", "second", "both-close", "neither-close", "uncertain")


def select(rule: dict, rows: list, takes: list) -> list:
    """Every original-reference target plus all first-seed controls. Keep the unpaired output."""
    index = {t["takeID"]: t for t in takes}
    selected, refused = [], []
    for r in rows:
        if r["arm"] not in ("base", "noise", "speaker40", "speaker41"):
            continue
        n, seed = r["ordinal"], r["seedSet"]
        target = n in rule["targets"]
        check(target or n in rule["control"])
        if not target and seed != 40:
            continue
        if r["outcome"] == "refused":
            refused.append((n, seed, r["mode"]))
            continue
        t = index[r["id"]]
        check(not t.get("personal") and t.get("privacy") != "personal" and t["mode"] == "clone")
        selected.append({"take": t, "pair": [n, seed], "group": "target" if target else "control",
                         "mode": r["mode"]})
    check(refused == [(92, 41, clone_isolation.TEXT)]
          and len(selected) == len({r["take"]["audioSHA256"] for r in selected}) == 21
          and len({r["take"]["referenceSHA256"] for r in selected}) == 3)
    return selected


def _copy(path: Path, data: bytes, prepare: bool) -> None:
    check(not path.is_symlink() and path.resolve() == path.absolute())
    if prepare:
        path.parent.mkdir(mode=0o700, exist_ok=True)
        with path.open("xb") as handle:
            handle.write(data)
    check(store.sha256_file(path) == hashlib.sha256(data).hexdigest())


def _pairs(items: dict, salt: str) -> dict:
    grouped: dict = {}
    for token, row in items.items():
        key = identity([salt, "pair", row["pair"]])[:24]
        group = grouped.setdefault(key, {})
        check(row["mode"] not in group)
        group[row["mode"]] = token
    pairs = {}
    for key, group in grouped.items():
        if len(group) == 1:
            check(items[group[clone_isolation.AUDIO]]["pair"] == [92, 41])
            continue
        a, b = group[clone_isolation.TEXT], group[clone_isolation.AUDIO]
        check(all(items[a]["take"][k] == items[b]["take"][k]
                  for k in ("language", "text", "referenceSHA256", "voice", "seed")))
        pairs[key] = (a, b)
    return pairs


def _identity(root: Path, binding: dict, items: dict, pairs: dict, references: dict, prepare: bool,
              reader: review_panel.BallotReader | None = None) -> dict:
    directory = root / "identity"
    check(not directory.is_symlink())
    if prepare:
        directory.mkdir(mode=0o700)
    for anchor, raw in references.items():
        _copy(root / f"references/{anchor}.wav", raw, prepare)
    ordered = sorted(pairs)
    # Balance sides within a ballot and alternate the order between listeners for each pair.
    random.Random(identity(binding)).shuffle(ordered)
    tallies = {pair: Counter() for pair in pairs}
    digests = []
    for offset, slot in enumerate(review_panel.RATERS):
        prompts, positions = [], {}
        for i, pair in enumerate(ordered):
            a, b = pairs[pair]
            if (offset + i) % 2:
                a, b = b, a
            positions[pair] = {"first": items[a]["mode"], "second": items[b]["mode"]}
            anchor = items[a]["anchor"]
            prompts.append({"token": pair, "reference": f"references/{anchor}.wav",
                            "first": f"audio/{a}.wav", "second": f"audio/{b}.wav", "vote": None})
        random.Random(identity([binding, slot])).shuffle(prompts)
        ballot = {"schema": "vocello.qc.clone-identity/1", "slot": slot, **binding,
                  "items": prompts, "choices": list(CHOICES)}
        file = directory / f"{slot}.json"
        check(not file.is_symlink())
        if reader:
            reader(file, ballot)
        elif prepare:
            store.write_json_atomic(file, ballot)
        else:
            saved = store.read_json(file)
            for pair, vote in review_panel._votes(ballot, saved).items():
                tallies[pair][positions[pair].get(vote, vote)] += 1
            digests.append(identity(saved))
    if prepare or reader:
        return {}
    grouped: dict = {}
    for pair, tally in tallies.items():
        group = items[pairs[pair][0]]["group"]
        grouped.setdefault(group, []).append(tally)
    return {"identityBallotSHA256": digests, "similarity": {
        k: {**review_panel._agreement(rows),
            "majority": dict(Counter(review_panel._majority(t) for t in rows))}
        for k, rows in grouped.items()}}


def _summary(items: dict, votes: list) -> dict:
    groups: dict = {}
    for token, item in items.items():
        tally = Counter(v[token] for v in votes)
        groups.setdefault(item["group"], {}).setdefault(item["mode"], Counter())[review_panel._majority(tally)] += 1
    return groups


def _seconds(data: bytes) -> float:
    with wave.open(io.BytesIO(data), "rb") as src:
        return src.getnframes() / src.getframerate()


def study(root: Path | None, rows: list, receipt: str, step: str, *,
          reader: review_panel.BallotReader | None = None) -> dict:
    prepare = step == "blind" and reader is None
    if root is not None:
        check(root.resolve() == root.absolute() and not (root / "key.json").is_symlink())
    salt = secrets.token_hex(32) if root is None or prepare else store.read_json(root / "key.json")["salt"]
    copies, seconds = bridge_panel._copies(rows)
    items, manifest, references, files = {}, {}, {}, {}
    for row, data in zip(rows, copies, strict=True):
        t = row["take"]
        token = identity([salt, row["pair"], row["mode"]])[:24]
        anchor = identity([salt, t["referenceSHA256"]])[:24]
        check(token not in items)
        if anchor not in references:
            references[anchor] = review_panel._native_wave(Path(t["reference"]), t["referenceSHA256"])
        items[token] = dict(row, anchor=anchor)
        files[token] = data
        manifest[token] = {k: v for k, v in items[token].items() if k != "take"} | {
            "audioSHA256": t["audioSHA256"], "referenceSHA256": t["referenceSHA256"],
            "textSHA256": store.sha256_text(t["text"]), "language": t["language"], "seed": t["seed"]}
    pairs = _pairs(items, salt)
    check(len(pairs) == 10 and len(items) + len(references) == 24)
    duration = sum(_seconds(references[items[a]["anchor"]]) + _seconds(files[a]) + _seconds(files[b])
                   for a, b in pairs.values())
    summary = {"step": step, "neverGates": True, "independentEvaluation": "NOT_ASSESSED",
               "clips": len(rows), "secondsPerPass": seconds, "references": len(references),
               "identityPairs": len(pairs), "identitySeconds": round(duration, 3),
               "unpairedClips": len(items) - 2 * len(pairs), "refused": 1}
    if root is None:
        return summary
    key = root / "key.json"
    doc = {"schema": "vocello.qc.clone-panel/1", "source": receipt, "salt": salt, "items": manifest}
    if prepare:
        root.mkdir(mode=0o700, parents=True)
        store.write_json_atomic(key, doc)
    check(store.read_json(key) == doc)
    for token, data in files.items():
        _copy(root / f"audio/{token}.wav", data, prepare)
    binding: dict = {"packetSHA256": identity(doc)}
    blind, hashes = bridge_panel._round(root, items, binding, prepare=prepare, fidelity=False,
                                        reader=reader if step == "blind" else None)
    if step != "blind":
        binding["blindBallotSHA256"] = hashes
        script, second = bridge_panel._round(root, items, binding, prepare=step == "fidelity" and reader is None,
                                             fidelity=True, reader=reader if step == "fidelity" else None)
        if step in ("identity", "report"):
            binding["fidelityBallotSHA256"] = second
            summary.update(_identity(root, binding, items, pairs, references, step == "identity" and reader is None,
                                     reader=reader))
            if step == "report":
                summary.update(acceptability=_summary(items, blind), fidelity=_summary(items, script))
    return {**summary, **binding}
