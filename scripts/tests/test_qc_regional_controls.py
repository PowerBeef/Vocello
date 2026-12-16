"""Regional diagnostic controls. No speech model or synthesis library needed."""
import contextlib
import importlib.util
import io
import subprocess
import tempfile
import unittest
import wave
from pathlib import Path
from unittest import mock

from qc import regional_controls as evidence, store
from qc.review_contract import MultimodalError


def votes(a, b):
    return dict(zip(evidence.sounds.ROLES, (a, b), strict=True))


class RegionalMeasurementsTests(unittest.TestCase):
    def test_pinned_dictionary_names_and_stale_voice_rejection(self):
        ref = evidence.ref
        for pair in ref.VOICES.values():
            self.assertEqual(len({identifier for _, identifier in pair}), 2)
            for label, identifier in pair:
                self.assertEqual(label, identifier.rsplit("/", 1)[1].lower())
        reader = object.__new__(ref.SyntheticReadings)
        library = mock.Mock()
        reader.lib = library
        library.espeak_SetVoiceByName.return_value = 0
        library.espeak_GetCurrentVoice.return_value.contents.identifier = b"gmw/en-US"
        with self.assertRaises(ValueError):
            reader.read("english", "input", 1)
        library.espeak_SetVoiceByName.assert_called_once_with(b"en")
        library.espeak_Synth.assert_not_called()

    def test_failure_keeps_command_arguments_and_diagnostics_out_of_the_console(self):
        spec = importlib.util.spec_from_file_location("qc_cli", Path(__file__).parents[1] / "qc.py")
        assert spec and spec.loader
        cli = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(cli)
        argv = ["controls", "regional", "--session", "test", "--source", "test", "--voices", "main",
                "--step", "prepare"]
        for error in (subprocess.TimeoutExpired(["internal-text"], 1),
                      subprocess.CalledProcessError(2, ["internal-text"]), wave.Error("internal-text")):
            with mock.patch.object(evidence, "analyze", side_effect=error), \
                    contextlib.redirect_stdout(io.StringIO()) as out, contextlib.redirect_stderr(io.StringIO()) as err:
                self.assertEqual(cli.main(argv), 2)
                self.assertEqual(out.getvalue(), "")
                self.assertIn("private controls", err.getvalue())
                self.assertNotIn("internal-text", err.getvalue())
                self.assertNotIn("Traceback", err.getvalue())

    def test_dictionary_differences_and_unsupported_input(self):
        spellings = [evidence._broad(x, "english") for x in ("ˈaɹ", "a")]
        self.assertEqual(evidence._position(spellings, ["a", "ɹ"], 1), -1)
        self.assertEqual(evidence._position(spellings, ["a"], 1), 1)
        self.assertIsNone(evidence._position(spellings, [], 1))
        self.assertIsNone(evidence._position([["a"], ["a"]], ["a"], 0))

    def test_each_recognizer_must_exceed_both_rate_movements(self):
        clear = evidence._controls([votes(-4, -3), votes(-3, -4), votes(3, 4), votes(2, 5)])
        self.assertIs(clear["aboveRate"], True)
        self.assertEqual(clear["normal"], "bothTargets")
        marginal = evidence._controls([votes(-4, -3), votes(-3, -4), votes(3, 4), votes(2, 0)])
        self.assertIs(marginal["aboveRate"], False)
        self.assertEqual(marginal["fast"], "toward")
        missing = evidence._controls([votes(1, None), votes(1, 1), votes(2, 3), votes(2, 3)])
        self.assertIsNone(missing["aboveRate"])
        self.assertEqual(missing["normal"], "unavailable")
        self.assertEqual(evidence._response(votes(3, 3), votes(2, 2)), "opposite")
        self.assertEqual(evidence._response(votes(1, 0), votes(2, 0)), "tiedOrMixed")

    def test_no_eligible_prompt_means_no_specific_observation(self):
        signals = evidence._controls([votes(1, None)] * 4)
        rows = [{"mode": "design", "response": "toward", "aboveRate": None, "exact": True}]
        out = evidence._summary([{"controls": signals, "paths": [["a"], ["a"]]}], rows)
        self.assertEqual(out["identical"], 1)
        self.assertEqual(out["panel"]["design"]["all"]["total"], 1)
        self.assertEqual(out["panel"]["design"]["specificExact"]["total"], 0)

    def test_waveforms_are_bound_to_the_correct_text_and_speed_slot(self):
        with tempfile.TemporaryDirectory() as path:
            folder = Path(path).resolve()
            digests = []
            for i in range(4):
                dest = folder / f"0-{i // 2}-{i % 2}.wav"
                with wave.open(str(dest), "wb") as out:
                    out.setparams((1, 2, 22050, 0, "NONE", ""))
                    out.writeframes(bytes([1, i]) * 50)
                digests.append(store.audio_sha256(dest))
            rows = [{"paths": [["a"], ["b"]], "digests": digests}]
            plan = [{"language": "english"}]
            self.assertEqual(len(evidence._items(folder, plan, rows)), 4)
            digests.reverse()
            with self.assertRaises(MultimodalError):
                evidence._items(folder, plan, rows)
