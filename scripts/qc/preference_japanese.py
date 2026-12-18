"""Bounded Japanese reading comparisons on frozen evidence. No text rewrites or scoring changes."""
from __future__ import annotations

import math
import unicodedata

import numpy as np

import quality_screen as screen
from qc import evidence, features, phones, pronunciation, text_coverage as tc
from qc.speech_cache import check


def units(text: str) -> list[str]:
    return screen.normalized_units(text, "japanese")


def forced(script: str, heard: str) -> dict[int, str]:
    """Return only substitutions with one unambiguous heard index on every optimal path."""
    target, actual = units(script), units(heard)
    if not target or not actual:
        return {}
    path = tc.Alignment(target, actual)
    out = {}
    for i, kinds in enumerate(path.options):
        left, right = path.columns[i:i+2]
        if kinds == tc.SUBSTITUTE and len(left) == len(right) == 1 and right[0] == left[0] + 1:
            out[i] = actual[left[0]]
    return out


def shared_change(script: str, pairs: list[tuple[str, str]]) -> tuple[int, str, int] | None:
    """Require both ASRs on other voices. Never break a tie by selecting one alignment."""
    observations = [(forced(script, a), forced(script, b)) for a, b in pairs]
    changes = []
    for i, original in enumerate(units(script)):
        values = {entry[i] for pair in observations for entry in pair if i in entry}
        support = sum(i in a and i in b for a, b in observations)
        if len(values) != 1 or support < 2:
            continue
        replacement = next(iter(values))
        if (unicodedata.name(original, "").startswith("CJK UNIFIED IDEOGRAPH-")
                and unicodedata.name(replacement, "").startswith("HIRAGANA LETTER ")):
            changes.append((i, replacement, support))
    return changes[0] if len(changes) == 1 else None


def substitute(script: str, index: int, replacement: str) -> str:
    """Keep punctuation, whitespace and all other code points for the isolated reader probe."""
    positions = [i for i, ch in enumerate(script) if units(ch)]
    check([script[i].lower() for i in positions] == units(script) and 0 <= index < len(positions)
          and len(replacement) == 1 and units(replacement) == [replacement])
    at = positions[index]
    return script[:at] + replacement + script[at+1:]


def span(reference: list, rival: list) -> dict | None:
    """Minimal single replacement bracket. Bounds describe a hypothesis, not timed audio."""
    if reference == rival:
        return None
    start = 0
    limit = min(len(reference), len(rival))
    while start < limit and reference[start] == rival[start]:
        start += 1
    tail = 0
    while start + tail < limit and reference[-tail-1] == rival[-tail-1]:
        tail += 1
    return dict(start=start, stop=len(reference)-tail, added=len(rival)-start-tail)


def likelihood(scores: np.ndarray, labels: list[str], path: list[str]) -> tuple[float, int] | None:
    """Sum over all distinct full tokenizations. Incomplete inventories or budgets abstain."""
    broad = phones.normalize(path, keep_rhotics=True, language="japanese")
    if not broad or len(broad) > 512:
        return None
    tokens, truncated = pronunciation._tokenizations(broad, labels, 32)
    if truncated or not tokens:
        return None
    values = np.array([phones.ctc_log_likelihood(scores, t) for t in tokens])
    total = float(phones._logsumexp(values))
    return (total, len(tokens)) if math.isfinite(total) else None


def score(layout, ids: dict, take: dict, output: dict, role: str, candidates: list[list]) -> dict:
    """Compare every transcript hypothesis to the same recorded utterance, including other voices' hypotheses."""
    data, meta = evidence.load_posteriors(layout, ids[role], take["audioSHA256"], output)
    check(data is not None and meta["inputStatus"] == "complete")
    if data is None:
        raise ValueError("missing cached phone probabilities")
    vocab = data["vocab"]
    check(len(set(vocab)) == len(vocab) and any(token in phones.BLANK_TOKENS for token in vocab))
    labels, groups, folded = phones.ctc_labels(vocab)
    scores = phones.merged_logprobs(data["logprobs"], groups, folded)
    check(bool(labels) and bool(np.allclose(phones._logsumexp(scores, axis=1), 0., atol=.002)))
    results = []
    for path in candidates:
        match = phones.compare(path, output["phones"], language="japanese",
                               model_dir=layout.model_dir(ids["g2p"]))
        check(match["distance"] == "panphon" and bool(match["recognized"]))
        fit = likelihood(scores, labels, path)
        results.append({"cost": round(sum(op["cost"] for op in match["ops"]), 6),
                        "per": match["features"]["per"], "tokens": fit[1] if fit else None,
                        "logProbability": round(fit[0], 6) if fit else None})
    return dict(input=meta, paths=results)


def reading(layout, ids: dict, text: str) -> list:
    found = features.g2p_cached(text, "japanese", layout, ids)
    if not found or not found.get("phones"):
        raise ValueError("missing cached Japanese pronunciation")
    return list(found["phones"])


def direction(measured: dict, candidate: int) -> str:
    """Require both phone recognizers and both views to favor the same path."""
    if candidate == 0:
        return "same"
    check(set(measured) == set(pronunciation.ROLES))
    votes = []
    for role in pronunciation.ROLES:
        paths = measured[role]["paths"]
        a, b = paths[0], paths[candidate]
        if a["logProbability"] is None or b["logProbability"] is None:
            return "unavailable"
        votes.extend([a["cost"] - b["cost"], b["logProbability"] - a["logProbability"]])
    if min(votes) > 0:
        return "alternative"
    if max(votes) < 0:
        return "script"
    return "mixed"
