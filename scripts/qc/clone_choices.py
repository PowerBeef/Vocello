"""Compare every fixed per-speaker choice on the tiny retained development set.

The preference below uses enrollment inputs only. Neither it nor an exhaustive
post-hoc comparison of the eight mappings is an adoption or release decision.
"""

from __future__ import annotations

from itertools import product

from qc import clone_contrasts, clone_identity, clone_speaker, store
from qc.speech_cache import Cache, check, identity


def _input(row: dict) -> dict:
    # The study screened the alternatives against a third recording before rendering.
    # Do not let its similarity or any synthesis evidence contribute to this choice.
    holds = clone_speaker._input_holds(row)
    return {"rates": row["rates"], "holds": holds}


def _prefer(original: dict, alternate: dict) -> bool:
    """Keep the original on disagreement or ties. No per-language or per-sample tuning."""
    if alternate["holds"]:
        return False
    if original["holds"]:
        return True
    changes = [b - a for a, b in zip(original["rates"], alternate["rates"], strict=True)]
    check(len(changes) == 2)
    return max(changes) <= 0 and min(changes) < 0


def _delta(pairs: list[tuple[dict, dict]], key: str) -> dict:
    values = [b[key] - a[key] for a, b in pairs if a.get(key) is not None and b.get(key) is not None]
    return clone_identity._change(values)


def _counts(pairs: list[tuple[dict, dict]]) -> dict:
    complete = [(a, b) for a, b in pairs if a.get("usable") == b.get("usable") == 2]
    return {"attempts": len(pairs),
            "refused": sum(b["outcome"] == "refused" for _, b in pairs),
            "gross": sum(b["gross"] for _, b in pairs),
            "newGross": sum(b["gross"] and not a["gross"] for a, b in pairs),
            "bothSource": sum(bool(b.get("bothSource")) for _, b in pairs),
            "dual": sum(b.get("usable") == 2 for _, b in pairs),
            "pairedDual": len(complete),
            "higherEdits": [sum(b["rates"][i] > a["rates"][i] for a, b in complete) for i in range(2)],
            "lowerEdits": [sum(b["rates"][i] < a["rates"][i] for a, b in complete) for i in range(2)],
            "anchor": _delta(pairs, "anchorSimilarity"), "own": _delta(pairs, "wholeSimilarity"),
            "worstSupported": _delta(pairs, "worst"),
            "lostFirst": sum(a.get("anchorFirst") is True and b.get("anchorFirst") is False for a, b in pairs)}


def _grid(pairings: dict, preferred: list[bool]) -> list[dict]:
    """One choice per speaker, fixed across all requests, both seeds and controls."""
    check(len(pairings) == len(preferred) == 3 and all(type(v) is bool for v in preferred))
    ids = list(pairings)
    for group in ("targets", "control"):
        keys = [(a["ordinal"], a["seedSet"]) for name in ids for a, _ in pairings[name][group]]
        check(len(keys) == len(set(keys)) == (8 if group == "targets" else 6))
        check(all({seed for index, seed in keys if index == i} == {40, 41} for i, _ in keys))
    output = []
    for choices in product((False, True), repeat=len(ids)):
        row = {"alternate": list(choices), "inputChoice": list(choices) == preferred}
        for group in ("targets", "control"):
            pairs = []
            for name, use in zip(ids, choices, strict=True):
                for a, b in pairings[name][group]:
                    check((a["ordinal"], a["seedSet"], a["mode"]) == (b["ordinal"], b["seedSet"], b["mode"]))
                    pairs.append((a, b if use else a))
            row[group] = _counts(pairs)
        output.append(row)
    return output


def _population(study: dict) -> list[dict]:
    """Describe unselected references separately. No alternative was rendered for those speakers."""
    sources = {v["index"]: _input(v) for v in study["references"]}
    attempts = study["attempts"]
    check(len(sources) == len(study["references"]) == 48
          and {v["reference"] for v in attempts} == set(sources)
          and len(attempts) == len({(v["ordinal"], v["seedSet"]) for v in attempts}) == 384)
    for key in sources:
        check(all(sum(t["seedSet"] == seed and t["reference"] == key for t in attempts) == 4 for seed in (40, 41)))

    result = []
    for pilot in (True, False):
        for held in (True, False):
            keys = {k for k, r in sources.items() if (k in clone_speaker.SELECTION) == pilot and bool(r["holds"]) == held}
            rows = [r for r in attempts if r["reference"] in keys]
            severe = [r for r in rows if r["limit"] or r["screenHigh"]]
            result.append({"selected": pilot, "inputHold": held, "references": len(keys), "attempts": len(rows),
                           "referencesWithGross": len({r["reference"] for r in severe}), "gross": len(severe),
                           "refused": sum(r["limit"] for r in rows), "dual": sum(r.get("usable") == 2 for r in rows),
                           "grossWithDual": sum(r.get("usable") == 2 for r in severe),
                           "crossLanguage": sum(r["cross"] for r in rows),
                           "crossLanguageGross": sum(r["cross"] for r in severe)})
    return result


def compare(layout: store.Layout, directory: str, references: str, plan: dict, pilot: dict, alt: dict, sources: dict,
            evidence: dict, report: dict, manifest: dict) -> dict:
    """Require all fourteen matched attempts and the replayed, untouched study."""
    study, _, _ = clone_contrasts._collect(layout, directory, references)
    check(study["source"] == report["referenceSource"] and study["receipts"][0]["plan"] == plan["planSHA256"])
    broader = _population(study)
    reference_checks = {plan["voices"][r["index"] - 1]["voice"]: r for r in study["references"]}
    names = [plan["voices"][i - 1]["voice"] for i in clone_speaker.SELECTION]
    check(len(set(names)) == 3 and set(names) == set(alt))
    inputs = []
    for name in names:
        original = _input(reference_checks[name])
        alternate = _input(sources[alt[name]["voice"]])
        inputs.append({"original": original, "alternate": alternate, "prefer": _prefer(original, alternate)})
    preferred = [v["prefer"] for v in inputs]
    rows = {r["id"]: r for r in report["rows"]}
    check(len(rows) == len(report["rows"]) == 28)
    recordings = {t["takeID"]: t for t in manifest["takes"]}
    cache = Cache(layout, ("asrA", "asrB", "speaker"))
    assigned: dict[str, dict[str, list]] = {}
    for idx, name in enumerate(names):
        other = alt[name]["voice"]
        assigned[name] = {}
        bank = {}
        for group in ("control", "targets"):
            pairs = []
            for n in pilot[group]:
                if plan["takes"][n - 1]["voice"] != name:
                    continue
                for left, right in zip(clone_identity.ORIGINAL, clone_speaker.ALTERNATE, strict=True):
                    a, b = rows.pop(f"{left}-{n}"), rows.pop(f"{right}-{n}")
                    check(a["requestSHA256"] == b["requestSHA256"] and a["enrollmentSHA256"] != b["enrollmentSHA256"])
                    for row, voice in ((a, name), (b, other)):
                        if row["outcome"] == "refused":
                            continue
                        take = recordings.pop(row["id"])
                        check(take["voice"] == voice)
                        ref = cache.read(take, row["duration"], roles=("speaker",))["speaker"]["reference"]
                        check(bank.setdefault(voice, ref) == ref)
                    pairs.append((a, b))
            assigned[name][group] = pairs
            inputs[idx][group] = {"original": _counts([(a, a) for a, _ in pairs]), "alternate": _counts(pairs)}
        anchor = evidence[other]["speaker"]["reference"]
        check(bank[other] == evidence[other]["speaker"]["whole"])
        inputs[idx]["referenceToAnchor"] = [clone_identity._similarity(bank[v], anchor) for v in (name, other)]
        inputs[idx]["betweenInputs"] = clone_identity._similarity(bank[name], bank[other])
    check(not rows and not recordings)
    grid = _grid(assigned, preferred)
    return {"schema": "vocello.qc.clone-choices/1", "neverGates": True, "independentEvaluation": "NOT_ASSESSED",
            "sourceSHA256": identity(report), "cacheSHA256": identity(cache.digests), "speakers": inputs, "choices": grid,
            "populationSHA256": identity(study), "population": broader}
