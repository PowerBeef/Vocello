"""Advisory comparison of complete section endings with shorter script hypotheses."""
from __future__ import annotations

from pathlib import Path

import numpy as np

import quality_screen as screen
from qc import korean_content, korean_omissions, korean_projects, long_phones, multimodal, store
from qc import text_coverage as tc
from qc.speech_cache import Cache, check, identity, locked


def _costs(before: list[str], sentences: list[list[str]], after: list[str], heard: list[str]) -> list[int]:
    """Index by count of trailing sentences removed. Preserve at least one.

    Split the heard sequence at every possible boundary between the retained
    prefix and the unchanged following sections. Each hypothesis can choose
    its own best split, without inheriting a transcript alignment.
    """
    n = len(before) + sum(map(len, sentences)) + len(after)
    check(bool(heard) and bool(sentences) and all(sentences) and max(n, len(heard)) <= tc.MAX_UNITS
          and n * len(heard) <= tc.MAX_CELLS)
    observed = np.asarray(heard)
    indices = np.arange(len(heard) + 1, dtype=np.int32)
    advance = korean_omissions._advance
    right = advance(indices, np.asarray(after[::-1]), observed[::-1], indices)[::-1]
    left = advance(indices, np.asarray(before), observed, indices)
    costs = []
    for sentence in sentences:
        left = advance(left, np.asarray(sentence), observed, indices)
        costs.append(int((left + right).min()))
    return costs[::-1]


def _summarize(costs: list[list[int]]) -> dict:
    check(len(costs) == 4 and len(costs[0]) > 0 and all(len(c) == len(costs[0]) for c in costs))
    choices = [[i for i, value in enumerate(c) if value == min(c)] for c in costs]
    if len(costs[0]) == 1:
        return {"status": "noAlternative"}
    if any(len(c) != 1 for c in choices):
        return {"status": "tie"}
    if any(c != choices[0] for c in choices):
        return {"status": "disagreement"}
    omitted = choices[0][0]
    return {"status": "review" if omitted else "full", "trailingSentences": omitted,
            "minimumMargin": min(sorted(c)[1] - min(c) for c in costs),
            "minimumEditReduction": min(c[0] - min(c) for c in costs)}


def _readings(cache: Cache, take: dict, seconds: float) -> list[list[str]]:
    outputs = cache.read(take, seconds)
    check(all(tc.usable(outputs.get(role), seconds) for role in long_phones.ASR))
    return [screen.normalized_units(outputs[role]["text"], "korean") for role in long_phones.ASR]


def analyze(layout: store.Layout, session: str) -> dict:
    report = korean_projects.analyze(layout, session, "report")
    check(report["delivered"] > 0)
    folder = multimodal.session_dir(layout, session)
    clips = multimodal.session_dir(layout, session + "-windows")
    receipt = clips / "sections/sentences.json"
    check(receipt.resolve() == receipt.absolute())
    with locked(layout):
        quality = report["quality"]
        cache = Cache(layout, long_phones.ASR)
        takes, docs = long_phones._sources(layout, quality["run"], Cache(layout, long_phones.ASR + long_phones.ROLES))
        check(docs == quality["documents"])
        plans = long_phones._plan(clips, takes, create=False)
        previous = store.read_json(receipt)["analysis"]
        check(previous["models"] == cache.runners)
        sections = iter(korean_omissions._records(plans, previous, clips))
        requests = store.read_json(folder / "plan.json")["plan"]["takes"]
        indices = {t["takeID"]: i for i, t in enumerate(requests)}
        rows = []
        for plan in plans:
            whole = plan["row"]
            joined = _readings(cache, whole, plan["frames"] / long_phones.RATE)
            script = screen.normalized_units(whole["text"], "korean")
            cursor = start = 0
            for j, (end, following) in enumerate(plan["pauses"]):
                section = next(sections)
                row = section["source"]
                window, take = section["isolated"]
                check((start, end) == (row["start"], row["end"]))
                korean_content._slice(Path(whole["audio"]), start, end, Path(take["audio"]), create=False)
                isolated = _readings(cache, take, window.seconds)
                parts = [screen.normalized_units(text, "korean") for text in section["parts"]]
                units = [unit for part in parts for unit in part]
                stop = cursor + len(units)
                check(units == script[cursor:stop])
                costs = [_costs(script[:cursor], parts, script[stop:], heard) for heard in joined]
                costs.extend(_costs([], parts, [], heard) for heard in isolated)
                rows.append({"requestIndex": indices[whole["takeID"]], "section": j + 1,
                             "sentences": len(parts), **_summarize(costs)})
                cursor, start = stop, following
            check(cursor == len(script))
        check(next(sections, None) is None and len(rows) == report["deliveredSegments"]
              and identity(cache.digests) == previous["cacheSHA256"])
        return {"projects": report, "sections": rows, "neverGates": True, "omissionTruth": "NOT_ASSESSED"}
