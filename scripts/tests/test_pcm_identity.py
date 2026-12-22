#!/usr/bin/env python3
from __future__ import annotations

import importlib.util
from pathlib import Path
import sys
import tempfile
import uuid
import wave
import unittest


SCRIPT = Path(__file__).resolve().parents[1] / "pcm_identity.py"
SPEC = importlib.util.spec_from_file_location("pcm_identity", SCRIPT)
assert SPEC and SPEC.loader
identity = importlib.util.module_from_spec(SPEC)
sys.modules[SPEC.name] = identity
SPEC.loader.exec_module(identity)


def take(key: str, digest: str, *, wall: float, audio: float = 10.0, warm: bool = True,
         first_chunk: float | None = 150.0) -> dict:
    mode, _, length = key.split("/")[0], None, key.split("/")[2]
    return {
        "key": key,
        "mode": mode, "variant": "speed", "modelID": mode + "_speed",
        "generationID": str(uuid.uuid4()), "delivery": None, "instructionDigest": "e" * 64,
        "sampleRate": 24000, "channels": 1, "sampleWidth": 2, "frames": 240000,
        "length": length,
        "warmState": "warm" if warm else "cold",
        "pcmSHA256": digest,
        "audioSeconds": audio,
        "wallSeconds": wall,
        "firstChunkMS": first_chunk,
    }


def manifest(takes: list[dict], seed: int = 7) -> dict:
    mode = takes[0]["mode"] if takes else "clone"
    warm = [t for t in takes if t["warmState"] == "warm"]
    rows = [dict(t, generationID=str(uuid.uuid4())) for t in takes]
    if mode != "clone" and warm:
        cold = [t for t in rows if t["warmState"] == "cold"]
        rows = (cold or [take(f"{mode}/speed/{warm[0]['length']}/cold#0", "c" * 64, wall=4, warm=False)]) + [
            t for t in rows if t["warmState"] == "warm"]
    return {"schemaVersion": identity.SCHEMA_VERSION, "seed": seed, "takes": rows,
            "runID": str(uuid.uuid4()), "modes": [mode], "variants": ["speed"],
            "lengths": [warm[0]["length"]] if warm else [], "warm": len(warm),
            "qosClamp": None, "stock": False, "delivery": None, "environmentOverrides": {},
            "fixtureDigest": "d" * 64, "speaker": None, "executableSHA256": "a" * 64}


class IdentityReportTests(unittest.TestCase):
    def test_equal_digests_are_identical_and_speed_is_paired_per_cell(self) -> None:
        before = manifest([
            take("custom/speed/medium/warm#0", "a" * 64, wall=3.0),
            take("custom/speed/medium/warm#1", "b" * 64, wall=3.2),
            take("custom/speed/medium/cold#0", "c" * 64, wall=5.0, warm=False),
        ])
        after = manifest([
            take("custom/speed/medium/warm#0", "a" * 64, wall=2.7),
            take("custom/speed/medium/warm#1", "b" * 64, wall=2.9),
            take("custom/speed/medium/cold#0", "c" * 64, wall=4.0, warm=False),
        ])
        report = identity.identity_report(before, after)
        self.assertTrue(report["identical"])
        self.assertEqual(report["comparedTakes"], 3)
        cell = report["warmSpeed"]["custom/speed/medium/warm/neutral"]
        self.assertEqual(cell["takes"], 2)
        self.assertEqual(cell["medianAudioSeconds"], 10)
        self.assertAlmostEqual(cell["medianWallSecondsBefore"], 3.1)
        self.assertAlmostEqual(cell["medianRTFBefore"], 0.31)
        self.assertAlmostEqual(cell["medianRTFAfter"], 0.28)
        self.assertLess(cell["rtfChangePercent"], 0)
        self.assertNotIn("hostCPU", report)

    def test_host_cpu_is_compared_only_over_identical_takes(self) -> None:
        takes = [take("custom/speed/medium/warm#0", "a" * 64, wall=3.0)]
        before = manifest(takes) | {"benchCPUSeconds": 20.0}
        after = manifest(takes) | {"benchCPUSeconds": 18.0}
        report = identity.identity_report(before, after)
        self.assertAlmostEqual(report["hostCPU"]["changePercent"], -10.0)
        changed = manifest([take("custom/speed/medium/warm#0", "f" * 64, wall=3.0)])
        changed["benchCPUSeconds"] = 18.0
        self.assertNotIn("hostCPU", identity.identity_report(before, changed))

    def test_one_changed_sample_stream_is_named(self) -> None:
        before = manifest([take("design/speed/short/warm#0", "a" * 64, wall=1.0)])
        after = manifest([take("design/speed/short/warm#0", "d" * 64, wall=1.0)])
        report = identity.identity_report(before, after)
        self.assertFalse(report["identical"])
        self.assertEqual(report["differing"], ["design/speed/short/warm#0"])

    def test_a_missing_or_extra_take_is_not_identity(self) -> None:
        before = manifest([
            take("clone/speed/short/warm#0", "a" * 64, wall=1.0),
            take("clone/speed/short/warm#1", "b" * 64, wall=1.0),
        ])
        after = manifest([
            take("clone/speed/short/warm#0", "a" * 64, wall=1.0),
            take("clone/speed/medium/warm#0", "e" * 64, wall=1.0),
        ])
        with self.assertRaises(RuntimeError):
            identity.identity_report(before, after)
        for row in (before, after):
            row["takes"].pop()
        with self.assertRaises(RuntimeError):
            identity.identity_report(before, after)

    def test_different_seeds_are_refused(self) -> None:
        with self.assertRaises(RuntimeError):
            identity.identity_report(manifest([], seed=1), manifest([], seed=2))

    def test_different_qos_clamps_are_refused(self) -> None:
        clamped = manifest([]) | {"qosClamp": "background"}
        with self.assertRaises(RuntimeError):
            identity.identity_report(manifest([]), clamped)
        with self.assertRaises(RuntimeError):
            identity.identity_report(clamped, dict(clamped))

    def test_delivery_default_and_invalid_timing(self):
        warm = take("custom/speed/medium/warm#0", "a" * 64, wall=1)
        left, right = manifest([warm]), manifest([warm])
        delivery = dict(left, delivery="Happy")
        self.assertEqual(identity.planned_keys(delivery)[-1], "custom/speed/medium/warm#delivery-happy.strong")
        for field, value in (("firstChunkMS", float("nan")), ("audioSeconds", 11)):
            invalid = manifest([dict(warm, **{field: value})])
            with self.assertRaises(RuntimeError):
                identity.identity_report(left, invalid)
        with self.assertRaises(RuntimeError):
            identity.identity_report(left, dict(right, benchCPUSeconds=-3))

    def test_independence_inputs_and_format(self):
        take_a = take("clone/speed/short/warm#0", "a" * 64, wall=1)
        left, right = manifest([take_a]), manifest([take_a])
        for invalid in (left, dict(right, takes=left["takes"]), dict(right, delivery="whisper"),
                        dict(right, seed=8), dict(right, qosClamp="background"), dict(right, schemaVersion=1),
                        dict(right, takes=right["takes"] * 2), dict(right, fixtureDigest="b" * 64)):
            with self.assertRaises(RuntimeError):
                identity.identity_report(left, invalid)
        for field in ("sampleRate", "sampleWidth", "channels", "frames"):
            report = identity.identity_report(left, dict(right, takes=[dict(right["takes"][0], **{field: 3})]))
            self.assertFalse(report["identical"])
            self.assertEqual(report["warmSpeed"], {})


class ReleaseOutputTests(unittest.TestCase):
    def test_final_wav_identity_refusals_and_unstable_controls(self):
        from qc import bridge_render, project_evidence

        attempts = [dict(case="x", seedSet=1, repeat=n, request={"seed": 7}) for n in range(2)]
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            arms = {"stable": [], "candidate": []}
            for name, rows in arms.items():
                (root / name).mkdir()
                for n in range(2):
                    wav = root / name / f"{n + 1:02d}.wav"
                    with wave.open(str(wav), "wb") as w:
                        w.setparams((1, 2, 24000, 0, "NONE", "NONE"))
                        w.writeframes(bytes(32))
                    if name == "candidate":
                        with wav.open("ab") as f:
                            f.write(b"JUNK\0\0\0\0")
                    rows.append({"takeID": f"x-1-{n}", "outcome": "generated", "seed": 7,
                                 "observedSeed": "7", "generationID": str(uuid.uuid4()),
                                 "evidence": project_evidence.capture(wav, {"result": {}}, "generated"),
                                 **identity.pcm_identity(wav)})

            def compare():
                return bridge_render.output_comparison(root, attempts, arms)

            self.assertTrue(compare()["identical"])
            attempts[0]["route"] = "always"
            with self.assertRaisesRegex(ValueError, "long-form assembly"):
                compare()
            attempts[0]["route"] = "never"
            for n in range(2):
                wav = root / "candidate" / f"{n + 1:02d}.wav"
                with wave.open(str(wav), "wb") as w:
                    w.setparams((1, 2, 24000, 0, "NONE", "NONE"))
                    w.writeframes(bytes(31) + b"\x01")
                arms["candidate"][n].update(
                    evidence=project_evidence.capture(wav, {"result": {}}, "generated"),
                    **identity.pcm_identity(wav))
                self.assertEqual(compare()["repeatable"], n == 1)
            self.assertEqual(compare()["differing"], [1, 2])
            self.assertFalse(compare()["identical"])
            arms["candidate"][1]["observedSeed"] = "8"
            with self.assertRaises(ValueError):
                compare()
            arms["candidate"][1]["observedSeed"] = "7"
            for n in (1, 0):
                wav = root / "candidate" / f"{n + 1:02d}.wav"
                wav.unlink()
                doc = {"error": {"code": "qc_rejected"}}
                arms["candidate"][n].update(outcome="refused", evidence=project_evidence.capture(wav, doc, "refused"))
                self.assertFalse(compare()["identical"])
                self.assertEqual(compare()["repeatable"], n == 0)
            for n in range(2):
                wav = root / "stable" / f"{n + 1:02d}.wav"
                wav.unlink()
                arms["stable"][n].update(outcome="refused", evidence=project_evidence.capture(wav, doc, "refused"))
            self.assertTrue(compare()["identical"])
            self.assertEqual(compare()["deliveredPairs"], 0)
            arms["candidate"][0]["outcome"] = "failed"
            with self.assertRaises(ValueError):
                compare()


class OverrideParsingTests(unittest.TestCase):
    def test_only_runtime_keys_pass_through(self) -> None:
        self.assertEqual(
            identity.parse_overrides(["MLX_MAX_OPS_PER_BUFFER=80", "QWENVOICE_DEBUG=1"]),
            {"MLX_MAX_OPS_PER_BUFFER": "80", "QWENVOICE_DEBUG": "1"},
        )
        for bad in ("PATH=/tmp", "MLX_MAX_OPS_PER_BUFFER", "=3"):
            with self.assertRaises(ValueError):
                identity.parse_overrides([bad])


if __name__ == "__main__":
    unittest.main()
