"""Where does adding a reference transcript change the recognized words and sounds?

Use every optimal path in each of two hard-decoded recognitions. Abstain on
ambiguous support. Do not expose text or assume the dictionary is ground truth.
"""
from __future__ import annotations

from collections import Counter, defaultdict

import quality_screen as screen
from qc import detectors, features, multimodal, phones, sound_choices, store, text_coverage as tc
from qc import voice_measure, voice_plan
from qc.speech_cache import Cache, check, identity

SCHEMA = "vocello.qc.clone-positions/1"
LANGUAGES = ("french", "italian")
COHORTS = ("english", "korean", "repeated")
ROLES = (*voice_measure.ASR, *sound_choices.ROLES)
SPLITS = ("words", "sounds", "vowels", "other")


def possible(target: list[str], heard: list[str]) -> list[set[str | None]] | None:
    """All observed symbols that a minimum-edit path can assign to each target. None means deletion."""
    try:
        alignment = tc.Alignment(target, heard)
    except ValueError:
        return None
    result: list[set[str | None]] = []
    for i, options in enumerate(alignment.options, start=1):
        values: set[str | None] = {heard[j - 1] for j in alignment.columns[i]
                                   if alignment.edges[i][j] & (tc.MATCH | tc.SUBSTITUTE)}
        if options & tc.DELETE:
            values.add(None)
        check(bool(values))
        result.append(values)
    return result


def joint(target: list[str], readings: list[list[str]]) -> list[str]:
    check(len(readings) == 2)
    a, b = (possible(target, seq) for seq in readings)
    if a is None or b is None:
        return ["missing"] * len(target)
    out = []
    for token, left, right in zip(target, a, b, strict=True):
        if left == right == {token}:
            out.append("match")
        elif token in left or token in right:
            out.append("uncertain")
        elif left == right == {None}:
            out.append("deletion")
        elif left == right and len(left) == 1:
            out.append("replacement")
        else:
            out.append("other")
    return out


def transition(a: str, b: str) -> str:
    adverse = ("deletion", "replacement", "other")
    if "missing" in (a, b):
        return "missing"
    if a == "match" and b in adverse:
        return "lost-" + b
    if b == "match" and a in adverse:
        return "gained-" + a
    if "uncertain" in (a, b):
        return "uncertain"
    return "retained" if a == b == "match" else "neither"


def _signals(cache: Cache, row: dict, state: dict, target: dict, ids: dict) -> dict:
    lang = target["language"]
    check(row["control"] is True and row["mode"] == "clone" and row["language"] == lang
          and row["text"] == target["text"] and state["resolvedLanguage"] == lang)
    # Cache durations are unrounded. Use the same verified waveform as in the parent report.
    check(store.audio_sha256(row["audio"]) == row["audioSHA256"])
    audio, rate = features.read_wav(row["audio"])
    seconds = len(audio) / rate
    out = cache.read(row, seconds)
    record = features.g2p_cached(row["text"], lang, cache.layout, ids)
    check(isinstance(record, dict))
    ipa = (record or {})["phones"]
    expected, owners = phones.normalize_with_owners(ipa, keep_rhotics=True, language=lang)
    optional = features.expected_optional((record or {}).get("words") or [], len(ipa))
    eligible = [not (optional and optional[o]) for o in owners]
    words = screen.normalized_units(row["text"], lang)
    texts = [screen.normalized_units(out[k]["text"], lang) if tc.usable(out.get(k), seconds) else []
             for k in voice_measure.ASR]
    sounds = [[x["phone"] for x in phones.recognized_phones(
        out[k].get("phones") or [], keep_rhotics=True, language=lang)]
        if k in out and not out[k].get("truncated") else [] for k in sound_choices.ROLES]
    check(bool(words) and bool(expected))
    return {"words": joint(words, texts), "sounds": joint(expected, sounds),
            "script": identity([words, expected, eligible]), "optional": eligible.count(False),
            "classes": ["skip" if not ok else "vowels" if symbol[0] in phones.VOWELS else "other"
                        for symbol, ok in zip(expected, eligible, strict=True)]}


def pairs(cache: Cache, stage: dict, ids: dict, *, repeated: bool) -> list[dict]:
    grouped: dict[tuple, dict] = defaultdict(dict)
    for row in stage["draws"]:
        if row["language"] in LANGUAGES and row["stage"] == "reuse":
            group = grouped[row["refLanguage"], row["pair"]]
            check(row["route"] not in group)
            group[row["route"]] = row
    result = []
    for (source, key), group in grouped.items():
        check(source in (("korean",) if repeated else COHORTS[:2]) and set(group) == set(voice_plan.ROUTES))
        a, b = (group[r] for r in voice_plan.ROUTES)
        check(all(a[k] == b[k] for k in ("profile", "language", "text", "seed")))
        row: dict = {"group": "repeated" if repeated else source, "language": a["language"], "pair": identity(key),
               "profile": a["profile"], "matched": identity([a["profile"], a["language"], a["text"], a["seed"]])}
        result.append(row)
        if any(target["id"] not in stage["takes"] for target in (a, b)):
            row.update(available=False)
            continue
        one, two = (stage["takes"][target["id"]] for target in (a, b))
        anchor = one["referenceSHA256"]
        check(bool(anchor) and anchor == two["referenceSHA256"])
        assays = stage["record"]["measurements"]
        left = _signals(cache, one, assays[a["id"]], a, ids)
        right = _signals(cache, two, assays[b["id"]], b, ids)
        check(all(left[k] == right[k] for k in ("script", "classes", "optional")))
        row.update(available=True, anchor=anchor, script=left["script"], optional=left["optional"])
        for kind in ("words", "sounds"):
            transitions = [transition(x, y) for x, y in zip(left[kind], right[kind], strict=True)]
            if kind == "words":
                row[kind] = transitions
            else:
                for split in ("sounds", "vowels", "other"):
                    row[split] = [t for c, t in zip(left["classes"], transitions, strict=True)
                                  if c != "skip" and split in ("sounds", c)]
    check(len(result) == (72 if repeated else 24))
    return result


def delta(items: list[str]) -> int:
    return sum(v.startswith("lost-") - v.startswith("gained-") for v in items)


def _stats(rows: list[dict], kind: str) -> dict:
    changes = Counter(t for r in rows for t in r[kind])
    anchors: dict[str, int] = defaultdict(int)
    for r in rows:
        anchors[r["anchor"]] += delta(r[kind])
    result = {"positions": sum(changes.values()), "status": dict(changes),
              "netLossPairs": sum(delta(r[kind]) > 0 for r in rows),
              "netGainPairs": sum(delta(r[kind]) < 0 for r in rows),
              "netLossReferences": sum(v > 0 for v in anchors.values()), "references": len(anchors)}
    for key in ("lost", "gained"):
        result[key] = sum(n for k, n in changes.items() if k.startswith(key + "-"))
        result[key + "Same"] = changes[key + "-replacement"] + changes[key + "-deletion"]
    return result


def recurrence(rows: list[dict], kind: str) -> dict:
    """Count positions where paired losses recur on both profiles. Keep initial sources separate."""
    scripts = {r["script"] for r in rows}
    check(bool(scripts))
    totals: Counter[str] = Counter()
    for script in sorted(scripts):
        samples = [r for r in rows if r["script"] == script]
        check(len({len(r[kind]) for r in samples}) == 1)
        new = [r for r in samples if r["group"] == "repeated"]
        if len(new) < 2 or len({r["profile"] for r in new}) < 2:
            continue
        check(len({r["anchor"] for r in new}) == len(new))
        for i in range(len(new[0][kind])):
            totals["positions"] += 1
            for event in ("lost", "gained"):
                hits = [r for r in new if r[kind][i].startswith(event + "-")]
                if 2 * len(hits) < len(new) or len({r["profile"] for r in hits}) < 2:
                    continue
                totals[event] += 1
                for k in COHORTS[:2]:
                    old = [r for r in samples if r["group"] == k]
                    if len(old) == 2:
                        totals[event + "Tested_" + k] += 1
                        n = sum(r[kind][i].startswith(event + "-") for r in old)
                        totals[event + "Any_" + k] += int(n > 0)
                        totals[event + "Both_" + k] += int(n == 2)
    return dict(totals)


def summarize(records: list[dict]) -> dict:
    total = {}
    for lang in LANGUAGES:
        group = [r for r in records if r["language"] == lang]
        per = {}
        matching = []
        for cohort in COHORTS:
            planned = [r for r in group if r["group"] == cohort]
            complete = [r for r in planned if r["available"]]
            matching.append({r["matched"] for r in planned})
            per[cohort] = {"pairs": len(planned), "complete": len(complete),
                           "optionalSkipped": sum(r["optional"] for r in complete),
                           **{k: _stats(complete, k) for k in SPLITS}}
        check(matching[0] == matching[1] == matching[2] and len(matching[0]) == 6)
        present = [r for r in group if r["available"]]
        total[lang] = {"sources": per, "recurrence": {k: recurrence(present, k) for k in SPLITS}}
    return total


def analyze_locked(layout: store.Layout, session: str, original: dict, repeat: dict, head: str, *, create: bool) -> dict:
    path = multimodal.session_dir(layout, session) / "position-contrasts.json"
    check(path.resolve() == path.absolute() and (not path.parent.exists() if create else path.is_file()))
    cache = Cache(layout, ROLES)
    ids = detectors.load_config(layout)["models"]
    records = []
    for index, group in enumerate((original, repeat)):
        check(not group["record"]["errors"] and not group["record"]["runnerFailures"])
        records.extend(pairs(cache, group, ids, repeated=bool(index)))
    summary = {"languages": summarize(records), "neverGates": True, "pronunciation": "NOT_ASSESSED"}
    evidence = {"schema": SCHEMA, "inputs": identity(cache.digests), "runners": cache.runners,
                "sources": [identity(s["record"]) for s in (original, repeat)], "rows": records, "summary": summary}
    if create:
        path.parent.mkdir(mode=0o700, parents=True, exist_ok=False)
        store.write_json_atomic(path, {"commit": head, "analysis": evidence})
    else:
        check(identity(evidence) == identity(store.read_json(path)["analysis"]))
    return summary
