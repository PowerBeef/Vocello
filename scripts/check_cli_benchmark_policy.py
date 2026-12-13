"""Exercise the real process latch before a local CLI build can run benchmarks."""

from __future__ import annotations

import os
from pathlib import Path
import subprocess
import sys
import tempfile


def verify(binary: Path) -> None:
    # Deliberate usage errors stop before clearing diagnostics or touching a
    # model. The order of the first two errors proves *which* policy ran.
    cases = [
        ("8gb", None, [], "--no-cold cannot warm Custom"),
        ("high", None, [], "--continue-delivery-failures requires --no-summary"),
        ("iphone", "iphone_pro", [], "forcing memory class: iphone_pro"),
        ("iphone", "8gb", [], "--force-class conflicts"),
        ("iphone", None, ["--codec-replay", "unused"], "--force-class requires a speech benchmark"),
    ]
    with tempfile.TemporaryDirectory() as directory:
        for tier, inherited, extra, expected in cases:
            env = {key: value for key, value in os.environ.items()
                   if not key.startswith(("QVOICE_", "QWENVOICE_"))}
            if inherited:
                env["QWENVOICE_FORCE_MEMORY_CLASS"] = inherited
            result = subprocess.run(
                [str(binary.resolve()), "bench", "--modes", "custom", "--delivery", "--no-cold",
                 "--continue-delivery-failures", "--keep", "--data-dir", directory, "--force-class", tier, *extra],
                env=env, text=True, capture_output=True, timeout=15, check=False,
            )
            if result.returncode != 2 or expected not in result.stderr or any(Path(directory).iterdir()):
                raise SystemExit(f"CLI benchmark policy check failed for {tier} (expected {expected!r})")
    print("CLI benchmark memory policy: PASS (fresh processes)")


if __name__ == "__main__":
    verify(Path(sys.argv[1]))
