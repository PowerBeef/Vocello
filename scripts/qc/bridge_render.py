"""Explicit Mac-only development rendering of the pinned audio review bridge."""

from __future__ import annotations

import json
import os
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
    products = layout.root / "build/cache/xcode/macos-optimized/Build/Products/Release"
    candidate = products / "vocello"
    shader = products / "VocelloMetal4Shaders.bundle/Contents/Resources/default.metallib"
    if screen.sha256_file(candidate) != pins["candidateCLI"] or screen.sha256_file(shader) != pins["candidateShaders"]:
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
         *, clone_probe: str | None = None, same_speaker: dict | None = None) -> list[dict]:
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


def render(layout: store.Layout, session: str, *, japanese: bool = False) -> dict[str, Any]:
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
            tools = binaries(layout, plan["contract"], directory)
            models = check_models(layout)
            arms = {name: _arm(layout, directory / name, binary, attempts, models) for name, binary in tools.items()}
            if screen.git_value("rev-parse", "HEAD") != head or screen.git_value("status", "--porcelain"):
                raise MultimodalError("checkout changed during rendering")
            pins = plan["contract"]["artifacts"]
            if (screen.sha256_file(tools["candidate"]) != pins["candidateCLI"]
                    or screen.sha256_file(tools["stable"]) != pins["stableCLI"]):
                raise MultimodalError("executable changed during rendering")
            expected = {f"{r['case']}-{r['seedSet']}-{r['repeat']}" for r in attempts}
            outcomes = review_bridge.paired_outcomes(expected, arms["stable"], arms["candidate"])
            summary = {"status": "rendered", "independentEvaluation": "NOT_ASSESSED", "neverGates": True,
                       "hostCommit": head, "pairedOutcomes": outcomes, "workloadSHA256": store.sha256_file(directory / "bridge.json"),
                       "outcomeSHA256": {k: store.sha256_file(directory / k / "outcomes.json") for k in arms}}
            store.write_json_atomic(directory / "render.json", summary)
            return summary
    except (screen.ScreenError, subprocess.SubprocessError) as error:
        raise MultimodalError("bridge host or build preflight failed") from error
