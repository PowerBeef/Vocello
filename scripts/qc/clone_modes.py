"""Cache-only comparison of the same Clone speaker across two registered studies.

Never select an enrollment or modify the score. The third recording is common
to all arms, including minimum-similarity windows with enough speech support.
"""
from __future__ import annotations

import numpy as np

import quality_screen as screen
from qc import clone_contrasts, clone_identity, clone_isolation, speech_support, store
from qc.multimodal_audio import read_wav_mono_float
from qc.speech_cache import Cache, check, identity


def populations(plan: dict, pilot: dict, study: dict) -> dict:
    """Keep selected French failures apart from other voices and exact script controls."""
    cases = plan["takes"]
    chosen = {n for n in pilot["targets"] if cases[n - 1]["language"] == "french"}
    check(len(chosen) == 2 and all(cases[n - 1]["referenceLanguage"] == "english" for n in chosen))
    texts = {cases[n - 1]["text"] for n in chosen}
    voices = {cases[n - 1]["voice"] for n in chosen}
    check(len(texts) == len(voices) == len(chosen))
    groups = {k: [] for k in ("selected", "otherCross", "sameScript", "otherSame", "sameVoiceEnglish")}
    seen = set()
    for row in study["attempts"]:
        n, seed = row["ordinal"], row["seedSet"]
        check(type(n) is int and 1 <= n <= len(cases) and seed in (40, 41) and (n, seed) not in seen)
        seen.add((n, seed))
        case = cases[n - 1]
        check((case["language"] == "french") == row["french"] and case["crossLanguage"] == row["cross"])
        if row["french"]:
            if row["cross"]:
                check(case["referenceLanguage"] == "english")
                key = "selected" if n in chosen else "otherCross"
            else:
                key = "sameScript" if case["text"] in texts else "otherSame"
        elif case["voice"] in voices and not row["cross"]:
            check(case["language"] == "english")
            key = "sameVoiceEnglish"
        else:
            continue
        groups[key].append(row)
    check(len(seen) == 2 * len(cases) and all(groups.values()))
    return {name: {**clone_contrasts._tally(rows),
                   "scripts": len({cases[r["ordinal"] - 1]["text"] for r in rows}),
                   "voices": len({cases[r["ordinal"] - 1]["voice"] for r in rows})}
            for name, rows in groups.items()}


def anchored(cache: Cache, row: dict, take: dict | None, anchor: list) -> dict:
    if row["outcome"] == "refused":
        check(take is None)
        return row
    if take is None:
        raise ValueError("missing delivered Clone take")
    check(row["outcome"] == "generated" and row["id"] == take["takeID"])
    check(store.audio_sha256(take["audio"]) == take["audioSHA256"])
    x, hz = read_wav_mono_float(take["audio"])
    out = cache.read(take, len(x) / hz, roles=("speaker", "phones", "phonesB"))
    speaker = out["speaker"]
    check(speech_support.acoustic(x, hz, out)["speaker"] == row["speaker"])
    scored = speech_support.acoustic(x, hz, {**out, "speaker": {**speaker, "reference": anchor}})["speaker"]
    if scored is None or scored["anchor"] != "reference":
        raise ValueError("missing independent speaker windows")
    whole = clone_identity._similarity(speaker["whole"], anchor)
    if "anchorSimilarity" in row:
        check(row["anchorSimilarity"] == whole)
    return {**row, "anchor": whole, "anchorWorst": scored["worst"]["similarity"],
            "anchorSupported": (scored["worstSupported"] or {}).get("similarity")}


def paired(pairs: list[tuple[dict, dict]]) -> dict:
    delivered = [(a, b) for a, b in pairs if a["outcome"] == b["outcome"] == "generated"]
    usable = [(a, b) for a, b in delivered if a["usable"] == b["usable"] == 2]

    # Do not offset a worse transcription or missing window with a better whole-file score.
    supported = [(a, b) for a, b in usable if a["anchorSupported"] is not None and b["anchorSupported"] is not None]
    improved = [(a, b) for a, b in supported if all(b["rates"][i] <= a["rates"][i] for i in (0, 1))
                and any(b["rates"][i] < a["rates"][i] for i in (0, 1))]
    maintained = sum(b["anchor"] >= a["anchor"] and b["anchorSupported"] >= a["anchorSupported"] for a, b in improved)

    def delta(field: str) -> dict:
        return clone_identity._change([b[field] - a[field] for a, b in delivered
                                       if a[field] is not None and b[field] is not None])

    def counts(rows: list[dict]) -> dict:
        dual = [r for r in rows if r.get("usable") == 2]
        return {"refused": sum(r["outcome"] == "refused" for r in rows),
                "screenGross": sum(r["gross"] for r in rows), "dual": len(dual),
                "bothSource": sum(r["bothSource"] for r in dual),
                "bothHigh": sum(min(r["rates"]) >= screen.GROSS_ERROR_RATE for r in dual)}

    return {"planned": len(pairs), "before": counts([a for a, _ in pairs]), "after": counts([b for _, b in pairs]),
            "shared": len(delivered), "sharedDual": len(usable), "sharedDualSupported": len(supported),
            "lowerErrorWithoutIncrease": len(improved), "alsoMaintainWholeAndSupported": maintained,
            "errorRate": [clone_identity._change([b["rates"][i] - a["rates"][i] for a, b in usable])
                          for i in (0, 1)],
            "whole": delta("anchor"), "weakest": delta("anchorWorst"), "supported": delta("anchorSupported")}


def validate(a: dict, b: dict, c: dict, other: dict) -> None:
    """Bind originals before considering either intervention, including a refusal."""
    # Only the same-speaker study had a third recording. Its report has
    # already re-derived these three extra fields on every delivery.
    extra = {"anchorSimilarity", "anchorFirst", "worst"} if a["outcome"] == "generated" else set()
    check(not extra.intersection(other) and set(a) == set(other) | extra
          and all(a[k] == value for k, value in other.items()))
    check(a["mode"] == c["mode"] == clone_isolation.TEXT and b["mode"] == clone_isolation.AUDIO)
    check(a["enrollmentSHA256"] == b["enrollmentSHA256"] != c["enrollmentSHA256"])
    for key in ("requestSHA256", "ordinal", "seedSet"):
        check(a[key] == b[key] == c[key])


def replay(layout: store.Layout, head: str, directory: str, references: str, isolation: tuple[str, str],
           plan: dict, pilot: dict, alt: dict, evidence: dict, report: dict, manifest: dict) -> dict:
    """Caller already holds the cache lock and has revalidated the same-speaker study."""
    from qc.clone_speaker import ALTERNATE

    rule, items, takes, mode, receipt = clone_identity._sources(layout, head, directory, *isolation, references)
    check(rule == pilot)
    study, _, _ = clone_contrasts._collect(layout, directory, references)
    check(study["source"] == report["referenceSource"] and study["receipts"][0]["plan"] == plan["planSHA256"])
    m = {r["id"]: r for r in items}
    s = {r["id"]: r for r in report["rows"]}
    previous = {t["takeID"]: t for t in takes}
    current = {t["takeID"]: t for t in manifest["takes"]}
    check(len(m) == len(items) == 44 and len(s) == len(report["rows"]) == 28
          and len(current) == len(manifest["takes"]) and len(previous) == len(takes))
    cache = Cache(layout, ("asrA", "asrB", "speaker", "phones", "phonesB"))
    groups: dict[str, list] = {}
    for group in ("targets", "control"):
        for n in pilot[group]:
            case = plan["takes"][n - 1]
            donor = alt[case["voice"]]["voice"]
            anchor = evidence[donor]["speaker"]["reference"]
            language = case["referenceLanguage"] + "To" + case["language"].capitalize()
            pairs = groups.setdefault(group + "-" + language, [])
            for names in zip(clone_identity.ORIGINAL, clone_identity.AUDIO, ALTERNATE, strict=True):
                left, right, swap = (f"{name}-{n}" for name in names)
                a, b, c = s.pop(left), m.pop(right), s.pop(swap)
                validate(a, b, c, m.pop(left))
                original, copy = current.pop(left, None), previous.pop(left, None)
                check((original is None) == (copy is None))
                if original is not None and copy is not None:
                    # Different WAV dates are expected across the two sessions.
                    check(all(original[k] == copy[k] for k in ("voice", "text", "language", "seed", "referenceSHA256")))
                    x, hz = read_wav_mono_float(original["audio"])
                    y, rate = read_wav_mono_float(copy["audio"])
                    check(hz == rate == 24000 and np.array_equal(x, y)
                          and store.audio_sha256(copy["audio"]) == copy["audioSHA256"])
                pairs.append((anchored(cache, a, original, anchor),
                              anchored(cache, b, previous.pop(right, None), anchor),
                              anchored(cache, c, current.pop(swap, None), anchor)))
    check(not s and not current and sum(map(len, groups.values())) == 14)
    return {"schema": "vocello.qc.clone-modes/1", "neverGates": True, "independentEvaluation": "NOT_ASSESSED",
            "recordingSHA256": identity(report), "modeSHA256": receipt, "populationSHA256": identity(study),
            "cacheSHA256": identity(cache.digests), "conditioning": mode["conditioning"],
            "populations": populations(plan, pilot, study),
            "groups": {key: {"audioOnly": paired([(a, b) for a, b, c in rows]),
                             "sameSpeakerAlternate": paired([(a, c) for a, b, c in rows])}
                       for key, rows in groups.items()}}
