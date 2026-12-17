"""Challenge a blinded exact-word selector on frozen public speech with known script changes."""
from __future__ import annotations

from collections import Counter, defaultdict

import quality_screen as screen
from qc import detectors, features, multimodal, preference, store, text_coverage, wording_controls as wording
from qc.speech_cache import Cache, check, identity, locked


def votes(original: tuple, changed: tuple) -> str:
    """A nominates an exact reading. B verifies independently. No acoustic inference."""
    rows = [{"status": "ok", "a": None if a is None else int(not a)} for a in (original[0], changed[0])]
    choice = preference.nominate(rows)
    if None in (*original, *changed):
        return "abstain"
    if original == changed == (True, True):
        return "tie"
    if choice == 0 and original[1] and not changed[1]:
        return "original"
    if choice == 1 and changed[1] and not original[1]:
        return "changed"
    return "abstain"


def summarize(counts: Counter, neutral: bool) -> dict:
    n = sum(counts.values())
    errors = counts["changed"] + (counts["original"] if neutral else 0)
    return {"cases": n, **dict(counts), "false": errors, "falseInterval": preference.interval(errors, n),
            "missed": None if neutral else n - counts["original"]}


def run(layout: store.Layout, session: str, signals: str, *, create: bool) -> dict:
    study = multimodal.session_dir(layout, signals) / "study.json"
    directory = multimodal.session_dir(layout, session)
    dest = directory / "challenge.json"
    check(study.resolve() == study.absolute() and dest.resolve() == dest.absolute())
    with locked(layout) as head:
        cache = Cache(layout, wording.ROLES)
        cases, _, _, pins = wording._source(layout, study, cache, detectors.load_config(layout))
        by_language: dict[str, dict[str, Counter]] = defaultdict(lambda: defaultdict(Counter))
        families: dict[str, set] = defaultdict(set)
        for row, tests, _ in cases:
            samples, rate = features.read_wav(row["audio"])
            seconds = len(samples) / rate
            out = cache.read(row, seconds)
            lang = row["language"]
            families[lang].add(row["family"])
            words = [screen.normalized_units(out[role]["text"], lang)
                     if role in out and text_coverage.usable(out[role], seconds) else None for role in wording.ROLES]
            results = {}
            for label, case in tests.items():
                target = screen.normalized_units(case["text"], lang)
                results[label] = tuple(target == heard if heard and target else None for heard in words)
            for label in wording.CASES[1:]:
                outcome = votes(results["original"], results[label]) if label in results else "missing"
                for group in (lang, "total"):
                    by_language[group][label][outcome] += 1
        check(set(families) == set(store.LANGUAGES))
        summary = {lang: {label: summarize(counts, label == "normalized") for label, counts in tests.items()}
                   for lang, tests in by_language.items()}
        record = {"schema": 1, "pins": pins, "measurements": identity(cache.digests),
                  "families": {k: len(v) for k, v in families.items()}, "results": summary}
        if create:
            directory.mkdir(parents=True, mode=0o700, exist_ok=False)
            store.write_json_atomic(dest, {"commit": head, "record": record})
        else:
            check(store.read_json(dest)["record"] == record)
        return {"families": record["families"], "results": summary, "diagnosticOnly": True}
