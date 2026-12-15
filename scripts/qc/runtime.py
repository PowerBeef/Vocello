"""Runtimes and the runner host: pinned venvs, one model subprocess at a time.

`setup_runtime` builds `build/cache/qc/runtimes/locked/<name>-<digest>` (mlx, onnx, torch) as a
venv of the pinned interpreter and installs `config/qc/runtimes/<name>.lock`.

`run_runner` sends the takes a model has not scored yet to its runner:

    <runtime python> -m qc.runners.<name> --job <job.json>

with `PYTHONPATH=scripts` and the repository root as the working directory. It
samples the peak RSS of the runner's process tree every 0.5 s, enforces a
timeout, and returns every take's result from the content-addressed cache.
Only one `qc.py` run holds `build/cache/qc/run.lock` at a time.
"""

from __future__ import annotations

import ast
import fcntl
import hashlib
import json
import os
import shutil
import signal
import subprocess
import sys
import tempfile
import threading
import time
import zipfile
import zlib
from contextlib import contextmanager
from dataclasses import dataclass, field
from datetime import datetime, timezone
from pathlib import Path
from typing import Any, Callable, Iterator

from qc import runtime_lock, store
from qc.models import RUNTIMES, code_extracted, model_files, pins_digest, runner_source
from qc.store import Layout

RECEIPT = "qc-runtime.json"
RECEIPT_SCHEMA = "vocello.qc.runtime/2"
# The standalone CPython the v1 harness pinned (cpython-3.14.4+20260414). Setup
# copies it under build/cache/qc/runtimes/python, so the v2 venvs never depend on
# the v1 cache that the cleanup removes.
LEGACY_INTERPRETER = "build/cache/delivery-analysis/external-models/audio-qc-python-3.14.4"
SAMPLE_SECONDS = 0.5


class RuntimeSetupError(RuntimeError):
    """A runtime could not be built or does not match its pins."""


class RunnerError(RuntimeError):
    """A runner could not start."""


class LockBusy(RuntimeError):
    """Another qc.py run holds the run lock."""


# --- interpreter and requirements -------------------------------------------

def interpreter_root(layout: Layout) -> Path:
    return layout.runtimes / "python"


def find_base_python(layout: Layout, *, copy_legacy: bool = True) -> tuple[Path, str]:
    """The interpreter the venvs are built from, and its identity.

    In order: v2's own copy of the pinned standalone interpreter; the v1
    harness's pinned copy, copied into v2's root first; the current python3.
    """

    own = interpreter_root(layout)
    executable = own / "python/bin/python3"
    receipt = own / "receipt.json"
    if executable.is_file():
        identity = "unknown"
        if receipt.is_file():
            identity = store.read_json(receipt).get("id", "unknown")
        return executable, identity
    legacy = layout.root / LEGACY_INTERPRETER
    if copy_legacy and (legacy / "python/bin/python3").is_file():
        identity = "unknown"
        if (legacy / "receipt.json").is_file():
            identity = store.read_json(legacy / "receipt.json").get("id", "unknown")
        staging = own.with_name("python.staging")
        shutil.rmtree(staging, ignore_errors=True)
        shutil.copytree(legacy / "python", staging / "python", symlinks=True)
        store.write_json_atomic(staging / "receipt.json", {"id": identity, "copiedFrom": LEGACY_INTERPRETER})
        own.parent.mkdir(parents=True, exist_ok=True)
        os.replace(staging, own)
        return executable, identity
    return Path(sys.executable), f"system-python-{sys.version_info.major}.{sys.version_info.minor}.{sys.version_info.micro}"


def runtime_lock_text(layout: Layout, runtime: str) -> str:
    if runtime not in RUNTIMES:
        raise RuntimeSetupError(f"unknown runtime: {runtime}")
    try:
        return runtime_lock.read(layout.runtime_requirements, runtime)
    except (OSError, ValueError) as error:
        raise RuntimeSetupError(f"{runtime}: invalid runtime lock ({error})") from error


def environment_identity(layout: Layout, runtime: str) -> str:
    return runtime_lock.fingerprint(runtime_lock_text(layout, runtime))


def runtime_dir(layout: Layout, runtime: str) -> Path:
    return layout.runtimes / "locked" / f"{runtime}-{environment_identity(layout, runtime)[:16]}"


def runtime_python(layout: Layout, runtime: str) -> Path:
    return runtime_dir(layout, runtime) / "bin/python3"


Runner = Callable[..., subprocess.CompletedProcess]
PROBE = """
import importlib.metadata as md, json, platform, sys
target = dict(python=platform.python_version(), implementation=sys.implementation.name,
              machine=platform.machine(), platform=sys.platform)
if sys.argv[1] == "base":
    import ensurepip
    target["pip"] = ensurepip.version()
else:
    target["pip"] = md.version('pip')
packages = []
if sys.argv[1] == "installed":
    import soundfile
    target["libsndfile"] = soundfile.__libsndfile_version__
    packages = [(d.metadata["Name"], d.version) for d in md.distributions()]
print(json.dumps([target, packages]))
"""


def _inspect(python: Path, lock: str, run: Runner, *, stage: str) -> list[str]:
    installed = stage == "installed"
    probe = run([str(python), "-I", "-B", "-c", PROBE, stage],
                check=False, capture_output=True, text=True)
    if probe.returncode:
        return ["cannot inspect the QC interpreter or its audio library"]
    target, packages = json.loads(probe.stdout)
    issues = [f"{key} is {target.get(key)}, pinned {value}" for key, value in runtime_lock.TARGET.items()
              if (installed or key != "libsndfile") and target.get(key) != value]
    if installed:
        expected = {**runtime_lock.versions(lock), "pip": runtime_lock.TARGET["pip"]}
        actual = {runtime_lock.canonical(k): v for k, v in packages}
        if len(actual) != len(packages):
            issues.append("duplicate installed distribution")
        for name in sorted(expected.keys() | actual.keys()):
            if actual.get(name) != expected.get(name):
                issues.append(f"{name} is {actual.get(name, 'missing')}, pinned {expected.get(name, 'absent')}")
        if run([str(python), "-I", "-m", "pip", "--isolated", "check"], check=False,
               capture_output=True).returncode:
            issues.append("pip check failed")
    return issues


def _receipt_fields(runtime: str, lock: str) -> dict[str, Any]:
    return {"schema": RECEIPT_SCHEMA, "runtime": runtime, "target": runtime_lock.TARGET,
            "lockSHA256": runtime_lock.digest(lock), "environmentSHA256": runtime_lock.fingerprint(lock)}


def setup_runtime(layout: Layout, runtime: str, *, run: Runner = subprocess.run,
                  log: Callable[[str], None] = lambda message: print(message, file=sys.stderr)) -> dict[str, Any]:
    lock = runtime_lock_text(layout, runtime)
    venv = runtime_dir(layout, runtime)
    python = venv / "bin/python3"
    with run_lock(layout):
        if (venv / RECEIPT).exists():
            problems = verify_runtime(layout, runtime, run=run)
            if problems:
                raise RuntimeSetupError("; ".join(problems))
            return store.read_json(venv / RECEIPT)
        base, identity = find_base_python(layout)
        if not python.is_file():
            issues = _inspect(base, lock, run, stage="base")
            if issues:
                raise RuntimeSetupError("; ".join(issues))
            log(f"qc runtimes: creating the {runtime} venv from {identity}")
            run([str(base), "-I", "-m", "venv", str(venv)], check=True)
        issues = _inspect(python, lock, run, stage="bootstrap")
        if issues:
            raise RuntimeSetupError("; ".join(issues))
        install = [str(python), "-I", "-m", "pip", "--isolated", "install", "--disable-pip-version-check",
                   "--no-input", "--require-hashes", "--no-build-isolation", "--only-binary=:all:"]
        if "unidic-lite" in runtime_lock.versions(lock):
            backend = venv / "build-requirements.lock"
            backend.write_text("".join(row for row in lock.splitlines(keepends=True)
                                       if row.partition("==")[0] in runtime_lock.BUILD_TOOLS), encoding="utf-8")
            run([*install, "-r", str(backend)], check=True)
            install.append("--no-binary=unidic-lite")
        log(f"qc runtimes: installing the hashed {runtime} dependency graph")
        manifest = venv / "requirements.lock"
        manifest.write_text(lock, encoding="utf-8")
        run([*install, "-r", str(manifest)], check=True)
        issues = _inspect(python, lock, run, stage="installed")
        if issues:
            raise RuntimeSetupError("; ".join(issues))
        receipt = {**_receipt_fields(runtime, lock), "interpreter": identity, "createdAt": utc_now()}
        store.write_json_atomic(venv / RECEIPT, receipt)
        return receipt


def verify_runtime(layout: Layout, runtime: str, *, run: Runner = subprocess.run) -> list[str]:
    """Verify the recorded target, all packages, dependency consistency and libsndfile."""
    try:
        lock = runtime_lock_text(layout, runtime)
    except RuntimeSetupError as error:
        return [str(error)]
    python = runtime_python(layout, runtime)
    if not python.is_file():
        return [f"{runtime}: no venv (run qc.py runtimes setup --runtime {runtime})"]
    try:
        receipt = store.read_json(runtime_dir(layout, runtime) / RECEIPT)
    except (OSError, ValueError):
        return [f"{runtime}: no setup receipt (re-run setup)"]
    if not isinstance(receipt, dict) or any(receipt.get(k) != v for k, v in _receipt_fields(runtime, lock).items()):
        return [f"{runtime}: setup receipt does not match the lock"]
    return [f"{runtime}: {issue}" for issue in _inspect(python, lock, run, stage="installed")]


# --- the run lock -----------------------------------------------------------

_HELD: dict[str, list[Any]] = {}


@contextmanager
def run_lock(layout: Layout) -> Iterator[None]:
    """Hold `build/cache/qc/run.lock` (re-entrant within this process); refuse when busy."""

    key = str(layout.run_lock)
    if key in _HELD:
        _HELD[key][1] += 1
        try:
            yield
        finally:
            _HELD[key][1] -= 1
        return
    layout.cache.mkdir(parents=True, exist_ok=True)
    handle = open(layout.run_lock, "a+")
    try:
        fcntl.flock(handle.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)
    except BlockingIOError:
        handle.close()
        raise LockBusy("another qc.py run holds build/cache/qc/run.lock") from None
    _HELD[key] = [handle, 1]
    try:
        yield
    finally:
        del _HELD[key]
        fcntl.flock(handle.fileno(), fcntl.LOCK_UN)
        handle.close()


# --- peak RSS ---------------------------------------------------------------

def tree_rss_bytes(root_pid: int) -> int:
    """Resident memory of a process and all its descendants, from `ps`."""

    try:
        listing = subprocess.run(["ps", "-A", "-o", "pid=,ppid=,rss="], capture_output=True, text=True,
                                 check=False, timeout=5).stdout
    except (OSError, subprocess.TimeoutExpired):
        return 0
    children: dict[int, list[int]] = {}
    rss: dict[int, int] = {}
    for line in listing.splitlines():
        parts = line.split()
        if len(parts) != 3 or not all(part.isdigit() for part in parts):
            continue
        pid, ppid, kilobytes = (int(part) for part in parts)
        rss[pid] = kilobytes
        children.setdefault(ppid, []).append(pid)
    total, stack, seen = 0, [root_pid], set()
    while stack:
        pid = stack.pop()
        if pid in seen:
            continue
        seen.add(pid)
        total += rss.get(pid, 0)
        stack.extend(children.get(pid, []))
    return total * 1024


# --- the runner host ----------------------------------------------------------

def utc_now() -> str:
    return datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def runner_identity(layout: Layout, model: dict[str, Any]) -> str:
    """`runnerSHA256`: the digest of the runner sources, the environment, model version and every pin.

    The sources are the runner file, every `qc.*` module it imports (the phone
    and G2P runners reach `qc/phones.py` that way) and the shared runner helpers
    it imports (`runners/_kit.py`, `runners/speech_common.py`). Any change to them, to the registry `version` or to a pinned model, dependency
    or code file gives a new identity, so cached results of the old one are
    re-run. Code a runner never imports, such as the feature code that reads its
    results, belongs to the scoring identity (`qc.detectors.scoring_identity`).
    """

    try:
        environment = environment_identity(layout, model["runtime"])
    except RuntimeSetupError as error:
        raise RunnerError(str(error)) from error
    payload = store.canonical_json({
        "environmentSHA256": environment,
        "pins": pins_digest(model),
        "sources": {path.relative_to(layout.scripts).as_posix(): hashlib.sha256(path.read_bytes()).hexdigest()
                    for path in runner_sources(layout, model)},
        "version": model["version"],
    })
    return store.sha256_text(payload)


def runner_sources(layout: Layout, model: dict[str, Any]) -> list[Path]:
    """The runner file and the shared code it can run, sorted: every `qc.*` module it imports,
    transitively (also inside functions, such as `runners/speech_common.py`), the `runners/_*.py`
    helpers included. A package name (`qc`, `qc.runners`) adds no file: its `__init__.py` is
    documentation only. So a `qc/phones.py` edit re-runs only the runners that import it (the
    phone recognizers and the G2P), never the ASR, pitch or speaker caches."""

    source = runner_source(layout, model)
    if not source.is_file():
        raise RunnerError(f"{model['id']}: runner source is missing ({model['runner']})")
    found: set[Path] = set()
    pending = [source]
    while pending:
        path = pending.pop()
        if path in found:
            continue
        found.add(path)
        try:
            tree = ast.parse(path.read_text(encoding="utf-8"))
        except (OSError, SyntaxError, ValueError):
            continue
        for node in ast.walk(tree):
            names: list[str] = []
            if isinstance(node, ast.Import):
                names = [alias.name for alias in node.names]
            elif isinstance(node, ast.ImportFrom) and node.module and node.level == 0:
                names = [node.module] + [f"{node.module}.{alias.name}" for alias in node.names]
            for name in names:
                if name.split(".")[0] == "qc":
                    # A package (`qc`, `qc.runners`) is not a module: `from qc import phones` must not
                    # pull in `scripts/qc.py`, the command line that shares the package's name, and
                    # with it every lane module (a feature edit would then re-score the phone models).
                    if layout.scripts.joinpath(*name.split(".")).is_dir():
                        continue
                    candidate = layout.scripts.joinpath(*name.split(".")).with_suffix(".py")
                    if candidate.is_file():
                        pending.append(candidate)
    return sorted(found)


@dataclass
class RunnerReport:
    model: str
    runner_sha: str
    results: dict[str, dict[str, Any]] = field(default_factory=dict)
    ran: int = 0
    cached: int = 0
    skipped: int = 0
    peak_rss_bytes: int = 0
    seconds: float = 0.0
    exit_code: int | None = None
    timed_out: bool = False

    @property
    def failed(self) -> list[str]:
        return sorted(token for token, result in self.results.items() if "error" in result)


def default_timeout(model: dict[str, Any], pending: int) -> float:
    if "timeoutSeconds" in model:
        return float(model["timeoutSeconds"])
    return 120.0 + 60.0 * pending


def _supported(model: dict[str, Any], take: dict[str, Any]) -> bool:
    languages = model.get("languages", "any")
    return languages == "any" or take.get("language") in languages


def _job_take(take: dict[str, Any], variant: str | None) -> dict[str, Any]:
    return {
        "token": take["token"], "audio": str(Path(take["audio"]).resolve()), "audioSHA256": take["audioSHA256"],
        "language": take.get("language"), "text": take.get("text"),
        "reference": str(Path(take["reference"]).resolve()) if take.get("reference") else None,
        "referenceSHA256": take.get("referenceSHA256"), "variantKey": variant,
    }


def _complete_digests(take: dict[str, Any]) -> dict[str, Any]:
    take = dict(take)
    if not take.get("audioSHA256"):
        take["audioSHA256"] = store.audio_sha256(take["audio"])
    if take.get("reference") and not take.get("referenceSHA256"):
        take["referenceSHA256"] = store.audio_sha256(take["reference"])
    return take


class _JobResults(Layout):
    """Use the normal result reader against a private, single-model directory."""
    def results_dir(self, model_id: str) -> Path:
        return self.root


def _valid_posteriors(path: Path) -> bool:
    try:
        with zipfile.ZipFile(path) as archive:
            return (sorted(archive.namelist()) == ["frameSeconds.npy", "logprobs.npy", "vocab.npy"]
                    and all(member.file_size > 0 for member in archive.infolist())
                    and archive.testzip() is None)
    except (OSError, EOFError, RuntimeError, ValueError, zlib.error, zipfile.BadZipFile):
        return False


def _valid_pronunciation(stage: Path, item: dict, values: dict) -> bool:
    from qc.runners import espeak_g2p as g2p
    text, language = item["text"], item["language"]
    if not text or not language:
        return False
    expected = g2p.g2p_key(text, language) + ".json"
    if values.get("g2p") != expected:
        return False
    try:
        entry = store.read_json(stage / expected)
    except (OSError, ValueError):
        return False
    return (isinstance(entry, dict) and entry.get("schema") == g2p.G2P_SCHEMA
            and entry.get("model") == g2p.G2P_MODEL_ID and entry.get("g2pVersion") == g2p.G2P_VERSION
            and entry.get("text") == text and entry.get("language") == language
            and all(k in entry and entry[k] == values.get(k) for k in ("ipa", "phones", "words")))


def _publish_job(stage: Path, output: Path, job: dict, exit_code: int) -> bool:
    """Check the entire subprocess result set before exposing a cache entry.

    An ordinary exit 1 may contain valid files alongside explicit per-take
    errors or a missing take. A crash, timeout or inconsistent exit must
    leave only private evidence. Publish dependent files before their JSON.
    """
    if exit_code not in (0, 1):
        return False
    files = list(stage.iterdir())
    if any(p.is_symlink() or not p.is_file() or not p.stat().st_size for p in files):
        return False
    source = _JobResults(stage)
    records: set[str] = set()
    dependencies: set[str] = set()
    partial = False
    for item in job["takes"]:
        key, variant = item["audioSHA256"], item["variantKey"]
        stem = store.result_stem(key, variant)
        name = stem + ".json"
        if Path(name).name != name:
            return False
        record = store.read_result(source, job["model"], key, variant, job["runnerSHA256"])
        if not record:
            if (stage / name).exists():
                return False
            partial = True
            continue
        records.add(name)
        if "error" in record:
            if "outputs" in record or not isinstance(record["error"], str) or not record["error"]:
                return False
            partial = True
            continue
        values = record.get("outputs")
        if not isinstance(values, dict):
            return False
        if "posteriors" in values or job["model"].startswith("phones."):
            if values.get("posteriors") != stem + ".npz" or not _valid_posteriors(stage / (stem + ".npz")):
                return False
            dependencies.add(stem + ".npz")
        if "g2p" in values or job["model"] == "g2p.espeak-ng":
            if not _valid_pronunciation(stage, item, values):
                return False
            dependencies.add(values["g2p"])
    if partial != (exit_code == 1) or {p.name for p in files} != records | dependencies:
        return False
    for filename in (*sorted(dependencies), *sorted(records)):
        (stage / filename).replace(output / filename)
    return True


def run_runner(
    model: dict[str, Any],
    takes: list[dict[str, Any]],
    options: dict[str, Any] | None = None,
    *,
    layout: Layout = Layout(),
    timeout: float | None = None,
    echo: Callable[[str], None] | None = None,
) -> RunnerReport:
    """Score `takes` with one model, reusing cached results; one model at a time."""

    echo = echo or (lambda line: print(line, file=sys.stderr, flush=True))
    runner_sha = runner_identity(layout, model)
    report = RunnerReport(model=model["id"], runner_sha=runner_sha)
    retry_errors = bool((options or {}).get("retryErrors"))
    pending: list[tuple[dict[str, Any], str | None]] = []
    for take in takes:
        if not _supported(model, take):
            report.skipped += 1
            continue
        take = _complete_digests(take)
        variant = store.take_variant(model, take)
        cached = store.read_result(layout, model["id"], take["audioSHA256"], variant, runner_sha)
        if cached is not None and not (retry_errors and "error" in cached):
            report.results[take["token"]] = cached
            report.cached += 1
        else:
            pending.append((take, variant))
    if not pending:
        return report

    problems = verify_runtime(layout, model["runtime"])
    if problems:
        raise RunnerError("; ".join(problems))
    python = runtime_python(layout, model["runtime"])
    model_dir = layout.model_dir(model["id"])
    for item in model_files(layout, model):
        if not item.destination.is_file() or item.destination.stat().st_size != item.pin["bytes"]:
            raise RunnerError(f"{model['id']}: model file {item.label} is missing "
                              f"(run qc.py models fetch --model {model['id']})")
    if not code_extracted(layout, model):
        raise RunnerError(f"{model['id']}: its code is not extracted (run qc.py models fetch --model {model['id']})")

    job_options = dict(model.get("options", {}))
    job_options.update({key: value for key, value in (options or {}).items() if key != "retryErrors"})
    output_dir = layout.results_dir(model["id"])
    output_dir.mkdir(parents=True, exist_ok=True)
    limit = timeout if timeout is not None else default_timeout(model, len(pending))

    with run_lock(layout):
        layout.jobs.mkdir(parents=True, exist_ok=True)
        stamp = datetime.now(timezone.utc).strftime("%Y%m%d-%H%M%S")
        stage = Path(tempfile.mkdtemp(prefix=f"{model['id']}-{stamp}-{os.getpid()}-", dir=layout.jobs))
        job_path = stage.with_name(stage.name + ".json")
        log_path = job_path.with_suffix(".log")
        job = {
            "model": model["id"], "modelDir": str(model_dir.resolve()), "outputDir": str(stage.resolve()),
            "runnerSHA256": runner_sha, "options": job_options,
            "takes": [_job_take(take, variant) for take, variant in pending],
        }
        store.write_json_atomic(job_path, job)
        environment = dict(os.environ)
        environment.update({"PYTHONPATH": str(layout.scripts.resolve()), "PYTHONUNBUFFERED": "1",
                            "HF_HUB_OFFLINE": "1", "TRANSFORMERS_OFFLINE": "1", "PYTHONDONTWRITEBYTECODE": "1"})
        environment.pop("VIRTUAL_ENV", None)
        started = time.monotonic()
        echo(f"qc run: {model['id']}: {len(pending)} takes to score, {report.cached} cached")
        with log_path.open("w", encoding="utf-8") as log_file:
            process = subprocess.Popen(
                [str(python), "-m", model["runner"], "--job", str(job_path.resolve())],
                cwd=layout.root, env=environment, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                text=True, errors="replace", start_new_session=True,
            )
            pump = threading.Thread(target=_pump, args=(process.stdout, log_file, model["id"], echo), daemon=True)
            pump.start()
            while True:
                report.peak_rss_bytes = max(report.peak_rss_bytes, tree_rss_bytes(process.pid))
                try:
                    process.wait(timeout=SAMPLE_SECONDS)
                    break
                except subprocess.TimeoutExpired:
                    pass
                if time.monotonic() - started > limit:
                    report.timed_out = True
                    _terminate(process)
                    break
            pump.join(timeout=5)
        report.exit_code = process.returncode
        report.seconds = round(time.monotonic() - started, 3)
        published = not report.timed_out and _publish_job(stage, output_dir, job, process.returncode)
        if published:
            stage.rmdir()
        elif not report.timed_out and process.returncode in (0, 1):
            echo(f"qc run: {model['id']}: incomplete or inconsistent job, withheld results")

    for take, variant in pending:
        result = store.read_result(layout, model["id"], take["audioSHA256"], variant, runner_sha) if published else None
        if result is None:
            result = {"error": "timeout" if report.timed_out else "no-result"}
        else:
            report.ran += 1
        report.results[take["token"]] = result
    store.append_jsonl(output_dir / "runs.jsonl", {
        "environmentSHA256": environment_identity(layout, model["runtime"]),
        "model": model["id"], "runnerSHA256": runner_sha, "takes": len(pending), "scored": report.ran,
        "peakRSSBytes": report.peak_rss_bytes, "memoryGB": model.get("memoryGB"), "seconds": report.seconds,
        "exitCode": report.exit_code, "timedOut": report.timed_out, "at": utc_now(),
    })
    if report.exit_code == 0 and published:
        job_path.unlink(missing_ok=True)
        log_path.unlink(missing_ok=True)
    else:
        echo(f"qc run: {model['id']}: runner exited {report.exit_code}{' (timeout)' if report.timed_out else ''}; "
             f"its job and log are kept under build/private/qc/jobs")
    return report


def _pump(stream, log_file, model_id: str, echo: Callable[[str], None]) -> None:
    for line in stream:
        log_file.write(line)
        log_file.flush()
        echo(f"[{model_id}] {line.rstrip()}")


def _terminate(process: subprocess.Popen) -> None:
    for sig, grace in ((signal.SIGTERM, 5.0), (signal.SIGKILL, 5.0)):
        try:
            os.killpg(process.pid, sig)
        except ProcessLookupError:
            return
        try:
            process.wait(timeout=grace)
            return
        except subprocess.TimeoutExpired:
            continue
