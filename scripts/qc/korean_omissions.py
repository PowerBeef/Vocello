"""One-sentence deletions and competing scripts on retained Korean phone tracks.

Use only verified project audio. Re-align the entire section for every hypothesis.
No original word-recognizer decisions or time alignments enter the phone comparison.
Report all ties. The result neither proves missing audio nor licenses an edit.
"""
from __future__ import annotations

from collections import Counter
from pathlib import Path
import re

import numpy as np

import quality_screen as screen
from qc import detectors, features, korean_content, long_phones as lp, models, multimodal, phones
from qc import runtime, store, text_coverage as tc, wording_controls
from qc.speech_cache import Cache, check, identity

SCHEMA = "vocello.qc.korean-omissions/1"
CONTEXTS = ("window", "isolated")


def _parts(text: str) -> list[str]:
    """Keep punctuation in each reading but require exactly the normalized sentence spans."""
    units = screen.normalized_units(text, "korean")
    parts, ranges = [], []
    cursor = 0
    for piece in re.findall(r"[^.?!。？！]+[.?!。？！]*", text):
        section = screen.normalized_units(piece, "korean")
        if section:
            parts.append(piece.strip())
            check(units[cursor:cursor + len(section)] == section)
            ranges.append((cursor, cursor + len(section)))
            cursor += len(section)
    check(bool(parts) and cursor == len(units) and ranges == tc.sentences(text, "korean"))
    return parts


def _advance(row: np.ndarray, sequence: np.ndarray, heard: np.ndarray, indices: np.ndarray) -> np.ndarray:
    """Extend one edit-distance row. The input may already cover earlier sentences."""
    for unit in sequence:
        following = row + 1
        following[1:] = np.minimum(following[1:], row[:-1] + (unit != heard))
        row = np.minimum.accumulate(following - indices) + indices
    return row


def contrasts(script: list[list[str]], foils: list[list[str]], heard: list[str]) -> list[dict] | None:
    """Drop, replace or precede sentence i with a different reading at that position.

    Only rows at sentence boundaries survive. For each alternative, minimize the sum
    of prefix and suffix costs over every possible partition of the heard sequence.
    """
    check(bool(script) and len(script) == len(foils))
    n, m = sum(map(len, script)), len(heard)
    if (not m or not all(script) or not all(foils) or max(n, m, sum(map(len, foils))) > tc.MAX_UNITS or
            (len(script) + 1) * (m + 1) > tc.MAX_CELLS):
        return None
    vocab = sorted(set(heard).union(*script, *foils))
    ids = {symbol: i for i, symbol in enumerate(vocab)}

    def array(tokens):
        return np.asarray([ids[t] for t in tokens], dtype=np.int32)

    observed = array(heard)
    indices = np.arange(m + 1, dtype=np.int32)
    right = [indices]
    for sentence in reversed(script):
        right.append(_advance(right[-1], array(sentence)[::-1], observed[::-1], indices))
    right = [r[::-1] for r in reversed(right)]
    full = int(right[0][0])
    left = indices
    counts = []
    for i, (target, rival) in enumerate(zip(script, foils, strict=True)):
        with_rival = _advance(left, array(rival), observed, indices)
        drop = int((left + right[i + 1]).min())
        other = int((with_rival + right[i + 1]).min())
        extra = int((with_rival + right[i]).min())
        counts.append({"length": len(target), "otherLength": len(rival), "full": full,
                       "drop": drop, "replace": other, "insert": extra})
        left = _advance(left, array(target), observed, indices)
        check(int((left + right[i + 1]).min()) == full)
    return counts


def _choose(sequences: dict, groups: list[list[str]]) -> dict:
    """Exclude the project and any pronunciation it contains. Resolve length ties by stable hashes."""
    selections = {}
    for i, texts in enumerate(groups):
        occupied = {identity(sequences[t]) for t in texts}
        choices = [v for v in sequences if identity(sequences[v]) not in occupied]
        check(bool(choices))
        for text in texts:
            n = len(sequences[text])
            selections[i, text] = min(choices, key=lambda x: (abs(len(sequences[x]) - n), identity([SCHEMA, sorted(occupied), text, x])))
    return selections


def _joint(row: dict) -> dict:
    tracks = row["tracks"]
    check(set(tracks) == {c + "-" + r for c in CONTEXTS for r in lp.ROLES})
    if any(x is None for x in tracks.values()):
        return {"pattern": "missing"}

    def votes(field, direction):
        return [key for key, values in tracks.items() if direction * (values[field] - values["full"]) > 0]

    missing = votes("drop", -1)
    present = votes("drop", 1)
    pattern = ("omit" if len(missing) == 4 else "keep" if len(present) == 4 else "undecided")
    return {"pattern": pattern, "omitSome": bool(missing),
            "window": all("window-" + r in missing for r in lp.ROLES),
            "isolated": all("isolated-" + r in missing for r in lp.ROLES),
            "targetOverOther": len(votes("replace", 1)) == 4,
            "otherOverTarget": len(votes("replace", -1)) == 4,
            "rejectInsertion": len(votes("insert", 1)) == 4,
            "tieOnDrop": len(missing) + len(present) < 4,
            "tenPercent": all((v["full"] - v["drop"]) * 10 >= v["length"] for v in tracks.values())}


def _counts(rows: list[dict]) -> dict:
    observations = [_joint(r) for r in rows]
    return {"sentences": len(rows), "projects": len({r["project"] for r in rows}),
            "pattern": dict(Counter(v["pattern"] for v in observations)),
            **{key: sum(bool(t.get(key)) for t in observations) for key in (
                "omitSome", "window", "isolated", "targetOverOther", "otherOverTarget",
                "rejectInsertion", "tieOnDrop", "tenPercent")}}


def _same_script(rows: list[dict]) -> dict:
    """Compare the deletion advantage on matched passages, never pooling different source positions."""
    cases = [r for r in rows if r["alert"]]
    tracks, stronger, equal, mixed = 0, 0, 0, 0
    matched = []
    for row in cases:
        if _joint(row)["pattern"] == "missing":
            continue
        others = [q for q in rows if not q["alert"] and q["position"] == row["position"] and
                  q["wav"] != row["wav"] and _joint(q)["pattern"] != "missing"]
        if not others:
            continue
        matched.append(row)
        for q in others:
            tracks += 1
            differences = []
            for key, v in row["tracks"].items():
                opponent = q["tracks"][key]
                differences.append((v["full"] - v["drop"]) - (opponent["full"] - opponent["drop"]))
            stronger += int(min(differences) > 0)
            equal += int(max(map(abs, differences)) == 0)
            mixed += int(min(differences) <= 0 <= max(differences) and any(differences))
    return {"alerts": len(cases), "matched": len(matched), "positions": len({v["position"] for v in matched}),
            "pairs": tracks, "strongerAll": stronger, "weakerAll": tracks - stronger - equal - mixed,
            "equalAll": equal, "mixed": mixed}


def _records(plans: list[dict], previous: dict, folder: Path) -> list[dict]:
    bound = []
    for i, plan in enumerate(plans):
        for j, (span, window) in enumerate(zip(plan["spans"], plan["sections"], strict=True)):
            row = previous["rows"][len(bound)]
            check((i, j) == (row["ordinal"], row["segment"]) and row["id"] == f"section-{i}-{j}")
            length = row["end"] - row["start"]
            key = row["id"]
            wav = folder / "sections" / (key + ".wav")
            check(wav.absolute() == wav.resolve() and store.audio_sha256(wav) == row["sha256"])
            parts = _parts(span.text)
            check(len(parts) == len(row["joined"]) == len(row["isolated"]) and
                  0 < length <= korean_content.MAX_FRAMES)
            take = {"token": store.take_token(folder.name, key), "takeID": key, "audio": str(wav),
                    "audioSHA256": row["sha256"], "language": "korean"}
            bound.append({"source": row, "parts": parts, "window": window, "project": i,
                          "isolated": (lp.Window(0, length, 0, length), take)})
    check(len(bound) == len(previous["rows"]))
    return bound


def _observe(cache: Cache, entry: dict, targets: list[list[str]], rivals: list[list[str]],
             sequences: list | None = None) -> list[dict]:
    row = entry["source"]
    measured, decoded_tracks = {}, {}
    for context in CONTEXTS:
        w, take = entry[context]
        check(store.audio_sha256(take["audio"]) == take["audioSHA256"])
        results = cache.read(take, w.seconds, roles=lp.ROLES)
        for role in lp.ROLES:
            check(role in results and not results[role].get("truncated"))
            decoded = lp._owned_phones(role, w, results[role])
            heard = phones.normalize(decoded, language="korean")
            key = context + "-" + role
            decoded_tracks[key] = heard
            measured[key] = contrasts(targets, rivals, heard)
    if sequences is not None:
        sequences.append((targets, rivals, decoded_tracks))
    observations = []
    for k, (a, b) in enumerate(zip(row["joined"], row["isolated"], strict=True)):
        tracks = {key: costs[k] if costs is not None else None for key, costs in measured.items()}
        alerts = [korean_content.sentence_review(s) == "review" for s in (a, b)]
        observations.append({"project": row["ordinal"] + 1, "section": row["segment"] + 1,
                             "position": identity([entry["parts"], k]), "wav": row["sha256"],
                             "sentence": k + 1, "ending": k + 1 == len(targets), "alert": any(alerts),
                             "both": all(alerts), "tracks": tracks})
    return observations


def _scripts(layout: store.Layout, grouped: list, ids: dict) -> tuple[dict, dict, dict]:
    scripts, hashes = {}, {}
    for text in sorted({t for items in grouped for t in items}):
        record = features.g2p_cached(text, "korean", layout, ids)
        check(bool(record and record.get("phones")))
        hashes[text] = identity(record)
        scripts[text] = phones.normalize((record or {})["phones"], language="korean")
        check(bool(scripts[text]))
    rivals = _choose(scripts, grouped)
    return scripts, hashes, rivals


def analyze_locked(layout: store.Layout, folder: Path, plans: list[dict], source: dict, head: str,
                   session: str, run: str, *, fill: bool, subset_session: str | None = None,
                   record_subsets: bool = False, placement_session: str | None = None,
                   record_placement: bool = False, phone_reference: str | None = None) -> dict:
    target = multimodal.session_dir(layout, session)
    path = target / "contrast.json"
    check(target != folder and path.absolute() == path.resolve() and
          (not target.exists() if fill else path.is_file()))
    parent = store.read_json(folder / "sections" / "sentences.json")["analysis"]
    check(identity(source) == parent["sourceSHA256"])
    sections = _records(plans, parent, folder)
    cache = Cache(layout, lp.ASR + lp.ROLES)
    check(cache.runners == source["models"])
    ids = detectors.load_config(layout)["models"]
    model = next(v for v in models.load_registry(layout) if v["id"] == ids["g2p"])
    g2p = {"id": model["id"], "runnerSHA256": runtime.runner_identity(layout, model)}
    recorded = store.read_json(layout.runs / run / "flags.json")["modelIdentities"]["g2p"]
    check(recorded["available"] and all(recorded[k] == v for k, v in g2p.items()))
    work = {}
    if fill:
        target.mkdir(mode=0o700, parents=True, exist_ok=False)
        requests = [(s["isolated"][1], {i: {"text": t} for i, t in enumerate(s["parts"])}, None) for s in sections]
        work["readings"] = wording_controls._fill(layout, requests, model, ids)
        pins = models.verify_models(layout, [cache.evaluators[k] for k in lp.ROLES])
        check({v["model"] for v in pins} == {ids[k] for k in lp.ROLES} and all(v["status"] == "ok" for v in pins))
        work["phones"] = korean_content._evaluate(layout, cache, lp.ROLES, [s["isolated"][1] for s in sections])
    grouped = [[t for s in sections if s["project"] == j for t in s["parts"]] for j in range(len(plans))]
    scripts, hashes, rivals = _scripts(layout, grouped, ids)
    rows = []
    sequences = [] if subset_session is not None else None
    for section in sections:
        targets = [scripts[t] for t in section["parts"]]
        foils = [scripts[rivals[section["project"], t]] for t in section["parts"]]
        rows.extend(_observe(cache, section, targets, foils, sequences))
    notes = parent["summary"]
    check(len(rows) == notes["sentences"] and sum(t["alert"] for t in rows) == len(notes["alerts"]))
    same = sum(phones.normalize(features.expected_phones(p["row"], {}, layout, ids)[0] or [], language="korean")
               == [v for t in group for v in scripts[t]] for p, group in zip(plans, grouped, strict=True))
    summary = {"projects": len(plans), "sections": len(sections), "sameWholeReading": same,
               "distinctProjects": len({identity(g) for g in grouped}), "distinctSentences": len(scripts),
               "all": _counts(rows), "matched": _same_script(rows),
               "flagged": _counts([r for r in rows if r["alert"]]),
               "unflagged": _counts([r for r in rows if not r["alert"]]),
               "inside": _counts([r for r in rows if r["alert"] and not r["ending"]]),
               "ending": _counts([r for r in rows if r["alert"] and r["ending"]]),
               "neverGates": True, "omissionTruth": "NOT_ASSESSED"}
    analysis = {"schema": SCHEMA, "parent": identity(parent), "models": cache.runners, "readings": g2p,
                "records": identity(cache.digests), "scripts": identity(hashes),
                "foils": identity([rivals[k] for k in sorted(rivals)]), "rows": rows, "summary": summary}
    if fill:
        store.write_json_atomic(path, {"commit": head, "analysis": analysis, "work": work})
    else:
        check(identity(store.read_json(path)["analysis"]) == identity(analysis))
        if subset_session is not None and sequences is not None:
            from qc import korean_subsets
            return korean_subsets.analyze_locked(layout, analysis, parent, sequences, head, subset_session,
                                                  create=record_subsets, placement_session=placement_session,
                                                  record_placement=record_placement, phone_reference=phone_reference)
    return summary
