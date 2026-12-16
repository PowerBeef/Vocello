"""One local model per process. The recognizer sees the waveform and a language name only."""
from __future__ import annotations

import json
from pathlib import Path
import sys

CODES = {"french": "fr", "italian": "it"}
ROLES = ("asrA", "asrB")
MODELS = dict(zip(ROLES, ("asr.qwen3-asr-1.7b", "asr.whisper-large-v3"), strict=True))


def _validate(job: dict, repo: Path) -> None:
    key = job["role"]
    if key not in ROLES or not 1 <= len(job["items"]) <= 168:
        raise ValueError("unexpected language control")
    model = repo / "build/cache/qc/models" / MODELS[key]
    if (Path(job["modelDir"]) != model or model.resolve() != model or not model.is_dir()
            or job["options"] or set(job) != {"role", "modelDir", "options", "items"}):
        raise ValueError("unexpected local recognizer")
    root = repo / "build/private/qc/multimodal"
    for row in job["items"]:
        source = Path(row["audio"])
        if (row["language"] not in CODES or set(row) != {"audio", "audioSHA256", "language"}
                or source.resolve() != source or not source.is_relative_to(root)
                or source.parent.name not in ("reuse", "references") or source.suffix != ".wav"):
            raise ValueError("unexpected input")


def main() -> None:
    sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
    from qc.runners import qwen3_asr, speech_common as common, whisper
    common.offline()
    job = json.load(sys.stdin)
    _validate(job, Path(__file__).resolve().parents[2])
    key, rows = job["role"], job["items"]
    with common.stdout_to_stderr():
        engine = qwen3_asr.build_engine(job) if key == ROLES[0] else whisper.build_engine(job)
        result = []
        for row in rows:
            lang = row["language"]
            signal, duration = common.load_take_audio(row)
            if not .1 <= duration <= 30:
                raise ValueError("unexpected length")
            limited = False
            if isinstance(engine, qwen3_asr.Qwen3AsrEngine):
                limit = qwen3_asr.token_budget(duration, job["options"])
                tokens = [int(t) for t, _ in engine.model.stream_generate(
                    signal, max_tokens=limit, language=lang.capitalize(), system_prompt=None)]
                engine.mx.clear_cache()
                limited = len(tokens) >= limit
                _, text = qwen3_asr.parse_asr_output(engine._decode(tokens))
            else:
                text = str(engine.transcribe(signal, CODES[lang]).get("text", "")).strip()
            result.append({"reading": text, "limited": limited, "language": lang, "audio": row["audioSHA256"]})
    print(json.dumps(result, allow_nan=False))


if __name__ == "__main__":
    main()
