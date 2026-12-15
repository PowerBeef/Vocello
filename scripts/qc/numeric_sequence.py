"""Check an explicitly designated sequence, preserving decimal digits and protected syntax."""

from __future__ import annotations

import re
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
    # A list of English digit names can carry ASR-inserted commas and a final stop.
    # Never strip the same punctuation from a numeral, sign or identifier.
    if language == "english" and re.fullmatch(r"[A-Za-z]+(?:,\s+[A-Za-z]+)+\.?", heard.strip()):
        heard = heard.strip().removesuffix(".").replace(",", "")
    actual = _groups(heard, language, allow_words=True)
    if target and re.fullmatch(r"\d+(?:-\d+)+", heard.strip()):
        # Keep the syntax visible as a separate form even if every digit is present.
        literal = "".join(str(unicodedata.decimal(c)) for c in heard.strip() if c != "-")
        same = literal == "".join(target[0])
        return {"grouping": "needsReview", "form": "hyphenatedOrdered" if same else "hyphenatedDifferent"}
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
