"""Deterministic development-only draw, disjoint from reserve, previous attempts and other modes."""
from __future__ import annotations

from collections import Counter
import re

import audio_qc_script_pool as pool
import quality_screen as screen
from qc import fresh_text, multimodal, review_reserve as reserve, store, voice_plan
from qc.speech_cache import check

VERSION = {"name": "preference-opportunity", "version": 1}
# Increasing numeric identity in the pinned CustomVoice config. Do not use display order.
SPEAKERS = ("aiden", "sohee", "ono_anna", "eric", "dylan", "uncle_fu", "ryan", "vivian", "serena")
CROSS = ("english", "german", "korean", "italian", "japanese",
         "portuguese", "russian", "spanish", "chinese", "french")


def inputs(layout: store.Layout, source: str) -> tuple[dict, list[str]]:
    spec = reserve.contract(layout)
    skip = spec["framePerLanguage"]
    blocked, frame = reserve._frame(layout, {**spec, "framePerLanguage": skip + 512})
    manifests, earlier, _ = reserve._archive(layout, None)
    blocked.update(earlier)
    seen: Counter[str] = Counter()
    for row in frame:
        lang = row["language"]
        seen[lang] += 1
        if seen[lang] <= skip:
            blocked.add(reserve._compact(row["text"], lang))
    blocked.update(pool.legacy_texts(store.read_json(layout.root / "config/language-bench-corpus.json")))
    # Include refused or never-rendered development requests not present in take manifests.
    for manifest in multimodal.multimodal_root(layout).glob("*/plan.json"):
        check(manifest.resolve() == manifest.absolute())
        doc = store.read_json(manifest)
        plan = doc.get("plan")
        if isinstance(plan, dict):
            for request in plan.get("draws", []):
                if request.get("text") and request.get("language") in store.LANGUAGES:
                    blocked.add(reserve._compact(request["text"], request["language"]))
    path = layout.private / multimodal.validate_session_name(source) / "chinese.json"
    check(path.absolute() == path.resolve())
    zh = store.read_json(path)
    check(isinstance(zh, list) and len(zh) == 10 and all(re.fullmatch(r"[一-鿿]{12,40}。", t) for t in zh))
    selected = {}
    for lang in store.LANGUAGES:
        rows = [r for r in frame if r["language"] == lang][skip:]
        if lang == "chinese":
            rows = [{"language": lang, "text": t, "length": len(t)-1} for t in zh]
        lo, hi = pool.LENGTH_WINDOWS[lang]
        subset = fresh_text.select(rows, blocked, [[lo, (lo+hi)//2 if lang != "chinese" else hi, 10]])
        selected[lang] = [r["text"] for r in subset]
        blocked.update(reserve._compact(t, lang) for t in selected[lang])
    return selected, manifests


def draws(texts: dict, book: dict) -> list[dict]:
    result = []
    check(set(texts) == set(store.LANGUAGES) == set(CROSS) and len(CROSS) == 10)
    check(len({t for lines in texts.values() for t in lines}) == 100)
    for i, lang in enumerate(store.LANGUAGES):
        lines = texts[lang]
        check(len(lines) == 10 and CROSS[i] != lang)
        for profile in range(2):
            for order in range(2):
                key = f"{lang}-source-{profile}-{order}"
                text = lines[6 + 2*profile + order]
                result.append(dict(stage="references", id=key, pair=key, cell="reference", profile=profile,
                                   order=order, brief=book["profiles"][profile], mode="design", language=lang,
                                   hint=lang, script=[store.sha256_text(text)], text=text,
                                   seed=screen.take_seed(VERSION, 1, key)))
        for j, mode in enumerate(("custom", "design", "clone")):
            for family in range(2):
                text = lines[2*j+family]
                pair = f"{lang}-{mode}-{family}"
                for side in range(2):
                    group = pair + "-" + str(side)
                    spec = {}
                    if mode == "custom":
                        spec["speaker"] = SPEAKERS[(2*i+family) % 9]
                        if side:
                            spec["delivery"] = book["frames"]["custom"].format(book["traits"]["pitch"][family])
                    elif mode == "design":
                        trait = ("pitch", "pace")[family]
                        spec["brief"] = book["frames"]["design"].format(book["traits"][trait][side])
                    else:
                        spec.update(profile=family, refLanguage=CROSS[i] if family else lang,
                                    route=voice_plan.ROUTES[side], cross=bool(family))
                    for slot in range(5):
                        if slot == 0 and (family or side):
                            continue
                        result.append(dict(stage="reuse" if mode == "clone" else "voices", group=group,
                                           id=f"{group}-{slot}", mode=mode, language=lang, hint=lang, pair=pair,
                                           cell=str(side), family=family, slot=slot, text=text,
                                           script=[store.sha256_text(text)], seed=screen.take_seed(VERSION, slot or 1, pair),
                                           **spec))
    check(len(result) == len({r["id"] for r in result}) == 550 and len({r["seed"] for r in result}) == 280)
    return result
