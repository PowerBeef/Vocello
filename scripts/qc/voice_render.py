"""Run the optimized CLI on a fixed synthetic-only voice study, without preview or publication."""
from __future__ import annotations

from collections.abc import Callable
import os
from pathlib import Path
import shutil
import subprocess
import sys

import check_delivery_instructions as diction
import quality_screen as screen
from qc import bridge_render, clone_support, project_evidence, store, voice_plan
from qc.review_contract import MultimodalError
from qc.speech_cache import check, identity


def build(layout: store.Layout, head: str) -> tuple[Path, dict]:
    root = layout.root / "build/cache/xcode/macos-optimized/Build/Products/Release"
    binary = root / "vocello"
    shaders = root / "VocelloMetal4Shaders.bundle/Contents/Resources/default.metallib"
    receipt = {"commit": head, "dirtyPaths": 0, "executableSHA256": screen.sha256_file(binary),
               "shadersSHA256": screen.sha256_file(shaders)}
    screen.require_screen_build(binary, receipt)
    return binary, receipt


def _command(row: dict, voice: str | None) -> list[str]:
    if row["mode"] == "custom":
        options = ["--speaker", row["speaker"]]
        if row.get("delivery"):
            options += ["--delivery", row["delivery"]]
    elif row["mode"] == "design":
        options = ["--voice-brief", row["brief"]]
    else:
        if row["mode"] != "clone" or not voice:
            raise MultimodalError("invalid matrix mode or missing synthetic reference")
        options = ["--voice", voice, "--confirm-consent"]
    return ["generate", "--mode", row["mode"], "--variant", "speed", "--language", row["hint"],
            "--text", row["text"], "--seed", str(row["seed"]), "--long-form", "never", *options]


def _receipt(request: dict, wav: Path, code: int, doc: dict) -> dict:
    outcome, _ = screen.outcome_of(code, doc)
    evidence = project_evidence.capture(wav, doc, outcome)
    fields = ("seed", "mode", "variant", "modelID", "generationID", "durationSeconds", "finishReason",
              "conditioningMode", "finalModelLanguage", "storedLanguageSelection", "detectedTargetLanguage",
              "languageTokenMode", "deliveryInstructionDigest", "targetTextDigest", "referenceAudioDigest",
              "referenceTranscriptDigest", "modelIntegrityManifestDigest", "audioQC")
    receipt = {"exit": code, "outcome": outcome, "evidence": evidence}
    if not evidence["valid"]:
        receipt["outcome"] = "failed"
    elif outcome == "generated":
        result = doc["result"]
        receipt.update(result={k: result.get(k) for k in fields}, pcm=screen.pcm_digest(wav))
        route = {"custom": "custom_voice", "design": "voice_design"}.get(request["mode"], request.get("route"))
        if (result.get("mode") != request["mode"] or result.get("variant") != "speed"
                or result.get("seed") != str(request["seed"]) or result.get("conditioningMode") != route
                or not result.get("generationID") or result.get("longForm")):
            receipt["outcome"] = "failed"
    return receipt


def _wav(directory: Path, row: dict) -> Path:
    ident = row["id"]
    check(Path(ident).name == ident and ident not in ("", ".", ".."))
    path = directory / (ident + ".wav")
    check(path.absolute() == path.resolve())
    return path


def _enroll(ref: dict, take: dict, row: dict, directory: Path) -> tuple[str, list[str]]:
    check(ref["stage"] == "references" and ref["mode"] == "design" and ref["language"] == row["refLanguage"]
          and ref["profile"] == row["profile"] and take["takeID"] == ref["id"] and take["mode"] == "design"
          and set(ref["script"]).isdisjoint(row["script"]) and row["route"] in voice_plan.ROUTES)
    wav = _wav(directory, ref)
    check(str(wav) == take["audio"] and store.audio_sha256(wav) == take["audioSHA256"])
    name = ref["id"] + "-" + row["route"]
    source = ["--audio-only"] if row["route"] == voice_plan.ROUTES[0] else ["--transcript", ref["text"]]
    return name, ["voices", "enroll", "--name", name, "--audio", str(wav), *source,
                  "--language", ref["language"], "--on-warnings", "keep", "--confirm-consent"]



def _copy_assets(layout: store.Layout, source: Path, data: Path) -> Path:
    """Clone model folders, including their integrity receipts, without sharing writable installation data."""
    assets = data / "models"
    assets.mkdir(mode=0o700, exist_ok=False)
    catalog = store.read_json(layout.root / "Sources/Resources/qwenvoice_production_model_catalog.json")
    for item in catalog["artifacts"]:
        name = item["folder"]
        check(Path(name).name == name and name not in ("", ".", ".."))
        original, copy = source / name, assets / name
        check(original.is_dir() and not original.is_symlink() and not any(p.is_symlink() for p in original.rglob("*")))
        command = ["/bin/cp", "-cR", str(original), str(copy)]
        check(subprocess.run(command, capture_output=True, timeout=60).returncode == 0)
        for file in item["files"]:
            relative = Path(file["relativePath"])
            check(not relative.is_absolute() and ".." not in relative.parts)
            target = copy / relative
            check(target.absolute() == target.resolve() and not target.samefile(original / relative)
                  and store.sha256_file(target) == file["sha256"])
    return assets


def render(layout: store.Layout, folder: Path, stage: str, draws: list[dict], head: str, pins: dict,
           picks: dict, references: dict, *, diagnostics: dict | None = None,
           progress: Callable[[], None] | None = None) -> None:
    binary, receipt = build(layout, head)
    check(receipt == pins)
    models = bridge_render.check_models(layout)
    directory = folder / stage
    directory.mkdir(mode=0o700, exist_ok=False)
    data = directory / "data"
    data.mkdir()
    assets = _copy_assets(layout, models, data)
    common = ["--data-dir", str(data), "--json", "--quiet", "--no-input"]
    env = {k: v for k, v in os.environ.items() if not k.startswith(screen.PASS_THROUGH_PREFIXES)}
    if diagnostics is not None:
        # Record per-generation receipts for the registered reading controls.
        trace = {screen.parity.SWITCH: "1"}
        trailing = trace | {"QWENVOICE_FULL_TEXT_CONDITIONING": "off"}
        padding = trace | {"QWENVOICE_REFERENCE_PADDING": "half-second"}
        check(diagnostics in ({}, trace, trailing, padding))
        if diagnostics == padding:
            check(stage == "reuse" and len(picks) == 64 and len(references) == 4 and
                  all(r["mode"] == "clone" and r["language"] == "french" for r in draws if r["stage"] == stage))
        if diagnostics == trailing:
            check(stage == "voices" and bool(draws) and
                  all(r["mode"] == "custom" and r["language"] == "japanese" for r in draws))
        env.update({"QWENVOICE_DEBUG": "1", **diagnostics})
    enrolled: dict[str, dict] = {}
    by_id = {r["id"]: r for r in draws}
    population = [r for r in draws if r["stage"] == stage]
    records = {}
    for index, row in enumerate(population, 1):
        if progress is not None:
            progress()
        if diagnostics is not None:
            screen.parity.preserve_records(directory, index)
        key = row["id"]
        wav = _wav(directory, row)
        ref_id, voice = picks.get(key), None
        record = {"request": identity(row), "reference": ref_id}
        if stage == "reuse" and ref_id:
            voice, command = _enroll(by_id[ref_id], references[ref_id], row, folder / "references")
            if voice not in enrolled:
                code, doc = bridge_render._invoke([str(binary), *command, *common], env)
                enrolled[voice] = {"exit": code, "ok": code == 0 and doc.get("ok") is True,
                                   "reference": references[ref_id]["audioSHA256"], "warnings": doc.get("warnings")}
                store.write_json_atomic(directory / "enrollments.json", enrolled)
                check(enrolled[voice]["ok"])
        if stage == "reuse" and not ref_id:
            record.update(outcome="missingReference")
        else:
            argv = [str(binary), *_command(row, voice), "--out", str(wav), *common]
            code, doc = bridge_render._invoke(argv, env)
            record.update(_receipt(row, wav, code, doc))
        path = directory / (key + ".json")
        store.write_json_atomic(path, record)
        check(record["outcome"] != "failed")
        records[key] = store.sha256_file(path)
        if index % 5 == 0:
            print(f"{stage} {index}/{len(population)}", file=sys.stderr, flush=True)
    check(build(layout, head)[1] == pins)
    store.write_json_atomic(directory / "render.json", {"build": pins, "records": records, "enrolled": enrolled})
    check(assets == data / "models" and assets.absolute() == assets.resolve())
    shutil.rmtree(assets)


def _verify_input(draw: dict, result: dict, ref: dict | None, rule: tuple[str, list[str], bool]) -> None:
    """Verify the actual short-form conditioning for this fixed, free-form study."""
    mode = draw["mode"]
    route = {"custom": "custom_voice", "design": "voice_design"}.get(mode, draw.get("route"))
    check(mode in ("clone", "design", "custom") and (mode == "clone") == (ref is not None))
    if ref is not None:
        check(route in voice_plan.ROUTES)
    transcript = store.sha256_text(ref["text"].strip()) if ref is not None and route == voice_plan.ROUTES[1] else None
    instruction = (draw["brief"].strip().rstrip(".") if mode == "design" else draw.get("delivery", "").strip())
    # No preset IDs, localized or combined delivery in these private controls.
    phrase, tokens, _ = rule
    if mode != "clone" and result["finalModelLanguage"] == "english" and diction.appends_reinforcement(instruction, tokens):
        instruction = (instruction.rstrip(".") + ". " if instruction else "") + phrase
    model = result["modelIntegrityManifestDigest"]
    check(result["modelID"] == f"pro_{mode}_speed" and result["mode"] == mode and result["variant"] == "speed"
          and isinstance(model, str) and len(model) == 64 and result["seed"] == str(draw["seed"])
          and result["conditioningMode"] == route and result["storedLanguageSelection"] == draw["hint"]
          and result["targetTextDigest"] == store.sha256_text(clone_support.calibration_text(draw["text"]))
          and result["referenceAudioDigest"] == (ref["audioSHA256"] if ref is not None else None)
          and result["referenceTranscriptDigest"] == transcript
          and result["deliveryInstructionDigest"] == (store.sha256_text(instruction) if instruction else None))


def retained(folder: Path, stage: str, draws: list[dict], pins: dict, picks: dict, references: dict) -> tuple[dict, dict]:
    """Verify the complete denominator and every byte before scoring or using any reference."""
    directory = folder / stage
    check(directory.absolute() == directory.resolve() and not (directory / "render.json").is_symlink())
    saved = store.read_json(directory / "render.json")
    population = [r for r in draws if r["stage"] == stage]
    check(saved["build"] == pins and set(saved["records"]) == {r["id"] for r in population})
    if saved["enrolled"]:
        check(stage == "reuse" and saved["enrolled"] == store.read_json(directory / "enrollments.json"))
    outcomes, takes, used = {}, {}, set()
    rule = diction.load_diction_rule(Path(__file__).resolve().parents[2])
    for row in population:
        key = row["id"]
        path = directory / (key + ".json")
        check(not path.is_symlink() and saved["records"][key] == store.sha256_file(path))
        record = store.read_json(path)
        ref = picks.get(key)
        check(identity(row) == record["request"] and record["reference"] == ref)
        wav = _wav(directory, row)
        outcome = record["outcome"]
        outcomes[key] = record
        if stage == "reuse" and not ref:
            check(outcome == "missingReference" and not wav.exists())
            continue
        if ref:
            name = ref + "-" + row["route"]
            enrol = saved["enrolled"][name]
            check(enrol["ok"] and enrol["reference"] == references[ref]["audioSHA256"])
            used.add(name)
        check(outcome in ("refused", "generated"))
        project_evidence.verify(wav, outcome, record["evidence"])
        if outcome == "refused":
            continue
        _verify_input(row, record["result"], references[ref] if ref else None, rule)
        check(screen.pcm_digest(wav) == record["pcm"])
        take = {"token": store.take_token(folder.name, key), "takeID": key, "audio": str(wav),
                "audioSHA256": record["evidence"]["finalSHA256"], "mode": row["mode"], "language": row["language"],
                "text": row["text"], "family": identity(row["script"]), "seed": row["seed"], "control": True,
                "finishReason": record["result"].get("finishReason")}
        if ref:
            take.update(reference=references[ref]["audio"], referenceSHA256=references[ref]["audioSHA256"])
            if row["route"] == voice_plan.ROUTES[1]:
                take["referenceText"] = references[ref]["text"]
        takes[key] = take
    check(set(saved["enrolled"]) == used and {v.name for v in directory.glob("*.wav")} == {k + ".wav" for k in takes})
    return outcomes, takes
