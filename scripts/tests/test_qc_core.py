"""QC v2 core: the model registry, fetch and verify, the runner host, the cache and takes I/O."""

from __future__ import annotations

import fcntl
import hashlib
import http.server
import importlib.util
import io
import json
import os
import shutil
import socketserver
import subprocess
import sys
import tarfile
import tempfile
import threading
import unittest
from pathlib import Path
from typing import Any
from unittest import mock

ROOT = Path(__file__).resolve().parents[2]
SCRIPTS = ROOT / "scripts"
if str(SCRIPTS) not in sys.path:
    sys.path.insert(0, str(SCRIPTS))

from qc import models, prune, runtime, store  # noqa: E402
from qc.store import Layout  # noqa: E402

PAYLOAD = b"vocello qc fixture weights\n" * 64
PAYLOAD_SHA = hashlib.sha256(PAYLOAD).hexdigest()
REVISION = "0123456789abcdef0123456789abcdef01234567"


def model_entry(**overrides):
    entry = {
        "id": "asr.fixture", "kind": "asr", "runner": "qc.runners.fake", "runtime": "onnx",
        "source": {"host": "huggingface", "repo": "example/fixture", "revision": REVISION,
                   "files": {"weights/model.bin": {"sha256": PAYLOAD_SHA, "bytes": len(PAYLOAD)}}},
        "license": "Apache-2.0", "notice": "", "memoryGB": 1.0, "languages": "any", "version": 1,
    }
    entry.update(overrides)
    return entry


def registry(*entries):
    return {"schemaVersion": 1, "models": list(entries)}


def make_tar(members):
    """A gzip tarball: name -> bytes (a file), None (a directory) or ("symlink", target)."""

    buffer = io.BytesIO()
    with tarfile.open(fileobj=buffer, mode="w:gz") as bundle:
        for name, value in members.items():
            info = tarfile.TarInfo(name.rstrip("/"))
            if value is None:
                info.type = tarfile.DIRTYPE
                info.mode = 0o755
                bundle.addfile(info)
            elif isinstance(value, tuple):
                info.type = tarfile.SYMTYPE
                info.linkname = value[1]
                bundle.addfile(info)
            else:
                info.size = len(value)
                info.mode = 0o755 if value.startswith(b"#!") else 0o644
                bundle.addfile(info, io.BytesIO(value))
    return buffer.getvalue()


class RegistryTests(unittest.TestCase):
    def test_valid_registry_loads(self):
        raw = model_entry(id="g2p.fixture", kind="g2p", source={
            "host": "github-raw", "repo": "example/fixture", "revision": REVISION,
            "files": {"data/table.csv": {"sha256": PAYLOAD_SHA, "bytes": 10}}})
        loaded = models.validate_registry(registry(model_entry(), raw,
                                                   model_entry(id="pitch.fixture", languages=["french", "english"])))
        self.assertEqual([entry["id"] for entry in loaded], ["asr.fixture", "g2p.fixture", "pitch.fixture"])

    def test_registry_violations_are_refused(self):
        cases = {
            "duplicate": registry(model_entry(), model_entry()),
            "kind": registry(model_entry(kind="vibes")),
            "runtime": registry(model_entry(runtime="tensorflow")),
            "revision": registry(model_entry(source=dict(model_entry()["source"], revision="main"))),
            "sha": registry(model_entry(source=dict(model_entry()["source"],
                                                    files={"a.bin": {"sha256": "abc", "bytes": 1}}))),
            "bytes": registry(model_entry(source=dict(model_entry()["source"],
                                                      files={"a.bin": {"sha256": PAYLOAD_SHA, "bytes": -1}}))),
            "path": registry(model_entry(source=dict(model_entry()["source"],
                                                     files={"../escape.bin": {"sha256": PAYLOAD_SHA, "bytes": 1}}))),
            "license": registry(model_entry(license=" ")),
            "runner": registry(model_entry(runner="os.system")),
            "no-runner": registry(model_entry(runner=None)),
            "language": registry(model_entry(languages=["klingon"])),
            "host": registry(model_entry(source={"host": "github-release", "files": {
                "x.zip": {"url": "https://github.com/example/x/releases/download/b1/x.zip",
                          "sha256": PAYLOAD_SHA, "bytes": 1}}})),
            "schema": {"schemaVersion": 2, "models": []},
        }
        for name, document in cases.items():
            with self.subTest(name), self.assertRaises(models.RegistryError):
                models.validate_registry(document)

    def test_missing_registry_is_empty(self):
        with tempfile.TemporaryDirectory() as directory:
            self.assertEqual(models.load_registry(Layout(Path(directory))), [])

    def test_urls_are_pinned_to_the_revision(self):
        entry = model_entry(source=dict(model_entry()["source"], files={
            "weights/model file.bin": {"sha256": PAYLOAD_SHA, "bytes": 1}}))
        entry["code"] = {"host": "github-raw", "repo": "example/code", "revision": REVISION,
                         "files": {"src/net.py": {"sha256": PAYLOAD_SHA, "bytes": 1}}}
        main, code = list(models.model_files(Layout(), entry))
        self.assertEqual(models.file_url(main),
                         f"https://huggingface.co/example/fixture/resolve/{REVISION}/weights/model%20file.bin")
        self.assertEqual(models.file_url(code),
                         f"https://raw.githubusercontent.com/example/code/{REVISION}/src/net.py")
        self.assertEqual(code.destination, Layout().model_dir("asr.fixture") / "code/src/net.py")

    def test_dependencies_and_code_archives_validate(self):
        entry = model_entry(dependencies=[{"name": "ssl-base", "source": dict(model_entry()["source"])}],
                            code={"host": "github-archive", "sha256": PAYLOAD_SHA, "bytes": 10,
                                  "url": f"https://codeload.github.com/example/code/tar.gz/{REVISION}"})
        models.validate_registry(registry(entry))
        for bad in ({"host": "github-archive", "sha256": PAYLOAD_SHA, "bytes": 10, "url": "https://example.com/x.tgz"},
                    {"host": "huggingface", "repo": "a/b", "revision": REVISION,
                     "files": {"x": {"sha256": PAYLOAD_SHA, "bytes": 1}}}):
            with self.subTest(bad), self.assertRaises(models.RegistryError):
                models.validate_registry(registry(dict(entry, code=bad)))
        duplicate = [{"name": "a", "source": entry["source"]}, {"name": "a", "source": entry["source"]}]
        with self.assertRaises(models.RegistryError):
            models.validate_registry(registry(dict(entry, dependencies=duplicate)))


class FixtureServer:
    """A local HTTP server: path -> (status, headers, body)."""

    def __init__(self):
        self.routes = {}
        routes = self.routes

        class Handler(http.server.BaseHTTPRequestHandler):
            def log_message(self, *args):
                return

            def do_GET(self):
                status, headers, body = routes.get(self.path, (404, {}, b""))
                self.send_response(status)
                for key, value in headers.items():
                    self.send_header(key, value)
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)

        class Server(http.server.ThreadingHTTPServer):
            def server_bind(self):  # skip the host-name lookup (seconds on a Mac)
                socketserver.TCPServer.server_bind(self)
                host, port = self.server_address[:2]
                self.server_name = str(host)
                self.server_port = int(port)

        self.server = Server(("127.0.0.1", 0), Handler)
        self.port = self.server.server_address[1]
        self.thread = threading.Thread(target=self.server.serve_forever, daemon=True)
        self.thread.start()

    def close(self):
        self.server.shutdown()
        self.server.server_close()


class FetchTests(unittest.TestCase):
    def setUp(self):
        self.directory = tempfile.TemporaryDirectory()
        self.layout = Layout(Path(self.directory.name))
        self.server = FixtureServer()
        self.base = f"http://127.0.0.1:{self.server.port}"
        self.environment = mock.patch.dict(os.environ, {"no_proxy": "*", "NO_PROXY": "*"})
        self.environment.start()
        self.logs = []

    def tearDown(self):
        self.environment.stop()
        self.server.close()
        self.directory.cleanup()

    def fetcher(self, **overrides: Any):
        local = ("127.0.0.1",)
        options: dict[str, Any] = dict(layout=self.layout, hf_base=self.base, raw_base=f"{self.base}/raw", allow_http=True,
                                       allowlist={host: local for host in models.HOST_ALLOWLIST}, token=None, log=self.logs.append)
        options.update(overrides)
        return models.Fetcher(**options)

    def route(self, path, body=PAYLOAD, status=200, headers=None):
        self.server.routes[f"/example/fixture/resolve/{REVISION}/{path}"] = (status, headers or {}, body)

    def destination(self):
        return self.layout.model_dir("asr.fixture") / "weights/model.bin"

    def test_downloads_verifies_and_then_skips(self):
        self.route("weights/model.bin")
        summary = self.fetcher().fetch([model_entry()])
        self.assertEqual(summary["downloaded"], 1)
        self.assertEqual(self.destination().read_bytes(), PAYLOAD)
        self.assertTrue(any(str(len(PAYLOAD)) in line for line in self.logs))
        self.assertEqual(self.fetcher().fetch([model_entry()])["downloaded"], 0)
        rows = models.verify_models(self.layout, [model_entry()])
        self.assertEqual([row["status"] for row in rows], ["ok"])

    def test_digest_mismatch_is_refused_and_leaves_nothing(self):
        self.route("weights/model.bin", body=b"x" * len(PAYLOAD))
        with self.assertRaisesRegex(models.FetchError, "SHA-256 mismatch"):
            self.fetcher().fetch([model_entry()])
        self.assertFalse(self.destination().exists())
        self.assertFalse(self.destination().with_name("model.bin.part").exists())

    def test_size_overrun_is_refused(self):
        self.route("weights/model.bin", body=PAYLOAD + b"extra")
        with self.assertRaises(models.FetchError):
            self.fetcher().fetch([model_entry()])
        self.assertFalse(self.destination().exists())

    def test_redirect_to_a_disallowed_host_is_refused(self):
        self.route("weights/model.bin", status=302,
                   headers={"Location": f"http://localhost:{self.server.port}/elsewhere/model.bin"})
        self.server.routes["/elsewhere/model.bin"] = (200, {}, PAYLOAD)
        with self.assertRaisesRegex(models.FetchError, "not allowed"):
            self.fetcher().fetch([model_entry()])
        self.assertFalse(self.destination().exists())

    def test_redirect_within_allowed_hosts_is_followed(self):
        self.route("weights/model.bin", status=302, headers={"Location": "/cdn/model.bin"})
        self.server.routes["/cdn/model.bin"] = (200, {}, PAYLOAD)
        self.fetcher().fetch([model_entry()])
        self.assertEqual(self.destination().read_bytes(), PAYLOAD)

    def test_plain_http_is_refused_by_default(self):
        self.route("weights/model.bin")
        with self.assertRaisesRegex(models.FetchError, "not https"):
            self.fetcher(allow_http=False).fetch([model_entry()])

    def test_production_host_rules(self):
        hosts = models.HOST_ALLOWLIST
        self.assertTrue(models.host_allowed("cas-bridge.xethub.hf.co", hosts["huggingface"]))
        self.assertTrue(models.host_allowed("huggingface.co", hosts["huggingface"]))
        self.assertFalse(models.host_allowed("huggingface.co.evil.example", hosts["huggingface"]))
        self.assertFalse(models.host_allowed("evilhf.co", hosts["huggingface"]))
        self.assertTrue(models.host_allowed("raw.githubusercontent.com", hosts["github-raw"]))
        self.assertTrue(models.host_allowed("codeload.github.com", hosts["github-archive"]))
        self.assertFalse(models.host_allowed("huggingface.co", hosts["github-raw"]))

    def test_dependencies_and_raw_code_land_in_their_directories(self):
        dependency_payload = b"encoder weights"
        code_payload = b"print('net')\n"
        entry = model_entry(
            dependencies=[{"name": "ssl-base", "source": {
                "host": "huggingface", "repo": "example/ssl", "revision": REVISION,
                "files": {"model.bin": {"sha256": hashlib.sha256(dependency_payload).hexdigest(),
                                        "bytes": len(dependency_payload)}}}}],
            code={"host": "github-raw", "repo": "example/code", "revision": REVISION,
                  "files": {"src/net.py": {"sha256": hashlib.sha256(code_payload).hexdigest(),
                                           "bytes": len(code_payload)}}})
        self.route("weights/model.bin")
        self.server.routes[f"/example/ssl/resolve/{REVISION}/model.bin"] = (200, {}, dependency_payload)
        self.server.routes[f"/raw/example/code/{REVISION}/src/net.py"] = (200, {}, code_payload)
        self.assertEqual(self.fetcher().fetch([entry])["downloaded"], 3)
        root = self.layout.model_dir("asr.fixture")
        self.assertEqual((root / "deps/ssl-base/model.bin").read_bytes(), dependency_payload)
        self.assertEqual((root / "code/src/net.py").read_bytes(), code_payload)
        self.assertEqual({row["status"] for row in models.verify_models(self.layout, [entry])}, {"ok"})

    def test_code_archives_are_extracted_safely(self):
        archive = make_tar({"repo-abc/": None, "repo-abc/pkg/net.py": b"x = 1\n", "repo-abc/run.sh": b"#!/bin/sh\n"})
        entry = model_entry(code={"host": "github-archive", "sha256": hashlib.sha256(archive).hexdigest(),
                                  "bytes": len(archive), "url": f"{self.base}/codeload/archive.tar.gz"})
        self.route("weights/model.bin")
        self.server.routes["/codeload/archive.tar.gz"] = (200, {}, archive)
        self.fetcher().fetch([entry])
        code = self.layout.model_dir("asr.fixture") / "code"
        self.assertEqual((code / "pkg/net.py").read_text(), "x = 1\n")
        self.assertTrue(models.code_extracted(self.layout, entry))
        self.assertEqual({row["status"] for row in models.verify_models(self.layout, [entry])}, {"ok"})

        for name, members in {"parent": {"repo/../escape.py": b"x"}, "absolute": {"/etc/passwd": b"x"},
                              "link": {"repo/": None, "repo/link": ("symlink", "../../outside")}}.items():
            with self.subTest(name):
                bad = Path(self.directory.name) / f"{name}.tar.gz"
                bad.write_bytes(make_tar(members))
                with self.assertRaises(models.FetchError):
                    models.safe_extract_tar(bad, Path(self.directory.name) / f"out-{name}", strip_components=1)

    def test_seed_directory_links_matching_files_instead_of_downloading(self):
        seed = Path(self.directory.name) / "old-cache/snapshot"
        seed.mkdir(parents=True)
        (seed / "renamed.bin").write_bytes(PAYLOAD)
        (seed / "same-size.bin").write_bytes(b"z" * len(PAYLOAD))
        summary = self.fetcher(seed_dirs=(seed.parent,)).fetch([model_entry()])  # the server has no route
        self.assertEqual((summary["seeded"], summary["downloaded"]), (1, 0))
        self.assertEqual(self.destination().read_bytes(), PAYLOAD)
        self.assertEqual(self.destination().stat().st_ino, (seed / "renamed.bin").stat().st_ino)

    def test_refuses_when_disk_is_short(self):
        self.route("weights/model.bin")
        usage = shutil._ntuple_diskusage(10**12, 10**12 - 1024, 1024)
        with mock.patch.object(models.shutil, "disk_usage", return_value=usage):
            with self.assertRaisesRegex(models.FetchError, "2 GB margin"):
                self.fetcher().fetch([model_entry()])

    def test_verify_reports_missing_and_mismatched_files(self):
        self.assertEqual(models.verify_models(self.layout, [model_entry()])[0]["status"], "missing")
        self.destination().parent.mkdir(parents=True)
        self.destination().write_bytes(b"y" * len(PAYLOAD))
        self.assertEqual(models.verify_models(self.layout, [model_entry()])[0]["status"], "digest-mismatch")


FAKE_RUNNER = '''
import argparse, json, os, sys, time
from qc import store

parser = argparse.ArgumentParser()
parser.add_argument("--job", required=True)
job = json.load(open(parser.parse_args().job))
options = job["options"]
if options.get("sleep"):
    time.sleep(options["sleep"])
ballast = bytearray(8 * 1024 * 1024)
for take in job["takes"]:
    if take["token"] == options.get("skipToken"):
        continue
    print(f"take {take['token']}", flush=True)
    store.write_result(job["outputDir"], model=job["model"], runner_sha=job["runnerSHA256"],
                       audio_sha=take["audioSHA256"], variant=take["variantKey"], duration_seconds=1.0,
                       outputs={"text": open(take["audio"], "rb").read().decode(), "language": take["language"],
                                "cwd": os.getcwd(), "modelDir": job["modelDir"]})
time.sleep(options.get("linger", 0.7))
sys.exit(options.get("exitCode", 0))
'''


class RunnerHostTests(unittest.TestCase):
    def setUp(self):
        self.directory = tempfile.TemporaryDirectory()
        self.root = Path(self.directory.name)
        self.layout = Layout(self.root)
        shutil.copytree(ROOT / "config/qc/runtimes", self.layout.runtime_requirements)
        package = self.root / "scripts/qc"
        (package / "runners").mkdir(parents=True)
        (package / "__init__.py").write_text("")
        (package / "runners/__init__.py").write_text("")
        shutil.copyfile(SCRIPTS / "qc/store.py", package / "store.py")
        (package / "runners/fake.py").write_text(FAKE_RUNNER)
        weights = self.layout.model_dir("asr.fixture") / "weights/model.bin"
        weights.parent.mkdir(parents=True)
        weights.write_bytes(PAYLOAD)
        self.takes = []
        for index, language in enumerate(("french", "english", "german")):
            audio = self.root / f"audio/take{index}.wav"
            audio.parent.mkdir(exist_ok=True)
            audio.write_text(f"take {index}")
            self.takes.append({"token": f"{index:016x}", "audio": str(audio), "language": language,
                               "text": f"script {index}", "reference": None})
        self.lines = []

    def tearDown(self):
        self.directory.cleanup()

    def run_model(self, model=None, takes=None, options=None, **kwargs):
        with mock.patch.object(runtime, "runtime_python", return_value=Path(sys.executable)), \
                mock.patch.object(runtime, "verify_runtime", return_value=[]):
            return runtime.run_runner(model or model_entry(), takes or self.takes, options, layout=self.layout,
                                      echo=self.lines.append, **kwargs)

    def runs_logged(self, model_id="asr.fixture"):
        return store.read_jsonl(self.layout.results_dir(model_id) / "runs.jsonl")

    def test_runs_pending_takes_then_serves_them_from_the_cache(self):
        report = self.run_model()
        self.assertEqual((report.ran, report.cached, report.exit_code, report.timed_out), (3, 0, 0, False))
        self.assertEqual(report.failed, [])
        first = report.results[self.takes[0]["token"]]["outputs"]
        self.assertEqual(first["text"], "take 0")
        self.assertEqual(Path(first["cwd"]).resolve(), self.root.resolve())
        self.assertEqual(Path(first["modelDir"]), self.layout.model_dir("asr.fixture").resolve())
        self.assertGreater(report.peak_rss_bytes, 8 * 1024 * 1024)
        self.assertTrue(any("take" in line for line in self.lines))
        self.assertEqual(list(self.layout.jobs.glob("*")), [])  # a successful job leaves no private residue
        logged = self.runs_logged()
        self.assertEqual(len(logged), 1)
        self.assertEqual(logged[0]["peakRSSBytes"], report.peak_rss_bytes)
        self.assertEqual(logged[0]["environmentSHA256"], runtime.environment_identity(self.layout, "onnx"))

        again = self.run_model()
        self.assertEqual((again.ran, again.cached), (0, 3))
        self.assertEqual(len(self.runs_logged()), 1)  # no subprocess for a fully cached run

    def test_runner_identity_change_reruns(self):
        self.run_model()
        bumped = self.run_model(model_entry(version=2))
        self.assertEqual((bumped.ran, bumped.cached), (3, 0))
        source = self.root / "scripts/qc/runners/fake.py"
        source.write_text(source.read_text() + "\n# changed\n")
        self.assertEqual(self.run_model(model_entry(version=2)).ran, 3)
        identity = runtime.runner_identity(self.layout, model_entry())
        with_dependency = model_entry(dependencies=[{"name": "ssl", "source": model_entry()["source"]}])
        self.assertNotEqual(runtime.runner_identity(self.layout, with_dependency), identity)
        # A helper the runner does not import leaves it alone; a helper it imports changes it, and so
        # does that helper's next edit.
        (self.root / "scripts/qc/runners/_kit.py").write_text("PROMPT = 'v1'\n")
        self.assertEqual(runtime.runner_identity(self.layout, model_entry()), identity)
        source.write_text(source.read_text() + "\nfrom qc.runners import _kit  # noqa: F401\n")
        with_helper = runtime.runner_identity(self.layout, model_entry())
        self.assertNotEqual(with_helper, identity)
        (self.root / "scripts/qc/runners/_kit.py").write_text("PROMPT = 'v2'\n")
        self.assertNotEqual(runtime.runner_identity(self.layout, model_entry()), with_helper)
        with_helper = runtime.runner_identity(self.layout, model_entry())
        # Code the runner does not import does not: qc/phones.py and qc/pitch.py belong to the scoring
        # identity, and to the runners that import them.
        (self.root / "scripts/qc/pitch.py").write_text("# pitch helpers\n")
        (self.root / "scripts/qc/phones.py").write_text("# phone helpers\n")
        self.assertEqual(runtime.runner_identity(self.layout, model_entry()), with_helper)
        # Imported shared modules count, whatever their name (the fake runner imports qc.store).
        store_copy = self.root / "scripts/qc/store.py"
        store_copy.write_text(store_copy.read_text() + "\n# changed\n")
        self.assertNotEqual(runtime.runner_identity(self.layout, model_entry()), with_helper)
        sources = {path.name for path in runtime.runner_sources(self.layout, model_entry())}
        self.assertEqual(sources, {"_kit.py", "fake.py", "store.py"})

    def test_each_registered_runner_covers_the_qc_code_it_imports(self):
        # A qc/phones.py edit re-runs the phone recognizers and the G2P only; the pitch trackers never
        # read qc/pitch.py (the feature code does, under the scoring identity).
        layout = Layout(ROOT)
        registry = {model["id"]: model for model in models.load_registry(layout)}

        def shared(model_id):
            sources = {path.relative_to(layout.scripts).as_posix()
                       for path in runtime.runner_sources(layout, registry[model_id])}
            return sources & {"qc/phones.py", "qc/pitch.py"}

        for model_id in ("phones.zipa-large-crctc-500k", "phones.wav2vec2-xlsr-53-espeak-cv-ft", "g2p.espeak-ng"):
            self.assertEqual(shared(model_id), {"qc/phones.py"}, model_id)
        for model_id in ("asr.qwen3-asr-1.7b", "asr.whisper-large-v3", "pitch.fcpe", "pitch.swiftf0",
                         "speaker.redimnet2-plus"):
            self.assertEqual(shared(model_id), set(), model_id)
        self.assertEqual(set(registry), {
            "asr.qwen3-asr-1.7b", "asr.whisper-large-v3", "phones.zipa-large-crctc-500k",
            "phones.wav2vec2-xlsr-53-espeak-cv-ft", "g2p.espeak-ng", "pitch.fcpe", "pitch.swiftf0",
            "speaker.redimnet2-plus"})

    def test_the_package_name_is_not_the_command_line(self):
        # `from qc import store` names the package `qc`, which must not resolve to scripts/qc.py: the
        # command line imports every lane module, so editing features or detectors would re-score
        # every take of a runner that imports the package.
        (self.root / "scripts/qc.py").write_text("from qc import lanes\n")
        (self.root / "scripts/qc/lanes.py").write_text("# lanes\n")
        identity = runtime.runner_identity(self.layout, model_entry())
        sources = {path.relative_to(self.layout.scripts).as_posix()
                   for path in runtime.runner_sources(self.layout, model_entry())}
        self.assertEqual(sources, {"qc/runners/fake.py", "qc/store.py"})
        (self.root / "scripts/qc/lanes.py").write_text("# lanes, changed\n")
        (self.root / "scripts/qc.py").write_text("from qc import lanes  # changed\n")
        self.assertEqual(runtime.runner_identity(self.layout, model_entry()), identity)

    def test_variant_models_key_results_by_text_language_and_reference(self):
        g2p = model_entry(id="g2p.fixture", kind="g2p")
        weights = self.layout.model_dir("g2p.fixture") / "weights/model.bin"
        weights.parent.mkdir(parents=True)
        weights.write_bytes(PAYLOAD)
        report = self.run_model(g2p)
        self.assertEqual(report.ran, 3)
        take = self.takes[0]
        digest = store.audio_sha256(take["audio"])
        key = store.variant_key(take["text"], take["language"], None)
        self.assertTrue(store.result_path(self.layout, "g2p.fixture", digest, key).is_file())
        changed = [dict(take, text="another script")] + self.takes[1:]
        rerun = self.run_model(g2p, changed)
        self.assertEqual((rerun.ran, rerun.cached), (1, 2))

    def test_unsupported_languages_are_skipped(self):
        report = self.run_model(model_entry(languages=["french", "english"]))
        self.assertEqual((report.ran, report.skipped), (2, 1))

    def test_environment_change_invalidates_runner_cache_and_selects_a_new_venv(self):
        identity = runtime.runner_identity(self.layout, model_entry())
        path = runtime.runtime_dir(self.layout, "onnx")
        lock = self.layout.runtime_requirements / "onnx.lock"
        lock.write_text(lock.read_text() + "new-dependency==1 --hash=sha256:" + "a" * 64 + "\n")
        self.assertNotEqual(runtime.runner_identity(self.layout, model_entry()), identity)
        self.assertNotEqual(runtime.runtime_dir(self.layout, "onnx"), path)

    def test_missing_results_and_failures_are_reported(self):
        report = self.run_model(options={"skipToken": self.takes[1]["token"], "exitCode": 1})
        self.assertEqual(report.exit_code, 1)
        self.assertEqual(report.failed, [self.takes[1]["token"]])
        self.assertEqual(report.results[self.takes[1]["token"]], {"error": "no-result"})
        self.assertEqual(len(list(self.layout.jobs.glob("*.json"))), 1)  # kept for debugging

    def test_timeout_kills_the_runner(self):
        report = self.run_model(options={"sleep": 30}, timeout=1.5)
        self.assertTrue(report.timed_out)
        self.assertLess(report.seconds, 15)
        self.assertEqual({result["error"] for result in report.results.values()}, {"timeout"})

    def test_abnormal_exit_after_all_writes_is_preserved_but_not_reused(self):
        for code in (1, 2, 77):
            with self.subTest(code=code):
                report = self.run_model(options={"exitCode": code, "linger": 0.0})
                self.assertEqual(report.exit_code, code)
                self.assertEqual(len(report.failed), len(self.takes))
                self.assertFalse(list(self.layout.results_dir("asr.fixture").glob("*.json")))
        for job in self.layout.jobs.glob("*.json"):
            staged = Path(store.read_json(job)["outputDir"])
            self.assertEqual(staged.parent.resolve(), self.layout.jobs.resolve())
            self.assertEqual(len(list(staged.glob("*.json"))), 3)
        self.assertEqual(len(list(self.layout.jobs.glob("*.json"))), 3)
        good = self.run_model(options={"linger": 0.0})
        self.assertEqual((good.ran, good.cached), (3, 0))
        self.assertEqual(self.run_model().cached, 3)

    def test_timeout_after_writes_and_zero_exit_missing_result_do_not_cache(self):
        report = self.run_model(options={"linger": 30}, timeout=1.5)
        self.assertTrue(report.timed_out)
        self.assertEqual(len(report.failed), len(self.takes))
        partial = self.run_model(options={"skipToken": self.takes[1]["token"], "linger": 0.0})
        self.assertEqual(partial.exit_code, 0)
        self.assertEqual(len(partial.failed), 3)
        self.assertEqual(self.run_model(options={"linger": 0.0}).cached, 0)

    def test_posteriors_need_a_matching_complete_sidecar_before_publication(self):
        import numpy as np

        stage, output = self.root / "held", self.root / "test-results"
        stage.mkdir()
        output.mkdir()
        job = {"model": "phones.test", "runnerSHA256": "x", "takes": [
            {"audioSHA256": "abc", "variantKey": None}]}
        store.write_result(stage, model="phones.test", runner_sha="x", audio_sha="abc",
                           variant=None, duration_seconds=1, outputs={"posteriors": "abc.npz"})
        self.assertFalse(runtime._publish_job(stage, output, job, 0))
        (stage / "abc.npz").write_bytes(b"sample")
        self.assertFalse(runtime._publish_job(stage, output, job, 0))
        np.savez_compressed(stage / "abc.npz", logprobs=[[0.0]], vocab=["a"], frameSeconds=0.02)
        sidecar = (stage / "abc.npz").read_bytes()
        self.assertFalse(runtime._publish_job(stage, output, job, -6))
        self.assertEqual(list(output.iterdir()), [])
        self.assertTrue(runtime._publish_job(stage, output, job, 0))
        self.assertEqual((output / "abc.npz").read_bytes(), sidecar)
        self.assertEqual(list(stage.iterdir()), [])

    def test_pronunciation_cache_requires_matching_text_and_allows_partial_exit(self):
        from qc.runners import espeak_g2p as g2p

        stage, output = self.root / "held", self.root / "test-results"
        stage.mkdir()
        output.mkdir()
        item = {"audioSHA256": "abc", "variantKey": "v1", "language": "english", "text": "example"}
        job = {"model": g2p.G2P_MODEL_ID, "runnerSHA256": "x", "outputDir": str(stage),
               "takes": [item, dict(item, text="", variantKey="v2")]}
        engine = mock.Mock()
        engine.name, engine.version = "fixture", "1"
        engine.phonemize.return_value = "a"
        self.assertEqual(g2p.run_g2p_job(job, engine=engine), 1)
        name = g2p.g2p_key("example", "english") + ".json"
        record = store.read_json(stage / name)
        store.write_json_atomic(stage / name, dict(record, text="other"))
        self.assertFalse(runtime._publish_job(stage, output, job, 1))
        store.write_json_atomic(stage / name, record)
        (stage / "extra").symlink_to(stage / name)
        self.assertFalse(runtime._publish_job(stage, output, job, 1))
        (stage / "extra").unlink()
        self.assertFalse(runtime._publish_job(stage, output, job, 0))
        self.assertEqual(list(output.iterdir()), [])
        self.assertTrue(runtime._publish_job(stage, output, job, 1))
        self.assertEqual({p.name for p in output.iterdir()}, {name, "abc.v1.json", "abc.v2.json"})
        self.assertEqual(store.read_json(output / "abc.v2.json")["error"], "text-missing")

    def test_refuses_while_another_run_holds_the_lock(self):
        self.layout.cache.mkdir(parents=True, exist_ok=True)
        with open(self.layout.run_lock, "a+") as other:
            fcntl.flock(other.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)
            with self.assertRaises(runtime.LockBusy):
                self.run_model()
        self.assertEqual(self.run_model().ran, 3)

    def test_drift_blocks_uncached_work_but_does_not_require_an_install_for_cache_hits(self):
        self.run_model(takes=self.takes[:1])
        with mock.patch.object(runtime, "verify_runtime", return_value=["package drift"]) as verify:
            cached = runtime.run_runner(model_entry(), self.takes[:1], layout=self.layout)
            self.assertEqual(cached.cached, 1)
            verify.assert_not_called()
            with self.assertRaisesRegex(runtime.RunnerError, "package drift"):
                runtime.run_runner(model_entry(), self.takes, layout=self.layout)
            verify.assert_called_once_with(self.layout, "onnx")
        self.assertEqual(len(self.runs_logged()), 1)

    def test_missing_model_files_or_runtime_refuse_to_start(self):
        shutil.rmtree(self.layout.models)
        with self.assertRaisesRegex(runtime.RunnerError, "models fetch"):
            self.run_model()
        with self.assertRaisesRegex(runtime.RunnerError, "runtimes setup"):
            runtime.run_runner(model_entry(), self.takes, layout=self.layout, echo=self.lines.append)


class CacheTests(unittest.TestCase):
    def setUp(self):
        self.directory = tempfile.TemporaryDirectory()
        self.layout = Layout(Path(self.directory.name))

    def tearDown(self):
        self.directory.cleanup()

    def test_round_trip_and_staleness(self):
        digest = "a" * 64
        output = self.layout.results_dir("m")
        store.write_result(output, model="m", runner_sha="r1", audio_sha=digest, variant=None,
                           duration_seconds=2.0, outputs={"mos": 3.9})
        loaded = store.read_result(self.layout, "m", digest, None, "r1")
        assert loaded is not None
        self.assertEqual(loaded["outputs"], {"mos": 3.9})
        self.assertIsNone(store.read_result(self.layout, "m", digest, None, "r2"))
        self.assertIsNone(store.read_result(self.layout, "m", digest, "abcd", "r1"))
        self.assertIsNone(store.read_result(self.layout, "other", digest, None, "r1"))
        self.assertEqual([path.name for path in output.iterdir()], [f"{digest}.json"])  # no temp files left

    def test_error_results_and_variants(self):
        digest = "b" * 64
        key = store.variant_key("bonjour", "french", None)
        self.assertEqual(len(key), 16)
        self.assertNotEqual(key, store.variant_key("bonjour", "english", None))
        store.write_result(self.layout.results_dir("m"), model="m", runner_sha="r", audio_sha=digest,
                           variant=key, duration_seconds=None, error="decode-failed")
        errored = store.read_result(self.layout, "m", digest, key, "r")
        assert errored is not None
        self.assertEqual(errored["error"], "decode-failed")
        with self.assertRaises(ValueError):
            store.write_result(self.layout.results_dir("m"), model="m", runner_sha="r", audio_sha=digest,
                               variant=None, duration_seconds=None)

    def test_audio_digest_is_the_file_bytes(self):
        path = Path(self.directory.name) / "x.wav"
        path.write_bytes(b"RIFF....")
        self.assertEqual(store.audio_sha256(path), hashlib.sha256(b"RIFF....").hexdigest())

    def test_take_variants_follow_the_model_kind(self):
        take = {"text": "t", "language": "french", "referenceSHA256": None}
        self.assertIsNone(store.take_variant({"kind": "asr"}, take))
        self.assertEqual(store.take_variant({"kind": "speaker"}, take), store.variant_key("t", "french", None))
        self.assertIsNone(store.take_variant({"kind": "speaker", "variant": False}, take))
        # G2P reads only the script: the same audio under another script keys another result.
        self.assertNotEqual(store.take_variant({"kind": "g2p"}, take), store.take_variant({"kind": "g2p"}, dict(take, text="u")))


def write_qc_takes_run(root: Path) -> Path:
    """A miniature qc-takes run: two generated takes (one clone) and one rejected take."""

    run = root / "qc-takes-fixture"
    (run / "wav").mkdir(parents=True)
    (run / "references").mkdir()
    (run / "batches").mkdir()
    (run / "wav/fr-0101--dylan.wav").write_bytes(b"dylan")
    (run / "wav/fr-0101--clone-refabc.wav").write_bytes(b"clone")
    (run / "references/refabc.wav").write_bytes(b"reference")
    takes = [
        {"takeID": "fr-0101--dylan", "status": "generated", "wavPath": "wav/fr-0101--dylan.wav",
         "wavSHA256": hashlib.sha256(b"dylan").hexdigest(), "language": "french", "text": "Bonjour à tous.",
         "mode": "custom", "voice": {"id": "dylan", "kind": "builtin"}, "cell": "cross-lingual",
         "reference": None, "finishReason": "eos", "seed": 7, "family": "fr-0101:dylan:7",
         "scriptID": "fr-0101", "batchID": "calibration-french-dylan"},
        {"takeID": "fr-0101--clone-refabc", "status": "generated", "wavPath": "wav/fr-0101--clone-refabc.wav",
         "wavSHA256": None, "language": "french", "text": "Bonjour à tous.", "mode": "clone",
         "voice": {"kind": "clone", "referenceKey": "refabc"}, "cell": "clone",
         "reference": {"wavPath": "references/refabc.wav", "wavSHA256": hashlib.sha256(b"reference").hexdigest()},
         "finishReason": "eos", "seed": 9, "scriptID": "fr-0101", "batchID": "calibration-clone-french-clone-refabc"},
        {"takeID": "fr-0102--design-calm", "status": "rejected", "wavPath": None, "wavSHA256": None,
         "language": "french", "text": "Salut.", "mode": "design",
         "voice": {"kind": "design", "briefID": "calm"}, "cell": "standard", "reference": None,
         "finishReason": None, "seed": 3, "scriptID": "fr-0102", "batchID": "calibration-french-design-calm"},
    ]
    (run / "takes-manifest.json").write_text(json.dumps({"runID": "mac-qc-takes-fixture", "takes": takes}))
    separator = "\x1f"
    rows = [
        separator.join(["calibration-french-dylan", "custom", "speed", "expressive", "7", "dylan", "", "1",
                        "lines.txt", "", "", ""]),
        separator.join(["calibration-clone-french-clone-refabc", "clone", "speed", "expressive", "9", "", "", "1",
                        "lines.txt", "references/refabc.wav", "Le transcript de la référence.", ""]),
    ]
    (run / "batches/index.tsv").write_text("\n".join(rows) + "\n")
    return run


class TakesTests(unittest.TestCase):
    def test_takes_from_a_qc_takes_run(self):
        with tempfile.TemporaryDirectory() as directory:
            run = write_qc_takes_run(Path(directory))
            manifest = store.takes_from_qc_takes_run(run)
            self.assertEqual(manifest["schema"], "vocello.qc.takes/1")
            self.assertEqual(manifest["source"], "mac-qc-takes-fixture")
            self.assertEqual([take["takeID"] for take in manifest["takes"]],
                             ["fr-0101--dylan", "fr-0101--clone-refabc"])
            dylan, clone = manifest["takes"]
            self.assertEqual(dylan["token"],
                             hashlib.sha256(b"mac-qc-takes-fixture" + b"fr-0101--dylan").hexdigest()[:16])
            self.assertEqual(dylan["voice"], "dylan")
            self.assertEqual(dylan["family"], "fr-0101")
            self.assertEqual((dylan["mode"], dylan["cell"], dylan["finishReason"], dylan["seed"]),
                             ("custom", "cross-lingual", "eos", 7))
            self.assertIsNone(dylan["reference"])
            self.assertEqual(clone["audioSHA256"], hashlib.sha256(b"clone").hexdigest())
            self.assertEqual(Path(clone["reference"]), run.resolve() / "references/refabc.wav")
            self.assertEqual(clone["referenceText"], "Le transcript de la référence.")
            self.assertEqual(clone["voice"], "clone-refabc")
            self.assertEqual(store.load_takes(run)["takes"], manifest["takes"])


class RuntimeTests(unittest.TestCase):
    def setUp(self):
        self.directory = tempfile.TemporaryDirectory()
        self.root = Path(self.directory.name)
        self.layout = Layout(self.root)
        (self.layout.runtime_requirements).mkdir(parents=True)

    def tearDown(self):
        self.directory.cleanup()

    def test_requirements_must_match_hashed_entries(self):
        folder = self.layout.runtime_requirements
        row = "numpy==2.4.6 --hash=sha256:" + "a" * 64 + "\n"
        (folder / "onnx.lock").write_text(row)
        for bad in ("numpy", "numpy>=2", "--extra-index-url https://example.org", "numpy==2.4.7", "-e ."):
            (folder / "onnx.txt").write_text(bad)
            with self.subTest(bad=bad), self.assertRaises(runtime.RuntimeSetupError):
                runtime.runtime_lock_text(self.layout, "onnx")
        (folder / "onnx.txt").write_text("numpy==2.4.6")
        for bad in ("", row + row, row.rstrip()[:-1], "numpy==2.4.6"):
            (folder / "onnx.lock").write_text(bad)
            with self.subTest(bad=bad), self.assertRaises(runtime.RuntimeSetupError):
                runtime.runtime_lock_text(self.layout, "onnx")

    def test_base_python_copies_the_pinned_interpreter_once(self):
        legacy = self.root / runtime.LEGACY_INTERPRETER
        (legacy / "python/bin").mkdir(parents=True)
        (legacy / "python/bin/python3").write_text("#!/bin/sh\n")
        (legacy / "receipt.json").write_text(json.dumps({"id": "cpython-3.14.4+20260414"}))
        executable, identity = runtime.find_base_python(self.layout)
        self.assertEqual(executable, self.layout.runtimes / "python/python/bin/python3")
        self.assertEqual(identity, "cpython-3.14.4+20260414")
        shutil.rmtree(legacy)
        self.assertEqual(runtime.find_base_python(self.layout), (executable, identity))

    def test_base_python_falls_back_to_the_current_interpreter(self):
        executable, identity = runtime.find_base_python(self.layout)
        self.assertEqual(executable, Path(sys.executable))
        self.assertTrue(identity.startswith("system-python-"))

    def test_setup_and_verify_with_a_stubbed_pip(self):
        requirements = self.layout.runtime_requirements / "onnx.txt"
        requirements.write_text("numpy==2.4.6\n")
        lock = "numpy==2.4.6 --hash=sha256:" + "a" * 64 + "\n"
        requirements.with_suffix(".lock").write_text(lock)
        calls = []
        target = dict(runtime.runtime_lock.TARGET)
        packages = [["NumPy", "2.4.6"], ["pip", target["pip"]]]

        def fake_run(command, **kwargs):
            calls.append(command)
            if "venv" in command:
                (Path(command[-1]) / "bin").mkdir(parents=True)
                (Path(command[-1]) / "bin/python3").write_text("")
            return subprocess.CompletedProcess(command, 0, json.dumps([target, packages]), "")

        receipt = runtime.setup_runtime(self.layout, "onnx", run=fake_run, log=lambda message: None)
        self.assertEqual(receipt["lockSHA256"], store.sha256_text(lock))
        self.assertIn("--require-hashes", next(cmd for cmd in calls if "install" in cmd))
        self.assertEqual(runtime.verify_runtime(self.layout, "onnx", run=fake_run), [])
        self.assertEqual(runtime.setup_runtime(self.layout, "onnx", run=fake_run), receipt)
        self.assertEqual(sum("install" in cmd for cmd in calls), 1)
        packages.append(["stray", "1"])
        target["libsndfile"] = "1.2.1"
        problems = runtime.verify_runtime(self.layout, "onnx", run=fake_run)
        self.assertTrue(any("stray" in problem for problem in problems))
        self.assertTrue(any("libsndfile" in problem for problem in problems))
        requirements.write_text("numpy==2.4.7\n")
        self.assertIn("does not match", runtime.verify_runtime(self.layout, "onnx", run=fake_run)[0])

    def test_report_renderer_rejects_unreviewable_sources_and_target_drift(self):
        target = runtime.runtime_lock.TARGET
        env = {"sys_platform": target["platform"], "platform_machine": target["machine"],
               "implementation_name": target["implementation"], "python_full_version": target["python"]}
        url = "https://files.pythonhosted.org/test.whl"
        download = {"archive_info": {"hashes": {"sha256": "a" * 64}}, "url": url}
        report = {"version": "1", "pip_version": target["pip"], "environment": env, "install": [
            {"metadata": {"name": "Example_Pkg", "version": "1"}, "download_info": download}]}
        self.assertEqual(runtime.runtime_lock.render(report), "example-pkg==1 --hash=sha256:" + "a" * 64 + "\n")
        for bad in ("file:///local.whl", url + ".tar.gz", "https://example.org/test.whl"):
            download["url"] = bad
            with self.assertRaises(ValueError):
                runtime.runtime_lock.render(report)
        download["url"] = url
        env["platform_machine"] = "x86_64"
        with self.assertRaises(ValueError):
            runtime.runtime_lock.render(report)

    def test_setup_refuses_wrong_interpreter_before_creating_venv(self):
        shutil.copytree(ROOT / "config/qc/runtimes", self.layout.runtime_requirements, dirs_exist_ok=True)
        target = {**runtime.runtime_lock.TARGET, "python": "3.11.0"}
        fake = mock.Mock(return_value=subprocess.CompletedProcess([], 0, json.dumps([target, []]), ""))
        with self.assertRaisesRegex(runtime.RuntimeSetupError, "python is 3.11.0"):
            runtime.setup_runtime(self.layout, "mlx", run=fake)
        fake.assert_called_once()
        self.assertFalse(runtime.runtime_dir(self.layout, "mlx").exists())

    def test_setup_refuses_an_unknown_runtime(self):
        with self.assertRaisesRegex(runtime.RuntimeSetupError, "unknown runtime"):
            runtime.setup_runtime(self.layout, "llamacpp", run=mock.Mock(), log=lambda message: None)

    def test_setup_refuses_an_empty_requirements_file(self):
        (self.layout.runtime_requirements / "torch.txt").write_text("# header only\n")
        with self.assertRaisesRegex(runtime.RuntimeSetupError, "invalid runtime lock"):
            runtime.setup_runtime(self.layout, "torch", run=mock.Mock(), log=lambda message: None)


class PruneTests(unittest.TestCase):
    """`qc.py models prune`: only unregistered models' files and results, and retired runtimes."""

    def setUp(self):
        self.directory = tempfile.TemporaryDirectory()
        self.root = Path(self.directory.name)
        self.layout = Layout(self.root)
        self.registered = [model_entry()]
        cache = self.layout.cache
        for relative, size in (("models/asr.fixture/weights/model.bin", 10), ("models/llm.gone/model.gguf", 100),
                               ("results/asr.fixture/a.json", 5), ("results/mos.gone/a.json", 20),
                               ("results/g2p/key.json", 7), ("runtimes/llamacpp/bin/llama-server", 30),
                               ("runtimes/onnx/bin/python3", 3), ("runtimes/python/python/bin/python3", 3),
                               ("work/excerpts/x.wav", 4)):
            path = cache / relative
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_bytes(b"x" * size)

    def tearDown(self):
        self.directory.cleanup()

    def listed(self, found):
        return sorted(target.path.relative_to(self.layout.cache).as_posix() for target in found)

    def test_dry_run_lists_unregistered_models_and_retired_runtimes(self):
        found = prune.prune(self.layout, self.registered, dry_run=True)
        self.assertEqual(self.listed(found), ["models/llm.gone", "results/mos.gone", "runtimes/llamacpp"])
        self.assertEqual({target.path.name: (target.bytes, target.freed) for target in found},
                         {"llm.gone": (100, 100), "mos.gone": (20, 20), "llamacpp": (30, 30)})
        self.assertTrue((self.layout.cache / "models/llm.gone/model.gguf").is_file())
        lines = prune.report_lines(self.layout, found, dry_run=True)
        self.assertIn("would remove build/cache/qc/models/llm.gone (model not in the registry): 100 bytes, 100 freed",
                      lines)

    def test_yes_removes_them_and_keeps_registered_models_the_text_cache_work_and_runtimes(self):
        prune.prune(self.layout, self.registered, dry_run=False)
        cache = self.layout.cache
        for gone in ("models/llm.gone", "results/mos.gone", "runtimes/llamacpp"):
            self.assertFalse((cache / gone).exists(), gone)
        for kept in ("models/asr.fixture/weights/model.bin", "results/asr.fixture/a.json", "results/g2p/key.json",
                     "runtimes/onnx/bin/python3", "runtimes/python/python/bin/python3", "work/excerpts/x.wav"):
            self.assertTrue((cache / kept).is_file(), kept)
        self.assertEqual(prune.prune(self.layout, self.registered, dry_run=True), [])

    def test_a_file_hard_linked_elsewhere_is_not_counted_as_freed(self):
        os.link(self.layout.cache / "models/llm.gone/model.gguf", self.root / "elsewhere.bin")
        found = {target.path.name: target for target in prune.prune(self.layout, self.registered, dry_run=True)}
        self.assertEqual((found["llm.gone"].bytes, found["llm.gone"].freed), (100, 0))

    def test_refuses_while_a_run_holds_the_lock(self):
        self.layout.cache.mkdir(parents=True, exist_ok=True)
        with open(self.layout.run_lock, "a+") as other:
            fcntl.flock(other.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)
            with self.assertRaisesRegex(prune.PruneError, "run.lock"):
                prune.prune(self.layout, self.registered, dry_run=False)
            self.assertEqual(len(prune.prune(self.layout, self.registered, dry_run=True)), 3)
        self.assertTrue((self.layout.cache / "models/llm.gone").is_dir())

    def test_a_symbolic_link_is_refused_and_nothing_is_removed(self):
        outside = self.root / "outside"
        (outside / "keep.bin").parent.mkdir(parents=True)
        (outside / "keep.bin").write_bytes(b"keep")
        os.symlink(outside, self.layout.cache / "models/linked.gone")
        with self.assertRaisesRegex(prune.PruneError, "symbolic link"):
            prune.prune(self.layout, self.registered, dry_run=False)
        self.assertTrue((outside / "keep.bin").is_file())
        self.assertTrue((self.layout.cache / "models/llm.gone").is_dir())

    def test_the_text_cache_is_the_g2p_runners_default_cache(self):
        from qc.runners import espeak_g2p

        self.assertIn(espeak_g2p.G2P_CACHE_DIR.name, prune.TEXT_CACHES)
        self.assertEqual(espeak_g2p.G2P_CACHE_DIR.parent, Layout().results)

    def test_cli_prune(self):
        self.layout.config.mkdir(parents=True)
        self.layout.registry.write_text(json.dumps(registry(model_entry())))
        spec = importlib.util.spec_from_file_location("qc_cli", SCRIPTS / "qc.py")
        assert spec is not None and spec.loader is not None
        cli = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(cli)
        with mock.patch("sys.stdout") as stdout:
            self.assertEqual(cli.main(["models", "prune", "--dry-run"], layout=self.layout), 0)
        printed = "".join(call.args[0] for call in stdout.write.call_args_list)
        self.assertIn("qc prune: 3 paths, 150 bytes", printed)
        self.assertTrue((self.layout.cache / "runtimes/llamacpp").is_dir())
        with mock.patch("sys.stdout"):
            self.assertEqual(cli.main(["models", "prune", "--yes"], layout=self.layout), 0)
        self.assertFalse((self.layout.cache / "runtimes/llamacpp").exists())
        with mock.patch("sys.stderr"), self.assertRaises(SystemExit):
            cli.main(["models", "prune"], layout=self.layout)


class RepositoryTests(unittest.TestCase):
    def test_protocol_matches_the_contract(self):
        protocol = json.loads((ROOT / "config/qc/protocol.json").read_text())
        self.assertEqual([item["id"] for item in protocol["classes"]], [
            "stutter", "mispronunciation", "wrong-language", "cutoff", "pause", "devoiced", "pitch", "tonal-collapse",
            "voice-change", "artifact", "unnatural", "other"])
        self.assertEqual(protocol["severities"], ["none", "mild", "moderate", "severe"])
        self.assertEqual(protocol["verdicts"], ["acceptable", "objectionable", "uncertain"])
        self.assertEqual({item["id"] for item in protocol["classes"] if item["linguistic"]},
                         {"stutter", "mispronunciation", "wrong-language"})

    def test_checked_in_registry_is_valid(self):
        models.load_registry(Layout(ROOT))

    def test_runtime_requirement_files_parse(self):
        for name in runtime.RUNTIMES:
            with self.subTest(name):
                runtime.runtime_lock_text(Layout(ROOT), name)

    def test_private_store_is_git_ignored(self):
        if shutil.which("git") is None or not (ROOT / ".git").exists():
            self.skipTest("not a git checkout")
        for path in ("build/private/qc/labels/batch.jsonl", "build/cache/qc/results/m/x.json"):
            result = subprocess.run(["git", "-C", str(ROOT), "check-ignore", "-q", path], check=False)
            self.assertEqual(result.returncode, 0, path)

    def test_cli_listing_and_gate_without_a_run(self):
        result = subprocess.run([sys.executable, str(SCRIPTS / "qc.py"), "--help"], capture_output=True, text=True,
                                check=False)
        self.assertEqual(result.returncode, 0)
        for command in ("models", "runtimes", "label", "run", "gate", "queue", "fit", "eval"):
            self.assertIn(command, result.stdout)
        with tempfile.TemporaryDirectory() as directory:
            layout = Layout(Path(directory))
            layout.config.mkdir(parents=True)
            layout.registry.write_text(json.dumps(registry(model_entry())))
            spec = importlib.util.spec_from_file_location("qc_cli", SCRIPTS / "qc.py")
            assert spec is not None and spec.loader is not None
            cli = importlib.util.module_from_spec(spec)
            spec.loader.exec_module(cli)
            with mock.patch("sys.stdout") as stdout:
                self.assertEqual(cli.main(["models", "list", "--json"], layout=layout), 0)
            printed = "".join(call.args[0] for call in stdout.write.call_args_list)
            self.assertEqual(json.loads(printed)[0]["fetched"], False)
            with mock.patch("sys.stdout"):
                self.assertEqual(cli.main(["models", "verify"], layout=layout), 1)
            with mock.patch("sys.stderr"):
                self.assertEqual(cli.main(["gate", "--lane", "lang-bench"], layout=layout), 2)


if __name__ == "__main__":
    unittest.main()
