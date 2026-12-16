"""Frozen, evaluation-only Japanese/Russian FLEURS controls. No training or live fit.

Google FLEURS (Conneau et al., 2022), CC BY 4.0, https://huggingface.co/datasets/google/fleurs
Use the published train/test speaker separation. TSV IDs refer to sentences,
never to individual speakers. Retain original 16 kHz float audio and raw text.
"""
from __future__ import annotations

from collections import Counter
import csv
from pathlib import Path
import re
import tarfile

import numpy as np

from qc import calibrate, detectors, features, input_report, lanes, models, multimodal, review_coverage, review_reserve, store
from qc.speech_cache import check, identity, locked

REVISION = "70bb2e84b976b7e960aa89f1c648e09c59f894dd"
LANGUAGES = {"ja_jp": "japanese", "ru_ru": "russian"}
SPLITS = {"train": calibrate.CALIBRATION, "test": calibrate.CHECK}
PER_SPLIT = 160
# Separate, evaluation-only follow-up. Skip the whole initial selection before reading any scores.
ADDITIONAL_JA = {"train": 336, "test": 144}
LANE = "fleurs-controls"
PINS = {
    ("ja_jp", "train"): ("728ddfac77544b63692c9b3f39b998b9604822832b2cf733a2620ae1da1aa227",
                          "9a67e38bff0077e74dded7c7b735f7958f1d1d2075e330e62f95c9e18deb30a7"),
    ("ja_jp", "test"): ("5dd9643511437414681ad3f23508596c621cdf78978724a09f1f06fefe9d300b",
                         "5de465fa7aaafc4e2c13aba44771550b8cd2dd29bb9b265daeb6d92ca8e0c136"),
    ("ru_ru", "train"): ("a18a051553daba44130d323ff8c7387dcde64ce855ade317c53209c0922885dc",
                          "1966e34c17d612317f03916fb45159c793947de77e1988fe76b3b53cf6c40b44"),
    ("ru_ru", "test"): ("cd54f261220f49afbb4c128633a737eca4a22f6c0a8233d3cc891478d06676e6",
                         "8a0d6a0d23c3421f50c575bcf65d875cd19dadae2f7cabb415024f81b65178b1"),
}


def _select(rows: list[list[str]], language: str, withheld: set[str], count: int) -> dict[str, dict]:
    """Select by stable filename hash before examining signal or evaluator output."""
    candidates, names = [], set()
    for group, filename, raw, normalized, _, frames, category in rows:
        check(group.isdecimal() and re.fullmatch(r"[0-9]+\.wav", filename) is not None and filename not in names
              and frames.isdecimal() and 0 < int(frames) <= 40 * 16_000 and bool(raw.strip() and normalized.strip())
              and category in ("FEMALE", "MALE"))
        names.add(filename)
        candidates.append((identity([REVISION, language, filename]), filename, group, raw, int(frames), category))
    seen, texts, chosen = set(), set(), {}
    for key, name, group, text, samples, category in sorted(candidates):
        compact = review_reserve._compact(text, language)
        if (not compact or group in seen or compact in texts
                or any(review_reserve._overlap(compact, value) for value in withheld)):
            continue
        seen.add(group)
        texts.add(compact)
        chosen[name] = {"id": key, "group": group, "text": text, "samples": samples, "category": category}
        if len(chosen) == count:
            break
    check(len(chosen) == count)
    return chosen


def _copy(archive: Path, split: str, chosen: dict[str, dict], folder: Path) -> None:
    """Never extract by member path. Read only pinned regular files of bounded size."""
    found = set()
    with tarfile.open(archive, "r|gz") as corpus:
        for entry in corpus:
            if entry.isdir():
                continue
            check(entry.isfile() and re.fullmatch(split + r"/[0-9]+\.wav", entry.name) is not None)
            name = entry.name.split("/")[1]
            if name not in chosen:
                continue
            check(name not in found and 44 < entry.size <= 3_000_000)
            stream = corpus.extractfile(entry)
            if stream is None:
                raise ValueError("missing data")
            data = stream.read(entry.size + 1)
            check(len(data) == entry.size)
            path = folder / (chosen[name]["id"] + ".wav")
            with path.open("xb") as handle:
                handle.write(data)
            pcm, rate = features.read_wav(path)
            check(rate == 16000 and len(pcm) == chosen[name]["samples"] and bool(np.isfinite(pcm).all()))
            found.add(name)
    check(found == set(chosen))

def _manifest(layout: store.Layout, inputs: Path, folder: Path, *, create: bool,
              extra_japanese: bool = False) -> dict:
    # Avoid the entire prospective frame without consulting its private draw.
    known, frame = review_reserve._frame(layout, review_reserve.contract(layout))
    withheld = known | {review_reserve._compact(t["text"], t["language"]) for t in frame}
    takes = []
    for name, language in LANGUAGES.items():
        if extra_japanese and language != "japanese":
            continue
        groups, texts = set(), set()
        for split in SPLITS:
            metadata = inputs / name / (split + ".tsv")
            archive = inputs / name / "audio" / (split + ".tar.gz")
            for path, digest in zip((metadata, archive), PINS[name, split], strict=True):
                if create or path == metadata:
                    check(path.absolute() == path.resolve() and store.sha256_file(path) == digest)
            with metadata.open(encoding="utf-8", newline="") as stream:
                rows = list(csv.reader(stream, delimiter="\t", quoting=csv.QUOTE_NONE))
            count = PER_SPLIT + (ADDITIONAL_JA[split] if extra_japanese else 0)
            selected = _select(rows, language, withheld, count)
            if extra_japanese:
                selected = dict(list(selected.items())[PER_SPLIT:])
            if create:
                try:
                    _copy(archive, split, selected, folder)
                except (EOFError, tarfile.TarError) as error:
                    raise ValueError("unreadable controls archive") from error
            for v in selected.values():
                compact = review_reserve._compact(v["text"], language)
                check(v["group"] not in groups and compact not in texts)
                groups.add(v["group"])
                texts.add(compact)
                wav = folder / (v["id"] + ".wav")
                check(wav.absolute() == wav.resolve())
                key = v["id"][:16]
                takes.append({"takeID": key, "token": store.take_token(LANE, key), "language": language,
                              "text": v["text"], "audio": str(wav), "audioSHA256": store.audio_sha256(wav),
                              "mode": "human", "cell": "control", "control": True, "family": "fleurs:" + split,
                              "voice": "unknown", "split": split, "category": v["category"]})
    for key in ("token", "audioSHA256"):
        check(len({t[key] for t in takes}) == len(takes))
    return {"schema": store.TAKES_SCHEMA, "source": "google/fleurs@" + REVISION, "takes": takes}


def _study(config: dict, takes: list[dict], rows: dict) -> dict:
    """In-memory exploratory fit. Only training features may select the measured set."""
    result = {}
    for language in LANGUAGES.values():
        labels = {split: Counter(t["category"] for t in takes if t["language"] == language
                                 and t["split"] == split) for split in SPLITS}
        group = [{"half": SPLITS[t["split"]], "features": rows[t["token"]]["features"],
                  "family": t["family"]} for t in takes if t["language"] == language]
        cells = {}
        for detector in config["detectors"]:
            if detector["id"] not in detectors.gated_detectors(config, "controls"):
                continue
            keys = {k["name"] for k in detector["features"]}
            measured = {k for k in keys if any(calibrate._value(r["features"], k) is not None
                                               for r in group if r["half"] == calibrate.CALIBRATION)}
            reference = calibrate._language_reference(detector, group, [], measured, calibrate.DEFAULT_QUANTILE)
            available = set(reference.get("features", {}))
            cell = {"unreferenced": sorted(keys - available), "usable": {}, "complete": {}}
            for split, half in SPLITS.items():
                samples = [r for r in group if r["half"] == half]
                full = [r for r in samples if all(calibrate._value(r["features"], k) is not None for k in keys)]
                cell["complete"][split] = len(full)
                if available:
                    scores = calibrate._scores(detector, samples, reference)
                    cell["usable"][split] = {"count": len(scores),
                                             "alerts": sum(s >= reference["cut"] for s in scores)}
            cells[detector["id"]] = cell
        result[language] = {"metadataCounts": labels, "detectors": cells}
    return result

def _analyze(layout: store.Layout, manifest: dict, run: str) -> dict:
    """Bind to the exact scored archive, including errors. Report only aggregate counts."""
    check(Path(run).name == run and run.startswith(LANE + "-"))
    review_coverage._private_run(layout, run)
    directory = layout.runs / run
    docs = {key: store.sha256_file(directory / key) for key in ("takes.json", "features.json", "flags.json")}
    flags, _, rows, current, effective = lanes._load_run(layout, run, LANE)
    check(current and not str(effective.get("reason", "")).startswith("stale")
          and store.load_takes(directory / "takes.json") == manifest)
    takes = manifest["takes"]
    check(all(t["control"] is True for t in flags["takes"]))
    inventory = input_report.inspect(layout, run)
    roles = {role: v["currentCache"] for role, v in inventory["roles"].items() if v["scheduled"]}
    check(len(roles) == 7 and all(inventory["roles"][k]["sameRunner"] for k in roles))
    return {"schema": "vocello.qc.fleurs/1", "run": run, "documents": docs,
            "recordedErrors": len(flags["errors"]), "runnerFailures": len(flags["assessment"]["runnerFailures"]),
            "report": _study(detectors.load_config(layout), takes, rows),
            "observedCache": roles, "liveCalibration": "NOT_ASSESSED", "neverGates": True}


def analyze(layout: store.Layout, source: str, session: str, step: str) -> dict:
    """Read pinned local inputs only. Never update thresholds, norms, holdouts or labels."""
    check(step in ("prepare", "score", "report"))
    inputs = layout.private / multimodal.validate_session_name(source) / "fleurs" / "data"
    folder = multimodal.session_dir(layout, session)
    document, target = folder / "takes.json", folder / "study.json"
    check(folder.resolve() == folder.absolute() and not document.is_symlink() and not target.is_symlink())
    with locked(layout, operation="fleurs" if step == "score" else "cache-only") as head:
        if step == "prepare":
            folder.mkdir(parents=True, mode=0o700, exist_ok=False)
        manifest = _manifest(layout, inputs, folder, create=step == "prepare")
        if step == "prepare":
            store.write_json_atomic(document, manifest)
            return {"takes": len(manifest["takes"]), "perSplit": PER_SPLIT, "neverGates": True}
        check(store.load_takes(document) == manifest)
        if step == "score":
            check(not target.exists())
            config = detectors.load_config(layout)
            roles = detectors.lane_roles(config, "controls") + ["pitchA", "pitchB"]
            registry = {m["id"]: m for m in models.load_registry(layout)}
            selected = [registry[config["models"][key]] for key in roles]
            verified = models.verify_models(layout, selected)
            check(bool(verified) and all(v["status"] == "ok" for v in verified))
            run = lanes.run(layout, str(document), LANE, roles=roles, echo=lambda _: None)
            record = _analyze(layout, manifest, run.name)
            store.write_json_atomic(target, {"commit": head, "analysis": record})
        else:
            original = store.read_json(target)["analysis"]
            record = _analyze(layout, manifest, original["run"])
            check(identity(record) == identity(original))
    return record
