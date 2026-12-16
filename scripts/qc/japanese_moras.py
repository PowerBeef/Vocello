"""Japanese dictionary candidates for an offline pitch check. No text leaves the local runtime."""
from __future__ import annotations

import hashlib
import json
from pathlib import Path
import sys
import unicodedata

# A long vowel, nasal and geminate consume a mora but have no independent vowel anchor here.
VOWELS = {c: v for v, letters in (
    ("a", "アカガサザタダナハバパマヤラワヮァャヵ"),
    ("i", "イキギシジチヂニヒビピミリヰィ"),
    ("u", "ウクグスズツヅヌフブプムユルヴゥュ"),
    ("e", "エケゲセゼテデネヘベペメレヱェヶ"),
    ("o", "オコゴソゾトドノホボポモヨロヲォョ"),
) for c in letters}
JOINED = frozenset("ァィゥェォャュョヮ")
SPECIAL = frozenset("ーンッ")


def moras(pron: str) -> list[str] | None:
    """Return the broad vowel per mora. Unknown material must not acquire an accent label."""
    result: list[str] = []
    for i, c in enumerate(pron):
        if c in JOINED:
            if not i or pron[i - 1] in JOINED or not result[-1]:
                return None
            result[-1] = VOWELS[c]
        elif c in SPECIAL:
            result.append("")
        elif c in VOWELS:
            result.append(VOWELS[c])
        else:
            return None
    return result or None


def project(tokens: list[tuple[str, str, str, str]]) -> dict:
    """Represent only unambiguous, word-internal contrasts, away from adjacent nouns and affixes."""
    nuclei, candidates, counted = [], [], 0
    missing = nouns = 0
    for i, (pron, pos, subclass, accent) in enumerate(tokens):
        if pos in ("補助記号", "記号"):
            continue
        sequence = moras(pron)
        if sequence is None:
            missing += 1
            continue
        counted += len(sequence)
        cursor = len(nuclei)
        nuclei.extend(v for v in sequence if v)
        if pos != "名詞" or subclass != "普通名詞" or len(sequence) < 2:
            continue
        nouns += 1
        if (any(tokens[j][1] in ("名詞", "接頭辞", "接尾辞") for j in (i - 1, i + 1) if 0 <= j < len(tokens))
                or not accent.isascii() or not accent.isdigit() or int(accent) > len(sequence)):
            continue
        key = hashlib.sha256(pron.encode()).hexdigest()
        for j, (a, b) in enumerate(zip(sequence, sequence[1:])):
            if a and b:
                candidates.append({"index": cursor, "boundary": j + 1, "fall": int(accent) == j + 1,
                                   "nuclei": a + b, "reading": key})
            cursor += bool(a)
    return {"sequence": nuclei, "positions": candidates, "unread": missing, "nouns": nouns, "moras": counted}


def main() -> None:
    sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
    from qc.runners.espeak_g2p import JapaneseReader
    reader = JapaneseReader()
    inputs = json.load(sys.stdin)
    if not 1 <= len(inputs) <= 512 or not all(isinstance(t, str) and 0 < len(t) <= 4096 for t in inputs):
        raise ValueError("unexpected dictionary batch")
    result = []
    for text in inputs:
        rows, words = [], []
        for item in reader._tagger(unicodedata.normalize("NFKC", text)):
            entry = item.feature
            pron = getattr(entry, "pron", None)
            word = (pron if pron and pron != "*" else item.surface).strip()
            if word:
                words.append(word)
                rows.append((word, *(str(getattr(entry, k, "") or "") for k in ("pos1", "pos2", "aType"))))
        result.append({**project(rows), "readingHash": hashlib.sha256(" ".join(words).encode()).hexdigest()})
    print(json.dumps({"reader": reader.name, "rows": result}, allow_nan=False))


if __name__ == "__main__":
    main()
