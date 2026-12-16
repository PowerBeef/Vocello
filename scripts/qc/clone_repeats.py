"""Change the recording of the same Design request. Preserve every matched target and both Clone routes."""
from __future__ import annotations

from collections import Counter, defaultdict
from pathlib import Path

import quality_screen as screen
from qc import crossed_clone, store, voice_matrix, voice_measure, voice_plan
from qc.speech_cache import check, identity

VERSION = {"name": "source-repeats", "version": 1}
REPEATS = 6
TARGETS = ("french", "italian")


def _targets(draws: list[dict]) -> list[dict]:
    return [r for r in draws if r["stage"] == "reuse" and r["language"] in TARGETS and r["refLanguage"] == "korean"]


def _repeat(draws: list[dict]) -> list[dict]:
    """One shared seed per repetition of the two Design requests. Do not change target seeds."""
    sources = [r for r in draws if r["stage"] == "references" and r["language"] == "korean"]
    targets = _targets(draws)
    check(sorted(r["profile"] for r in sources) == [0, 1] and len(targets) == 24)
    counts = Counter((r["profile"], r["language"], r["route"]) for r in targets)
    check(all(counts[p, lang, route] == 3 for p in (0, 1) for lang in TARGETS for route in voice_plan.ROUTES))
    out = []
    seeds = [screen.take_seed(VERSION, 1, f"source-{i}") for i in range(REPEATS)]
    check(len(set(seeds)) == REPEATS and set(seeds).isdisjoint(r["seed"] for r in draws))
    for i, seed in enumerate(seeds):
        for src in sources:
            name = f"ko-{src['profile']}-r{i}"
            out.append(dict(src, pair=name, id=name + "-ref", order=0, seed=seed, repetition=i))
        for row in targets:
            suffix = f"-r{i}"
            out.append(dict(row, id=row["id"] + suffix, pair=row["pair"] + suffix, repetition=i))
    check(len({r["id"] for r in out}) == len(out))
    return out


def selections(draws: list[dict], scores: dict) -> dict:
    """A failed reference removes both routes. Never substitute a different recording."""
    refs = {(r["profile"], r["repetition"]): r["id"] for r in draws if r["stage"] == "references"}
    check(len(refs) == REPEATS * 2 and set(refs.values()) == set(scores))
    result = {}
    for r in _targets(draws):
        key = refs[r["profile"], r["repetition"]]
        sample = scores[key]
        ok = (sample["outcome"] == "generated" and sample["finishReason"] == "eos"
              and 1 <= sample["seconds"] <= 30 and sample["content"] == "dualExact")
        result[r["id"]] = key if ok else None
    check(len(result) == REPEATS * 24)
    return result


def summarize(plan: dict, scores: dict) -> dict:
    draws = plan["draws"]
    refs = {r["id"]: scores[r["id"]] for r in draws if r["stage"] == "references"}
    picks = selections(draws, refs)
    eligible = {v for v in picks.values() if v is not None}
    distinct = {refs[k]["pcm"] for k in eligible}
    summary = {"references": voice_measure._count(list(refs.values())), "eligible": len(eligible),
               "distinct": len(distinct), "new": len(distinct - set(plan["originalPCM"])),
               "byProfile": {str(p): sum(r["profile"] == p and r["id"] in eligible for r in draws)
                             for p in (0, 1)}, "neverGates": True, "identity": "NOT_ASSESSED"}
    if scores.keys() == refs.keys():
        return summary
    check(set(scores) == set(refs) | set(picks))
    groups = defaultdict(list)
    for r in _targets(draws):
        sample = scores[r["id"]]
        picked = picks[r["id"]]
        check((sample["outcome"] == "missingReference") == (picked is None))
        if sample["outcome"] == "generated":
            check(sample["reference"] == picked)
        for group in ("all", r["language"], str(r["profile"]), f"{r['profile']}-{r['repetition']}"):
            groups[group].append({**r, **sample})
    return {**summary, "outcomes": voice_measure._count([scores[k] for k in picks]),
            "pairs": {k: crossed_clone._summarize(v) for k, v in groups.items()}}


def _plan(draws: list[dict], data: dict, refs: dict, outcomes: dict) -> dict:
    models = {outcomes[r["id"]]["result"]["modelIntegrityManifestDigest"] for r in _targets(draws)
              if outcomes[r["id"]]["outcome"] == "generated"}
    check(len(models) == 1)
    originals = [screen.pcm_digest(Path(refs[r["id"]]["audio"])) for r in draws
                 if r["stage"] == "references" and r["language"] == "korean"]
    return {"schema": "vocello.qc.clone-repeats/1", "version": VERSION, "draws": _repeat(draws),
            "parent": identity(data), "originalPCM": originals, "model": models.pop(),
            "neverGates": True, "evaluationOnly": True}


def run(layout: store.Layout, source: str, session: str, step: str, stage: str | None, head: str,
        draws: list[dict], data: dict, refs: dict, outcomes: dict, *,
        language_session: str | None = None, create_language: bool = False) -> dict:
    """Enter only after the crossed comparison has been fully replayed under the host lock."""
    plan = _plan(draws, data, refs, outcomes)
    archive = {} if language_session is not None else None
    summary = voice_matrix._run_locked(layout, source, session, step, stage, head, True, archive, repeat_plan=plan)
    if archive is not None and language_session is not None:
        from qc import clone_language
        return clone_language.analyze_locked(layout, language_session, archive, summary, head, create=create_language)
    return summary
