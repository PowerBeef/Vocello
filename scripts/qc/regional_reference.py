"""Private eSpeak NG controls. Invoked in the locked ONNX environment, without playback.

No user files or credentials. Accept an internal list over stdin and return in-memory waveforms.
C interface: https://github.com/espeak-ng/espeak-ng/blob/1.52.0/src/include/espeak-ng/speak_lib.h
"""
from __future__ import annotations

import base64
import ctypes as c
import json
import sys
from typing import Any

# Select by the actual dictionary basename. In this pinned library "en-gb" and
# "pt-pt" fail and leave the previous voice selected. Check the full identifier too.
VOICES = {
    "english": (("en-us", "gmw/en-US"), ("en", "gmw/en")),
    "spanish": (("es-419", "roa/es-419"), ("es", "roa/es")),
    "portuguese": (("pt-br", "roa/pt-BR"), ("pt", "roa/pt")),
}
RATES = (175, 215)
SYNCHRONOUS_RETRIEVAL = 2
DONT_EXIT = 0x8000
CHARS_UTF8 = 1
CALLBACK = c.CFUNCTYPE(c.c_int, c.POINTER(c.c_short), c.c_int, c.c_void_p)


class _Voice(c.Structure):
    _fields_ = [("name", c.c_char_p), ("languages", c.c_char_p), ("identifier", c.c_char_p)]


def _require(condition: bool) -> None:
    if not condition:
        raise ValueError("ineligible regional control")


class SyntheticReadings:
    """One non-playback library instance per short-lived interpreter."""

    def __init__(self, path: str, data: str):
        self.lib = lib = c.CDLL(path)
        lib.espeak_Initialize.argtypes = [c.c_int, c.c_int, c.c_char_p, c.c_int]
        lib.espeak_Initialize.restype = c.c_int
        lib.espeak_SetSynthCallback.argtypes = [CALLBACK]
        lib.espeak_SetSynthCallback.restype = None
        lib.espeak_SetVoiceByName.argtypes = [c.c_char_p]
        lib.espeak_GetCurrentVoice.argtypes = []
        lib.espeak_GetCurrentVoice.restype = c.POINTER(_Voice)
        lib.espeak_SetParameter.argtypes = [c.c_int, c.c_int, c.c_int]
        lib.espeak_TextToPhonemes.argtypes = [c.POINTER(c.c_char_p), c.c_int, c.c_int]
        lib.espeak_TextToPhonemes.restype = c.c_char_p
        lib.espeak_Synth.argtypes = [c.c_char_p, c.c_size_t, c.c_uint, c.c_int, c.c_uint, c.c_uint,
                                    c.POINTER(c.c_uint), c.c_void_p]
        self.rate = lib.espeak_Initialize(SYNCHRONOUS_RETRIEVAL, 0, data.encode(), DONT_EXIT)
        _require(self.rate == 22050 and c.sizeof(c.c_short) == 2 and sys.byteorder == "little")
        self.raw = bytearray()
        self.failed = False
        self.callback = CALLBACK(self._receive)
        lib.espeak_SetSynthCallback(self.callback)

    def _receive(self, samples: Any, count: int, _events: Any) -> int:
        if not samples:
            return 0
        if count < 0 or len(self.raw) + count * 2 > self.rate * 2 * 60:
            self.failed = True
            return 1
        self.raw.extend(c.string_at(samples, count * 2))
        return 0

    def read(self, language: str, text: str, side: int) -> dict:
        label, expected = VOICES[language][side]
        _require(0 < len(text) < 2048 and "\x00" not in text)
        lib = self.lib
        _require(lib.espeak_SetVoiceByName(label.encode()) == 0)
        voice = lib.espeak_GetCurrentVoice()
        _require(bool(voice) and voice.contents.identifier == expected.encode())
        _require(lib.espeak_SetParameter(1, RATES[0], 0) == 0)
        raw = text.encode("utf-8")
        pointer = c.pointer(c.c_char_p(raw))
        clauses = []
        for _ in range(len(text) + 2):
            if not pointer.contents.value:
                break
            fragment = lib.espeak_TextToPhonemes(pointer, CHARS_UTF8, 2)
            if fragment:
                clauses.append(fragment.decode("utf-8"))
        _require(not pointer.contents.value and bool(clauses))
        audio = []
        for speed in RATES:
            self.raw.clear()
            self.failed = False
            _require(lib.espeak_SetParameter(1, speed, 0) == 0)
            _require(lib.espeak_Synth(raw, len(raw) + 1, 0, 1, 0, CHARS_UTF8, None, None) == 0)
            _require(not self.failed and len(self.raw) > self.rate and any(self.raw))
            audio.append(base64.b64encode(self.raw).decode("ascii"))
        return {"name": expected, "rate": self.rate, "ipa": " ".join(clauses), "pcm": audio}


def main() -> int:
    from importlib import import_module

    loader = import_module("espeakng_loader")
    rows = json.load(sys.stdin)
    _require(isinstance(rows, list) and 1 <= len(rows) <= 5)
    reader = SyntheticReadings(str(loader.get_library_path()), str(loader.get_data_path()))
    result = [[reader.read(row["language"], row["text"], i) for i in (0, 1)] for row in rows]
    json.dump(result, sys.stdout)
    return 0


if __name__ == "__main__":
    sys.exit(main())
