"""Isolated local speaker instrument for verified public or generated study clips only."""
from __future__ import annotations

import json
from pathlib import Path
import shutil
import subprocess
import tempfile

import numpy as np

from qc import multimodal, runtime, store, wespeaker_inference as runner
from qc.speech_cache import check, identity

REPO = "Wespeaker/wespeaker-voxceleb-resnet34-LM"
REVISION = "f0c48c298fd835726c27956a5d617bad7115627e"


def inputs(layout: store.Layout, public: list[dict], panels: dict) -> dict[str, str]:
    """Do not accept a directory scan, personal references or an independent input manifest."""
    jobs = {}
    corpus = layout.root / "build/cache/audio-qc-corpora"
    private = multimodal.multimodal_root(layout)

    def add(take: dict, public: bool) -> None:
        path = Path(take["audio"])
        check(path.absolute() == path.resolve() and path.suffix == ".wav" and take["control"] is True)
        if public:
            check(take["mode"] == "human" and take["family"].startswith("human:")
                  and take["reference"] is None and path.is_relative_to(corpus))
        else:
            check(take["mode"] in ("custom", "clone", "design") and path.parent.parent.parent == private
                  and path.parent.name in ("references", "reuse", "voices"))
        digest = take["audioSHA256"]
        check(store.audio_sha256(path) == digest)
        jobs[digest] = str(path)
    for row in public:
        add(row, True)
    for stages in panels.values():
        for stage in stages.values():
            for key, take in stage["takes"].items():
                check(key == take["takeID"] and stage["outcomes"][key]["outcome"] == "generated")
                if take["mode"] == "clone":
                    ref = stage["outcomes"][key]["reference"]
                    src = stages["references"]["takes"][ref]
                    check(src["mode"] == "design" and take["reference"] == src["audio"]
                          and take["referenceSHA256"] == src["audioSHA256"])
                else:
                    check(take.get("reference") is None)
                add(take, False)
    check(0 < len(jobs) < 5000)
    return dict(sorted(jobs.items()))


def _check_model(path: Path) -> None:
    check(path.resolve() == path.absolute() and path.is_file() and path.stat().st_size == runner.SIZE
          and store.sha256_file(path) == runner.SHA256)


def _collect(layout: store.Layout, model: Path, jobs: dict[str, str], path: Path) -> None:
    check(shutil.disk_usage(path.parent).free > 4 * (1024 ** 3))
    for env in ("torch", "onnx"):
        check(not runtime.verify_runtime(layout, env))

    def command(env: str, *args: str) -> list[str]:
        return [str(runtime.runtime_python(layout, env)), "-I", "-B", runner.__file__, *args]

    try:
        with tempfile.TemporaryFile(dir=path.parent) as arrays:
            result = subprocess.run(command("torch", "features"), input=json.dumps(list(jobs.items())).encode(),
                                    stdout=arrays, timeout=1200)
            check(result.returncode == 0)
            arrays.seek(0)
            with path.open("xb") as output:
                result = subprocess.run(command("onnx", "vectors", str(model), str(len(jobs))),
                                        stdin=arrays, stdout=output, timeout=2400)
                check(result.returncode == 0)
    except subprocess.TimeoutExpired as error:
        raise ValueError("speaker measurement timeout") from error


def read_vectors(path: Path, jobs: dict[str, str]) -> dict:
    check(path.absolute() == path.resolve() and path.stat().st_size == 4 * len(jobs) * runner.DIMENSION)
    matrix = np.fromfile(path, dtype="<f4").reshape(len(jobs), runner.DIMENSION)
    norms = np.linalg.norm(matrix.astype(np.float64), axis=1)
    check(bool(np.isfinite(norms).all() and np.all((0 < norms) & (norms < 1.e6))))
    return {k: v.tolist() for k, v in zip(jobs, matrix, strict=True)}


def verify(layout: store.Layout, source: str, folder: Path, jobs: dict[str, str], *, create: bool) -> tuple[dict, dict]:
    model = layout.private / multimodal.validate_session_name(source) / "wespeaker" / runner.MODEL
    path = folder / "embeddings.f32"
    _check_model(model)
    check(0 < len(jobs) < 5000 and list(jobs) == sorted(jobs))
    script = Path(runner.__file__)
    pins = {"environments": {k: runtime.environment_identity(layout, k) for k in ("torch", "onnx")},
            "model": REPO, "revision": REVISION, "modelSHA256": runner.SHA256, "executed": store.sha256_file(script),
            "inputs": identity(list(jobs)), "count": len(jobs), "dimension": runner.DIMENSION}
    if create:
        _collect(layout, model, jobs, path)
        _check_model(model)
        check(store.sha256_file(script) == pins["executed"])
    vectors = read_vectors(path, jobs)
    return vectors, dict(pins, vectors=store.sha256_file(path))
