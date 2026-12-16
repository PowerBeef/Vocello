#!/usr/bin/env python3
"""Replay full-history storage demand from retained Qwen3 screens, speech traces or batches.

Only the screen carries allocator events. A trace or batch supplies lengths
for a projection. Preserve the status of isolated sections from refused projects.
No playback, inference, new decisions, or inferred process memory.
"""
from __future__ import annotations

import argparse
import base64
from collections import Counter
from dataclasses import dataclass
import hashlib
import json
import math
from pathlib import Path
import re
import sys

import quality_screen as screen
from lib import quality_parity as parity

# Qwen3-TTS 1.7B only. Count K and V for every layer.
ROW_BYTES = {"talker": 28 * 2 * 8 * 128 * 2, "decoder": 8 * 2 * 16 * 64 * 4}
LIMIT = 2048
MIB = 1024**2


def require(test: bool) -> None:
    if not test:
        raise ValueError("invalid full-history evidence")


def rounded(rows: int) -> int:
    return max(128, 1 << (rows - 1).bit_length())


@dataclass(frozen=True)
class Demand:
    used: int
    first: int
    final: int
    # What if we only split the existing 512 bucket at 384?
    smaller: bool


def plan(prompt: int, target: int, reference: int, frames: int, streaming: bool) -> dict[str, Demand]:
    """Mirror the first linear allocations with the production 2-frame EOS floor.

    A Talker prefill needing a 512-slot plan still adds 128 to the
    required prompt length. Nonstreaming Mimi already knows every code.
    The hint never truncates a history or changes the request limit.
    """
    require(all(type(n) is int for n in (prompt, target, reference, frames)) and type(streaming) is bool)
    require(0 < prompt <= 32768 and 0 < target <= 32768 and 0 <= reference <= 8000
            and 0 < frames <= LIMIT and prompt + frames <= 32768 and reference + frames <= 8000)
    reserve = min(LIMIT, 512, max(96, 32 + 7 * min(target, 69)))
    talker = prompt + reserve
    first = min(512, rounded(talker))
    if first == 512:
        first = min(32768, rounded(max(512, prompt + 128)))
    decoder = max(reference + 2, min(512, reference + reserve)) if streaming else reference + frames
    decoder_first = min(8000, rounded(decoder))
    return {
        "talker": Demand(prompt + frames, first, max(first, rounded(prompt + frames)),
                         first == 512 and talker <= 384),
        "decoder": Demand(reference + frames, decoder_first, min(8000, max(decoder_first, rounded(reference + frames))),
                          decoder_first == 512 and decoder <= 384),
    }


def observed(record: dict) -> dict[str, Demand]:
    """Called only for the engine row bound to a delivered waveform by quality_parity."""
    receipt, notes = record["requestReceipt"], record["notes"]
    require(type(receipt["samplingPolicy"]["maximumCodecTokens"]) is int
            and receipt["samplingPolicy"]["maximumCodecTokens"] == LIMIT and receipt["streaming"] is True
            and record["usedStreaming"] is True and record["mode"] in ("custom", "design", "clone"))
    prompt = int(notes["metal4PrefillRows"])
    reference = int(notes["metal4ReferenceFrames"])
    require((record["mode"] == "clone") == (reference > 0))
    demand = plan(prompt, int(notes["metal4TargetTokens"]), reference,
                  record["timingsMS"]["qwen_generated_code_count"], True)
    # Do not mistake byte counters or Clone cache totals for capacity.
    stages = notes["metal4HistoryRows"].split(",")
    require(0 < len(stages) <= 35)
    current: dict[str, int] = {}
    completed: set[str] = set()
    primed = False
    for i, stage in enumerate(stages):
        require(bool(re.fullmatch(r"[A-Za-z]+/[0-9]{1,10}/[0-9]{1,12}", stage)))
        name, a, b = stage.split("/")
        need, capacity = int(a), int(b)
        require(i < 32 or name in {"cacheBytes", "snapshotBytes", "prefixHit"})
        if name in {"prefillNewBytes", "prefillReuseBytes", "decoderNewBytes", "decoderRetainedBytes",
                    "primedBytes", "cacheBytes", "snapshotBytes", "prefixHit", "snapshotSkipped"}:
            continue
        if name == "primed":
            require(not primed and "talker" not in current and reference > 0 and need == reference
                    and current.get("decoder") == capacity)
            primed = True
            continue
        kind = name.removesuffix("Done")
        require(kind in demand and kind not in completed)
        sizes = demand[kind]
        if name == kind:
            # Clone primes the decoder before prefill. No history can
            # grow after the Talker completion sample in streamed calls.
            require(not completed)
            if kind == "talker":
                require(primed == bool(reference))
            elif "talker" not in current:
                require(not primed and need <= reference)
            old = current.get(kind, 0)
            growth = 2 * old if kind == "talker" else min(8000, 2 * old)
            require(old < need <= min(capacity, sizes.used) and capacity == (growth if old else sizes.first))
            if kind == "talker":
                require(need == (old + 1 if old else prompt))
            current[kind] = capacity
        else:
            require(current.keys() == demand.keys() and kind == ("decoder" if completed else "talker"))
            require(need == sizes.used and capacity == current.get(kind) == sizes.final)
            completed.add(kind)
    require(completed == set(ROW_BYTES) and primed == bool(reference))
    return demand


def summarize(items: list[dict[str, Demand]]) -> dict:
    require(bool(items))
    result = {}
    for kind, size in ROW_BYTES.items():
        rows = [item[kind] for item in items]
        used, total = sum(x.used for x in rows), sum(x.final for x in rows)
        changed = [x for x in rows if x.smaller]
        # On a miss at 385 rows the trial would first restore 512 slots.
        # Old and new buffers must coexist until the copy completes.
        result[kind] = {
            "bytesPerRow": size, "initialRowsHistogram": dict(sorted(Counter(x.first for x in rows).items())),
            "usedRows": used, "finalCapacityRows": total, "maxUsedRows": max(x.used for x in rows),
            "growthTakes": sum(x.final > x.first for x in rows),
            "meanUnusedPayloadMiB": (total - used) * size / MIB / len(rows),
            "split512At384": {
                "smallerStarts": len(changed),
                "meanInitialPayloadSavedMiB": len(changed) * 128 * size / MIB / len(rows),
                "extraGrowthTakes": sum(x.used > 384 for x in changed),
                "largestChangedDemand": max((x.used for x in changed), default=None),
                "payloadDuringMissMiB": (384 + 512) * size / MIB,
            },
        }
    return {"takes": len(items), **result}


def from_screen(run: Path, arm: str) -> dict:
    require(re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9_.-]{0,95}", arm) is not None)
    run = run.absolute()
    folder = run / "arms" / arm
    for file in (run / "plan.json", folder / "arm.json", folder / "takes.json"):
        require(file.resolve(strict=True) == file and file.is_file())
    inputs = screen.checked_plan(run / "plan.json")
    definition = screen.load_screen(inputs["screen"])
    require(bool(definition.get("parityOf")))
    screen.require_parity_plan(definition, inputs)
    modes: dict[str, list] = {}

    def collect(row: dict) -> None:
        sizes = observed(row)
        modes.setdefault(row["mode"], []).append(sizes)

    view = screen.arm_view(run, arm, inputs, read_scores=False, on_delivery=collect)
    identity = screen.arm_identity(view, inputs)
    parity.require_arm(definition, identity)
    require(re.fullmatch(r"[0-9a-f]{40}", identity["commit"]) is not None)
    takes = list(view["rows"].values())
    refused = sum(row["outcome"] == "refused" for row in takes)
    delivered = sum(map(len, modes.values()))
    require(delivered > 0 and delivered + refused == len(takes))
    return {"source": "verified-screen-events", "commit": identity["commit"],
            "planSHA256": inputs["planSHA256"], "attempted": len(takes),
            "refusedWithoutAllocationEvidence": refused,
            "delivered": delivered,
            "modes": {mode: summarize(items) for mode, items in modes.items()}}


def from_trace(session: str) -> dict:
    # The trace contains lengths, not allocator events. Verify the actual
    # saved recording and native code history before projecting demand.
    from qc import speech_dynamics, speech_trace, store

    folder, source, inputs, capture, _ = speech_dynamics._restore(store.Layout(), session)
    require(re.fullmatch(r"[0-9a-f]{40}", source["commit"]) is not None)
    groups: dict[str, list] = {}
    missing = refused_parents = 0
    for i, (item, row) in enumerate(zip(inputs, capture["rows"], strict=True)):
        raw = speech_trace._file(folder / "native", f"trace-{i}.json").read_bytes()
        require(row["index"] == i and hashlib.sha256(raw).hexdigest() == row["traceSHA256"])
        trace = json.loads(raw)
        require(trace["index"] == i and len(trace["codes"]) == row["stats"]["frames"])
        sizes = plan(trace["promptRows"], trace["targetTokens"], 0, len(trace["codes"]), item["streaming"])
        language = item["language"]
        require(language in ("korean", "japanese"))
        groups.setdefault(language, []).append(sizes)
        missing += row["markedReproduced"] is None
        refused_parents += item.get("parent") == "refused"
    require(bool(groups))
    return {"source": "projected-from-trace-lengths", "commit": source["commit"],
            "planSHA256": source["planSHA256"], "traceRequests": len(inputs),
            "withoutOriginalMarkedSection": missing, "explicitlyRefusedParents": refused_parents,
            "projectOutcomesAssessed": False,
            "languages": {lang: summarize(items) for lang, items in groups.items()}}


def batch_projection(inputs: list[dict], rows: list[dict], fixture: bytes) -> dict:
    """The batch session allocates four equal slices, even for a narrow active span."""
    groups: dict[str, list[int]] = {}
    for index, take in enumerate(inputs):
        if take["mode"] == "custom":
            require(isinstance(take["speaker"], str) and bool(take["speaker"]))
            groups.setdefault(take["speaker"], []).append(index)
    require(bool(groups) and all(len(group) % 4 == 0 for group in groups.values()))
    quartets = [group[i:i + 4] for _, group in sorted(groups.items()) for i in range(0, len(group), 4)]
    maxima = []
    for indices, row in zip(quartets, rows, strict=True):
        times = [row[key] for key in ("previewMS", "leadMS", "totalMS")]
        require(all(type(n) is int for key in ("indices", "order") for n in row[key])
                and row["indices"] == indices and sorted(row["order"]) == [0, 1, 2, 3]
                and base64.b64decode(row["fixtureSHA256"], validate=True) == fixture
                and all(type(t) in (int, float) and math.isfinite(t) for t in times)
                and 0 < times[0] <= times[1] <= times[2]
                and len(row["batch"]) == 4 and parity.digest(row["batch"]) == parity.digest(row["single"]))
        used = []
        for take in row["batch"]:
            prompt, frames = take["promptRows"], take["frames"]
            require(take["complete"] is True and take["finish"] == "end_of_sequence"
                    and type(prompt) is int and type(frames) is int and 0 < prompt <= 256
                    and 0 < frames <= 512 - prompt
                    and type(take["samples"]) is int and take["samples"] == 1920 * frames
                    and all(len(base64.b64decode(take[key], validate=True)) == 32
                            for key in ("codes", "decoder", "entropy", "eos")))
            used.append(prompt + frames)
        maxima.append(max(used))
    # This fixture fits one production allocation. Model just the first
    # replacement, without presuming that its pages are all resident.
    per_position = 4 * ROW_BYTES["talker"] / MIB
    return {"quartets": len(maxima), "maxUsedRowsPerSlot": max(maxima), "currentTalkerMiB": 512 * per_position,
            "alternatives": [{"rowsPerSlot": n, "initialMiB": n * per_position,
                              "growthQuartets": sum(high > n for high in maxima),
                              "payloadDuringMissMiB": (n + 512) * per_position} for n in (256, 384)]}


def from_batch(folder: Path, native: str) -> dict:
    from qwen3_reference import native_receipt

    require(re.fullmatch(r"mac-core-[0-9]{8}-[0-9]{6}-[A-Za-z0-9]+", native) is not None)
    test = screen.ROOT / "build/artifacts/macos/tests" / native
    folder = folder.absolute()
    plan_path = folder / "plan.json"
    snapshot = folder / "benchmark-source.json"
    data = folder / "batch-rows.json"
    for file in (plan_path, snapshot, data, test / "build-receipt.json", test / "core.test-results.json"):
        require(file.resolve(strict=True) == file and file.is_file())
    source = screen.read_json(snapshot)["source"]
    require(source["dirty"] is False and source["changedPaths"] == [] and source["fingerprintsMatch"] is True
            and re.fullmatch(r"[0-9a-f]{40}", source["commit"]) is not None
            and parity.sha(source["workspaceFingerprint"])
            and source["preFingerprint"] == source["postFingerprint"] == source["workspaceFingerprint"])
    receipt = native_receipt(test, source["commit"],
                             selection="Metal4HostIntegrationTests/testMetal4BatchRowsWithLocalFixture")
    fixture = hashlib.sha256(plan_path.read_bytes()).digest()
    inputs = screen.checked_plan(plan_path)
    require(inputs["screen"] == "metal4-parity-single-ends" and inputs["seedSet"] == 40)
    screen.require_parity_plan(screen.load_screen(inputs["screen"]), inputs)
    require(hashlib.sha256(plan_path.read_bytes()).digest() == fixture)
    raw = data.read_bytes()
    return {"source": "projected-from-batch-lengths", "commit": source["commit"], "native": receipt,
            "planSHA256": inputs["planSHA256"], "rowsSHA256": hashlib.sha256(raw).hexdigest(),
            **batch_projection(inputs["takes"], json.loads(raw), fixture)}


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest="command", required=True)
    panel = commands.add_parser("screen", help="check single-request streaming parity events")
    panel.add_argument("--run", type=Path, required=True)
    panel.add_argument("--arm", required=True)
    trace = commands.add_parser("trace", help="project lengths from one saved Japanese or Korean session")
    trace.add_argument("--session", required=True)
    batch = commands.add_parser("batch", help="project four-slot Talker demand from a completed Mac fixture")
    batch.add_argument("--fixture", type=Path, required=True)
    batch.add_argument("--test-run", required=True, help="optimized mac-core run ID, not a path")
    args = parser.parse_args(argv)
    try:
        if args.command == "screen":
            data = from_screen(args.run, args.arm)
        elif args.command == "batch":
            data = from_batch(args.fixture, args.test_run)
        else:
            data = from_trace(args.session)
        print(json.dumps({"schemaVersion": 1, "neverGates": True, "payloadOnly": True, **data},
                         indent=2, allow_nan=False))
        return 0
    except (OSError, KeyError, TypeError, IndexError, AttributeError, ValueError, OverflowError, RuntimeError,
            screen.ScreenError):
        print("Incomplete or incompatible history evidence. Check the retained inputs.", file=sys.stderr)
        return 2


if __name__ == "__main__":
    raise SystemExit(main())
