"""Read-only runner and source bindings for local development diagnostics."""

from __future__ import annotations

from contextlib import contextmanager
from pathlib import Path
from typing import Iterator

import quality_screen as screen
from qc import detectors, lanes, models, runtime, store, text_coverage
from qc.review_contract import MultimodalError

ROLES = ("asrA", "asrB", "phones", "phonesB", "speaker")


def check(condition: bool) -> None:
    if not condition:
        raise MultimodalError("incomplete or changed private speech evidence")


def identity(value: object) -> str:
    return store.sha256_text(store.canonical_json(value))


@contextmanager
def locked(layout: store.Layout, *, operation: str = "cache-only") -> Iterator[str]:
    try:
        with screen.screen_host(operation), runtime.run_lock(layout):
            head = screen.git_value("rev-parse", "HEAD")
            check(bool(head) and not screen.git_value("status", "--porcelain"))
            yield head
            check(head == screen.git_value("rev-parse", "HEAD") and not screen.git_value("status", "--porcelain"))
    except screen.ScreenError as error:
        raise MultimodalError("offline speech analysis needs a clean checkpoint and the host lock") from error


class Cache:
    def __init__(self, layout: store.Layout, roles: tuple[str, ...] = ROLES):
        self.layout = layout
        ids = detectors.load_config(layout)["models"]
        check((ids["asrA"], ids["asrB"]) == screen.ASR_MODELS and ids["speaker"] == screen.SPEAKER_MODEL
              and {"asrA", "asrB"} <= set(roles) <= {*ROLES, "pitchA", "pitchB"}
              and len({ids[role] for role in roles}) == len(roles))
        registry = {v["id"]: v for v in models.load_registry(layout)}
        self.evaluators = {role: registry[ids[role]] for role in roles}
        self.runners = {role: {"id": model["id"], "runnerSHA256": runtime.runner_identity(layout, model)}
                        for role, model in self.evaluators.items()}
        self.digests: dict[str, str] = {}

    def retained(self, run: str, lane: str) -> tuple[dict, list[dict]]:
        check(Path(run).name == run and run not in ("", ".", ".."))
        folder = self.layout.runs / run
        check(not folder.is_symlink() and folder.resolve().is_relative_to(self.layout.private.resolve()))
        files = ("flags.json", "features.json", "takes.json")
        check(all(not (folder / name).is_symlink() for name in files))
        flags, _, _, current, effective = lanes._load_run(self.layout, run, lane)
        check(current and not flags["errors"] and flags.get("assessment", {}).get("runnerFailures") == []
              and not str(effective.get("reason", "")).startswith("stale"))
        for role, info in self.runners.items():
            recorded = flags["modelIdentities"][role]
            check(recorded["available"] is True and all(recorded[key] == value for key, value in info.items()))
        source = {"createdAt": flags["createdAt"], "decision": effective["decision"],
                  "scoringSHA256": flags["scoringSHA256"],
                  "documentsSHA256": {name: store.sha256_file(folder / name) for name in files}}
        return source, store.load_takes(folder / "takes.json")["takes"]

    def read(self, take: dict, seconds: float, *, roles: tuple[str, ...] | None = None) -> dict:
        """Cache keys include all model-specific variants. Missing results stay unavailable."""
        output = {}
        for role in roles if roles is not None else self.evaluators:
            model = self.evaluators[role]
            key = store.take_variant(model, take)
            sha = take["audioSHA256"]
            path = store.result_path(self.layout, model["id"], sha, key)
            check(not path.is_symlink() and path.resolve().is_relative_to(self.layout.results.resolve()))
            record = store.read_result(self.layout, model["id"], sha, key, self.runners[role]["runnerSHA256"])
            self.digests[identity([role, sha, key])] = identity(record)
            if not record or "error" in record or not isinstance(record.get("outputs"), dict):
                continue
            duration = record.get("durationSeconds")
            if text_coverage.valid_time(duration) and abs(duration - seconds) <= 0.001:
                output[role] = record["outputs"]
        return output
