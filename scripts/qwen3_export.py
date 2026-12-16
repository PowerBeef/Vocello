#!/usr/bin/env python3
"""Isolated parent-to-hybrid transport check. Never activates, signs, installs or publishes weights."""
from __future__ import annotations

import argparse
from collections import Counter, defaultdict
import hashlib
import json
from pathlib import Path
import struct
import sys

import numpy as np

from qc import multimodal, store
from qc.speech_cache import locked
from qwen3_dense import Weights, check
from qwen3_packing import ARITHMETIC, Affine, encode, expand, recipe
from qwen3_reference import CATALOG, OFFICIAL, digest, models

PARENTS = {
    "pro_clone": ("fd4b254389122332181a7c3db7f27e918eec64e3",
                  "38fc7fc51c5e776e840414b6fd443962e9411b9654888fd7913e4da643cb857c"),
    "pro_custom": ("0c0e3051f131929182e2c023b9537f8b1c68adfe",
                   "38b1d5971bdbd982b561cccec982669a53b0537c3cf5e9bd4778ed07bb2f5137"),
    "pro_design": ("5ecdb67327fd37bb2e042aab12ff7391903235d3",
                   "391e8db219f292c515297cdceeb43e4eae67cdde35fa57e79a6a8a532fca0522"),
}
PARTS = ("weight", "scales", "biases")
CONFIG_FILES = ("generation_config.json", "preprocessor_config.json", "vocab.json", "merges.txt",
                "tokenizer_config.json", "speech_tokenizer/config.json", "speech_tokenizer/configuration.json",
                "speech_tokenizer/preprocessor_config.json",
                "speech_tokenizer/model.safetensors")


def verify(layout: store.Layout, source: str) -> dict[str, Path]:
    parent = layout.private / multimodal.validate_session_name(source) / "parents"
    check(parent.resolve() == parent.absolute(), "unexpected source location")
    index = {v["modelID"]: v for v in store.read_json(layout.root / CATALOG)["artifacts"]}
    roots = {}
    for mid, (_, expected) in PARENTS.items():
        path = parent / mid
        files = {v["relativePath"]: v["sha256"] for v in index[mid]["files"]}
        pins = {key: files[key] for key in CONFIG_FILES}
        pins["model.safetensors"] = expected
        check(all((path / k).resolve() == (path / k).absolute() and store.sha256_file(path / k) == v
                  for k, v in pins.items()), "parent or tokenizer mismatch")
        config = path / "config.json"
        check(config.absolute() == config.resolve() and digest(store.read_json(config)) == OFFICIAL[mid],
              "parent config mismatch")
        roots[mid] = path
    return roots


def view(model: Weights, key: str) -> np.ndarray:
    entry = model.header[key]
    a, b = entry["data_offsets"]
    item = {"U32": "<u4", "BF16": "<u2"}[entry["dtype"]]
    return model.raw[model.start + a:model.start + b].view(item).reshape(entry["shape"])


def _format(tensors: dict, bits: dict[str, int]) -> tuple[dict, bytes, int]:
    """Derive sorted safetensors layout from the parent alone, with just the registered recipe."""
    formats = {}
    for key, entry in tensors.items():
        if key == "__metadata__":
            continue
        check(entry["dtype"] == "BF16", "unexpected parent type")
        shape = entry["shape"]
        module = key.removesuffix(".weight")
        if key.endswith(".weight") and module in bits:
            rows, width = shape
            check(width % 64 == 0 and bits[module] in (4, 8), "bad affine layout")
            formats[key] = ("U32", [rows, width * bits[module] // 32])
            for suffix in PARTS[1:]:
                formats[module + "." + suffix] = ("BF16", [rows, width // 64])
        elif len(shape) == 3:
            check(key.startswith("speaker_encoder.") and key.endswith(".weight"), "unexpected conv")
            formats[key] = ("BF16", [shape[0], shape[2], shape[1]])
        else:
            formats[key] = ("BF16", shape)
    directory, offset = {}, 0
    for key, (dtype, sizes) in sorted(formats.items()):
        size = (4 if dtype == "U32" else 2) * int(np.prod(sizes))
        directory[key] = {"dtype": dtype, "shape": sizes, "data_offsets": [offset, offset + size]}
        offset += size
    header = json.dumps(directory, separators=(",", ":")).encode()
    header += b" " * (-len(header) % 8)
    header = struct.pack("<Q", len(header)) + header
    return directory, header, len(header) + offset


def _destination(path: Path, header: bytes, size: int) -> Weights:
    with path.open("xb") as handle:
        handle.write(header)
        handle.truncate(size)
    result = Weights(path)
    result.raw = np.memmap(path, dtype=np.uint8, mode="r+")
    return result


def _block(model: Weights, module: str, selection: slice) -> Affine:
    return Affine(*(view(model, module + "." + part)[selection] for part in PARTS))


def _probe(parent: Weights, installed: Weights, bits: dict) -> dict:
    """Prespecified first rows across all modules. Never tune a setting per tensor."""
    counts = defaultdict(Counter)
    for key, depth in bits.items():
        kind = "text" if key == "talker.model.text_embedding" else "q" + str(depth)
        sample = slice(0, 16)
        x = expand(view(parent, key + ".weight")[sample])
        expected = _block(installed, key, sample)
        for policy in ARITHMETIC:
            result = counts[kind, policy]
            result["modules"] += 1
            packed = encode(x, depth, policy)
            for suffix, a, b in zip(PARTS, packed, expected, strict=True):
                result[suffix + "Differences"] += int(np.count_nonzero(a != b))
                result[suffix] += a.size
    return {kind + "-" + policy: dict(v) for (kind, policy), v in counts.items()}



def _squares(x: np.ndarray) -> float:
    return float(np.einsum("ij,ij->", x, x, dtype=np.float64))


def _quantize(parent: Weights, output: Weights, deployed: Weights, module: str, bits: int, policy: str) -> dict:
    weights = view(parent, module + ".weight")
    step = max(1, 1_048_576 // weights.shape[1])
    error, squared = Counter(), defaultdict(float)
    peak = 0.
    for start in range(0, len(weights), step):
        section = slice(start, start + step)
        original = expand(weights[section])
        transport = _block(output, module, section)
        packed = encode(original, bits, policy)
        for dst, data in zip(transport, packed, strict=True):
            dst[:] = data
        incumbent = _block(deployed, module, section).decode(bits)
        decoded = transport.decode(bits)
        delta = incumbent - decoded
        peak = max(peak, float(np.max(np.abs(delta))))
        error["changed"] += int(np.count_nonzero(delta))
        error["elements"] += delta.size
        squared["source"] += _squares(original)
        squared["packed"] += _squares(decoded - original)
        squared["incumbent"] += _squares(incumbent - original)
        squared["difference"] += _squares(delta)
        q8 = decoded if bits == 8 else encode(original, 8, policy).decode(8)
        squared["allQ8"] += _squares(q8 - original)
    return {"bits": bits, "peak": peak, **dict(error), "squares": dict(squared)}


def _metrics(modules: dict) -> dict:
    groups = {}
    for b in (4, 8):
        group = [v for v in modules.values() if v["bits"] == b]
        norm = sum(v["squares"]["source"] for v in group)
        check(norm > 0, "missing weight energy")
        groups[str(b)] = {"modules": len(group), "changed": sum(r["changed"] for r in group),
                          "elements": sum(r["elements"] for r in group), "peak": max(r["peak"] for r in group),
                          "relativeL2": {k: (sum(v["squares"][k] for v in group) / norm) ** .5
                                         for k in ("difference", "incumbent", "packed", "allQ8")}}
    return groups


def _compare(installed: Weights, output: Weights) -> tuple[dict, dict]:
    details, counts = {}, Counter()
    for key in sorted(installed.header):
        if key == "__metadata__":
            continue
        def sha(archive: Weights) -> str:
            return hashlib.sha256(view(archive, key)).hexdigest()
        actual, expected = sha(output), sha(installed)
        if actual != expected:
            details[key] = {"reconstructed": actual, "installed": expected}
            counts[key.split(".")[-1]] += 1
    return details, dict(counts)


def _export(parent: Weights, deployed: Weights, output: Weights, bits: dict, policy: str) -> dict:
    records, transposed = {}, 0
    for key in parent.header:
        if key == "__metadata__":
            continue
        module = key.removesuffix(".weight")
        if key.endswith(".weight") and module in bits:
            records[module] = _quantize(parent, output, deployed, module, bits[module], policy)
            continue
        source = view(parent, key)
        if source.ndim == 3:
            source = source.swapaxes(1, 2)
            transposed += 1
        view(output, key)[:] = source
    check(len(records) == len(bits), "missing matrix in export")
    return {"modules": records, "transposed": transposed}


def _model(folder: Path, parent: Path, installed: Path, policy: str, action: str) -> dict:
    source = Weights(parent / "model.safetensors")
    model = installed / "model.safetensors"
    target = Weights(model)
    bits = recipe(store.read_json(installed / "config.json"), target.header)
    mapping, header, length = _format(source.header, bits)
    check(mapping == target.header, "unexpected deployed layout")
    if action == "probe":
        return {"summary": _probe(source, target, bits)}
    payload = folder / (parent.name + ".safetensors")
    record = folder / (parent.name + ".json")
    check(payload.resolve() == payload.absolute() and record.resolve() == record.absolute(), "unexpected output")
    if action == "export":
        out = _destination(payload, header, length)
        result = _export(source, target, out, bits, policy)
        out.raw.flush()
        del out
        store.write_json_atomic(record, result)
    saved = store.read_json(record)
    check(saved["transposed"] == (38 if parent.name == "pro_clone" else 0)
          and {k: v["bits"] for k, v in saved["modules"].items()} == bits, "invalid payload inventory")
    reopened = Weights(payload)
    check(reopened.header == mapping and len(reopened.raw) == length, "invalid output size or layout")
    differences, counts = _compare(target, reopened)
    generated, expected = store.sha256_file(payload), store.sha256_file(model)
    summary = {"identicalFile": generated == expected, "differentTensors": len(differences),
               "tensors": len(mapping), "differencesBySuffix": counts, "transposed": saved["transposed"],
               "quantization": _metrics(saved["modules"])}
    return {"summary": summary, "differences": differences, "records": store.sha256_file(record),
            "reconstructed": generated, "installed": expected}



def run(layout: store.Layout, source: str, session: str, policy: str, action: str) -> dict:
    check(action in ("probe", "export", "replay") and policy in ARITHMETIC, "invalid check")
    folder = layout.private / "transport" / multimodal.validate_session_name(session)
    path = folder / "transport.json"
    check(path.resolve() == path.absolute(), "unexpected output folder")
    with locked(layout, operation="qwen3-export") as head:
        sources = verify(layout, source)
        _, folders = models(layout)
        if action != "replay":
            folder.mkdir(parents=True, mode=0o700, exist_ok=False)
        results = {}
        for mid, parent in sources.items():
            results[mid] = _model(folder, parent, folders[mid], policy, action)
            print(f"checked {mid}", file=sys.stderr, flush=True)
        body = {"schema": "vocello.qwen3.transport/1", "parents": PARENTS, "policy": policy, "models": results,
                "mode": "probe" if action == "probe" else "export"}
        if action == "replay":
            check(digest(store.read_json(path)["data"]) == digest(body), "retained export or checks have changed")
        else:
            store.write_json_atomic(path, {"commit": head, "data": body})
    complete = action != "probe" and all(r["summary"]["identicalFile"] for r in results.values())
    return {"models": {k: v["summary"] for k, v in results.items()}, "identicalWeights": complete,
            "audioQuality": "NOT_ASSESSED", "researchOnly": True}


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--source", required=True, help="private folder with pinned parents")
    parser.add_argument("--session", required=True, help="fresh research ID for each probe/export")
    parser.add_argument("--arithmetic", choices=ARITHMETIC, default="division")
    parser.add_argument("action", choices=("probe", "export", "replay"))
    args = parser.parse_args()
    try:
        result = run(store.Layout(), args.source, args.session, args.arithmetic, args.action)
        print(json.dumps(result, sort_keys=True, allow_nan=False))
        return 0 if args.action == "probe" or result["identicalWeights"] else 1
    except (OSError, KeyError, TypeError, ValueError, AttributeError, RuntimeError, ArithmeticError):
        print("Qwen3 transport needs a clean host and matching pinned files and receipts", file=sys.stderr)
        return 2


if __name__ == "__main__":
    raise SystemExit(main())
