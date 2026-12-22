#!/usr/bin/env python3
"""Fixed-seed PCM identity and paired speed for a runtime change (RF-44).

`capture` runs `vocello bench` at one seed in an isolated data directory and
records each take's PCM SHA-256 with its bench timings. `compare` says whether
two captures produced the same samples and how their speeds differ.

Quick captures are diagnostics only. compare-release uses the signed 3.2.1
package and a clean current optimized candidate on the registered Mac workload. The read-only compare-retained command checks existing
Metal 4 run directories without running the CLI or writing any history.

Run it with the repository's Python, after `scripts/build.sh cli-optimized`:

    "$(python3 scripts/select_python.py)" scripts/pcm_identity.py capture --label before
    "$(python3 scripts/select_python.py)" scripts/pcm_identity.py compare <before> <after>
    "$(python3 scripts/select_python.py)" scripts/pcm_identity.py compare-retained RUN_A RUN_B

Comparisons exit 0 for agreement, 1 for a difference and 2 on an error.
"""

from __future__ import annotations

import argparse
import datetime as dt
import hashlib
import json
import math
import os
import re
import resource
import statistics
import subprocess
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))

from telemetry_overhead import (  # noqa: E402
    DEBUG_ROOT,
    RESEARCH_MODELS_ROOT,
    ROOT,
    STOCK_CONTRACT,
    load_bench_results,
    managed_output_path,
    pcm_identity,
)

from lib import jsonio  # noqa: E402

SCHEMA_VERSION = 2
DEFAULT_SEED = 19_790_615  # the gate bench's seed
CLONE_VOICE = "A_warm_elderly_woman"
# Strip inherited runtime overrides. Only explicit diagnostic capture settings
# reach the child process. MLX keys are for historical diagnostic builds.
PASS_THROUGH_PREFIXES = ("MLX_", "QWENVOICE_", "QVOICE_")


def utc_stamp() -> str:
    return dt.datetime.now(dt.timezone.utc).strftime("%Y%m%d-%H%M%S")


def file_sha256(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as stream:
        for block in iter(lambda: stream.read(1 << 20), b""):
            digest.update(block)
    return digest.hexdigest()


def git_value(*arguments: str) -> str:
    completed = subprocess.run(
        ["git", *arguments], cwd=ROOT, text=True, capture_output=True, check=False
    )
    return completed.stdout.strip() if completed.returncode == 0 else ""


def parse_overrides(values: list[str]) -> dict[str, str]:
    overrides: dict[str, str] = {}
    for value in values:
        name, separator, setting = value.partition("=")
        if not separator or not name or not name.startswith(PASS_THROUGH_PREFIXES):
            raise ValueError(
                f"--set-env takes KEY=VALUE with a {', '.join(PASS_THROUGH_PREFIXES)} key: {value!r}"
            )
        overrides[name] = setting
    return overrides


def take_key(take: dict) -> str:
    """One stable name per take: the bench cell plus its repetition."""
    return f"{take['cell']}"


def prepare_data_dir(data_dir: Path, modes: list[str], stock: bool = False) -> None:
    # RF-59: `--stock` measures the 3.0 Speed and Quality packages, kept in the research folder.
    source_models = RESEARCH_MODELS_ROOT if stock else DEBUG_ROOT / "models"
    if not source_models.exists():
        hint = "move the 3.0 packages there" if stock else "run scripts/macos_test.sh models ensure"
        raise RuntimeError(f"the model root {source_models} is missing; {hint}")
    data_dir.mkdir(parents=True)
    (data_dir / "models").symlink_to(source_models.resolve(), target_is_directory=True)
    if "clone" in modes:
        voices = data_dir / "voices"
        voices.mkdir()
        for suffix in (".wav", ".txt"):
            source = DEBUG_ROOT / "voices" / f"{CLONE_VOICE}{suffix}"
            if source.is_file():
                (voices / source.name).symlink_to(source.resolve())
        if not (voices / f"{CLONE_VOICE}.wav").exists():
            raise RuntimeError("the clone fixture voice is missing; run scripts/macos_test.sh models ensure")


def capture(args: argparse.Namespace) -> Path:
    if not re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9_.-]*", args.label):
        raise RuntimeError("capture label must be a local name")
    modes = [mode for mode in args.modes.split(",") if mode]
    overrides = parse_overrides(args.set_env)
    # `--vocello` names a preserved build (the executable with its resource
    # bundles beside it), so a change and its baseline can be captured in
    # alternation and host drift cancels out of the comparison.
    vocello = Path(args.vocello) if args.vocello else managed_output_path("QVOICE_BUILD_ROOT") / "vocello"
    if not vocello.exists():
        raise RuntimeError(f"{vocello} is missing; run scripts/build.sh cli-optimized")
    run_dir = (
        managed_output_path("QVOICE_ARTIFACTS_MACOS") / "pcm-identity" / f"{args.label}-{utc_stamp()}"
    )
    data_dir = run_dir / "data"
    prepare_data_dir(data_dir, modes, stock=args.stock)

    command = [
        str(vocello), "bench",
        "--modes", ",".join(modes), "--variants", args.variants, "--lengths", args.lengths,
        "--warm", str(args.warm), "--seed", str(args.seed),
        "--telemetry", "off", "--data-dir", str(data_dir), "--no-summary",
        "--label", args.label,
        *(["--manifest", str(STOCK_CONTRACT)] if args.stock else []),
    ]
    if args.delivery:
        # Instruct-bearing takes: they build their prompt on another path.
        command += ["--delivery", args.delivery]
    if "clone" in modes:
        # The fixture is a Voice Design reference the repository generated itself.
        command += ["--voice", CLONE_VOICE, "--confirm-consent"]
    if args.clamp:
        # `taskpolicy -c` clamps the whole process to that QoS. `background`
        # keeps it on the efficiency cores, where the host, not the GPU, bounds
        # a frame: the regime a slower phone may be in, reproduced on a Mac.
        command = ["/usr/sbin/taskpolicy", "-c", args.clamp, *command]
    executable = file_sha256(vocello.resolve())
    environment = {k: v for k, v in os.environ.items() if not k.startswith(PASS_THROUGH_PREFIXES)}
    environment.update(overrides)
    before = resource.getrusage(resource.RUSAGE_CHILDREN)
    completed = subprocess.run(command, cwd=ROOT, text=True, capture_output=True, env=environment)
    after = resource.getrusage(resource.RUSAGE_CHILDREN)
    # The bench process's user plus system CPU time, model loads included. The
    # host builds and encodes every frame's graph, so for two captures of the
    # same takes this is how much host work the change added or removed,
    # whatever the GPU did meanwhile.
    bench_cpu_seconds = (after.ru_utime - before.ru_utime) + (after.ru_stime - before.ru_stime)
    (run_dir / "bench.stdout.log").write_text(completed.stdout, encoding="utf-8")
    (run_dir / "bench.stderr.log").write_text(completed.stderr, encoding="utf-8")
    if completed.returncode:
        raise RuntimeError(
            f"vocello bench exited {completed.returncode}; see {run_dir / 'bench.stderr.log'}"
        )

    results = load_bench_results(data_dir)
    if (results.get("seed") != args.seed or results.get("executableSHA256") != executable
            or file_sha256(vocello.resolve()) != executable or results.get("streaming") is not True
            or results.get("referenceFailures") or results.get("deliveryFailures")):
        raise RuntimeError("unverified bench identity or incomplete capture")
    output_dir = data_dir / "outputs" / "bench"
    takes = []
    for take in results["takes"]:
        output_path = output_dir / take["outputFileName"]
        takes.append({
            "key": take_key(take),
            "mode": take["mode"],
            "length": take["length"],
            "warmState": take["warmState"],
            "generationID": take["generationID"],
            "variant": take["variant"],
            "modelID": take["modelID"],
            "delivery": take.get("delivery"),
            "instructionDigest": jsonio.sha256_json(take.get("deliveryInstruction")),
            **pcm_identity(output_path),
            "audioSeconds": float(take["audioSeconds"]),
            "wallSeconds": float(take["wallSeconds"]),
            "firstChunkMS": take.get("firstChunkMS"),
            "thermalState": (take.get("environment") or {}).get("thermalState"),
            "loadAverage1Minute": (take.get("environment") or {}).get("loadAverage1Minute"),
        })
    keys = [take["key"] for take in takes]
    if len(set(keys)) != len(keys):
        raise RuntimeError("bench produced two takes with the same cell key")

    manifest = {
        "schemaVersion": SCHEMA_VERSION,
        "label": args.label,
        "runID": results["runID"],
        "fixtureDigest": jsonio.sha256_json(results["fixtureDigests"]),
        "speaker": results.get("customSpeakerID"),
        "seed": args.seed,
        "modes": modes,
        "variants": args.variants.split(","),
        "lengths": args.lengths.split(","),
        "warm": args.warm,
        "delivery": args.delivery,
        "stock": args.stock,
        "environmentOverrides": overrides,
        "qosClamp": args.clamp,
        "captureCheckout": {
            "commit": git_value("rev-parse", "HEAD"),
            "dirtyPaths": len([line for line in git_value("status", "--porcelain").splitlines() if line]),
        },
        "executableSHA256": executable,
        "benchCPUSeconds": bench_cpu_seconds,
        "takes": takes,
    }
    checked_takes(manifest)
    manifest_path = run_dir / "manifest.json"
    manifest_path.write_text(json.dumps(manifest, indent=2) + "\n", encoding="utf-8")
    return manifest_path


def load_manifest(path: Path) -> dict:
    return jsonio.load_json(path, reject_duplicate_keys=True)


def planned_keys(manifest: dict) -> list[str]:
    from publish_benchmark_history import bench_matrix_cells

    modes, variants, lengths = (manifest[name] for name in ("modes", "variants", "lengths"))
    warm = manifest["warm"]
    if (any(not isinstance(items, list) or not items or not all(isinstance(i, str) and i for i in items)
            or len(items) != len(set(items)) for items in (modes, variants, lengths))
            or type(warm) is not int or not 0 <= warm <= len(manifest["takes"])):
        raise RuntimeError("invalid bench matrix")
    cells = []
    for mode in modes:
        for variant in variants:
            cells.extend(bench_matrix_cells([mode], [variant], lengths, warm))
            if mode != "clone" and manifest["delivery"]:
                for raw in manifest["delivery"].split(","):
                    item = raw.strip().lower()
                    # CLIBenchmarkRun.resolveDelivery supplies the implicit intensity.
                    if "." not in item:
                        item += ".strong"
                    cells.append(f"{mode}/{variant}/medium/warm#delivery-{item}")
    return cells


def checked_takes(manifest: dict) -> dict[str, dict]:
    if (not isinstance(manifest, dict) or manifest.get("schemaVersion") != SCHEMA_VERSION
            or not isinstance(manifest.get("takes"), list) or not manifest["takes"]
            or not isinstance(manifest.get("runID"), str) or not manifest["runID"].strip()
            or type(manifest.get("seed")) is not int or not 0 <= manifest["seed"] < 2**64
            or type(manifest.get("stock")) is not bool or not isinstance(manifest.get("environmentOverrides"), dict)):
        raise RuntimeError("need a populated v2 PCM capture with run identity")
    cpu = manifest.get("benchCPUSeconds")
    if cpu is not None and (type(cpu) not in (float, int) or not math.isfinite(cpu) or cpu < 0):
        raise RuntimeError("invalid CPU measurement")
    rows = manifest["takes"]
    keys = [row["key"] for row in rows]
    generations = [row["generationID"] for row in rows]
    if (len(set(keys)) != len(rows) or keys != planned_keys(manifest)
            or any(not isinstance(g, str) or not g.strip() for g in generations)
            or len(set(generations)) != len(rows)):
        raise RuntimeError("missing, duplicate or unexpected PCM take")
    for row in rows:
        first_chunk = row.get("firstChunkMS")
        if first_chunk is not None and (type(first_chunk) not in (float, int) or not math.isfinite(first_chunk) or first_chunk < 0):
            raise RuntimeError("invalid first chunk measurement")
        mode, variant, length, cell = row["key"].split("/")
        if ([mode, variant, length, cell.partition("#")[0]] != [row[k] for k in ("mode", "variant", "length", "warmState")]
                or not row["modelID"] or row["delivery"] != (cell.partition("#delivery-")[2] or None)
                or any(type(row[k]) is not int or row[k] <= 0 for k in ("sampleRate", "channels", "frames", "sampleWidth"))
                or any(not isinstance(v, str) or not re.fullmatch("[a-f0-9]{64}", v) for v in (
                    row["pcmSHA256"], row["instructionDigest"], manifest["fixtureDigest"], manifest["executableSHA256"]))
                or any(type(row[k]) not in (int, float) or not math.isfinite(row[k]) or row[k] <= 0
                       for k in ("audioSeconds", "wallSeconds"))):
            raise RuntimeError("invalid PCM take identity or timing")
    return dict(zip(keys, rows, strict=True))


def identity_report(baseline: dict, candidate: dict) -> dict:
    """Check complete independent diagnostic captures before comparing samples."""
    reference, observed = checked_takes(baseline), checked_takes(candidate)
    if (baseline["runID"] == candidate["runID"]
            or {t["generationID"] for t in reference.values()} & {t["generationID"] for t in observed.values()}):
        raise RuntimeError("choose independent captures")
    for field in ("seed", "qosClamp", "stock", "delivery", "environmentOverrides", "fixtureDigest", "speaker",
                  "modes", "variants", "warm", "lengths"):
        if baseline[field] != candidate[field]:
            raise RuntimeError(f"incompatible capture field {field}")
    for key, row in reference.items():
        if any(row[field] != observed[key][field] for field in ("modelID", "instructionDigest")):
            raise RuntimeError("incompatible model or delivery instruction")
    missing = sorted(set(reference) - set(observed))
    extra = sorted(set(observed) - set(reference))
    differing = sorted(
        key for key in set(reference) & set(observed)
        if any(reference[key][k] != observed[key][k] for k in ("pcmSHA256", "frames", "channels", "sampleRate", "sampleWidth"))
    )
    cells: dict[str, dict] = {}
    for key in sorted(set(reference) & set(observed)):
        before, after = reference[key], observed[key]
        if differing or before["warmState"] != "warm":
            continue
        cell = cells.setdefault(
            key.partition("#")[0] + "/" + (before["delivery"] or "neutral"),
            {"before": [], "after": [], "firstBefore": [], "firstAfter": [], "wallBefore": [], "wallAfter": [], "audio": []},
        )
        duration = before["frames"] / before["sampleRate"]
        if any(abs(row["audioSeconds"] - duration) > 1 / row["sampleRate"] for row in (before, after)):
            raise RuntimeError("reported duration disagrees with measured PCM")
        cell["audio"].append(duration)
        cell["wallBefore"].append(before["wallSeconds"])
        cell["wallAfter"].append(after["wallSeconds"])
        cell["before"].append(before["wallSeconds"] / duration)
        cell["after"].append(after["wallSeconds"] / duration)
        if isinstance(before.get("firstChunkMS"), (int, float)) and isinstance(after.get("firstChunkMS"), (int, float)):
            cell["firstBefore"].append(float(before["firstChunkMS"]))
            cell["firstAfter"].append(float(after["firstChunkMS"]))
    speed = {}
    for name, cell in cells.items():
        before, after = statistics.median(cell["before"]), statistics.median(cell["after"])
        entry = {
            "takes": len(cell["before"]),
            "medianAudioSeconds": statistics.median(cell["audio"]),
            "medianWallSecondsBefore": statistics.median(cell["wallBefore"]),
            "medianWallSecondsAfter": statistics.median(cell["wallAfter"]),
            "firstChunkPairs": len(cell["firstBefore"]),
            "medianRTFBefore": before,
            "medianRTFAfter": after,
            "rtfChangePercent": (after / before - 1.0) * 100.0,
        }
        if cell["firstBefore"]:
            entry["medianFirstChunkMSBefore"] = statistics.median(cell["firstBefore"])
            entry["medianFirstChunkMSAfter"] = statistics.median(cell["firstAfter"])
        speed[name] = entry
    report = {
        "scope": "diagnostic-bench", "eligibleForPromotion": False,
        "timing": "CLI dispatch-inclusive wall/audio",
        "identical": not (missing or extra or differing),
        "comparedTakes": len(set(reference) & set(observed)),
        "differing": differing,
        "missing": missing,
        "extra": extra,
        "warmSpeed": speed,
    }
    cpu_before, cpu_after = baseline.get("benchCPUSeconds"), candidate.get("benchCPUSeconds")
    # Host CPU compares only over the same takes: a different take set does
    # different work.
    if report["identical"] and cpu_before and cpu_after:
        report["hostCPU"] = {
            "secondsBefore": cpu_before,
            "secondsAfter": cpu_after,
            "changePercent": (cpu_after / cpu_before - 1.0) * 100.0,
        }
    return report


def compare(args: argparse.Namespace) -> int:
    baseline = load_manifest(Path(args.baseline))
    candidate = load_manifest(Path(args.candidate))
    report = identity_report(baseline, candidate)
    print(json.dumps(report, indent=2))
    return 0 if report["identical"] else 1


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest="command", required=True)
    capture_parser = commands.add_parser("capture", help="run one seeded bench and record its PCM digests")
    capture_parser.add_argument("--label", required=True)
    capture_parser.add_argument("--seed", type=int, default=DEFAULT_SEED)
    capture_parser.add_argument("--modes", default="custom,design,clone")
    capture_parser.add_argument("--variants", default="speed", help="speed, quality or speed,quality (quality needs --stock)")
    capture_parser.add_argument("--stock", action="store_true",
                                help="the 3.0 Speed and Quality packages from the research folder (RF-59)")
    capture_parser.add_argument("--lengths", default="short,medium")
    capture_parser.add_argument("--warm", type=int, default=2)
    capture_parser.add_argument(
        "--delivery", metavar="LIST",
        help="add the bench's instruct-bearing cells, for example happy.strong,whisper.strong",
    )
    capture_parser.add_argument(
        "--vocello", metavar="PATH",
        help="capture with this executable instead of build/vocello (a preserved baseline build)",
    )
    capture_parser.add_argument(
        "--clamp", choices=("utility", "background"),
        help="clamp the bench to this QoS; background is the host-bound proxy (efficiency cores)",
    )
    capture_parser.add_argument(
        "--set-env", action="append", default=[], metavar="KEY=VALUE",
        help="pass one environment override to the bench and record it (repeatable)",
    )
    compare_parser = commands.add_parser("compare", help="compare two captures' samples and speed")
    compare_parser.add_argument("baseline")
    compare_parser.add_argument("candidate")
    release = commands.add_parser("compare-release", help="generate the Mac challenge on shipped 3.2.1 and current Metal")
    release.add_argument("--session", required=True, help="new local evidence ID")
    retained = commands.add_parser("compare-retained", help="recheck two saved Mac runs without generation")
    retained.add_argument("baseline")
    retained.add_argument("candidate")
    args = parser.parse_args()
    if args.command == "compare-retained":
        from lib.retained_pcm import ComparisonError, compare_runs

        try:
            report = compare_runs(args.baseline, args.candidate)
        except ComparisonError as error:
            print(f"pcm_identity: {error}", file=sys.stderr)
            return 2
        print(json.dumps(report, indent=2))
        return 0 if report["identical"] else 1
    from quality_screen import ScreenError, screen_host

    try:
        if args.command == "compare-release":
            from qc import bridge_render, store

            report = bridge_render.render(store.Layout(), args.session, current=True)["outputComparison"]
            print(json.dumps(report, indent=2))
            return 2 if not report["repeatable"] else 0 if report["identical"] else 1
        if args.command == "capture":
            with screen_host("pcm-identity"):
                print(capture(args))
            return 0
        return compare(args)
    except (ScreenError, RuntimeError, ValueError, OSError, KeyError, TypeError, AttributeError, OverflowError) as error:
        print(f"pcm_identity: {error}", file=sys.stderr)
        return 2


if __name__ == "__main__":
    raise SystemExit(main())
