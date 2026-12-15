"""Check an explicitly designated sequence, preserving decimal digits and protected syntax."""

from __future__ import annotations

import unicodedata

# Only the unambiguous, one-word-per-digit spellings for the current English fixture.
_ENGLISH = {word: str(i) for i, word in enumerate("zero one two three four five six seven eight nine".split())}


def _groups(raw: str, language: str, *, allow_words: bool) -> tuple[list[str], bool] | None:
    words = raw.split()
    if not words:
        return None
    result = []
    verbal = False
    for group in words:
        if group.isdecimal():
            result.append("".join(str(unicodedata.decimal(c)) for c in group))
        elif allow_words and language == "english" and group.casefold() in _ENGLISH:
            result.append(_ENGLISH[group.casefold()])
            verbal = True
        else:
            return None
    return result, verbal


def observe(expected: str, heard: str | None, language: str, *, truncated: bool = False) -> dict:
    """Never coerce a quantity, sign, currency, decimal point, identifier or ambiguous reading."""
    if heard is None or truncated:
        return {"grouping": "unavailable", "form": "truncated" if truncated else "missing"}
    target = _groups(expected, language, allow_words=False)
    actual = _groups(heard, language, allow_words=True)
    if target is None or actual is None:
        return {"grouping": "needsReview", "form": "indeterminate"}
    groups, words = actual
    identical = target[0] == groups
    ordered = "".join(target[0]) == "".join(groups)
    if words:
        return {"grouping": "needsReview", "form": "verbalOrdered" if ordered else "verbalDifferent"}
    if identical:
        return {"grouping": "sameUnits", "form": "sameUnits"}
    status = "sameDigitsRegrouped" if ordered else "differentDigits"
    return {"grouping": status, "form": status}
