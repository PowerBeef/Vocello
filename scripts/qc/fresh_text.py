"""New development texts outside the published pool, the entire reserve frame and prior manifests."""
from __future__ import annotations

from collections import Counter

from qc import clone_support, review_reserve as reserve, store
from qc.speech_cache import check, identity


def eligible(text: str) -> bool:
    return (bool(text) and text[-1] in ".。!?" and clone_support.calibration_text(text) == text
            and all(c.isalpha() or c in " ',-、" for c in text[:-1]))


def select(rows: list[dict], blocked: set[str], quotas: list[list[int]]) -> list[dict]:
    """First eligible rows in pinned order. The caller supplies disjoint inclusive length bins."""
    taken: set[str] = set()
    result = []
    for low, high, count in quotas:
        check(0 < low <= high and count > 0)
        accepted = 0
        for row in rows:
            if not low <= row["length"] <= high or not eligible(row["text"]):
                continue
            key = reserve._compact(row["text"], row["language"])
            if not key or any(reserve._overlap(key, other) for other in taken | blocked):
                continue
            result.append(row)
            taken.add(key)
            accepted += 1
            if accepted == count:
                break
        check(accepted == count)
    return result


def draw(layout: store.Layout, language: str, quotas: list[list[int]], manifests: list[str] | None = None,
         *, planned: set[str] | None = None) -> dict:
    spec = reserve.contract(layout)
    # Reproduce the pinned pool and reserve from the same licensed input, then continue the ordering.
    skip = spec["framePerLanguage"]
    original, expanded = reserve._frame(layout, {**spec, "framePerLanguage": skip + 512})
    seen: Counter[str] = Counter()
    candidates, protected = [], set()
    for row in expanded:
        lang = row["language"]
        seen[lang] += 1
        if seen[lang] <= skip:
            protected.add(reserve._compact(row["text"], lang))
        elif lang == language:
            candidates.append(row)
    files, earlier, _ = reserve._archive(layout, manifests)
    blocked = original | protected | earlier | (planned or set())
    return {"contract": identity(spec), "manifests": files, "excluded": identity(sorted(blocked)),
            "rows": select(candidates, blocked, quotas)}
