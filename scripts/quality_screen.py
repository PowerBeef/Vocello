#!/usr/bin/env python3
"""Paired machine screens for the quality remediation (RF-50).

Nobody listens to Vocello's output, so a change that alters samples is decided
by a screen: the same takes generated under two arms that differ in one thing,
scored by the same models, and compared take by take under a rule recorded
before the takes exist. The calibration lane (`macos_test.sh qc-takes`) is not
that screen: it passes when scoring fails, no lane of it measures both who is
speaking and what was said, it drops refused takes from its averages, and two
arms share one data directory (the audit of 2026-11-11). This tool is built
around those defects:

- every arm runs in its own data directory, so no prompt or cache made by one
  arm can serve another;
- every planned take has an outcome, and a take that was refused or failed
  counts against its arm instead of leaving the average;
- identity is the PCM digest (a WAV's bytes carry its creation time);
- both ASR families score every generated take. Reference and long-form
  screens also require the speaker model. Cached results must match the
  audio, variant and runner identity.
- the edit rate is a true one (substitutions, deletions and insertions over the
  reference length), per family;
- an arm records what it was: its environment overrides, the executable's
  digest and the commit.

    plan     write the take plan of a screen (deterministic; `--seed-set` gives
             the same takes other seeds, for the noise floor)
    run      generate one arm of a plan
    score    score an arm
    compare  compare two arms: `--expect identical` for a determinism check,
             `--expect noise` to report the floor, `--rule NAME` to decide

Run it with the repository's Python after `scripts/build.sh cli-optimized`.
Arms, audio and transcripts stay under `build/artifacts`; nothing here is
benchmark-history evidence.
"""

from __future__ import annotations

import argparse
from collections.abc import Callable
from contextlib import contextmanager
import hashlib
import json
import math
import os
import random
import subprocess
import sys
import unicodedata
import wave
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))

from lib import quality_parity as parity  # noqa: E402
from qc import project_evidence  # noqa: E402
from telemetry_overhead import (  # noqa: E402
    DEBUG_ROOT, RESEARCH_MODELS_ROOT, ROOT, SHIPPED_CONTRACT, STOCK_CONTRACT, managed_output_path, pcm_digest,
)

SCHEMA_VERSION = 1
CONFIG = ROOT / "config/quality-screens.json"
SCRIPT_POOL = ROOT / "config/audio-qc-script-pool.json"
CORPORA = ROOT / "build/cache/audio-qc-corpora"
ASR_MODELS = ("asr.qwen3-asr-1.7b", "asr.whisper-large-v3")
SPEAKER_MODEL = "speaker.redimnet2-plus"
# Compared by character: no spaces between words, or spacing that varies.
CHARACTER_LANGUAGES = {"chinese", "japanese", "korean"}
# Written without spaces: their sentences join with no separator.
UNSPACED_LANGUAGES = {"chinese", "japanese"}
# The late part of a take starts here: the speech tokenizer decoder attends
# over 72 frames at 12.5 Hz (5.76 s), so a speaker window that starts at 6 s
# lies wholly past what a frame near the start can see (RF-54).
LATE_FROM_SECONDS = 6.0
PASS_THROUGH_PREFIXES = ("MLX_", "QWENVOICE_", "QVOICE_")
BOOTSTRAP_RESAMPLES = 2_000


class ScreenError(Exception):
    pass


def sha256_text(text: str) -> str:
    return hashlib.sha256(text.encode("utf-8")).hexdigest()


def sha256_file(path: Path) -> str:
    digest = hashlib.sha256()
    with open(path, "rb") as handle:
        for block in iter(lambda: handle.read(1 << 20), b""):
            digest.update(block)
    return digest.hexdigest()


def read_json(path: Path):
    return json.loads(path.read_text(encoding="utf-8"))


def write_json(path: Path, value) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    temporary = path.with_suffix(path.suffix + ".tmp")
    temporary.write_text(json.dumps(value, indent=1, ensure_ascii=False) + "\n", encoding="utf-8")
    os.replace(temporary, path)


def load_screen(name: str, config: dict | None = None) -> dict:
    loaded: dict = config if config is not None else read_json(CONFIG)
    screen = (loaded.get("screens") or {}).get(name)
    if not screen:
        raise ScreenError(f"no screen named '{name}' in {CONFIG.name}")
    if original := screen.get("diagnosticOf"):
        source = loaded["screens"].get(original) or {}
        if original != "long-form" or source.get("kind") != "long-form" or source.get("diagnosticOf"):
            raise ScreenError("the Korean probe needs the original long-form population")
        screen = {**source, **screen, "strata": {"custom-korean": source["strata"]["custom-korean"]},
                  "sourceScreen": dict(source, name=original)}
    if original := screen.get("parityOf"):
        source = loaded["screens"].get(original) or {}
        if (not (source.get("kind") == "clone" or source.get("longForm") == "never")
                or source.get("parityOf") or not screen.get("rules", {}).get("transparent", {}).get("requiresExactOutput")):
            raise ScreenError("an output parity screen needs a single-take population and an exact rule")
        screen = {**source, **screen, "population": original}
    if parent := screen.get("replicateScreen"):
        source = loaded["screens"].get(parent) or {}
        if source.get("kind") != "custom" or source.get("replicateScreen"):
            raise ScreenError("a replicated screen needs an original custom screen")
        screen = {**source, **screen}
    return dict(screen, name=name)


# ---------------------------------------------------------------- plan


def rank(key: str) -> str:
    return sha256_text(key)


def take_seed(screen: dict, seed_set: int, take_id: str) -> int:
    source = screen.get("speakerEnds", {}).get("replay", screen["name"])
    key = f"quality-screen|{source}|v{screen['version']}|seed-set {seed_set}|{take_id}"
    return int(sha256_text(key)[:16], 16) & ((1 << 63) - 1)


def corpus_clips(source: str) -> tuple[Path, list[dict]]:
    manifests = sorted((CORPORA / source).glob("*/extracted/manifest.json"))
    if len(manifests) != 1:
        raise ScreenError(f"the '{source}' corpus is not extracted once under build/cache/audio-qc-corpora")
    return manifests[0].parent, read_json(manifests[0])["clips"]


TRANSCRIPT_FORMS = ("as-given", "unpunctuated")
# Marks a recognizer writes as part of a token even with punctuation off.
KEPT_SIGNS = frozenset("%\u2030&@#/*\\")


def _han_or_kana(character: str) -> bool:
    if not character:
        return False
    code = ord(character)
    return (0x3040 <= code <= 0x30FF or 0x31F0 <= code <= 0x31FF or 0xFF66 <= code <= 0xFF9F
            or 0x3400 <= code <= 0x4DBF or 0x4E00 <= code <= 0x9FFF or 0xF900 <= code <= 0xFAFF
            or 0x20000 <= code <= 0x323AF or 0x3005 <= code <= 0x3007)


def unpunctuated(text: str) -> str:
    """A transcript's words as Apple's on-device recognizer gives them with
    punctuation off (G-15): every punctuation mark removed except an apostrophe
    or hyphen inside a word, a mark between two digits (3.5, 1,000) and the
    signs a number or address carries (% & @ # /); letters, digits, symbols and
    case kept. A mark between two Han or kana characters leaves nothing, any
    other a space, and whitespace is collapsed."""
    out: list[str] = []
    for index, character in enumerate(text):
        if not unicodedata.category(character).startswith("P") or character in KEPT_SIGNS:
            out.append(character)
            continue
        before = text[index - 1] if index > 0 else ""
        after = text[index + 1] if index + 1 < len(text) else ""
        if character in "'\u2019-\u2010" and before.isalnum() and after.isalnum():
            out.append(character)
        elif before.isdigit() and after.isdigit():
            out.append(character)
        elif not (_han_or_kana(before) and _han_or_kana(after)):
            out.append(" ")
    return " ".join("".join(out).split())


def enrolled_transcript(transcript: str, form: str) -> str:
    """The transcript a voice is enrolled with under an arm's transcript form."""
    if form not in TRANSCRIPT_FORMS:
        raise ScreenError(f"transcript form '{form}' is not one of {', '.join(TRANSCRIPT_FORMS)}")
    return unpunctuated(transcript) if form == "unpunctuated" else transcript


def population(screen: dict) -> str:
    """The name references and scripts are drawn under: a screen that varies
    another screen's references (`population`) draws the same ones."""
    return screen.get("population") or screen["name"]


# ---------------------------------------------------------------- channel layouts

CHANNEL_LAYOUTS = ("duplicate", "left-only")
STEREO_REFERENCES = "quality-screen-references"


def stereo_frames(mono: bytes, layout: str) -> bytes:
    """Two-channel 16-bit frames from one channel: the same signal on both
    (a mono recording saved as stereo, the common case), or the signal on the
    left with silence on the right (a microphone on one input). Sample
    values are copied, never recomputed."""
    if layout not in CHANNEL_LAYOUTS:
        raise ScreenError(f"unknown channel layout '{layout}'")
    if len(mono) % 2:
        raise ScreenError("a 16-bit clip has an odd byte count")
    silence = b"\x00\x00"
    out = bytearray()
    for index in range(0, len(mono), 2):
        sample = mono[index:index + 2]
        out += sample + (sample if layout == "duplicate" else silence)
    return bytes(out)


def layout_for(screen: dict, index: int) -> str | None:
    """The channel layout of a screen's index-th reference of a language
    (1-based): alternating, so each language has both."""
    if screen.get("referenceChannels") != "alternate-duplicate-left-only":
        return None
    return CHANNEL_LAYOUTS[(index - 1) % 2]


def two_channel_reference(source: Path, layout: str) -> tuple[Path, str]:
    """The reference as a two-channel WAV, stored by its content digest under
    the managed artifacts, so every plan that asks for it shares one file."""
    with wave.open(str(source), "rb") as handle:
        if handle.getnchannels() != 1 or handle.getsampwidth() != 2:
            raise ScreenError(f"{source.name}: a two-channel layout needs a mono 16-bit source")
        rate = handle.getframerate()
        frames = handle.readframes(handle.getnframes())
    stereo = stereo_frames(frames, layout)
    directory = managed_output_path("QVOICE_ARTIFACTS_MACOS") / STEREO_REFERENCES
    directory.mkdir(parents=True, exist_ok=True)
    temporary = directory / f".partial-{os.getpid()}.wav"
    try:
        with wave.open(str(temporary), "wb") as handle:
            handle.setnchannels(2)
            handle.setsampwidth(2)
            handle.setframerate(rate)
            handle.writeframes(stereo)
    except BaseException:
        temporary.unlink(missing_ok=True)
        raise
    digest = sha256_file(temporary)
    target = directory / f"{digest}.wav"
    os.replace(temporary, target)
    return target, digest


def select_references(screen: dict, language: str, clips_by_source: dict[str, tuple[Path, list[dict]]]) -> list[dict]:
    """One clip per speaker, speakers and clips in hash order; clips at or
    above the preferred length first, so short ones fill in only where a
    corpus has nothing longer."""
    minimum, preferred, maximum = screen["referenceSeconds"]
    candidates = []
    for source in screen["languages"][language]:
        root, clips = clips_by_source[source]
        for clip in clips:
            if clip.get("language") != language or not (clip.get("text") or "").strip() or not clip.get("speaker"):
                continue
            if clip.get("clippedSamples") or not minimum <= clip["durationSeconds"] <= maximum:
                continue
            candidates.append(dict(clip, source=source, path=str(root / clip["wavPath"])))
    by_speaker: dict[str, list[dict]] = {}
    for clip in candidates:
        by_speaker.setdefault(f"{clip['source']}/{clip['speaker']}", []).append(clip)
    chosen = []
    for speaker, clips in by_speaker.items():
        clips.sort(key=lambda clip: (clip["durationSeconds"] < preferred, rank(f"{population(screen)}|clip|{clip['clipID']}")))
        chosen.append((clips[0]["durationSeconds"] < preferred, rank(f"{population(screen)}|speaker|{speaker}"), clips[0]))
    chosen.sort(key=lambda item: item[:2])
    references = [item[2] for item in chosen[: screen["referencesPerLanguage"]]]
    if len(references) < screen["referencesPerLanguage"]:
        raise ScreenError(f"{language}: only {len(references)} eligible reference speakers")
    return references


def select_scripts(screen: dict, pool: list[dict], language: str, reference_key: str, count: int) -> list[dict]:
    """`count` scripts in hash order. A screen with `sentencesPerTake` N joins
    N pool sentences into each script, in that order, so its takes run long
    enough for what only acts late in a take; one sentence is the default."""
    per_take = screen.get("sentencesPerTake", 1)
    entries = [entry for entry in pool if entry["language"] == language and entry["split"] == screen["scriptSplit"]]
    entries.sort(key=lambda entry: rank(f"{population(screen)}|script|{reference_key}|{entry['id']}"))
    if len(entries) < count * per_take:
        raise ScreenError(f"{language}: the script pool holds fewer than {count * per_take} scripts")
    if per_take == 1:
        return entries[:count]
    return [joined_script(entries[index * per_take:(index + 1) * per_take], language) for index in range(count)]


def joined_script(entries: list[dict], language: str) -> dict:
    separator = "" if language in UNSPACED_LANGUAGES else " "
    return {"id": "+".join(entry["id"] for entry in entries), "language": language,
            "text": separator.join(entry["text"] for entry in entries)}


def build_plan(screen: dict, seed_set: int, languages: list[str] | None = None,
               variations: list[str] | None = None) -> dict:
    if screen.get("diagnosticOf"):
        if languages or variations:
            raise ScreenError("the Korean probe always uses the full registered block")
        return korean_plan(screen, seed_set)
    if screen.get("kind") == "long-form":
        return build_long_form_plan(screen, seed_set, languages, variations)
    if variations:
        raise ScreenError("--variations applies to a long-form screen")
    if screen.get("kind") == "custom":
        return build_custom_plan(screen, seed_set, languages)
    if screen.get("kind") != "clone":
        raise ScreenError(f"screen kind '{screen.get('kind')}' is not implemented")
    pool = read_json(SCRIPT_POOL)["entries"]
    selected = languages or list(screen["languages"])
    unknown = [language for language in selected if language not in screen["languages"]]
    if unknown:
        raise ScreenError(f"not in the screen: {', '.join(unknown)}")
    sources = {source for language in selected for source in screen["languages"][language]}
    clips_by_source = {source: corpus_clips(source) for source in sorted(sources)}
    voices, takes = [], []
    for language in selected:
        for index, clip in enumerate(select_references(screen, language, clips_by_source), start=1):
            voice = f"screen-{language}-{index:02d}"
            transcript = " ".join(unicodedata.normalize("NFC", clip["text"]).split())
            entry = {"voice": voice, "language": language, "clipID": clip["clipID"], "source": clip["source"],
                     "audio": clip["path"], "audioSHA256": clip["wavSHA256"],
                     "seconds": clip["durationSeconds"], "sampleRate": clip["sampleRate"], "transcript": transcript}
            layout = layout_for(screen, index)
            if layout:
                path, digest = two_channel_reference(Path(clip["path"]), layout)
                entry.update(audio=str(path), audioSHA256=digest, channelLayout=layout,
                             monoAudio=clip["path"], monoAudioSHA256=clip["wavSHA256"])
            voices.append(entry)
            other = screen["crossLanguage"].get(language, screen["crossLanguage"]["default"])
            scripts = [(language, script) for script in
                       select_scripts(screen, pool, language, clip["clipID"], screen["scriptsPerReference"])]
            scripts += [(other, script) for script in
                        select_scripts(screen, pool, other, clip["clipID"], screen["crossLanguageScripts"])]
            for script_language, script in scripts:
                take_id = f"{voice}--{script['id']}"
                takes.append({"takeID": take_id, "voice": voice, "referenceLanguage": language,
                              "language": script_language, "crossLanguage": script_language != language,
                              "scriptID": script["id"], "text": script["text"], "seed": take_seed(screen, seed_set, take_id)})
    plan = {"schemaVersion": SCHEMA_VERSION, "screen": screen["name"], "screenVersion": screen["version"],
            "mode": screen["mode"], "variant": screen["variant"], "seedSet": seed_set, "voices": voices, "takes": takes}
    plan["planSHA256"] = sha256_text(json.dumps(plan, sort_keys=True, ensure_ascii=False))
    return plan


def korean_plan(screen: dict, seed_set: int) -> dict:
    """Two readings per project. Preserve the long-form seeds before making row IDs unique."""
    rule = screen["rules"]["reset"]
    blocks = screen["blocks"]
    sets = [s for block in blocks.values() for s in block]
    if (not rule.get("recorded") or seed_set not in (rule["seedSet"], rule["noiseSeedSet"])
            or len(sets) != len(set(sets)) or len(sets) != 4):
        raise ScreenError("use the registered, disjoint Korean seed blocks")
    sources = [build_long_form_plan(screen["sourceScreen"], seed, ["custom-korean"])
               for seed in blocks[str(seed_set)]]
    if (len(sources) != 2 or not same_takes_other_seeds(*sources) or len(sources[0]["takes"]) != 4
            or any(src["planSHA256"] != screen["sourcePlanSHA256"][str(src["seedSet"])] for src in sources)):
        raise ScreenError("Korean script, ordering, speaker or seed drift")
    takes = [dict(take, takeID=f"{take['takeID']}--r{n}", replicate=n)
             for n, source in enumerate(sources, 1) for take in source["takes"]]
    plan = {k: v for k, v in sources[0].items() if k != "planSHA256"}
    plan.update(screen=screen["name"], screenVersion=screen["version"], takes=takes,
                designSHA256=sha256_text(json.dumps(screen["rules"], sort_keys=True)))
    plan["planSHA256"] = sha256_text(json.dumps(plan, sort_keys=True, ensure_ascii=False))
    return plan


def build_long_form_plan(screen: dict, seed_set: int, strata: list[str] | None = None,
                         variations: list[str] | None = None) -> dict:
    """Long-form projects (RF-50): per stratum, `projectsPerStratum` scripts of
    `sentencesPerProject` pool sentences, each run once per variation with the
    same script (Expressive only since RF-58). A project, not a take, is the
    unit the interval resamples (its `voice`)."""
    pool = read_json(SCRIPT_POOL)["entries"]
    selected = strata or list(screen["strata"])
    unknown = [name for name in selected if name not in screen["strata"]]
    if unknown:
        raise ScreenError(f"not in the screen: {', '.join(unknown)}")
    per, count = screen["sentencesPerProject"], screen["projectsPerStratum"]
    if screen.get("longForm", "always") not in LONG_FORM_ROUTES:
        raise ScreenError(f"longForm must be one of {', '.join(LONG_FORM_ROUTES)}")
    retired = [name for name in screen["variations"] if name != "expressive"]
    if retired:
        # The CLI samples every take as Expressive since RF-58, so such a take
        # would carry a label it was not generated under.
        raise ScreenError(f"retired variation (RF-58): {', '.join(retired)}")
    unknown_variations = [name for name in variations or [] if name not in screen["variations"]]
    if unknown_variations:
        raise ScreenError(f"not a variation of the screen: {', '.join(unknown_variations)}")
    takes = []
    for name in selected:
        stratum = screen["strata"][name]
        language, mode = stratum["language"], stratum["mode"]
        voices = stratum["speakers"] if mode == "custom" else stratum["voiceBriefs"]
        # "all" draws from both halves of the pool: a project needs more
        # sentences than one half holds.
        entries = [entry for entry in pool if entry["language"] == language
                   and screen["scriptSplit"] in ("all", entry["split"])]
        entries.sort(key=lambda entry: rank(f"{population(screen)}|{name}|script|{entry['id']}"))
        if len(entries) < per * count:
            raise ScreenError(f"{name}: the script pool holds fewer than {per * count} {language} scripts")
        for index in range(count):
            script = joined_script(entries[index * per:(index + 1) * per], language)
            project = f"{name}-{index + 1:02d}"
            voice = voices[index % len(voices)]
            for variation in screen["variations"]:
                if variations and variation not in variations:
                    continue
                take_id = f"{project}--{variation}"
                take = {"takeID": take_id, "voice": project, "stratum": name, "mode": mode, "language": language,
                        "variation": variation, "scriptID": script["id"], "text": script["text"],
                        "seed": take_seed(screen, seed_set, take_id)}
                take["speaker" if mode == "custom" else "voiceBrief"] = voice
                takes.append(take)
    plan = {"schemaVersion": SCHEMA_VERSION, "screen": screen["name"], "screenVersion": screen["version"],
            "kind": "long-form", "variant": screen["variant"], "seedSet": seed_set, "voices": [], "takes": takes}
    if "longForm" in screen:
        # Written only when a screen sets it, so earlier plans keep their digests.
        plan["longForm"] = screen["longForm"]
    plan["planSHA256"] = sha256_text(json.dumps(plan, sort_keys=True, ensure_ascii=False))
    return plan


# How a long-form screen's takes are routed: `always` plans each script into
# segments as the apps route long text; `never` asks for one take of the whole
# script, a single Built-in Voice or Voice Design take (the `single` screen).
LONG_FORM_ROUTES = ("always", "never")


def short_sentence_candidates(lines: list[str], language: str, maximum_words: int) -> list[tuple[str, str]]:
    """Sentences that pass every rule of the script pool but its length window
    and hold one to `maximum_words` words: short, well-formed scripts of the
    kind a person types to try a voice (D6). (line id, text), one per
    normalized text, in line order."""
    import audio_qc_script_pool as pool  # imported late: only a custom plan reads sentences
    numbered = [(number, line) for number, line in enumerate(lines, start=1) if line.strip()]
    names = pool.name_lexicon([line for _number, line in numbered], language)
    unique: dict[str, tuple[str, str]] = {}
    for number, line in numbered:
        if pool.text_rejection(line, language, names) != "lengthWindow":
            continue
        if not 1 <= len(pool.normalized_units(line, language)) <= maximum_words:
            continue
        unique.setdefault(pool.normalized_text(line, language), (f"cv-{language}-{number}", line))
    return list(unique.values())


def short_sentences(language: str, maximum_words: int) -> list[tuple[str, str]]:
    """`short_sentence_candidates` over the pinned Common Voice file the
    script pool is drawn from (config/audio-qc-script-pool-sources.json)."""
    import audio_qc_script_pool as pool
    sources = read_json(pool.SOURCES_PATH)
    pins = {entry["language"]: entry for entry in sources["languages"]}
    if language not in pins:
        raise ScreenError(f"{language}: no pinned sentence file")
    try:
        lines = pool.read_source_lines(pool.source_directory(sources) / pins[language]["path"], pins[language])
    except pool.ScriptPoolError as error:
        raise ScreenError(str(error)) from None
    return short_sentence_candidates(lines, language, maximum_words)


def replicated_plan(screen: dict, seed_set: int, languages: list[str] | None) -> dict:
    """Repeat each original script at registered seeds without changing its bootstrap cluster."""
    pairs = screen["seedPairs"]
    if (seed_set not in (1, 2) or not pairs or any(len(pair) != 2 for pair in pairs)
            or any(type(n) is not int or n < 1 for pair in pairs for n in pair)
            or len({n for pair in pairs for n in pair}) != 2 * len(pairs)):
        raise ScreenError("replication requires seed set 1 or 2 and disjoint seed pairs")
    original = load_screen(screen["replicateScreen"])
    source = build_custom_plan(original, pairs[0][seed_set - 1], languages)
    takes = []
    for panel, pair in enumerate(pairs, 1):
        # The source take ID is the cluster key (voice). Only the output ID
        # varies. Repeated readings of a script are not independent scripts.
        for take in source["takes"]:
            seed = take_seed(original, pair[seed_set - 1], take["takeID"])
            takes.append(dict(take, replicate=panel, takeID=f"r{panel}-{take['takeID']}", seed=seed))
    plan: dict = dict(source, screen=screen["name"], screenVersion=screen["version"], seedSet=seed_set, takes=takes)
    del plan["planSHA256"]
    plan["planSHA256"] = sha256_text(json.dumps(plan, sort_keys=True, ensure_ascii=False))
    return plan


def build_custom_plan(screen: dict, seed_set: int, languages: list[str] | None = None) -> dict:
    """Single Built-in Voice takes. D6 uses short sentences. The punctuation
    screen uses a pinned subset of the existing calibration pool, with the
    hash count recorded on each take. Each script is one cluster."""
    if screen.get("replicateScreen"):
        return replicated_plan(screen, seed_set, languages)
    order = list(screen["languages"])
    selected = languages or order
    unknown = [language for language in selected if language not in order]
    if unknown:
        raise ScreenError(f"not in the screen: {', '.join(unknown)}")
    if len(selected) != len(set(selected)):
        raise ScreenError("duplicate custom-screen language")
    count, speakers = screen["scriptsPerLanguage"], screen["speakers"]
    lengths = screen.get("hashRunLengths")
    if lengths is not None:
        if (not lengths or count % len(lengths) or any(type(n) is not int or n < 0 for n in lengths)
                or 0 not in lengths or not any(n >= 2 for n in lengths)):
            raise ScreenError("hash runs require complete cycles with repeated signs and plain controls")
        pool = [entry for entry in read_json(SCRIPT_POOL)["entries"]
                if entry["split"] == screen["scriptSplit"] and "#" not in entry["text"]
                and screen["minimumWords"] <= len(entry["text"].split()) <= screen["maximumWords"]]
    takes = []
    for language in selected:
        if lengths is None:
            candidates = short_sentences(language, screen["maximumWords"])
        else:
            candidates = [(entry["id"], entry["text"]) for entry in pool if entry["language"] == language]
        candidates.sort(key=lambda candidate: rank(f"{screen['name']}|{language}|script|{candidate[0]}"))
        if len(candidates) < count:
            raise ScreenError(f"{language}: fewer than {count} short sentences")
        offset = order.index(language)
        for index, (script_id, text) in enumerate(candidates[:count]):
            take_id = f"{language}-{index + 1:02d}"
            run_length = lengths[index % len(lengths)] if lengths is not None else None
            if run_length:
                text = "#" * run_length + " " + text
            request_language = screen["requestLanguage"]
            takes.append({"takeID": take_id, "voice": take_id, "mode": "custom", "language": language,
                          "requestLanguage": language if request_language == "script" else request_language,
                          **({"hashRunLength": run_length} if run_length is not None else {}),
                          "speaker": speakers[(index + offset) % len(speakers)], "scriptID": script_id,
                          "text": text, "seed": take_seed(screen, seed_set, take_id)})
    plan = {"schemaVersion": SCHEMA_VERSION, "screen": screen["name"], "screenVersion": screen["version"],
            "kind": "custom", "mode": "custom", "variant": screen["variant"], "seedSet": seed_set, "voices": [],
            "takes": takes}
    plan["planSHA256"] = sha256_text(json.dumps(plan, sort_keys=True, ensure_ascii=False))
    return plan


def long_form_command(vocello: Path, plan: dict, take: dict, wav: Path, common: list[str]) -> list[str]:
    voice = ["--speaker", take["speaker"]] if take["mode"] == "custom" else ["--voice-brief", take["voiceBrief"]]
    return [str(vocello), "generate", "--mode", take["mode"], "--variant", plan["variant"], *voice,
            "--text", take["text"], "--language", take["language"], "--seed", str(take["seed"]),
            "--variation", take["variation"], "--long-form", plan.get("longForm", "always"), "--out", str(wav), *common]


def segment_summary(result: dict) -> dict:
    """What a project's segments say: how many, how each ended, and how many
    passed with Fast QC warnings (a refused segment fails the project)."""
    segments = result.get("longFormSegments") or []
    reasons: dict[str, int] = {}
    for segment in segments:
        reason = segment.get("finishReason") or "unknown"
        reasons[reason] = reasons.get(reason, 0) + 1
    return {"count": len(segments), "finishReasons": dict(sorted(reasons.items())),
            "warned": sum(bool(segment.get("qcWarnings")) for segment in segments),
            "warnings": sorted({warning for segment in segments for warning in segment.get("qcWarnings") or []}),
            "longestSeconds": max((segment.get("durationSeconds") or 0 for segment in segments), default=0)}


# ---------------------------------------------------------------- run


def parse_overrides(values: list[str]) -> dict[str, str]:
    overrides: dict[str, str] = {}
    for value in values:
        name, separator, setting = value.partition("=")
        if not separator or not name.startswith(PASS_THROUGH_PREFIXES):
            raise ScreenError(f"--env takes KEY=VALUE with a {', '.join(PASS_THROUGH_PREFIXES)} key: {value!r}")
        overrides[name] = setting
    return overrides


def plan_for_variant(plan: dict, variant: str | None) -> tuple[dict, str | None]:
    """The plan an arm runs: the screen's own, or the same takes on another
    installed variant of the model (`run --variant`), which the arm records.
    The plan's digest is unchanged: the takes are the same."""
    if variant is None or variant == plan["variant"]:
        return plan, None
    return dict(plan, variant=variant), variant


def require_variant_offered(contract_path: Path, variant: str) -> None:
    """RF-59: the shipped contract offers one package per mode, and the CLI runs a retired
    `--variant quality` on that one model with only a warning; an arm must never measure another
    model than it names, so it refuses a package its contract does not offer."""
    contract = json.loads(contract_path.read_text(encoding="utf-8"))
    for model in contract.get("models", []):
        offered = {variant_entry.get("id") for variant_entry in model.get("variants", [])
                   if "macOS" in variant_entry.get("platforms", [])}
        if variant not in offered:
            raise ScreenError(
                f"{contract_path.name} offers no '{variant}' package for {model.get('id')}; "
                "the 3.0 Speed and Quality packages run with --stock"
            )


def git_value(*arguments: str) -> str:
    completed = subprocess.run(["git", *arguments], cwd=ROOT, text=True, capture_output=True, check=False)
    if completed.returncode:
        raise ScreenError("cannot verify the source checkpoint")
    return completed.stdout.strip()


def invoke(command: list[str], environment: dict[str, str]) -> tuple[int, dict]:
    """Runs one `vocello --json` command; its one JSON document is the answer
    whether it succeeded or not."""
    completed = subprocess.run(command, env=environment, text=True, capture_output=True, check=False)
    for stream in (completed.stdout, completed.stderr):
        for line in reversed(stream.strip().splitlines()):
            if line.startswith("{"):
                try:
                    return completed.returncode, json.loads(line)
                except json.JSONDecodeError:
                    continue
    return completed.returncode, {}


def outcome_of(code: int, document: dict) -> tuple[str, str | None]:
    """generated, refused (Fast QC or the generation limit: the engine made a
    take it would not publish) or failed (anything else)."""
    if code == 0 and document.get("ok"):
        return "generated", None
    error = document.get("error")
    error = error if isinstance(error, dict) else {}
    detail = error.get("detail")
    reason = (detail.get("reason") if isinstance(detail, dict) else None) or error.get("code") or f"exit {code}"
    limit = error.get("code") == "generation_failed" and reason == "generation.incomplete"
    return ("refused" if error.get("code") == "qc_rejected" or limit else "failed"), reason


def require_screen_build(vocello: Path, arm: dict) -> dict:
    from lib.build_provenance import ProvenanceError, load_build_provenance

    binary = vocello.resolve()
    try:
        receipt = load_build_provenance(binary.with_name(binary.name + ".provenance.json"), platform="macos",
                                        executed_sha256=arm["executableSHA256"])
    except ProvenanceError as error:
        raise ScreenError("screen requires the current scripts/build.sh cli-optimized receipt") from error
    if (receipt.get("producer") != "scripts/build.sh cli-optimized" or receipt.get("optimization") != "-O"
            or receipt.get("gitRevision") != arm["commit"] or not arm["commit"] or arm["dirtyPaths"]
            or receipt.get("executable") != binary):
        raise ScreenError("build the optimized CLI at the clean screen checkpoint")
    arm["optimization"] = receipt["optimization"]
    return receipt


def require_parity_plan(screen: dict, plan: dict) -> None:
    rule = screen["rules"]["transparent"]
    if (not rule.get("recorded") or plan["seedSet"] not in (rule["seedSet"], rule["noiseSeedSet"])
            or plan != build_plan(screen, plan["seedSet"])):
        raise ScreenError("parity requires a complete registered population and seed set")
    if supplement := screen.get("speakerEnds"):
        pilot = load_screen(supplement["replay"])
        if (pilot["name"] != "metal4-parity-single" or supplement["seconds"] != 2
                or plan["takes"] != build_plan(pilot, plan["seedSet"])["takes"]):
            raise ScreenError("the endpoint replication needs every original take and seed")


def verify_arm_end(arm: dict, vocello: Path) -> None:
    """A complete arm cannot span two checkpoints or executables."""
    if arm.get("optimization") and (arm["commit"] != git_value("rev-parse", "HEAD")
                                    or git_value("status", "--porcelain")
                                    or arm["executableSHA256"] != sha256_file(vocello.resolve())):
        raise ScreenError("build or checkout changed while generating")


def run_arm(args: argparse.Namespace) -> Path:
    plan_path = Path(args.plan)
    plan = checked_plan(plan_path)
    arm_dir = plan_path.parent / "arms" / args.arm
    if arm_dir.exists():
        raise ScreenError(f"arm '{args.arm}' already exists; an arm is never regenerated in place")
    vocello = Path(args.vocello) if args.vocello else managed_output_path("QVOICE_BUILD_ROOT") / "vocello"
    if not vocello.exists():
        raise ScreenError(f"{vocello} is missing; run scripts/build.sh cli-optimized")
    overrides = parse_overrides(args.env or [])
    plan, variant = plan_for_variant(plan, getattr(args, "variant", None))
    transcript_form = getattr(args, "transcript_form", None) or "as-given"
    enrolled_transcript("", transcript_form)
    if transcript_form != "as-given" and plan.get("kind") in ("long-form", "custom"):
        raise ScreenError("--transcript-form applies to a screen with references")
    stock = bool(getattr(args, "stock", False))
    if stock and (getattr(args, "models_root", None) or getattr(args, "manifest", None)):
        raise ScreenError("--stock names its own model root and contract")
    if getattr(args, "models_root", None):
        models = Path(args.models_root).resolve()
    else:
        models = RESEARCH_MODELS_ROOT if stock else DEBUG_ROOT / "models"
    if not models.exists():
        hint = "move the 3.0 packages there (docs/reference/qc.md)" if stock else "run scripts/macos_test.sh models ensure"
        raise ScreenError(f"the model root {models} is missing; {hint}")
    # Worker management belongs to this driver. Never send inherited host
    # diagnostic switches to the child or attribute them to the planned arm.
    environment = {key: value for key, value in os.environ.items() if not key.startswith(PASS_THROUGH_PREFIXES)}
    environment.update(overrides)
    environment["QWENVOICE_DEBUG"] = "1"
    arm = {"schemaVersion": SCHEMA_VERSION, "arm": args.arm, "planSHA256": plan["planSHA256"],
           "environment": overrides, "executableSHA256": sha256_file(vocello.resolve()),
           "commit": git_value("rev-parse", "HEAD"), "dirtyPaths": len(git_value("status", "--porcelain").splitlines())}
    if variant:
        arm["variant"] = variant
    if transcript_form != "as-given":
        arm["transcriptForm"] = transcript_form
    if getattr(args, "manifest", None):
        manifest: Path | None = Path(args.manifest).resolve()
    else:
        manifest = STOCK_CONTRACT if stock else None
    require_variant_offered(manifest or SHIPPED_CONTRACT, plan["variant"])
    if stock:
        arm["stock"] = True
    if manifest:
        # A development or stock contract (a built hybrid, RF-55; the 3.0 packages, RF-59): its
        # digest names the models the arm ran.
        arm.update(manifest=manifest.name, manifestSHA256=sha256_file(manifest), modelsRoot=str(models))
    screen = load_screen(plan["screen"])
    if screen.get("diagnosticOf"):
        if (variant or manifest or getattr(args, "models_root", None) or plan != build_plan(screen, plan["seedSet"])):
            raise ScreenError("the Korean probe requires all original requests on the shipped contract")
        require_screen_build(vocello, arm)
        require_korean_arm(screen, plan, arm, plan_path.parent, getattr(args, "paired_run", None))
    elif screen.get("parityOf"):
        require_parity_plan(screen, plan)
        if (overrides or variant or manifest or getattr(args, "models_root", None)
                or transcript_form != "as-given"):
            raise ScreenError("parity requires the shipped model, original transcript and no extra overrides")
        arm["parity"] = parity.context(screen, require_screen_build(vocello, arm))
        overrides[parity.SWITCH] = "1"
        environment.update(overrides)
    elif screen.get("noisePopulation"):
        if overrides or variant or manifest:
            raise ScreenError("this screen uses the shipped contract and no overrides")
        require_screen_build(vocello, arm)
    data_dir = arm_dir / "data"
    data_dir.mkdir(parents=True)
    (arm_dir / "wav").mkdir()
    (data_dir / "models").symlink_to(models.resolve(), target_is_directory=True)
    write_json(arm_dir / "arm.json", arm)
    common = ["--data-dir", str(data_dir), "--json", "--quiet", "--no-input",
              *(["--manifest", str(manifest)] if manifest else [])]
    if plan.get("kind") == "long-form":
        return run_long_form_arm(args, plan, arm, arm_dir, vocello, environment, common)
    if plan.get("kind") == "custom":
        return run_custom_arm(args, plan, arm, arm_dir, vocello, environment, common)

    # A reference that is not the file the plan was made from would fail or
    # change its voice's takes, and the arm would carry the blame.
    for voice in plan["voices"]:
        if not Path(voice["audio"]).is_file() or sha256_file(Path(voice["audio"])) != voice["audioSHA256"]:
            raise ScreenError(f"{voice['voice']}: the reference is missing or not the one the plan names; plan again")
    enrolled: dict[str, str | None] = {}
    for voice in plan["voices"]:
        code, document = invoke([
            str(vocello), "voices", "enroll", "--name", voice["voice"], "--audio", voice["audio"],
            "--transcript", enrolled_transcript(voice["transcript"], transcript_form), "--language", voice["language"],
            "--on-warnings", "keep", "--confirm-consent", *common], environment)
        enrolled[voice["voice"]] = None if code == 0 and document.get("ok") else (
            (document.get("error") or {}).get("code") or f"exit {code}")

    rows = []
    for index, take in enumerate(plan["takes"], start=1):
        if "parity" in arm:
            parity.preserve_records(arm_dir, index)
        row = {"takeID": take["takeID"], "seed": take["seed"]}
        if enrolled[take["voice"]] is not None:
            row.update(outcome="failed", reason=f"voice not enrolled ({enrolled[take['voice']]})")
        else:
            wav = arm_dir / "wav" / f"{take['takeID']}.wav"
            code, document = invoke([
                str(vocello), "generate", "--mode", plan["mode"], "--variant", plan["variant"],
                "--voice", take["voice"], "--confirm-consent", "--text", take["text"], "--seed", str(take["seed"]),
                "--long-form", "never", "--out", str(wav), *common], environment)
            outcome, reason = outcome_of(code, document)
            row.update(outcome=outcome, reason=reason)
            if outcome == "generated":
                if not wav.is_file():
                    row.update(outcome="failed", reason="no output file")
                else:
                    result = document["result"]
                    quality = result.get("audioQC") or {}
                    row.update(wav=str(wav.relative_to(arm_dir)), pcmSHA256=pcm_digest(wav),
                               generationID=result.get("generationID"),
                               durationSeconds=result.get("durationSeconds"), finishReason=result.get("finishReason"),
                               wallSeconds=result.get("wallSeconds"),
                               fastQC={key: quality.get(key) for key in (
                                   "verdict", "writtenOutputVerdict", "flags", "trailingSilenceMS", "longestSilenceMS",
                                   "stepBurstPeakCount",
                                   "clickEventCount", "clippedSamples", "rmsDBFS", "instabilityVerdict")})
        rows.append(row)
        if index % 20 == 0 or index == len(plan["takes"]):
            write_json(arm_dir / "takes.json", {"schemaVersion": SCHEMA_VERSION, "arm": args.arm, "takes": rows})
            print(f"{args.arm}: {index}/{len(plan['takes'])} takes", flush=True)
    evidence = arm_evidence(data_dir / "diagnostics/engine/generations.jsonl", rows)
    write_json(arm_dir / "takes.json", {"schemaVersion": SCHEMA_VERSION, "arm": args.arm, "takes": rows})
    counts = {name: sum(row["outcome"] == name for row in rows) for name in ("generated", "refused", "failed")}
    unread = unread_overrides(overrides, evidence["activeOverrideKeys"])
    verify_arm_end(arm, vocello)
    write_json(arm_dir / "arm.json", dict(
        arm, complete=not unread, outcomes=counts, activeOverrideKeys=evidence["activeOverrideKeys"],
        overridesNotRead=unread, voicesNotEnrolled=sum(value is not None for value in enrolled.values())))
    print(json.dumps({"arm": args.arm, "outcomes": counts, "activeOverrideKeys": evidence["activeOverrideKeys"]}))
    if unread:
        raise ScreenError(f"the engine never read {', '.join(unread)}: this arm ran as the control and is not usable")
    return arm_dir


def run_long_form_arm(args: argparse.Namespace, plan: dict, arm: dict, arm_dir: Path, vocello: Path,
                      environment: dict[str, str], common: list[str]) -> Path:
    rows = []
    for index, take in enumerate(plan["takes"], start=1):
        if "parity" in arm:
            parity.preserve_records(arm_dir, index)
        wav = arm_dir / "wav" / f"{take['takeID']}.wav"
        code, document = invoke(long_form_command(vocello, plan, take, wav, common), environment)
        outcome, _ = outcome_of(code, document)
        evidence = project_evidence.capture(wav, document, outcome)
        row = {"takeID": take["takeID"], "seed": take["seed"], "outcome": outcome,
               "reason": evidence["reason"], "exit": code, "evidence": evidence}
        if not evidence["valid"]:
            row.update(outcome="failed", reason="invalid output evidence")
        elif outcome == "generated":
            result = document["result"]
            row.update(wav=str(wav.relative_to(arm_dir)), pcmSHA256=pcm_digest(wav),
                       generationID=result.get("generationID"), durationSeconds=result.get("durationSeconds"),
                       finishReason=result.get("finishReason"), wallSeconds=result.get("wallSeconds"),
                       segments=segment_summary(result))
            if quality := result.get("audioQC"):
                row["fastQC"] = {key: quality.get(key) for key in ("verdict", "writtenOutputVerdict", "flags")}
        rows.append(row)
        write_json(arm_dir / "takes.json", {"schemaVersion": SCHEMA_VERSION, "arm": args.arm, "takes": rows})
        if plan.get("screen") == "long-form-korean-reset" and row["outcome"] == "failed":
            raise ScreenError("Korean project execution failed, retained the partial diagnostic block")
    counts = {kind: sum(row["outcome"] == kind for row in rows) for kind in ("generated", "refused", "failed")}
    # A long-form project's engine rows are its segments; any of them names
    # the keys the engine read.
    active: set[str] = set()
    telemetry = arm_dir / "data/diagnostics/engine/generations.jsonl"
    if "parity" in arm:
        active.update(arm_evidence(telemetry, rows)["activeOverrideKeys"])
        write_json(arm_dir / "takes.json", {"schemaVersion": SCHEMA_VERSION, "arm": args.arm, "takes": rows})
    elif telemetry.is_file():
        for line in telemetry.read_text(encoding="utf-8").splitlines():
            try:
                record = json.loads(line)
            except json.JSONDecodeError:
                continue
            provenance = ((record.get("summary") or {}).get("runEnvironment") or {}).get("runtimeDebugProvenance") or {}
            active.update(provenance.get("activeOverrideKeys") or [])
    unread = unread_overrides(arm["environment"], sorted(active))
    verify_arm_end(arm, vocello)
    write_json(arm_dir / "arm.json", dict(arm, complete=not unread, outcomes=counts, activeOverrideKeys=sorted(active),
                                          projectEvidenceSHA256=sha256_file(arm_dir / "takes.json"),
                                          overridesNotRead=unread))
    print(json.dumps({"arm": args.arm, "outcomes": counts, "activeOverrideKeys": sorted(active)}))
    if unread:
        raise ScreenError(f"the engine never read {', '.join(unread)}: this arm ran as the control and is not usable")
    return arm_dir


def run_custom_arm(args: argparse.Namespace, plan: dict, arm: dict, arm_dir: Path, vocello: Path,
                   environment: dict[str, str], common: list[str]) -> Path:
    """One Built-in Voice take per planned script, each in its own process,
    sent with the plan's request language."""
    rows = []
    telemetry = arm_dir / "data/diagnostics/engine/generations.jsonl"
    for index, take in enumerate(plan["takes"], start=1):
        # The engine trims its log at 8 MiB. Preserve completed panels
        # between processes in the arm's private diagnostics directory.
        if index > 1 and take.get("replicate") != plan["takes"][index - 2].get("replicate"):
            prior = plan["takes"][index - 2]["replicate"]
            archived = telemetry.with_name(f"generations-panel-{prior}.jsonl")
            if not telemetry.is_file() or archived.exists():
                raise ScreenError("unable to preserve each panel's engine log")
            telemetry.rename(archived)
        wav = arm_dir / "wav" / f"{take['takeID']}.wav"
        code, document = invoke([
            str(vocello), "generate", "--mode", "custom", "--variant", plan["variant"], "--speaker", take["speaker"],
            "--text", take["text"], "--language", take["requestLanguage"], "--seed", str(take["seed"]),
            "--long-form", "never", "--out", str(wav), *common], environment)
        outcome, reason = outcome_of(code, document)
        row = {"takeID": take["takeID"], "seed": take["seed"], "outcome": outcome, "reason": reason}
        if outcome == "generated":
            if not wav.is_file():
                row.update(outcome="failed", reason="no output file")
            else:
                result = document["result"]
                quality = result.get("audioQC") or {}
                row.update(wav=str(wav.relative_to(arm_dir)), pcmSHA256=pcm_digest(wav),
                           generationID=result.get("generationID"), durationSeconds=result.get("durationSeconds"),
                           finishReason=result.get("finishReason"), wallSeconds=result.get("wallSeconds"),
                           fastQC={key: quality.get(key) for key in (
                               "verdict", "writtenOutputVerdict", "flags", "trailingSilenceMS",
                               "longestSilenceMS", "rmsDBFS",
                               "instabilityVerdict")})
        rows.append(row)
        if index % 20 == 0 or index == len(plan["takes"]):
            write_json(arm_dir / "takes.json", {"schemaVersion": SCHEMA_VERSION, "arm": args.arm, "takes": rows})
    evidence = arm_evidence(telemetry, rows)
    if arm.get("optimization") and any(
        row["outcome"] == "generated" and not row.get("finalModelLanguage") for row in rows
    ):
        raise ScreenError("incomplete engine receipts for the optimized screen")
    write_json(arm_dir / "takes.json", {"schemaVersion": SCHEMA_VERSION, "arm": args.arm, "takes": rows})
    counts = {kind: sum(row["outcome"] == kind for row in rows) for kind in ("generated", "refused", "failed")}
    unread = unread_overrides(arm["environment"], evidence["activeOverrideKeys"])
    verify_arm_end(arm, vocello)
    write_json(arm_dir / "arm.json", dict(arm, complete=not unread, outcomes=counts,
                                          activeOverrideKeys=evidence["activeOverrideKeys"], overridesNotRead=unread))
    print(json.dumps({"arm": args.arm, "outcomes": counts, "activeOverrideKeys": evidence["activeOverrideKeys"]}))
    if unread:
        raise ScreenError(f"the engine never read {', '.join(unread)}: this arm ran as the control and is not usable")
    return arm_dir


def refresh_evidence(args: argparse.Namespace) -> int:
    """Reads an arm's evidence again from the telemetry it kept. The takes are
    not touched: this only repeats what `run` does after its last take."""
    arm_dir = Path(args.run) / "arms" / args.arm
    arm = read_json(arm_dir / "arm.json")
    rows = read_json(arm_dir / "takes.json")["takes"]
    if ("projectEvidenceSHA256" in arm
            and arm["projectEvidenceSHA256"] != sha256_file(arm_dir / "takes.json")):
        raise ScreenError("project outcomes changed after rendering")
    if "outcomes" not in arm or len(rows) != len(read_json(Path(args.run) / "plan.json")["takes"]):
        raise ScreenError(f"arm '{args.arm}' did not finish generating")
    evidence = arm_evidence(arm_dir / "data/diagnostics/engine/generations.jsonl", rows)
    unread = unread_overrides(arm["environment"], evidence["activeOverrideKeys"])
    write_json(arm_dir / "takes.json", {"schemaVersion": SCHEMA_VERSION, "arm": args.arm, "takes": rows})
    if "projectEvidenceSHA256" in arm:
        arm["projectEvidenceSHA256"] = sha256_file(arm_dir / "takes.json")
    write_json(arm_dir / "arm.json", dict(arm, complete=not unread, overridesNotRead=unread,
                                          activeOverrideKeys=evidence["activeOverrideKeys"]))
    print(json.dumps({"arm": args.arm, "complete": not unread, "activeOverrideKeys": evidence["activeOverrideKeys"],
                      "takesWithReferenceDigest": sum(bool(row.get("referenceAudioDigest")) for row in rows)}))
    return 2 if unread else 0


def arm_evidence(telemetry: Path, rows: list[dict]) -> dict:
    """What the engine's own rows say the arm was: the override keys it read,
    and for each take the digest of the reference audio it was conditioned on.
    An arm is believed from this, not from the environment it was given."""
    # The CLI prints a generation's identifier in lowercase; the engine's row
    # carries it in uppercase.
    by_generation = {row["generationID"].lower(): row for row in rows if row.get("generationID")}
    active: set[str] = set()
    files = sorted(telemetry.parent.glob(f"{telemetry.stem}-panel-*.jsonl"))
    if telemetry.is_file():
        files.append(telemetry)
    for log in files:
        for line in log.read_text(encoding="utf-8").splitlines():
            try:
                record = json.loads(line)
            except json.JSONDecodeError:
                continue
            row = by_generation.get(str(record.get("generationID") or "").lower())
            if row is None:
                continue
            provenance = ((record.get("summary") or {}).get("runEnvironment") or {}).get("runtimeDebugProvenance") or {}
            active.update(provenance.get("activeOverrideKeys") or [])
            receipt = record.get("requestReceipt") or {}
            row["referenceAudioDigest"] = receipt.get("normalizedReferenceAudioDigest")
            # The language the engine sent and the one it detected in the
            # script (absent when detection could not decide).
            if receipt.get("finalModelLanguage") is not None:
                row["finalModelLanguage"] = receipt["finalModelLanguage"]
                row["detectedTargetLanguage"] = receipt.get("detectedTargetLanguage")
            codes = generated_code_count(record)
            if codes is not None:
                row["generatedCodeCount"] = codes
    return {"activeOverrideKeys": sorted(active)}


def generated_code_count(record: dict) -> int | None:
    """The talker's codec frames for a take, from the engine row's own timing
    map (`qwen_generated_code_count`), wherever the row nests it."""
    stack = [record]
    while stack:
        value = stack.pop()
        if isinstance(value, dict):
            if isinstance(value.get("qwen_generated_code_count"), int):
                return value["qwen_generated_code_count"]
            stack.extend(value.values())
        elif isinstance(value, list):
            stack.extend(value)
    return None


def unread_overrides(overrides: dict[str, str], active: list[str]) -> list[str]:
    """The app's own keys that no take reported as read. MLX reads its keys
    itself and the registry cannot see them, so they are not checked."""
    return sorted(name for name in overrides if not name.startswith("MLX_") and name not in active)


# ---------------------------------------------------------------- score


def normalized_units(text: str, language: str) -> list[str]:
    """NFKC, lowercase, punctuation and symbols to spaces; words, or characters
    for the languages compared by character."""
    folded = unicodedata.normalize("NFKC", text).lower()
    cleaned = "".join(" " if unicodedata.category(char)[0] in "PSZC" else char for char in folded)
    if language in CHARACTER_LANGUAGES:
        return [char for char in cleaned if not char.isspace()]
    return cleaned.split()


def edit_distance(reference: list[str], hypothesis: list[str]) -> int:
    previous = list(range(len(hypothesis) + 1))
    for row, expected in enumerate(reference, start=1):
        current = [row]
        for column, heard in enumerate(hypothesis, start=1):
            current.append(min(previous[column] + 1, current[column - 1] + 1,
                               previous[column - 1] + (expected != heard)))
        previous = current
    return previous[-1]


def error_rate(reference_text: str, hypothesis_text: str, language: str) -> float | None:
    reference = normalized_units(reference_text, language)
    if not reference:
        return None
    return edit_distance(reference, normalized_units(hypothesis_text, language)) / len(reference)


def cosine(a: list[float], b: list[float]) -> float:
    norm = math.sqrt(sum(x * x for x in a)) * math.sqrt(sum(x * x for x in b))
    return sum(x * y for x, y in zip(a, b)) / norm if norm else 0.0


def qc_store():
    from qc import store  # scripts/qc; imported late so `plan` and `compare` need no QC tree state
    return store


def scoring_identities(speaker_scored: bool) -> tuple[dict, dict]:
    from qc import models, runtime

    layout = qc_store().Layout()
    registry = {entry["id"]: entry for entry in models.load_registry(layout)}
    required = (*ASR_MODELS, SPEAKER_MODEL) if speaker_scored else ASR_MODELS
    try:
        identities = {key: runtime.runner_identity(layout, registry[key]) for key in required}
    except (KeyError, runtime.RunnerError) as error:
        raise ScreenError("cannot verify the required QC runner identities") from error
    return registry, identities


def scoring_inputs(arm_dir: Path, name: str, plan: dict, takes: dict) -> list[dict]:
    """Derive QC inputs from the verified plan, references and generated files."""
    planned = {take["takeID"]: take for take in plan["takes"]}
    voices = {voice["voice"]: voice for voice in plan["voices"]}
    store = qc_store()
    manifest_takes = []
    for take_id, row in takes.items():
        if row["outcome"] != "generated":
            continue
        take, audio = planned[take_id], arm_dir / row["wav"]
        if pcm_digest(audio) != row.get("pcmSHA256"):
            raise ScreenError(f"{take_id}: generated audio no longer matches the arm")
        voice = voices.get(take["voice"])
        entry = {
            "takeID": take_id, "token": store.take_token(f"{plan['planSHA256'][:12]}-{name}", take_id),
            "audio": str(audio), "audioSHA256": store.audio_sha256(audio), "language": take["language"],
            "text": take["text"], "mode": take.get("mode") or plan["mode"], "voice": take["voice"],
            "cell": plan["screen"], "finishReason": row.get("finishReason"), "seed": row["seed"],
            "family": take["scriptID"]}
        if voice:
            entry.update(reference=voice["audio"], referenceSHA256=store.audio_sha256(Path(voice["audio"])),
                         referenceText=voice["transcript"])
        manifest_takes.append(entry)
    return manifest_takes


def cached_scores(manifest_takes: list[dict], speaker_scored: bool) -> tuple[dict, dict, dict]:
    store = qc_store()
    layout = store.Layout()
    registry, identities = scoring_identities(speaker_scored)

    def result(model: str, take: dict) -> dict:
        key = store.take_variant(registry[model], take)
        value = store.read_result(layout, model, take["audioSHA256"], key, identities[model])
        if value is None:
            raise ScreenError(f"{take['takeID']}: no current {model} result for this audio and runner")
        return value

    scores = {}
    for take in manifest_takes:
        speaker = result(SPEAKER_MODEL, take) if speaker_scored else {"outputs": {}}
        asr = {model: result(model, take) for model in ASR_MODELS}
        failed = [model for model, value in [(SPEAKER_MODEL, speaker), *asr.items()]
                  if "outputs" not in value and not is_measured_outcome(value)]
        if failed:
            raise ScreenError(f"{take['takeID']}: the {', '.join(failed)} runner reported an error")
        rates = {model: error_rate(take["text"], (value.get("outputs") or {}).get("text") or "", take["language"])
                 for model, value in asr.items()}
        score = {"speakerSimilarity": None, "errorRate": rates}
        if "outputs" in speaker and speaker["outputs"].get("reference"):
            score["speakerSimilarity"] = cosine(speaker["outputs"]["whole"], speaker["outputs"]["reference"])
            score.update(window_similarities(speaker["outputs"]))
        elif "outputs" in speaker:
            spread = window_spread(speaker["outputs"])
            if spread is not None:
                score["speakerWindowSpread"] = spread
        else:
            # Too short for a speaker embedding: a take that cannot hold its
            # script, counted as a gross failure rather than dropped.
            score["tooShortToScore"] = True
        scores[take["takeID"]] = score
    return scores, registry, identities


def reuse_exact_scores(run_dir: Path, plan: dict, screen: dict, a: dict, b: dict) -> dict:
    """For an exact comparison only. No cache writes or new evaluation receipts."""
    left, right = arm_identity(a, plan), arm_identity(b, plan)
    parity.require_context(screen, left, right)
    if (left["commit"] == right["commit"] or left["executableSHA256"] == right["executableSHA256"]
            or b["scores"] or b["runners"] or not a["scores"]):
        raise ScreenError("score reuse requires a scored control and a distinct, unscored candidate")
    differences = parity.compare(plan["takes"], a, b)
    if differences or not matching_outcomes(plan["takes"], a, b):
        raise ScreenError(f"score reuse refused, changed outcomes or intermediate results: {differences}")
    original = run_dir / "arms" / left["arm"]
    candidate = run_dir / "arms" / right["arm"]
    for key, row in a["rows"].items():
        if row["outcome"] != "generated":
            continue
        control = (original / row["wav"]).read_bytes()
        current = (candidate / b["rows"][key]["wav"]).read_bytes()
        if not parity.same_scoring_audio(control, current):
            raise ScreenError("score reuse requires identical WAV bytes except for the provenance creation time")
    inputs = scoring_inputs(original, left["arm"], plan, a["rows"])
    replay, registry, identities = cached_scores(inputs, True)
    if screen.get("speakerEnds"):
        add_endpoint_scores(original, plan, a["rows"], replay, registry[SPEAKER_MODEL], identities[SPEAKER_MODEL], run=False)
    if identities != a["runners"] or replay != a["scores"]:
        raise ScreenError("original scores do not reproduce from current evaluator results")
    return {**b, "scores": replay, "runners": identities}


def score_arm(args: argparse.Namespace) -> Path:
    run_dir = Path(args.run)
    plan = checked_plan(run_dir / "plan.json")
    arm_dir = run_dir / "arms" / args.arm
    takes = arm_view(run_dir, args.arm, plan, read_scores=False)["rows"]
    speaker_scored = plan.get("kind") != "custom"
    store = qc_store()
    manifest_takes = scoring_inputs(arm_dir, args.arm, plan, takes)
    manifest_path = arm_dir / "qc-takes.json"
    write_json(manifest_path, {"schema": store.TAKES_SCHEMA, "source": f"quality-screen-{args.arm}", "takes": manifest_takes})
    if not args.cache_only:
        python = subprocess.run([sys.executable, str(ROOT / "scripts/select_python.py")],
                                text=True, capture_output=True, check=True).stdout.strip()
        completed = subprocess.run(
            [python, str(ROOT / "scripts/qc.py"), "run", "--takes", str(manifest_path), "--lane", "quality-screen",
             "--models", ",".join((*ASR_MODELS, SPEAKER_MODEL) if speaker_scored else ASR_MODELS)],
            cwd=ROOT, check=False)
        if completed.returncode != 0:
            raise ScreenError(f"QC scoring failed (exit {completed.returncode}); nothing was scored for this arm")

    scores, registry, identities = cached_scores(manifest_takes, speaker_scored)
    if plan["screen"] == "metal4-parity-single-ends":
        definition = load_screen(plan["screen"])
        require_parity_plan(definition, plan)
        add_endpoint_scores(arm_dir, plan, takes, scores, registry[SPEAKER_MODEL], identities[SPEAKER_MODEL],
                            run=not args.cache_only)
    write_json(arm_dir / "scores.json", {"schemaVersion": SCHEMA_VERSION, "arm": args.arm, "scores": scores,
                                         "planSHA256": plan["planSHA256"], "runners": identities,
                                         "takesSHA256": sha256_file(arm_dir / "takes.json")})
    print(json.dumps({"arm": args.arm, "scored": len(scores)}))
    return arm_dir / "scores.json"


def window_similarities(outputs: dict) -> dict[str, float]:
    """The take's worst speaker window and the mean of its late windows (those
    starting at LATE_FROM_SECONDS or later), each as similarity to the
    reference; a take with no late window has no late value."""
    reference = outputs.get("reference")
    windows = [window for window in outputs.get("windows") or [] if window.get("embedding")]
    if not reference or not windows:
        return {}
    values = {"speakerSimilarityWorstWindow": min(cosine(window["embedding"], reference) for window in windows)}
    late = [cosine(window["embedding"], reference) for window in windows if window["start"] >= LATE_FROM_SECONDS]
    if late:
        values["speakerSimilarityLate"] = sum(late) / len(late)
    return values


def window_spread(outputs: dict) -> float | None:
    """How far the take's speaker windows drift from the take as a whole: the
    range of their cosine distances to its whole embedding. Higher is less
    consistent; None for a take of one window."""
    whole = outputs.get("whole")
    windows = [window for window in outputs.get("windows") or [] if window.get("embedding")]
    if not whole or len(windows) < 2:
        return None
    distances = [1.0 - cosine(window["embedding"], whole) for window in windows]
    return max(distances) - min(distances)


ENDPOINT_METRICS = ("speakerEndpointSpread", "speakerCombinedSpread")


def endpoint_spreads(outputs: dict, ends: list[list[float]], frames: int) -> dict:
    """Keep all native four-second windows. Also require two measured two-second ends on every clip."""
    whole = outputs.get("whole") or []
    windows = [window.get("embedding") or [] for window in outputs.get("windows") or [] if isinstance(window, dict)]
    expected = 1 + max(0, math.ceil((frames - 4 * 24000) / 24000))
    if (outputs.get("windowSeconds") != 4 or outputs.get("hopSeconds") != 1 or frames <= 48000
            or len(windows) != len(outputs.get("windows") or [])
            or len(windows) != expected or len(ends) != 2 or not whole
            or any(not isinstance(vector, list) or len(vector) != len(whole) or not any(vector)
                   or not all(type(x) in (float, int) and math.isfinite(x) and abs(x) <= 1 for x in vector)
                   for vector in [whole, *windows, *ends])):
        raise ScreenError("incomplete original or endpoint speaker measurements")
    distances = [1.0 - cosine(vector, whole) for vector in ends]
    combined = distances + [1.0 - cosine(vector, whole) for vector in windows]
    return {"speakerEndpointSpread": max(distances) - min(distances),
            "speakerCombinedSpread": max(combined) - min(combined)}


def add_endpoint_scores(arm_dir: Path, plan: dict, rows: dict, scores: dict, model: dict, runner: str, *, run: bool) -> None:
    """Score only the ends with the existing locked speaker runner. Replay from the cache on every comparison."""
    from qc import runtime, store

    layout = store.Layout()
    jobs: dict[str, list[dict]] = {}
    originals = {}
    directory = arm_dir / "speaker-ends"
    if directory.is_symlink():
        raise ScreenError("unexpected endpoint directory")
    if run:
        directory.mkdir(exist_ok=True)
    for take in plan["takes"]:
        key = take["takeID"]
        row = rows[key]
        if row["outcome"] != "generated":
            continue
        if not row.get("parity") or key not in scores:
            raise ScreenError("the endpoint check needs verified audio and original scores")
        data = (arm_dir / row["wav"]).read_bytes()
        originals[key] = {"audioSHA256": hashlib.sha256(data).hexdigest(), "text": take["text"], "language": take["language"]}
        jobs[key] = []
        for i, excerpt in enumerate(parity.speaker_ends(data, row["parity"])):
            digest = hashlib.sha256(excerpt).hexdigest()
            path = directory / (digest + ".wav")
            if run and not path.exists() and not path.is_symlink():
                with path.open("xb") as handle:
                    handle.write(excerpt)
            if path.is_symlink() or not path.is_file() or sha256_file(path) != digest:
                raise ScreenError("missing or changed speaker excerpt")
            jobs[key].append({"token": store.take_token(plan["planSHA256"], f"{key}-{i}"),
                              "audio": str(path), "audioSHA256": digest, "language": take["language"]})
    if run:
        try:
            report = runtime.run_runner(model, [item for pair in jobs.values() for item in pair], layout=layout)
        except (runtime.RunnerError, runtime.LockBusy) as error:
            raise ScreenError("endpoint speaker scoring could not run") from error
        if (report.failed or report.skipped or report.timed_out or report.exit_code not in (None, 0)
                or report.runner_sha != runner or len(report.results) != 2 * len(jobs)):
            raise ScreenError("incomplete endpoint speaker job")

    def read(job: dict) -> dict:
        result = store.read_result(layout, SPEAKER_MODEL, job["audioSHA256"], store.take_variant(model, job), runner)
        if not result or "error" in result or not (result.get("outputs") or {}).get("whole"):
            raise ScreenError("missing current speaker result")
        return result["outputs"]

    for key, pair in jobs.items():
        original = read(originals[key])
        values = endpoint_spreads(original, [read(item)["whole"] for item in pair], rows[key]["parity"]["frames"])
        if scores[key].get("speakerWindowSpread") != window_spread(original):
            raise ScreenError("the original speaker measurements changed")
        scores[key].update(values)


def is_measured_outcome(result: dict) -> bool:
    """A runner's refusal that says something about the take itself: audio
    too short to embed. Any other runner error is a scoring failure."""
    return result.get("error") == "audio-too-short"


# ---------------------------------------------------------------- compare

# Higher is worse for every metric here except the speaker similarities.
SIMILARITY_METRICS = ("speakerSimilarity", "speakerSimilarityLate", "speakerSimilarityWorstWindow")
METRICS = (*SIMILARITY_METRICS, "errorRateBetterFamily", "errorRate:" + ASR_MODELS[0],
           "errorRate:" + ASR_MODELS[1], "trailingSilenceMS", "durationSeconds",
           "speakerWindowSpread", "segmentsWarned", *ENDPOINT_METRICS)
# A take whose better ASR family misses half of the script says something else.
GROSS_ERROR_RATE = 0.5
# Every edit rate is read bounded at one edit per script unit.
MAXIMUM_EDIT_RATE = 1.0


def take_metrics(row: dict, score: dict | None) -> dict[str, float]:
    values: dict[str, float] = {}
    if row.get("durationSeconds") is not None:
        values["durationSeconds"] = row["durationSeconds"]
    silence = (row.get("fastQC") or {}).get("trailingSilenceMS")
    if silence is not None:
        values["trailingSilenceMS"] = silence
    if row.get("segments"):
        values["segmentsWarned"] = row["segments"]["warned"]
    if score:
        for metric in (*SIMILARITY_METRICS, "speakerWindowSpread", *ENDPOINT_METRICS):
            if score.get(metric) is not None:
                values[metric] = score[metric]
        # Bounded at 1 (since 2026-11-11): a recognizer that runs away on a
        # take inserts without limit, and one such take could carry a mean.
        rates = {model: min(rate, MAXIMUM_EDIT_RATE) for model, rate in score["errorRate"].items() if rate is not None}
        for model, rate in rates.items():
            values[f"errorRate:{model}"] = rate
        if rates:
            values["errorRateBetterFamily"] = min(rates.values())
    return values


def checked_plan(path: Path) -> dict:
    plan = read_json(path)
    body = {key: value for key, value in plan.items() if key != "planSHA256"}
    if sha256_text(json.dumps(body, sort_keys=True, ensure_ascii=False)) != plan.get("planSHA256"):
        raise ScreenError("plan content no longer matches its digest")
    takes = plan.get("takes") or []
    if not takes or len({take["takeID"] for take in takes}) != len(takes):
        raise ScreenError("a plan needs distinct, nonempty takes")
    return plan


def same_takes_other_seeds(plan: dict, other: dict) -> bool:
    """Only seeds may change, and every take needs an independent seed."""
    def shape(value: dict) -> dict:
        body = {key: field for key, field in value.items() if key not in ("planSHA256", "seedSet", "takes")}
        body["takes"] = [{key: take[key] for key in take if key != "seed"} for take in value["takes"]]
        return body
    return (bool(plan["takes"]) and shape(plan) == shape(other)
            and ("seedSet" not in plan or plan["seedSet"] != other.get("seedSet"))
            and all(left["seed"] != right["seed"] for left, right in zip(plan["takes"], other["takes"])))


def arm_view(run_dir: Path, name: str, plan: dict, *, read_scores: bool = True,
             on_delivery: Callable[[dict], None] | None = None) -> dict:
    arm_dir = run_dir / "arms" / name
    arm = read_json(arm_dir / "arm.json")
    if arm.get("arm") != name or arm.get("planSHA256") != plan["planSHA256"] or not arm.get("complete"):
        raise ScreenError(f"arm '{name}' is incomplete or belongs to another plan")
    takes_path = arm_dir / "takes.json"
    recorded = read_json(takes_path)
    rows = {row["takeID"]: row for row in recorded["takes"]}
    expected = {take["takeID"]: take["seed"] for take in plan["takes"]}
    if (recorded.get("arm") != name or len(rows) != len(recorded["takes"]) or rows.keys() != expected.keys()
            or any(row.get("seed") != expected[key] or row.get("outcome") not in ("generated", "refused", "failed")
                   or (row["outcome"] == "generated" and not row.get("pcmSHA256")) for key, row in rows.items())):
        raise ScreenError(f"arm '{name}' must report one valid outcome per planned take and seed")
    if arm.get("parity"):
        parity.bind(arm_dir, plan, rows, on_delivery=on_delivery)
    if "projectEvidenceSHA256" in arm or any("evidence" in row for row in rows.values()):
        if arm.get("projectEvidenceSHA256") != sha256_file(takes_path):
            raise ScreenError("project outcomes changed after rendering")
        try:
            for key, row in rows.items():
                if row["outcome"] != "failed":
                    project_evidence.verify(arm_dir / "wav" / f"{key}.wav", row["outcome"], row["evidence"])
        except (KeyError, OSError, ValueError) as error:
            raise ScreenError("project evidence no longer matches the arm") from error
    scores_path = arm_dir / "scores.json"
    scored = read_json(scores_path) if read_scores and scores_path.is_file() else None
    if scored is not None:
        generated = {key for key, row in rows.items() if row["outcome"] == "generated"}
        if (scored.get("arm") != name or scored.get("planSHA256") != plan["planSHA256"]
                or scored.get("takesSHA256") != sha256_file(takes_path) or not scored.get("runners")
                or set(scored["scores"]) != generated):
            raise ScreenError(f"arm '{name}' needs current scores for all generated takes")
        if arm.get("parity"):
            registry, current = scoring_identities(True)
            if scored["runners"] != current:
                raise ScreenError("parity needs the current ASR and speaker evaluators")
            if plan["screen"] == "metal4-parity-single-ends":
                original = scored["scores"]
                replay = {key: dict(score) for key, score in original.items()}
                add_endpoint_scores(arm_dir, plan, rows, replay, registry[SPEAKER_MODEL], current[SPEAKER_MODEL], run=False)
                if original != replay:
                    raise ScreenError("endpoint scores do not reproduce from their excerpts")
            for score in scored["scores"].values():
                rates = score.get("errorRate") or {}
                if any(not isinstance(rates.get(key), (int, float)) or not math.isfinite(rates[key])
                       or rates[key] < 0 for key in ASR_MODELS):
                    raise ScreenError("parity requires both ASR results on every generated take")
    return {"arm": arm, "rows": rows, "scores": scored["scores"] if scored else {},
            "runners": scored["runners"] if scored else {}}


def matching_outcomes(takes: list[dict], a: dict, b: dict) -> bool:
    """A refusal must recur on its own script. Operational failures cannot prove identity."""
    for take in takes:
        left, right = a["rows"][take["takeID"]], b["rows"][take["takeID"]]
        if left["outcome"] == "failed" or left["outcome"] != right["outcome"]:
            return False
        if left["outcome"] == "generated":
            if not left.get("pcmSHA256") or left["pcmSHA256"] != right.get("pcmSHA256"):
                return False
        elif left.get("reason") != right.get("reason"):
            return False
        elif "evidence" in left or "evidence" in right:
            if ("evidence" not in left or "evidence" not in right
                    or project_evidence.refusal_signature(left["evidence"])
                    != project_evidence.refusal_signature(right["evidence"])):
                return False
    return bool(takes)


def bootstrap_interval(clusters: dict[str, list[float]], generator: random.Random) -> tuple[float, float]:
    """A 95% interval of the mean, resampling whole references: a reference's
    takes share its voice, so they are not independent observations."""
    names = sorted(clusters)
    means = []
    for _ in range(BOOTSTRAP_RESAMPLES):
        values = [value for name in generator.choices(names, k=len(names)) for value in clusters[name]]
        means.append(sum(values) / len(values))
    means.sort()
    return means[int(0.025 * len(means))], means[int(0.975 * len(means)) - 1]


def summarize(plan: dict, a: dict, b: dict, takes: list[dict] | None = None) -> dict:
    takes = plan["takes"] if takes is None else takes
    generator = random.Random(20_261_111)
    outcomes = {name: {kind: sum(view["rows"][take["takeID"]]["outcome"] == kind for take in takes)
                       for kind in ("generated", "refused", "failed")} for name, view in (("a", a), ("b", b))}
    paired = [take for take in takes
              if a["rows"][take["takeID"]]["outcome"] == "generated" and b["rows"][take["takeID"]]["outcome"] == "generated"]
    identical = sum(a["rows"][take["takeID"]]["pcmSHA256"] == b["rows"][take["takeID"]]["pcmSHA256"] for take in paired)
    # Equal lengths: the same number of codec frames, so a change meant only
    # for the decoder left the talker alone.
    same_duration = sum(a["rows"][take["takeID"]].get("durationSeconds") is not None
                        and a["rows"][take["takeID"]].get("durationSeconds") == b["rows"][take["takeID"]].get("durationSeconds")
                        for take in paired)
    # The talker's own count of codec frames: unlike a take's length, which a
    # clone's onset trim can move, it changes only when the talker did.
    same_codes = sum(a["rows"][take["takeID"]].get("generatedCodeCount") is not None
                     and a["rows"][take["takeID"]].get("generatedCodeCount")
                     == b["rows"][take["takeID"]].get("generatedCodeCount")
                     for take in paired)
    metrics = {}
    for metric in METRICS:
        clusters: dict[str, list[float]] = {}
        a_values, b_values = [], []
        for take in paired:
            left = take_metrics(a["rows"][take["takeID"]], a["scores"].get(take["takeID"])).get(metric)
            right = take_metrics(b["rows"][take["takeID"]], b["scores"].get(take["takeID"])).get(metric)
            if left is None or right is None:
                continue
            a_values.append(left)
            b_values.append(right)
            clusters.setdefault(take["voice"], []).append(right - left)
        if not clusters:
            continue
        differences = [value for values in clusters.values() for value in values]
        low, high = bootstrap_interval(clusters, generator)
        metrics[metric] = {"pairs": len(differences), "meanA": sum(a_values) / len(a_values),
                           "meanB": sum(b_values) / len(b_values), "meanDifference": sum(differences) / len(differences),
                           "interval95": [low, high], "largestAbsoluteDifference": max(abs(value) for value in differences)}

    def gross(view: dict) -> int:
        count = 0
        for take in takes:
            row = view["rows"][take["takeID"]]
            score = view["scores"].get(take["takeID"])
            rate = take_metrics(row, score).get("errorRateBetterFamily")
            limits = ("max_tokens", "maximum_tokens")
            reasons = (row.get("segments") or {}).get("finishReasons") or {}
            runaway = row.get("finishReason") in limits or any(reasons.get(reason) for reason in limits)
            count += (row["outcome"] != "generated"
                      or bool(score and score.get("tooShortToScore"))
                      or (rate is not None and rate >= GROSS_ERROR_RATE)
                      or runaway)
        return count

    def warned(view: dict) -> int:
        count = 0
        for take in takes:
            row = view["rows"][take["takeID"]]
            if row["outcome"] != "generated":
                continue
            qc = row.get("fastQC") or {}
            if (qc.get("flags") or "warn" in (qc.get("verdict"), qc.get("writtenOutputVerdict"))
                    or (row.get("segments") or {}).get("warned")):
                count += 1
        return count

    references = [(a["rows"][take["takeID"]].get("referenceAudioDigest"), b["rows"][take["takeID"]].get("referenceAudioDigest"))
                  for take in paired]
    limits = {key: sum(view["rows"][take["takeID"]].get("boundGenerationLimit") is True for take in takes)
              for key, view in (("a", a), ("b", b))}
    return {"planned": len(takes), "outcomes": outcomes, "paired": len(paired), "identicalPCM": identical,
            **({"verifiedGenerationLimits": limits} if any(limits.values()) else {}),
            "sameDuration": same_duration, "sameCodeCount": same_codes,
            "referenceAudioDiffers": sum(1 for left, right in references if left and right and left != right),
            "grossFailures": {"a": gross(a), "b": gross(b)}, "fastQCWarned": {"a": warned(a), "b": warned(b)},
            "scored": bool(a["scores"]) and bool(b["scores"]), "metrics": metrics}


POPULATIONS = ("undetected-language", "hash-affected")


def undetected_language(row: dict) -> bool:
    """The engine's receipt says it could not tell the script's language (it
    names the language it sent but none it detected)."""
    return "finalModelLanguage" in row and row.get("detectedTargetLanguage") is None


def population_takes(plan: dict, a: dict, b: dict, name: str) -> list[dict]:
    """The takes a rule decides on. `undetected-language`: those whose script
    either arm's receipt found no language in (D6); every other take is
    outside the change and should be identical in both arms."""
    if name == "hash-affected":
        return [take for take in plan["takes"] if take["hashRunLength"] >= 2]
    if name not in POPULATIONS:
        raise ScreenError(f"population '{name}' is not one of {', '.join(POPULATIONS)}")
    return [take for take in plan["takes"]
            if undetected_language(a["rows"][take["takeID"]]) or undetected_language(b["rows"][take["takeID"]])]


def floor_violations(rule: dict, floor: dict | None) -> list[str]:
    """A rule may require the screen's own noise floor to sit well inside its
    margins: a floor report (compare --expect noise of the same population
    under two seed sets) whose bound on a guard exceeds the given share of
    that guard's margin makes the screen unable to decide."""
    share = rule.get("maximumFloorShareOfMargin")
    if share is None:
        return []
    if floor is None:
        return ["the rule needs this screen's noise floor (--floor)"]
    reasons = []
    for metric, guard in rule["guards"].items():
        measured = (floor.get("metrics") or {}).get(metric)
        if not measured:
            reasons.append(f"the noise floor did not measure {metric}")
            continue
        if rule.get("requiresSelfTest") and measured.get("pairs") != floor.get("paired"):
            reasons.append(f"the noise floor did not cover all pairs for {metric}")
        bound = max(abs(value) for value in measured["interval95"])
        if bound > share * guard["margin"]:
            reasons.append(f"the noise floor of {metric} ({bound:.4g}) exceeds {share} of its margin")
    if retained := rule.get("retainedWindowCheck"):
        observed = floor.get("metrics", {}).get("speakerWindowSpread")
        if not observed or observed.get("pairs") != retained["pairs"]:
            reasons.append("the original four-second pairs did not reproduce")
        elif max(abs(value) for value in observed["interval95"]) > share * retained["margin"]:
            reasons.append("the original four-second interval exceeds its registered noise bound")
    return reasons


def decide(summary: dict, rule: dict, floor: dict | None = None) -> dict:
    """ADOPT when arm B fails no more takes than arm A (within the allowance)
    and is not worse on any guarded metric beyond its margin; REJECT when it is
    worse beyond a margin with the interval excluding zero harm; otherwise
    INCONCLUSIVE."""
    reasons, harms = [], []
    if "maximumExtraRefusals" in rule:
        refusals = summary["outcomes"]["b"]["refused"] - summary["outcomes"]["a"]["refused"]
        if refusals > rule["maximumExtraRefusals"]:
            harms.append(f"{refusals} more refusals than arm A")
    if rule.get("requiresIdenticalControls") and not summary.get("controlsIdentical"):
        harms.append("controls changed outcome or PCM")
    extra = summary["grossFailures"]["b"] - summary["grossFailures"]["a"]
    if extra > rule["maximumExtraGrossFailures"]:
        harms.append(f"{extra} more gross failures than arm A")
    for metric, guard in rule["guards"].items():
        measured = summary["metrics"].get(metric)
        if not measured:
            reasons.append(f"{metric} was not measured")
            continue
        if rule.get("requiresSelfTest") and measured.get("pairs") != summary.get("paired"):
            reasons.append(f"not all generated pairs were measured for {metric}")
        low, high = measured["interval95"]
        # Signed so that positive is harm.
        worst = -low if guard["higherIsBetter"] else high
        best = -high if guard["higherIsBetter"] else low
        if best > guard["margin"]:
            harms.append(f"{metric} is worse by more than {guard['margin']}")
        elif worst > guard["margin"]:
            reasons.append(f"{metric}: the interval reaches past the margin of {guard['margin']}")
    if rule.get("requiresSameCodeCount") and summary.get("sameCodeCount") != summary.get("paired"):
        reasons.append(f"{summary.get('paired', 0) - summary.get('sameCodeCount', 0)} paired takes changed their "
                       "talker's code count, so the change reached the talker")
    if rule.get("requiresSameDuration") and summary.get("sameDuration") != summary.get("paired"):
        reasons.append(f"{summary.get('paired', 0) - summary.get('sameDuration', 0)} paired takes changed length, "
                       "so the change reached the talker")
    reasons += floor_violations(rule, floor)
    verdict = "REJECT" if harms else ("INCONCLUSIVE" if reasons else "ADOPT")
    return {"verdict": verdict, "harms": harms, "open": reasons}


def arm_identity(view: dict, plan: dict) -> dict:
    arm = view["arm"]
    return {key: arm[key] for key in ("arm", "environment", "executableSHA256", "commit")} | {
        "variant": arm.get("variant") or plan["variant"], "transcriptForm": arm.get("transcriptForm", "as-given"),
        "manifestSHA256": arm.get("manifestSHA256"), "activeOverrideKeys": arm.get("activeOverrideKeys", []),
        "optimization": arm.get("optimization"), "dirtyPaths": arm.get("dirtyPaths"),
        **({"parity": arm["parity"]} if arm.get("parity") else {})}


def same_setting(a: dict, b: dict) -> bool:
    fields = ("environment", "executableSHA256", "variant", "transcriptForm", "manifestSHA256", "activeOverrideKeys")
    return all(a[key] == b[key] for key in fields)


def require_clean_screen(identity: dict, summary: dict) -> None:
    if (not identity["commit"] or identity["dirtyPaths"] != 0 or identity["optimization"] != "-O"
            or identity["activeOverrideKeys"] or identity["environment"] or identity["manifestSHA256"]):
        raise ScreenError("expected a clean optimized screen without overrides")
    if any(result["failed"] for result in summary["outcomes"].values()):
        raise ScreenError("operational failures invalidate the screen")


def require_pilot_outcomes(screen: dict, plan: dict, view: dict) -> None:
    """A larger self-test keeps every original seed, PCM digest and refusal."""
    if not screen.get("replicateScreen"):
        return
    original = [view["rows"][take["takeID"]] for take in plan["takes"] if take["replicate"] == 1]
    outcomes = [[row["seed"], row["outcome"], row.get("pcmSHA256") or row.get("reason")] for row in original]
    expected = screen["pilotOutcomesSHA256"][plan["seedSet"] - 1]
    if not original or sha256_text(json.dumps(outcomes, separators=(",", ":"))) != expected:
        raise ScreenError("baseline failed to reproduce the original seed panel")


def require_endpoint_controls(screen: dict, plan: dict, a: dict, other: dict, noise: dict) -> None:
    if supplement := screen.get("speakerEnds"):
        for control_plan, view in ((plan, a), (other, noise)):
            expected = supplement["controlSHA256"].get(str(control_plan["seedSet"]))
            if parity.control_digest(control_plan, view) != expected:
                raise ScreenError("speaker replication did not reproduce the original pilot and scores")


def verify_parity_floor(args: argparse.Namespace, screen: dict, plan: dict, a: dict, report: dict) -> None:
    """Replay the stored noise comparison, including validation of the second arm's actual WAVs."""
    if not args.noise_run:
        raise ScreenError("parity needs --noise-run for the original second seed set")
    directory = Path(args.noise_run)
    other = checked_plan(directory / "plan.json")
    require_parity_plan(screen, other)
    if (not same_takes_other_seeds(plan, other) or other["planSHA256"] != report.get("otherPlanSHA256")
            or other["seedSet"] != report["otherSeedSet"]):
        raise ScreenError("the second registered plan does not match the noise floor")
    noise = arm_view(directory, report["b"]["arm"], other)
    identity = arm_identity(noise, other)
    if (identity != report["b"] or identity != dict(report["a"], arm=identity["arm"])
            or noise["runners"] != a["runners"]):
        raise ScreenError("noise must use the referenced control build, settings and evaluators")
    require_endpoint_controls(screen, plan, a, other, noise)
    changes = parity.compare(plan["takes"], a, noise, noise=True)
    measured = summarize(plan, a, noise)
    if (measured["paired"] <= measured["identicalPCM"] or any(key in changes for key in ("prompt", "reference"))
            or any(value != report["summary"].get(key) for key, value in measured.items())):
        raise ScreenError("the noise floor does not reproduce from its independent seed arm")


def korean_signature(row: dict) -> str:
    saved = row["evidence"]["project"]["saved"]
    parts = [(s["index"], s["pcmSHA256"]) for s in saved]
    return sha256_text(qc_store().canonical_json([row["outcome"], row.get("pcmSHA256"), parts]))


def korean_repeat(screen: dict, plan: dict, control: dict, repeat: dict) -> list[str]:
    rule = screen["rules"]["reset"]
    if (plan != korean_plan(screen, rule["seedSet"])
            or arm_identity(control, plan) != dict(arm_identity(repeat, plan), arm="control")
            or control["arm"]["arm"] != "control" or repeat["arm"]["arm"] != "repeat"):
        raise ScreenError("the Korean repeat needs two independent arms on the same optimized checkpoint")
    require_clean_screen(arm_identity(control, plan), summarize(plan, control, repeat))
    issues = []
    keys = [t["takeID"] for t in plan["takes"]]
    if (not matching_outcomes(plan["takes"], control, repeat)
            or any(korean_signature(control["rows"][k]) != korean_signature(repeat["rows"][k]) for k in keys)):
        issues.append("project or saved segment did not repeat")
    if [korean_signature(control["rows"][k]) for k in keys[::4]] != screen["anchorSHA256"]:
        issues.append("the two original bridge cases did not reproduce")
    return issues


def korean_floor(screen: dict, plan: dict, a: dict, noise_plan: dict, noise: dict) -> list[str]:
    rule = screen["rules"]["reset"]
    if (plan != korean_plan(screen, rule["seedSet"]) or noise_plan != korean_plan(screen, rule["noiseSeedSet"])
            or not same_takes_other_seeds(plan, noise_plan) or a["arm"]["arm"] != "control"
            or noise["arm"]["arm"] != "noise" or not a["runners"] or a["runners"] != noise["runners"]
            or arm_identity(noise, noise_plan) != dict(arm_identity(a, plan), arm="noise")):
        raise ScreenError("use independent noise on the same Korean population, settings, build and evaluators")
    summary = summarize(plan, a, noise)
    require_clean_screen(arm_identity(a, plan), summary)
    issues = floor_violations(rule, summary)
    paired = {t["voice"] for t in plan["takes"] if all(
        v["rows"][t["takeID"]]["outcome"] == "generated" for v in (a, noise))}
    if len(paired) < rule["minimumPairedScripts"]:
        issues.append("one or more original scripts lack a generated pair")
    if summary["paired"] <= summary["identicalPCM"]:
        issues.append("independent seeds gave no measurable variation")
    for key, guard in rule["guards"].items():
        metric = summary["metrics"].get(key)
        if metric and max(map(abs, metric["interval95"])) == rule["maximumFloorShareOfMargin"] * guard["margin"]:
            issues.append(f"the noise interval touches the {key} margin")
    return issues


def require_korean_arm(screen: dict, plan: dict, arm: dict, directory: Path, paired_run: str | None) -> None:
    """Rebuild the self-test from source prior to changing even the diagnostic budget."""
    rule = screen["rules"]["reset"]
    name = arm["arm"]
    expected = rule["noiseSeedSet"] if name == "noise" else rule["seedSet"]
    if (name not in ("control", "repeat", "noise", "candidate") or plan != korean_plan(screen, expected)
            or arm["environment"] != (rule["candidateEnvironment"] if name == "candidate" else {})):
        raise ScreenError("use the registered Korean arm, seed block and only its planned environment")
    if name == "control":
        return
    if name in ("noise", "candidate") and not paired_run:
        raise ScreenError("supply --paired-run with the other Korean block directory")
    base = Path(paired_run or "") if name == "noise" else directory
    original = checked_plan(base / "plan.json")
    if original != korean_plan(screen, rule["seedSet"]):
        raise ScreenError("expected the original Korean control block")
    a = arm_view(base, "control", original, read_scores=name == "candidate")
    if any(a["arm"][k] != arm[k] for k in ("commit", "executableSHA256", "optimization", "dirtyPaths")):
        raise ScreenError("the Korean control build changed")
    if name == "repeat":
        return
    repeat = arm_view(base, "repeat", original, read_scores=False)
    if korean_repeat(screen, original, a, repeat):
        raise ScreenError("the Korean control must reproduce before proceeding")
    if name == "candidate":
        other = Path(paired_run or "")
        noise_plan = checked_plan(other / "plan.json")
        noise = arm_view(other, "noise", noise_plan)
        for root, arm_name, block, view in ((base, "control", original, a), (other, "noise", noise_plan, noise)):
            inputs = scoring_inputs(root / "arms" / arm_name, arm_name, block, view["rows"])
            scores, _, runners = cached_scores(inputs, True)
            if scores != view["scores"] or runners != view["runners"]:
                raise ScreenError("the Korean noise floor no longer reproduces from cache")
        if korean_floor(screen, original, a, noise_plan, noise):
            raise ScreenError("Korean noise floor is inconclusive, preserve the existing budget")


def compare_arms(args: argparse.Namespace) -> int:
    run_dir = Path(args.run)
    plan = checked_plan(run_dir / "plan.json")
    screen = load_screen(plan["screen"])
    rule = (screen.get("rules") or {}).get(args.rule) or {}
    if screen.get("diagnosticOf") and not args.expect:
        raise ScreenError("the Korean probe is diagnostic only and cannot produce an adoption verdict")
    if not args.expect and not rule.get("recorded"):
        raise ScreenError(f"rule '{args.rule}' is not recorded in {CONFIG.name}")
    strict = bool(screen.get("noisePopulation"))
    exact = bool(screen.get("parityOf"))
    if exact:
        require_parity_plan(screen, plan)
    if strict and plan != build_plan(screen, plan["seedSet"]):
        raise ScreenError("this screen requires the complete registered plan")
    reuse = getattr(args, "reuse_exact_scores", False)
    if reuse and (not exact or args.rule != "transparent" or args.expect or args.b_run):
        raise ScreenError("--reuse-exact-scores is limited to a transparent candidate on the same plan")
    read_scores = args.expect != "identical"
    a = arm_view(run_dir, args.a, plan, read_scores=read_scores)
    if args.expect == "noise" and not args.b_run:
        raise ScreenError("noise requires an independent seed set with --b-run")
    if args.b_run:
        # The noise floor: the same takes under other seeds, so the difference
        # is what sampling alone does to each metric.
        other_dir = Path(args.b_run)
        other_plan = checked_plan(other_dir / "plan.json")
        if args.expect != "noise" or not same_takes_other_seeds(plan, other_plan):
            raise ScreenError("--b-run compares the same takes under another seed set, with --expect noise only")
        if strict and other_plan != build_plan(screen, other_plan["seedSet"]):
            raise ScreenError("noise requires a second complete registered plan")
        if exact:
            require_parity_plan(screen, other_plan)
        b = arm_view(other_dir, args.b, other_plan)
    else:
        other_plan = plan
        b = arm_view(run_dir, args.b, plan, read_scores=read_scores)
        if reuse:
            b = reuse_exact_scores(run_dir, plan, screen, a, b)
    summary = summarize(plan, a, b)
    # Report-only strata: a decision reads the whole population.
    layouts = {voice["voice"]: voice.get("channelLayout") for voice in plan["voices"]}
    if any(layouts.values()):
        summary["strata"] = {
            layout: summarize(plan, a, b, [take for take in plan["takes"] if layouts[take["voice"]] == layout])
            for layout in sorted({value for value in layouts.values() if value})}
    if plan.get("kind") == "long-form":
        groups = sorted({take["stratum"] for take in plan["takes"]}) + sorted({take["variation"] for take in plan["takes"]})
        summary["strata"] = {group: summarize(plan, a, b, [take for take in plan["takes"]
                                                           if group in (take["stratum"], take["variation"])])
                             for group in groups}
    left, right = arm_identity(a, plan), arm_identity(b, other_plan)
    if args.expect == "identical" and (args.a == args.b or left["arm"] == right["arm"]
                                       or left != dict(right, arm=args.a)):
        raise ScreenError("a repeat needs independent arms on the same build and settings")
    same_arm = same_setting(left, right)
    if read_scores and (not summary["scored"] or a["runners"] != b["runners"]):
        raise ScreenError("both arms need scores from the same runners")
    if strict:
        require_clean_screen(left, summary)
        require_clean_screen(right, summary)
        require_pilot_outcomes(screen, plan, a)
        if args.expect == "noise":
            require_pilot_outcomes(screen, other_plan, b)
        summary["strata"] = {language: summarize(plan, a, b, [take for take in plan["takes"]
                                                              if take["language"] == language])
                             for language in screen["languages"]}
    report = {"schemaVersion": SCHEMA_VERSION, "screen": plan["screen"], "planSHA256": plan["planSHA256"],
              "screenVersion": plan["screenVersion"], "a": left, "b": right, "summary": summary,
              "runners": a["runners"], "seedSet": plan["seedSet"], "otherSeedSet": other_plan["seedSet"]}
    if reuse:
        report["scoreReuse"] = {"sourceArm": args.a, "verifiedWAVs": len(b["scores"]),
                               "allowedDifference": "ICMT.created", "freshEvaluatorRun": False}
    population_name = rule.get("population") if rule else (screen.get("noisePopulation") if args.expect == "noise" else None)
    if population_name:
        members = population_takes(plan, a, b, population_name)
        inside = {take["takeID"] for take in members}
        controls = [take for take in plan["takes"] if take["takeID"] not in inside]
        outside = summarize(plan, a, b, controls)
        report["wholePlan"] = summary
        summary = summarize(plan, a, b, members)
        summary["controlsIdentical"] = matching_outcomes(controls, a, b)
        if screen.get("replicateScreen"):
            summary["clusters"] = len({take["voice"] for take in members})
            summary["panels"] = {str(panel): summarize(plan, a, b, [take for take in members
                                                                   if take["replicate"] == panel])
                                 for panel in range(1, len(screen["seedPairs"]) + 1)}
        report["summary"] = summary
        report["population"] = {"name": population_name, "takes": len(members), "outside": len(controls),
                                "outsidePaired": outside["paired"], "outsideIdenticalPCM": outside["identicalPCM"]}
    code = 0
    identical = matching_outcomes(plan["takes"], a, b)
    if exact:
        parity.require_context(screen, left, right)
        differences = parity.compare(plan["takes"], a, b, noise=args.expect == "noise")
        report["firstDifferences"] = differences
        if args.expect == "noise":
            registered = screen["rules"]["transparent"]
            require_endpoint_controls(screen, plan, a, other_plan, b)
            if (plan["seedSet"] != registered["seedSet"] or other_plan["seedSet"] != registered["noiseSeedSet"]
                    or summary["paired"] <= summary["identicalPCM"]
                    or any(key in differences for key in ("prompt", "reference"))):
                raise ScreenError("parity needs independent seed variation with identical conditioning")
            report["otherPlanSHA256"] = other_plan["planSHA256"]
        identical = identical and not differences
    if screen.get("diagnosticOf"):
        if args.expect == "identical":
            issues = korean_repeat(screen, plan, a, b)
            report["verdict"] = "DIFFERENT" if issues else "IDENTICAL"
            report["repeatCheck"] = {"passed": not issues, "open": issues}
        else:
            repeat = arm_view(run_dir, "repeat", plan, read_scores=False)
            issues = korean_repeat(screen, plan, a, repeat) + korean_floor(screen, plan, a, other_plan, b)
            report.update(verdict="INCONCLUSIVE" if issues else "NOISE-FLOOR",
                          otherPlanSHA256=other_plan["planSHA256"], repeat=arm_identity(repeat, plan),
                          floorCheck={"passed": not issues, "open": issues})
        code = int(bool(issues))
    elif args.expect == "identical":
        report["verdict"] = "IDENTICAL" if identical else "DIFFERENT"
        code = 0 if identical else 1
    elif args.expect == "noise":
        if not same_arm or left["commit"] != right["commit"] or left["dirtyPaths"] or right["dirtyPaths"]:
            raise ScreenError("noise requires the same clean build, contract and settings")
        report["verdict"] = "NOISE-FLOOR"
        if exact:
            issues = floor_violations(screen["rules"]["transparent"], summary)
            report["floorCheck"] = {"passed": not issues, "open": issues}
            code = 1 if issues else 0
    else:
        if rule.get("requiresSelfTest"):
            if plan["seedSet"] != rule["seedSet"] or not args.repeat or args.repeat in (args.a, args.b):
                raise ScreenError("use the registered seed set and an independent baseline --repeat arm")
            repeat = arm_view(run_dir, args.repeat, plan, read_scores=False)
            control = arm_identity(repeat, plan)
            if (control != dict(left, arm=args.repeat) or not matching_outcomes(plan["takes"], a, repeat)
                    or (exact and parity.compare(plan["takes"], a, repeat))):
                raise ScreenError("repeat must reproduce every baseline outcome and PCM on the same build")
            report["repeat"] = control
            if same_arm or left["commit"] == right["commit"]:
                raise ScreenError("this rule requires a distinct candidate build and checkpoint")
        if not exact and not same_arm and identical:
            report.update(verdict="INERT", decision={"verdict": "INERT", "harms": [], "open": []})
            code = 1
        else:
            floor = None
            if args.floor:
                floor_report = read_json(Path(args.floor))
                if (floor_report.get("verdict") != "NOISE-FLOOR"
                        or floor_report.get("screen") != plan["screen"]
                        or floor_report.get("planSHA256") != plan["planSHA256"]
                        or floor_report.get("a") != left or floor_report.get("runners") != a["runners"]
                        or floor_report.get("population", {}).get("name") != population_name
                        or (rule.get("noiseSeedSet") and floor_report.get("otherSeedSet") != rule["noiseSeedSet"])):
                    raise ScreenError("--floor requires this baseline, population, seed pair and runners")
                if exact:
                    verify_parity_floor(args, screen, plan, a, floor_report)
                floor = floor_report["summary"]
                report["floor"] = {"report": Path(args.floor).name, "a": floor_report["a"]["arm"], "b": floor_report["b"]["arm"]}
            decision = decide(summary, rule, floor)
            if exact:
                if not identical:
                    decision["harms"].append("outcome or exact intermediate or final output changed")
                    decision["verdict"] = "REJECT"
                elif decision["verdict"] == "ADOPT":
                    decision["verdict"] = "MATCH"
            report.update(verdict=decision["verdict"], decision=decision, rule={"name": args.rule, **rule})
            code = 0 if decision["verdict"] in ("ADOPT", "MATCH") else 1
    out = run_dir / f"compare-{args.a}-vs-{args.b}.json"
    write_json(out, report)
    print(json.dumps({"verdict": report["verdict"], "report": str(out.relative_to(ROOT)) if out.is_relative_to(ROOT) else out.name,
                      **({"floorCheck": report["floorCheck"]} if "floorCheck" in report else {}),
                      **{key: summary[key] for key in ("planned", "outcomes", "paired", "identicalPCM", "sameDuration",
                                                       "sameCodeCount", "grossFailures", "fastQCWarned")}},
                     indent=1))
    return code


# ---------------------------------------------------------------- commands


def command_plan(args: argparse.Namespace) -> int:
    screen = load_screen(args.screen)
    languages = [value for value in (args.languages or "").split(",") if value] or None
    variations = [value for value in (args.variations or "").split(",") if value] or None
    plan = build_plan(screen, args.seed_set, languages, variations)
    run_dir = Path(args.out) if args.out else (
        managed_output_path("QVOICE_ARTIFACTS_MACOS") / "quality-screen" / f"{args.screen}-{plan['planSHA256'][:12]}")
    if (run_dir / "plan.json").exists():
        if read_json(run_dir / "plan.json")["planSHA256"] != plan["planSHA256"]:
            raise ScreenError("another plan is already in that directory")
    else:
        write_json(run_dir / "plan.json", plan)
    print(json.dumps({"run": str(run_dir), "planSHA256": plan["planSHA256"], "voices": len(plan["voices"]),
                      "takes": len(plan["takes"]), "seedSet": plan["seedSet"]}, indent=1))
    return 0


# The repository shell functions own both stale-lock handling and release.
# The helper holds the lease until Python closes its pipe, even on an error.
_SCREEN_HOST = r"""
set -eu
ROOT_DIR="$PWD"
SCRIPT_DIR="$ROOT_DIR/scripts"
. "$SCRIPT_DIR/lib/build_paths.sh"
. "$SCRIPT_DIR/lib/build_cache.sh"
. "$SCRIPT_DIR/lib/host_preflight.sh"
if [ "$1" = cache-only ]; then
    check_cache_only_host >&2
else
    require_quiet_host "quality-screen-$1" >&2
fi
acquire_native_lock "quality-screen-$1" >&2
trap release_native_lock EXIT
echo ready
read -r _ || true
"""


@contextmanager
def screen_host(operation: str):
    with subprocess.Popen(["/bin/bash", "-c", _SCREEN_HOST, "quality-screen", operation],
                          cwd=ROOT, text=True, stdin=subprocess.PIPE, stdout=subprocess.PIPE) as lease:
        if lease.stdout is None or lease.stdout.readline().strip() != "ready":
            raise ScreenError("host preflight or native lock failed")
        yield
        if lease.poll() is not None:
            raise ScreenError("lost native lock during screen")


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Paired machine screens for the quality remediation.")
    commands = parser.add_subparsers(dest="command", required=True)
    plan = commands.add_parser("plan", help="write the take plan of a screen")
    plan.add_argument("--screen", required=True)
    plan.add_argument("--seed-set", type=int, default=1)
    plan.add_argument("--languages", help="a subset of the screen's languages (a long-form screen's strata), comma-separated")
    plan.add_argument("--variations", help="a long-form screen: a subset of its variations, comma-separated")
    plan.add_argument("--out", help="run directory (default: under build/artifacts)")
    plan.set_defaults(run_command=command_plan)
    run = commands.add_parser("run", help="generate one arm")
    run.add_argument("--plan", required=True)
    run.add_argument("--arm", required=True)
    run.add_argument("--paired-run", help="the other registered block for the Korean noise or diagnostic arm")
    run.add_argument("--env", action="append", help="KEY=VALUE for this arm's processes; repeatable")
    run.add_argument("--vocello", help="a preserved build (default: build/vocello)")
    run.add_argument("--transcript-form", choices=TRANSCRIPT_FORMS, default="as-given",
                     help="enroll each reference with its transcript as given or unpunctuated, as recognition gives it (G-15)")
    run.add_argument("--models-root", help="a model directory other than the debug root (a built hybrid's)")
    run.add_argument("--manifest", help="a development qwenvoice_contract.json for every command (a built hybrid's)")
    run.add_argument("--variant", choices=("speed", "quality"),
                     help="run the plan's takes on this installed variant instead of the screen's own")
    run.add_argument("--stock", action="store_true",
                     help="run the 3.0 Speed and Quality packages from the research folder (RF-59)")
    run.set_defaults(run_command=lambda args: (run_arm(args), 0)[1])
    score = commands.add_parser("score", help="score an arm with the QC v2 runners")
    score.add_argument("--run", required=True)
    score.add_argument("--arm", required=True)
    score.add_argument("--cache-only", action="store_true", help="read results already in the QC cache")
    score.set_defaults(run_command=lambda args: (score_arm(args), 0)[1])
    evidence = commands.add_parser("evidence", help="read an arm's evidence again from its telemetry")
    evidence.add_argument("--run", required=True)
    evidence.add_argument("--arm", required=True)
    evidence.set_defaults(run_command=refresh_evidence)
    compare = commands.add_parser("compare", help="compare two arms of one plan")
    compare.add_argument("--run", required=True)
    compare.add_argument("--a", required=True)
    compare.add_argument("--b", required=True)
    compare.add_argument("--b-run", help="arm B's run directory when it is the same plan under another seed set")
    compare.add_argument("--floor", help="with --rule: this screen's noise-floor report, when the rule requires one")
    compare.add_argument("--repeat", help="the independent baseline repeat arm required by a self-tested rule")
    compare.add_argument("--noise-run", help="parity only: verify the floor against the second seed set's source arm")
    compare.add_argument("--reuse-exact-scores", action="store_true",
                         help="transparent only: replay verified baseline results when only WAV creation time differs")
    mode = compare.add_mutually_exclusive_group(required=True)
    mode.add_argument("--expect", choices=("identical", "noise"))
    mode.add_argument("--rule")
    compare.set_defaults(run_command=compare_arms)
    args = parser.parse_args(argv)
    try:
        if args.command in ("run", "score"):
            with screen_host("cache-only" if getattr(args, "cache_only", False) else args.command):
                return args.run_command(args)
        return args.run_command(args)
    except (ScreenError, parity.ParityError) as error:
        print(f"error: {error}", file=sys.stderr)
        return 2


if __name__ == "__main__":
    sys.exit(main())
