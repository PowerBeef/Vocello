"""Explicit Mac-only development rendering of the pinned audio review bridge."""

from __future__ import annotations

import hashlib
import json
import os
import platform
from pathlib import Path
import subprocess
import sys
from typing import Any

import quality_screen as screen
from qc import project_evidence, review_bridge, store
from qc.multimodal import session_dir, validate_audio_source
from qc.review_contract import MultimodalError


def _check(command: list[str]) -> None:
    if subprocess.run(command, capture_output=True, timeout=60).returncode:
        raise MultimodalError("bridge package or executable verification failed")


SHADER_BUNDLES = ("VocelloMetal4Shaders", "VocelloExactShaders", "VocelloExactAcceleratorShaders")


def shader_digest(products: Path) -> str:
    """One digest for the shader libraries beside a CLI. Builds from before the exact path have only the first."""
    first, *others = (products / f"{name}.bundle/Contents/Resources/default.metallib" for name in SHADER_BUNDLES)
    present = [path for path in others if path.exists()]
    if present and present != others:
        raise MultimodalError("one of the two exact shader libraries is missing beside the CLI")
    digests = [screen.sha256_file(path) for path in (first, *present)]
    return digests[0] if len(digests) == 1 else hashlib.sha256("".join(digests).encode()).hexdigest()


def _candidate(layout: store.Layout) -> Path:
    return layout.root / "build/cache/xcode/macos-optimized/Build/Products/Release/vocello"


def current_contract(layout: store.Layout, historical: dict, head: str) -> dict:
    """Keep the released arm and workload immutable. Bind a separate optimized candidate."""
    candidate = _candidate(layout)
    digest = screen.sha256_file(candidate)
    if digest == historical["artifacts"]["stableCLI"] or head == historical["stableCommit"]:
        raise MultimodalError("expected a distinct Metal candidate")
    receipt = screen.require_screen_build(candidate, {"commit": head, "dirtyPaths": 0, "executableSHA256": digest})
    engines = {
        "stable": {"backend": "MLX", "xcodeVersion": None},
        "candidate": {"backend": "Metal 4", "xcodeVersion": receipt.get("xcodeVersion"),
                      "optimization": receipt["optimization"],
                      "buildReceiptSHA256": screen.sha256_file(candidate.with_name(candidate.name + ".provenance.json"))},
    }
    return dict(historical, candidateCommit=head, engines=engines, artifacts=dict(
        historical["artifacts"], candidateCLI=digest, candidateShaders=shader_digest(candidate.parent)))


def binaries(layout: store.Layout, contract: dict, directory: Path) -> dict[str, Path]:
    """Expand only the exact published installer, without running installer scripts."""
    pins = contract["artifacts"]
    pkg = layout.root / "build/artifacts/quality-promotion/v3.2.1/release/Vocello-macos26-cli.pkg"
    if screen.sha256_file(pkg) != pins["stablePackage"]:
        raise MultimodalError("unexpected stable package")
    _check(["/usr/sbin/pkgutil", "--check-signature", str(pkg)])
    expanded = directory / "expanded"
    _check(["/usr/sbin/pkgutil", "--expand-full", str(pkg), str(expanded)])
    payload = expanded / "vocello-cli.pkg/Payload"
    manifest = payload / "package-manifest.json"
    if store.sha256_file(manifest) != pins["stableManifest"]:
        raise MultimodalError("stable manifest drift")
    data = store.read_json(manifest)
    if data["release"]["commitSHA"] != contract["stableCommit"]:
        raise MultimodalError("unexpected stable source")
    files = {f["name"]: f for f in data["files"]}
    actual = set()
    for path in payload.rglob("*"):
        if path.is_symlink():
            raise MultimodalError("unexpected payload link")
        if not path.is_file() or path == manifest:
            continue
        name = str(path.relative_to(payload))
        actual.add(name)
        if name not in files or store.sha256_file(path) != files[name]["sha256"]:
            raise MultimodalError("stable payload drift")
    if (actual != set(files) or files["qwenvoice_production_model_catalog.json"]["sha256"]
            != contract["binding"]["sources"][review_bridge.SOURCES[-1]]):
        raise MultimodalError("incomplete payload or mismatched model catalog")
    stable = payload / "vocello"
    if screen.sha256_file(stable) != pins["stableCLI"]:
        raise MultimodalError("unexpected stable executable")
    _check(["/usr/bin/codesign", "--verify", "--strict", str(stable)])
    candidate = _candidate(layout)
    if screen.sha256_file(candidate) != pins["candidateCLI"] or shader_digest(candidate.parent) != pins["candidateShaders"]:
        raise MultimodalError("the frozen optimized build is unavailable")
    screen.require_screen_build(candidate, {"commit": contract["candidateCommit"], "dirtyPaths": 0,
                                            "executableSHA256": pins["candidateCLI"]})
    return {"stable": stable, "candidate": candidate}


def check_models(layout: store.Layout) -> Path:
    root = screen.DEBUG_ROOT / "models"
    catalog = store.read_json(layout.root / review_bridge.SOURCES[-1])
    for entry in catalog["artifacts"]:
        for item in entry["files"]:
            source = root / entry["folder"] / item["relativePath"]
            if source.stat().st_size != item["sizeBytes"] or store.sha256_file(source) != item["sha256"]:
                raise MultimodalError("installed weights differ from the frozen catalog")
    return root


def command(binary: Path, row: dict, wav: Path, common: list[str]) -> list[str]:
    take = row["request"]
    if "reference" in row:
        return [str(binary), "generate", "--mode", "clone", "--variant", row["variant"],
                "--voice", take["voice"], "--confirm-consent", "--text", take["text"],
                "--seed", str(take["seed"]), "--long-form", "never", "--out", str(wav), *common]
    return screen.long_form_command(binary, {"variant": row["variant"], "longForm": row["route"] or "always"},
                                    take, wav, common)


def _invoke(argv: list[str], environment: dict[str, str]) -> tuple[int, dict]:
    try:
        result = subprocess.run(argv, env=environment, stdin=subprocess.DEVNULL, text=True,
                                capture_output=True, timeout=150, check=False)
    except subprocess.TimeoutExpired:
        return 124, {}
    for stream in (result.stdout, result.stderr):
        for line in reversed(stream.splitlines()):
            if line.startswith("{"):
                try:
                    doc = json.loads(line)
                except ValueError:
                    continue
                if isinstance(doc, dict):
                    return result.returncode, doc
    return result.returncode, {}


def _arm(layout: store.Layout, path: Path, binary: Path, attempts: list[dict], models: Path,
         *, exact: bool = False, clone_probe: str | None = None, same_speaker: dict | None = None) -> list[dict]:
    if clone_probe is not None and (clone_probe not in ("clone_transcript_backed", "clone_audio_only")
                                    or not attempts or any("reference" not in row for row in attempts)):
        raise MultimodalError("invalid Clone conditioning experiment")
    path.mkdir()
    data = path / "data"
    data.mkdir()
    (data / "models").symlink_to(models.resolve(), target_is_directory=True)
    env = {k: v for k, v in os.environ.items() if not k.startswith(screen.PASS_THROUGH_PREFIXES)}
    if clone_probe:
        env.update(QWENVOICE_DEBUG="1")
        env[screen.parity.SWITCH] = "1"
        (path / "wav").mkdir()
    common = ["--data-dir", str(data), "--json", "--quiet", "--no-input"]
    voices = {}
    if any("reference" in row for row in attempts):
        clone = screen.build_plan(screen.load_screen("metal4-parity-clone"), attempts[0]["seedSet"])
        voices = {v["voice"]: v for v in clone["voices"]}
    if same_speaker is not None:
        if (clone_probe != "clone_transcript_backed" or not same_speaker
                or set(same_speaker) != {r["request"]["voice"] for r in attempts}
                or set(same_speaker) & set(voices)):
            raise MultimodalError("invalid supplementary corpus references")
        voices = same_speaker
    enrolled: set[str] = set()
    results: list[dict] = []
    for index, attempt in enumerate(attempts, 1):
        take = attempt["request"]
        if "reference" in attempt and take["voice"] not in enrolled:
            voice = voices[take["voice"]]
            audio = validate_audio_source(layout, voice["audio"], take=voice)
            if (not audio.is_relative_to(screen.CORPORA.resolve())
                    or voice["voice"] != take["voice"]
                    or any(voice[k] != attempt["reference"][k] for k in ("source", "clipID"))
                    or store.audio_sha256(audio) != attempt["reference"]["audioSHA256"]
                    or voice["transcript"] != attempt["reference"]["transcript"]):
                raise MultimodalError("mismatched corpus reference")
            form = ["--audio-only"] if clone_probe == "clone_audio_only" else ["--transcript", voice["transcript"]]
            code, doc = _invoke([str(binary), "voices", "enroll", "--name", take["voice"], "--audio", str(audio),
                                 *form, "--language", voice["language"],
                                 "--on-warnings", "keep", "--confirm-consent", *common], env)
            if code or not doc.get("ok"):
                store.write_json_atomic(path / "failure.json", {"stage": "enrollment", "index": index, "exit": code})
                raise MultimodalError("enrollment failed, retained partial bridge")
            enrolled.add(take["voice"])
        wav = (path / "wav" if clone_probe else path) / f"{index:02d}.wav"
        code, doc = _invoke(command(binary, attempt, wav, common), env)
        outcome, _ = screen.outcome_of(code, doc)
        evidence = project_evidence.capture(wav, doc, outcome)
        row: dict[str, Any] = {"takeID": f"{attempt['case']}-{attempt['seedSet']}-{attempt['repeat']}",
                               "seed": take["seed"], "outcome": outcome, "exit": code, "evidence": evidence}
        if not evidence["valid"]:
            row["outcome"] = "failed"
        elif outcome == "generated":
            result = doc["result"]
            row.update(audioSHA256=store.audio_sha256(wav), pcmSHA256=screen.pcm_digest(wav),
                       durationSeconds=result.get("durationSeconds"), finishReason=result.get("finishReason"),
                       fastQC=result.get("audioQC"), segments=screen.segment_summary(result))
            if exact:
                row.update(observedSeed=result.get("seed"), generationID=result.get("generationID"))
            if clone_probe:
                row.update(generationID=result.get("generationID"), wav=str(wav.relative_to(path)))
        elif outcome != "refused" or wav.exists():
            row.update(outcome="failed")
        results.append(row)
        store.write_json_atomic(path / "outcomes.json", results)
        if row["outcome"] == "failed":
            raise MultimodalError("operational failure, retained partial bridge")
        if index % 4 == 0:
            print(f"{path.name} {index}/{len(attempts)}", file=sys.stderr, flush=True)
    return results


def output_comparison(directory: Path, attempts: list[dict], arms: dict[str, list[dict]]) -> dict:
    """Compare independently rendered final WAVs. Project evidence verifies the join separately."""
    from telemetry_overhead import pcm_identity

    ids = [f"{a['case']}-{a['seedSet']}-{a['repeat']}" for a in attempts]
    if not ids or len(set(ids)) != len(ids) or set(arms) != {"stable", "candidate"}:
        raise MultimodalError("invalid comparison population")
    outcomes = review_bridge.paired_outcomes(set(ids), arms["stable"], arms["candidate"])
    seen = set()
    differences, unstable, refusal_details = [], [], []
    paired = repeats = 0
    signatures: dict[str, dict[tuple, object]] = {"stable": {}, "candidate": {}}
    for i, attempt in enumerate(attempts, 1):
        seed = attempt["request"]["seed"]
        key = (attempt["case"], attempt["seedSet"])
        values = []
        for name, rows in arms.items():
            row = rows[i - 1]
            wav = directory / name / f"{i:02d}.wav"
            proof = row["evidence"]
            if (row["takeID"] != ids[i - 1] or row["seed"] != seed or row["outcome"] == "failed"
                    or proof.get("valid") is not True):
                raise MultimodalError("invalid comparison attempt")
            project_evidence.verify(wav, row["outcome"], proof)
            if row["outcome"] == "generated":
                if "reference" not in attempt and attempt.get("route", "never") in (None, "always"):
                    if proof["project"]["source"] != "assembly" or not proof.get("finishReasons"):
                        raise MultimodalError("missing verified long-form assembly")
                generation = row.get("generationID")
                audio = pcm_identity(wav)
                if (not isinstance(generation, str) or not generation or generation in seen
                        or str(row.get("observedSeed")) != str(seed) or audio["pcmSHA256"] != row["pcmSHA256"]):
                    raise MultimodalError("missing or inconsistent independent output")
                seen.add(generation)
                value = audio
            else:
                if proof.get("reason") in (None, "unknown"):
                    raise MultimodalError("unverified refusal")
                value = project_evidence.refusal_signature(proof)
            values.append(value)
            if attempt["repeat"]:
                if key not in signatures[name]:
                    raise MultimodalError("missing repeat control")
                if value != signatures[name][key]:
                    unstable.append({"arm": name, "attempt": i})
            else:
                signatures[name][key] = value
        repeats += int(bool(attempt["repeat"]))
        paired += int(all(isinstance(v, dict) for v in values))
        if values[0] != values[1]:
            if all(isinstance(v, tuple) for v in values):
                refusal_details.append(i)
            else:
                differences.append(i)
    if not repeats:
        raise MultimodalError("missing independent repeats")
    return {"scope": "macos-cli-bridge", "planned": len(ids), "pairedOutcomes": outcomes,
            "deliveredPairs": paired, "refusalDetailDifferences": refusal_details,
            "differing": differences, "repeatPairsPerArm": repeats,
            "unstable": unstable, "repeatable": not unstable, "identical": not differences and not unstable,
            "eligibleForPromotion": False, "performance": "NOT_ASSESSED"}


def render(layout: store.Layout, session: str, *, japanese: bool = False, current: bool = False) -> dict[str, Any]:
    try:
        with screen.screen_host("audio-bridge"):
            head = screen.git_value("rev-parse", "HEAD")
            if not head or screen.git_value("status", "--porcelain"):
                raise MultimodalError("bridge needs a clean committed checkpoint")
            check = review_bridge.preflight(layout, session, japanese=japanese)
            if not check["releasePackageMatchesReceipt"]:
                raise MultimodalError("missing release package or receipt")
            directory = session_dir(layout, session)
            plan = store.read_json(directory / "bridge.json")
            attempts = plan["attemptsPerArm"]
            contract = current_contract(layout, plan["contract"], head) if current else plan["contract"]
            if current:
                store.write_json_atomic(directory / "current-candidate.json", contract)
            tools = binaries(layout, contract, directory)
            models = check_models(layout)
            arms = {name: _arm(layout, directory / name, binary, attempts, models, exact=current)
                    for name, binary in tools.items()}
            if screen.git_value("rev-parse", "HEAD") != head or screen.git_value("status", "--porcelain"):
                raise MultimodalError("checkout changed during rendering")
            pins = contract["artifacts"]
            if (screen.sha256_file(tools["candidate"]) != pins["candidateCLI"]
                    or screen.sha256_file(tools["stable"]) != pins["stableCLI"]):
                raise MultimodalError("executable changed during rendering")
            expected = {f"{r['case']}-{r['seedSet']}-{r['repeat']}" for r in attempts}
            outcomes = review_bridge.paired_outcomes(expected, arms["stable"], arms["candidate"])
            summary = {"status": "rendered", "independentEvaluation": "NOT_ASSESSED", "neverGates": True,
                       "hostCommit": head, "pairedOutcomes": outcomes, "workloadSHA256": store.sha256_file(directory / "bridge.json"),
                       "outcomeSHA256": {k: store.sha256_file(directory / k / "outcomes.json") for k in arms}}
            if current:
                if current_contract(layout, plan["contract"], head) != contract:
                    raise MultimodalError("candidate changed during comparison")
                summary["outputComparison"] = dict(
                    output_comparison(directory, attempts, arms), stableCommit=contract["stableCommit"],
                    candidateCommit=head, artifacts=pins, engines=contract["engines"], macOSVersion=platform.mac_ver()[0],
                    machine=platform.machine(), workloadSHA256=summary["workloadSHA256"])
            store.write_json_atomic(directory / ("output-comparison.json" if current else "render.json"), summary)
            return summary
    except (screen.ScreenError, subprocess.SubprocessError) as error:
        raise MultimodalError("bridge host or build preflight failed") from error
