"""Independent CPU Talker check on *verified* built-in Japanese and Korean histories.

No free-form text, generation, KV cache or model discovery. The replay caller has already
bound the original plans, codes, model files and native outputs to the capture.
"""
from __future__ import annotations

import base64
import hashlib
import json
from pathlib import Path
import re
import unicodedata

import numpy as np

from qc import speech_trace, store, text_influence
from qwen3_dense import Weights, check
from qwen3_feedback import measure
from qwen3_history import compare, read_logits
from qwen3_reading import Reading, ReadingSample, matched_delays, sentence_widths


def pieces(text: str) -> list[str]:
    """Qwen2 pre-split restricted to the alphabet of the registered traces."""
    text = unicodedata.normalize("NFC", text)
    # No contractions, numeric, newline or repeated-space branches are needed on
    # these inputs. Never silently generalize this diagnostic to other scripts.
    kinds = {"Lo": "L", "Lm": "L", "Po": "P"}
    mask = "".join(" " if c == " " else kinds.get(unicodedata.category(c), "?") for c in text)
    check(0 < len(mask) <= 2048 and "?" not in mask and "'" not in text and "  " not in mask and
          mask == mask.strip(), "unsupported trace alphabet")
    rows = [text[m.start():m.end()] for m in re.finditer(r"[^L]?L+| ?P+", mask)]
    check("".join(rows) == text, "incomplete trace split")
    return rows


def byte_characters() -> dict[int, str]:
    keep = {*range(33, 127), *range(161, 173), *range(174, 256)}
    result = {i: chr(i) for i in keep}
    result.update({b: chr(256 + i) for i, b in enumerate(n for n in range(256) if n not in keep)})
    return result


def merge(symbols: list[str], ranks: dict[tuple[str, str], int]) -> list[str]:
    """Merge every non-overlapping occurrence of the first-ranked pair."""
    while len(symbols) > 1:
        pair = min(zip(symbols, symbols[1:]), key=lambda p: ranks.get(p, 1 << 30))
        if pair not in ranks:
            break
        merged = []
        i = 0
        while i < len(symbols):
            if i + 1 < len(symbols) and (symbols[i], symbols[i + 1]) == pair:
                merged.append(symbols[i] + symbols[i + 1])
                i += 2
            else:
                merged.append(symbols[i])
                i += 1
        symbols = merged
    return symbols


class TraceTokens:
    def __init__(self, model: Path):
        self.vocab = store.read_json(model / "vocab.json")
        lines = (model / "merges.txt").read_text(encoding="utf-8").split("\n")
        if lines[0].startswith("#version"):
            lines = lines[1:]
        pairs = [line.split(" ") for line in lines if line]
        check(len(pairs) == 151387 and all(len(t) == 2 for t in pairs), "unexpected merge table")
        self.published = {(a, b): i for i, (a, b) in enumerate(pairs)}
        self.current = {k: i for k, i in self.published.items() if not k[0].startswith("#")}
        check(len(self.published) - len(self.current) == 96, "unexpected merge exclusions")
        self.letters = byte_characters()

    def widths(self, text: str, language: str, ids: list[int]) -> list[int]:
        # Each byte maps to exactly one code point in the BPE alphabet.
        parts = text_influence._parts(unicodedata.normalize("NFC", text), language)
        tokens = [part for word in pieces(text) for part in merge([self.letters[b] for b in word.encode()], self.current)]
        check([self.vocab[t] for t in tokens] == ids[3:-5], "different reading token order")
        return sentence_widths(parts, [len(t) for t in tokens])

    def chat(self, text: str, trace: dict) -> tuple[list[int], bool]:
        words = [[self.letters[b] for b in piece.encode()] for piece in pieces(text)]

        def encode(ranks: dict[tuple[str, str], int]) -> list[int]:
            return [self.vocab[part] for word in words for part in merge(word, ranks)]

        body = encode(self.current)
        ids = [151644, 77091, 198, *body, 151645, 198, 151644, 77091, 198]
        check(len(ids) == trace["chatTokens"] and len(body) == trace["targetTokens"] and
              all(type(i) is int and 0 <= i < 151936 for i in ids), "unexpected trace tokens")
        digest = hashlib.sha256(np.asarray(ids, dtype="<i8").tobytes()).digest()
        check(digest == base64.b64decode(trace["tokenDigest"], validate=True), "different trace tokens")
        return ids, body == encode(self.published)


def inputs(w: Weights, ids: list[int], controls: list[int], codes: np.ndarray,
           trailing: bool) -> tuple[np.ndarray, int]:
    """Return the prompt plus feedback for a known prefix, and the row for the first choice."""
    bos, eos, pad = w.text([151672, 151673, 151671])
    blank, start = w.codec([2148, 2149])
    text = w.text(ids)
    target = text[3:-5]
    prefix = [text[:3], w.codec(controls) + pad, (blank + bos)[None]]
    if trailing:
        prefix.append(target[:1] + start)
        tail = np.vstack([target[1:], eos])
    else:
        prefix.extend([np.vstack([target, eos]) + blank, (start + pad)[None]])
        tail = pad[None]
    pre = np.vstack(prefix)
    feedback = w.frames(codes) + np.vstack([tail, np.broadcast_to(pad, (len(codes), len(pad)))])[:len(codes)]
    return np.vstack([pre, feedback]), len(pre) - 1


def selection(count: int, indices: list[int]) -> list[int]:
    check(0 < count <= 27 and len(indices) == len(set(indices)) and
          all(type(i) is int and 0 <= i < count for i in indices), "duplicate or invalid history index")
    return indices or list(range(count))


def analyze(folder: Path, model: Path, requests: list[dict], captured: list[dict], indices: list[int],
            *, reading: bool = False, probes: dict | None = None,
            feedback: str | None = None, predictor: list[dict] | None = None) -> dict:
    check(len(requests) == len(captured), "wrong history count")
    selected = selection(len(captured), indices)
    config = store.read_json(model / "config.json")["talker_config"]
    vocab = TraceTokens(model)
    w = Weights(model / "model.safetensors")
    rows = []
    samples: dict[int, ReadingSample] = {}
    for i in selected:
        native = captured[i]
        request = requests[i]
        path = speech_trace._file(folder, f"trace-{i}.json")
        data = path.read_bytes()
        check(hashlib.sha256(data).hexdigest() == native["traceSHA256"], "changed history input")
        trace = json.loads(data)
        language = request["language"]
        check(language in ("japanese", "korean") and request["cell"] == native["cell"] and
              type(request["longForm"]) is bool, "unexpected conditioning")
        probe = None if probes is None else probes[native["traceSHA256"]]
        check(probe is None or (reading and probe["language"] == language), "mismatched influence language")
        ids, same = vocab.chat(request["text"], trace)
        controls = [2154, 2156, config["codec_language_id"][language], 2157, config["spk_id"][request["speaker"]]]
        codes = np.asarray(trace["codes"], dtype=np.int32)
        x, first = inputs(w, ids, controls, codes, request["longForm"])
        check(first + 1 == trace["promptRows"] and len(codes) + 1 == native["steps"], "wrong prompt or feedback")
        observer = (Reading(first, len(codes), vocab.widths(request["text"], language, ids), request["longForm"])
                    if reading else None)
        hidden = w.stack(x, observe=observer)[first:]
        logits = w.linear(hidden, "codec_head")
        if observer is not None:
            # Bind speaker, language, text and feedback to the actual native prompt.
            digests = [base64.b64decode(trace[name], validate=True)
                       for name in ("tokenDigest", "prefillDigest", "trailingDigest")]
            check(all(len(digest) == 32 for digest in digests), "invalid prompt digest")
            key = hashlib.sha256(b"".join(digests)).hexdigest()
            samples[i] = ReadingSample(key, request["seed"], tuple(observer.widths), observer.trailing,
                                       observer.positions(5))
        result = {}
        for kind in ("fp16", "fp32"):
            baseline, digest = read_logits(folder / "native", i, kind, len(codes))
            check(digest == native[kind], "changed history logits")
            result[kind] = compare(baseline, logits, codes[:, 0], request["seed"])
            if kind == "fp16" and observer is not None:
                result["reading"] = {**observer.report(baseline, codes[:, 0], request["seed"], probe),
                                     "denseLogitsSHA256": hashlib.sha256(logits.tobytes()).hexdigest(),
                                     "denseHiddenSHA256": hashlib.sha256(hidden.tobytes()).hexdigest()}
        if feedback:
            if predictor is None or len(predictor) != len(captured):
                raise ValueError("incomplete predictor history")
            check(predictor[i]["traceSHA256"] == native["traceSHA256"], "changed predictor order")

            def compute(edited: np.ndarray) -> np.ndarray:
                sequence, offset = inputs(w, ids, controls, edited, request["longForm"])
                check(first == offset, "changed prompt layout")
                return w.linear(w.stack(sequence)[first:], "codec_head")

            result["feedback"] = measure(folder / "native", i, predictor[i], codes, request["seed"],
                                         logits, compute, feedback)
        rows.append({"index": i, "samePublishedIDs": same, "steps": len(logits), **result})
    if reading:
        for row in rows:
            current = samples[row["index"]]
            peers = [other for other in samples.values()
                     if other.conditioning == current.conditioning and other is not current]
            row["reading"]["matchedDelays"] = matched_delays(current, peers)
    return summary(rows)


def summary(rows: list[dict]) -> dict:
    steps = sum(r["steps"] for r in rows)
    totals = {}
    for kind in ("fp16", "fp32"):
        results = [row[kind] for row in rows]
        totals[kind] = {
            "maxAbsLogit": max(r["maxAbsLogit"] for r in results),
            "maxRawTV": max(r["rawTV"]["max"] for r in results),
            "meanRawTV": sum(r["rawTV"]["mean"] * r["steps"] for r in results) / steps,
            "meanFilteredTV": sum(r["sampleTV"]["mean"] * r["steps"] for r in results) / steps,
            "differentRawBest": sum(r["differentRawBest"] for r in results),
            "differentDraws": sum(r["differentDraws"] for r in results),
        }
    # These are engineering limits on the dense FP32 comparison only.
    full = totals["fp32"]
    return {"steps": steps, "samePublishedIDs": sum(r["samePublishedIDs"] for r in rows),
            "withinTolerance": full["maxAbsLogit"] <= .005 and full["maxRawTV"] <= .001,
            **totals, "rows": rows}
