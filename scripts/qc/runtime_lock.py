"""Platform-specific QC locks. Render a reviewed pip dry-run report without recording URLs."""
from __future__ import annotations

import hashlib
import json
import re
from pathlib import Path
from typing import Any

TARGET = {"python": "3.14.4", "implementation": "cpython", "machine": "arm64",
          "platform": "darwin", "pip": "26.0.1", "libsndfile": "1.2.2"}
LOCK_LINE = re.compile(r"([a-z0-9]+(?:-[a-z0-9]+)*)==([0-9][a-zA-Z0-9.!+_-]*) --hash=sha256:([a-f0-9]{64})")
BUILD_TOOLS = ("packaging", "setuptools")


def canonical(name: str) -> str:
    return re.sub(r"[-_.]+", "-", name).lower().strip()


def digest(text: str) -> str:
    return hashlib.sha256(text.encode()).hexdigest()


def render(report: dict[str, Any]) -> str:
    """Only emit exact, hashed public distributions. Never include index or host paths."""
    env = report["environment"]
    if (report["version"] != "1" or report["pip_version"] != TARGET["pip"]
            or env["python_full_version"] != TARGET["python"] or env["sys_platform"] != TARGET["platform"]
            or env["platform_machine"] != TARGET["machine"] or env["implementation_name"] != TARGET["implementation"]):
        raise ValueError("pip report does not match the QC target")
    rows: dict[str, str] = {}
    for entry in report["install"]:
        meta, download = entry["metadata"], entry["download_info"]
        name = canonical(meta["name"])
        sha = download["archive_info"]["hashes"]["sha256"]
        row = f"{name}=={meta['version']} --hash=sha256:{sha}"
        suffix = ".tar.gz" if name == "unidic-lite" else ".whl"
        if (name in rows or not LOCK_LINE.fullmatch(row) or entry.get("is_yanked") or entry.get("is_direct")
                or not download["url"].startswith("https://files.pythonhosted.org/")
                or not download["url"].endswith(suffix)):
            raise ValueError(f"unsupported, duplicate or unverified distribution: {name}")
        rows[name] = row
    if not rows:
        raise ValueError("empty dependency solve")
    return "\n".join(rows[k] for k in sorted(rows)) + "\n"


def versions(text: str) -> dict[str, str]:
    result = {}
    for line in text.splitlines():
        match = LOCK_LINE.fullmatch(line)
        if not match or match[1] in result:
            raise ValueError("missing hash, malformed or duplicate QC lock entry")
        result[match[1]] = match[2]
    if not result or "pip" in result:
        raise ValueError("expected locked runtime packages, excluding the installer")
    return result


def read(directory: Path, runtime: str) -> str:
    lock = (directory / f"{runtime}.lock").read_text(encoding="utf-8")
    packages = versions(lock)
    direct = (directory / f"{runtime}.txt").read_text(encoding="utf-8")
    names = set()
    for line in direct.splitlines():
        spec = line.partition("#")[0].strip()
        if not spec:
            continue
        key, sep, version = spec.partition("==")
        name = canonical(key)
        if not sep or name in names or packages.get(name) != version:
            raise ValueError(f"{runtime}: {name} pin does not match the lock")
        names.add(name)
    if not names or ("unidic-lite" in packages and not set(BUILD_TOOLS) <= names):
        raise ValueError(f"{runtime}: incomplete runtime or build requirements")
    return lock


def fingerprint(lock: str) -> str:
    return digest(json.dumps(TARGET, sort_keys=True) + "\n" + lock)


if __name__ == "__main__":
    import argparse

    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("report", type=Path, help="local pip install --dry-run --ignore-installed --report JSON")
    print(render(json.loads(parser.parse_args().report.read_text(encoding="utf-8"))), end="")
