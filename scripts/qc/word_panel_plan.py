"""Fixed Japanese pitch-accent and English stress probes with verified synthetic references only."""
from __future__ import annotations

from collections import Counter, defaultdict
import sys

import quality_screen as screen
from qc import prosodic_inputs as inputs, review_reserve, store, voice_plan
from qc.speech_cache import check, identity

VERSION = {"name": "marked-words", "version": 1}
BUILTIN = {"japanese": "ono_anna", "english": "ryan"}
ROUTES = ("custom", "design", *voice_plan.ROUTES)


def lines(layout: store.Layout, source: str, rows: list) -> list:
    """Read text only from the two verified tables. Bind every row back to its audio index."""
    root, pins = inputs._source(layout, source)
    previous = sys.dont_write_bytecode
    sys.dont_write_bytecode = True
    scripts = []
    try:
        reader = inputs._reader(root)
        for lang, (base, size, _, _) in inputs.TABLES.items():
            jp = lang == "japanese"
            data = reader.ParquetFile(root/(base+".parquet"), pre_buffer=False)
            cols = ["text", "label", "speaker", "target_onset", "target_offset"]
            cols.extend(["surface_kana", "context_id"] if jp else ["target"])
            values = data.read(columns=cols, use_threads=False).to_pylist()
            check(len(values) == size)
            for v in values:
                r = rows[len(scripts)]
                word = v["surface_kana"] if jp else v["target"].casefold()
                check(r["language"] == lang and r["speaker"] == identity([inputs.SCHEMA, lang, v["speaker"]])
                      and r["lexical"] == identity([inputs.SCHEMA, lang, word]) and r["label"] == v["label"]
                      and r["start"] == v["target_onset"] and r["end"] == v["target_offset"]
                      and r["carrier"] == identity([r["lexical"], v["context_id"] if jp else v["text"]]))
                scripts.append({**r, "text": v["text"]})
    finally:
        sys.dont_write_bytecode = previous
    check(len(rows) == len(scripts) and inputs._source(layout, source)[1] == pins)
    return scripts


def select(rows: list, blocked: set[str]) -> dict:
    """Require eight readings of a sentence with one marked label, and both labels for its form."""
    sentences = defaultdict(list)
    for row in rows:
        sentences[row["language"], row["context"], row["text"]].append(row)
    possible = defaultdict(lambda: defaultdict(list))
    for (lang, context, text), readings in sentences.items():
        check(len({r["speaker"] for r in readings}) == len(readings) and 1 <= len(readings) <= 10)
        label, support = Counter(r["label"] for r in readings).most_common(1)[0]
        compact = review_reserve._compact(text, lang)
        if support < 8 or not compact or any(review_reserve._overlap(compact, old) for old in blocked):
            continue
        check(not any(c.isdigit() for c in text) and "\n" not in text and text.strip() == text and len(text) <= 256)
        option = {"language": lang, "lexical": readings[0]["lexical"], "context": context,
                  "carrier": readings[0]["carrier"], "label": label, "text": text, "support": support,
                  "observations": len(readings), "script": [identity([VERSION, lang, text])]}
        possible[lang, context][label].append(option)
    result = {}
    for language in BUILTIN:
        limits = {(0, 2): 1, (1, 2): 2, (0, 1): 5} if language == "japanese" else {(1, 2): 8}
        occupied = set()
        selected = []
        for pair, limit in limits.items():
            keys = [c for c, choices in possible.items() if c[0] == language and tuple(sorted(choices)) == pair]
            count = 0
            for key in sorted(keys, key=lambda k: identity([VERSION, k])):
                if count == limit:
                    break
                options = [min(possible[key][label], key=lambda x: (-x["support"], x["script"])) for label in pair]
                lexical = options[0]["lexical"]
                if lexical in occupied:
                    continue
                check(lexical == options[1]["lexical"] and options[0]["text"] != options[1]["text"])
                occupied.add(lexical)
                selected.append(options)
                count += 1
            check(count == limit)
        result[language] = selected
    return result


def requests(selection: dict, references: dict) -> tuple[list, dict, dict]:
    ref_draws = references["draws"]
    measurements = references["record"]["measurements"]
    chosen, draws, picks = {}, [], {}
    for language in BUILTIN:
        for i, pair in enumerate(selection[language]):
            profile = i % 2
            refs = [r for r in ref_draws if r["language"] == language and r["profile"] == profile]
            check(len(refs) == 3 and len({r["brief"] for r in refs}) == 1)
            key = voice_plan.choose([{"id": r["id"], "order": r["order"], **measurements[r["id"]]}
                                     for r in refs], transcript=True)
            check(bool(key) and key in references["takes"])
            take = references["takes"][key]
            check(take["mode"] == "design" and take["control"] is True and take["language"] == language)
            chosen[key] = take
            prefix = f"{language}-{i:02d}"
            seed = screen.take_seed(VERSION, 1, prefix)
            for n, side in enumerate(pair):
                check(side["language"] == language and side["text"] != take["text"])
                for route in ROUTES:
                    tag = prefix + f"-{n}-" + route
                    mode = route if route in ("custom", "design") else "clone"
                    draw = dict(side, name=tag, id=tag, pair=prefix, cell=route, mode=mode, hint=language,
                                seed=seed, profile=profile, stage="reuse" if mode == "clone" else "voices")
                    if mode == "custom":
                        draw.update(speaker=BUILTIN[language])
                    elif mode == "design":
                        draw.update(brief=refs[0]["brief"])
                    else:
                        draw.update(route=route, refLanguage=language, cross=False)
                        picks[tag] = key
                    draws.append(draw)
    check(len({r["id"] for r in draws}) == len(draws) == 128 and len(set(r["seed"] for r in draws)) == 16
          and len({r["text"] for r in draws}) == 32 and len(chosen) == 4 and len(picks) == 64)
    return [r for r in ref_draws if r["id"] in chosen] + draws, picks, chosen
