"""Fixed development draw for local Built-in, Design and synthetic Clone comparisons."""
from __future__ import annotations

from collections import Counter
from typing import Any

import quality_screen as screen
from qc import multimodal, store
from qc.speech_cache import check, identity

POOL = "7cd1e6f4f4a914b7d710e391cb654be043a1c51c80b8ec3732917df12d0a6a8a"
BRIEFS = "be09ca10d06507983d59d6f6cc32c578905f5815278d57f483ce294a42cdb1a9"
LANGUAGES = ("italian", "korean", "portuguese", "russian", "japanese",
             "french", "english", "german", "chinese", "spanish")
TRAITS = ("pitch", "pace", "energy", "air", "accent")
ROUTES = ("clone_audio_only", "clone_transcript_backed")
STAGES = ("references", "reuse", "voices")
VERSION = {"name": "voice-matrix", "version": 1}
SHORT = ("korean", "russian", "japanese", "portuguese", "french", "english")
SHORT_ROWS = (59, 58, 57, 56, 55, 53)


def _script(rows: list[dict]) -> dict:
    check(1 <= len(rows) <= 3 and len({r["language"] for r in rows}) == 1
          and all(r["split"] == "calibration" and r["textSHA256"] == store.sha256_text(r["text"]) for r in rows))
    return {"script": [r["id"] for r in rows], "language": rows[0]["language"],
            "text": " ".join(r["text"] for r in rows)}


def _requests(language: str, pool: list[dict], speakers: list[str], book: dict) -> list[dict]:
    """Vary one instruction at a time. Keep paired text and seed fixed even for Auto."""
    i = LANGUAGES.index(language)
    rows = sorted([r for r in pool if r["language"] == language and r["split"] == "calibration"],
                  key=lambda r: (-r["length"], r["id"]))
    check(len(rows) == 60 and len({r["textSHA256"] for r in rows}) == 60)
    out = []

    def add(stage: str, case: str, cell: str, mode: str, text: list[dict], **fields: Any) -> None:
        group = language + "-" + case
        seed = screen.take_seed(VERSION, 1, group)
        out.append({"stage": stage, "id": group + "-" + cell, "pair": group, "cell": cell, "mode": mode,
                    "seed": seed, "hint": language, **_script(text), **fields})

    for persona, brief in enumerate(book["profiles"]):
        # Never use a target text for its own reference. Keep all attempts, including ineligible references.
        for n, indices in enumerate(((0, 1, 2), (18, 19), (45,))):
            add("references", f"ref{persona}-{n}", "reference", "design", [rows[k] for k in indices],
                profile=persona, order=n, brief=brief)
        for ref in (language, LANGUAGES[(i + 1) % len(LANGUAGES)]):
            for route in ROUTES:
                add("reuse", f"clone{persona}", ref + "-" + route, "clone", [rows[39 + persona]],
                    profile=persona, refLanguage=ref, route=route, cross=language != ref)

    def phrase(key: str, side: int, mode: str) -> str:
        options = book["traits"][key]
        return book["frames"][mode].format((options[language] if key == "accent" else options)[side])

    for n, key in enumerate(TRAITS):
        for side in (0, 1):
            add("voices", "design-" + key, str(side), "design", [rows[12 + 7 * n]],
                trait=key, brief=phrase(key, side, "design"))
        if n == 0:
            add("voices", "design-" + key, "repeat", "design", [rows[12]],
                trait=key, brief=phrase(key, 0, "design"))

    for j, speaker in enumerate(speakers):
        key, side = TRAITS[(i + j) % len(TRAITS)], (i + j) % 2
        request = {"speaker": speaker, "trait": key, "side": side}
        # Shared texts across all speakers disallow recognizing identity by the reading.
        text = [rows[(5, 29, 54)[i % 3]]]
        for cell in ("neutral", "instructed", "auto", "second", "repeat"):
            if cell == "repeat" and j != i % len(speakers):
                continue
            spec: dict[str, Any] = dict(request)
            if cell == "instructed":
                spec["delivery"] = phrase(key, side, "custom")
            if cell == "auto":
                spec["hint"] = "auto"
            add("voices", speaker, cell, "custom", [rows[37]] if cell == "second" else text, **spec)
    return out



def _validate(draws: list[dict]) -> None:
    check(len({r["id"] for r in draws}) == len(draws)
          and Counter(r["stage"] for r in draws) == {"references": 60, "reuse": 80, "voices": 480})
    for name in {r["pair"] for r in draws}:
        group = [row for row in draws if row["pair"] == name]
        cells = {r["cell"]: r for r in group}
        check(len(cells) == len(group)
              and all(len({identity(r[field]) for r in group}) == 1 for field in ("language", "mode", "stage", "seed")))
        if group[0]["mode"] == "custom":
            check(set(cells) - {"repeat"} == {"neutral", "auto", "instructed", "second"}
                  and len({r["speaker"] for r in group}) == 1)
            # This anchor is intentionally on different words. All delivery comparisons must agree.
            anchor = cells.pop("second")
            check(set(anchor["script"]).isdisjoint(cells["neutral"]["script"])
                  and anchor["text"] != cells["neutral"]["text"])
        check(len({identity([r["script"], r["text"]]) for r in cells.values()}) == 1)


def _short(draws: list[dict], pool: list[dict]) -> list[dict]:
    """A separate development cohort. Never fill, replace or drop cells in the primary matrix."""
    out = []
    existing = {v for r in draws for v in r["script"]}
    for language in SHORT:
        rows = sorted([r for r in pool if r["language"] == language and r["split"] == "calibration"],
                      key=lambda r: (-r["length"], r["id"]))
        prototypes = [r for r in draws if r["stage"] == "references" and r["language"] == language and r["order"] == 0]
        check(sorted(r["profile"] for r in prototypes) == [0, 1])
        for sample in prototypes:
            for n, index in enumerate(SHORT_ROWS):
                brief = _script([rows[index]])
                check(existing.isdisjoint(brief["script"]))
                group = f"{language}-s{sample['profile']}-{n}"
                out.append(dict(sample | brief, id=group + "-ref", pair=group, order=n,
                                seed=screen.take_seed(VERSION, 1, group)))
    # Keep the original target words and seeds. Add French targets from every short
    # source and English targets from French. Use one reference for both routes if eligible.
    for row in draws:
        if row["stage"] != "reuse":
            continue
        if row["refLanguage"] in SHORT:
            out.append(row)
        if row["cross"] or row["language"] not in ("english", "french"):
            continue
        for ref in (SHORT if row["language"] == "french" else ("french",)):
            if ref == row["language"]:
                continue
            cell = ref + "-" + row["route"]
            if not any(r["pair"] == row["pair"] and r["cell"] == cell for r in draws):
                out.append(dict(row, id=row["pair"] + "-" + cell, cell=cell, refLanguage=ref, cross=True))
    check(len({r["id"] for r in out}) == len(out)
          and Counter(r["stage"] for r in out) == {"references": 72, "reuse": 68})
    return out


def _pitch_panel(draws: list[dict], bank: list[dict], book: dict, speakers: list[str]) -> list[dict]:
    """Fresh same-seed contrasts with the existing instruction wording. Keep neutral and enrollment distinct."""
    used = {v for r in draws for v in r["script"]}
    out = []
    for lang in LANGUAGES:
        rows = sorted([r for r in bank if r["language"] == lang and r["split"] == "calibration"],
                      key=lambda r: (-r["length"], r["id"]))
        check(len(rows) == 60 and len(set(speakers)) == len(speakers) == 9)
        check(all(rows[n]["id"] not in used and n not in SHORT_ROWS for n in (22, 47)))
        for speaker in [*speakers, None]:
            mode = "custom" if speaker else "design"
            group = lang + "-pitch-" + (speaker or "design")
            seed = screen.take_seed(VERSION, 1, group)
            cells = ("plain", "low", "high", "second") if speaker else ("low", "high")
            for cell in cells:
                request: dict[str, Any] = _script([rows[22 if cell == "second" else 47]])
                if speaker:
                    request["speaker"] = speaker
                if cell in ("low", "high"):
                    side = int(cell == "high")
                    phrase = book["frames"][mode].format(book["traits"]["pitch"][side])
                    request["delivery" if speaker else "brief"] = phrase
                out.append({"stage": "voices", "id": group + "-" + cell, "pair": group, "cell": cell,
                            "mode": mode, "seed": seed, "hint": lang, "trait": "pitch", **request})
    check(len(out) == len({r["id"] for r in out}) == 380 and len({r["seed"] for r in out}) == 100)
    return out


def plan(layout: store.Layout, source: str, *, short: bool = False, pitch_panel: bool = False,
         combined_design: bool = False, rotation: int | None = None) -> dict:
    check(sum((short, pitch_panel, combined_design, rotation is not None)) <= 1)
    pool = layout.root / "config/audio-qc-script-pool.json"
    briefs = layout.private / multimodal.validate_session_name(source) / "briefs.json"
    contract = layout.root / "Sources/Resources/qwenvoice_contract.json"
    check(briefs.resolve() == briefs.absolute() and store.sha256_file(briefs) == BRIEFS
          and store.sha256_file(pool) == POOL)
    speakers = store.read_json(contract)["speakers"]["Built-in"]
    check(set(LANGUAGES) == set(store.LANGUAGES) and len(set(speakers)) == len(speakers) == 9)
    bank = store.read_json(pool)["entries"]
    book = store.read_json(briefs)
    draws = [row for lang in LANGUAGES for row in _requests(lang, bank, speakers, book)]
    _validate(draws)
    if rotation is not None:
        from qc import voice_rotation
        subset = voice_rotation.select(draws, _short(draws, bank), _pitch_panel(draws, bank, book, speakers),
                                       speakers, rotation)
        return {"schema": "vocello.qc.voice-rotation/1", "briefs": BRIEFS, "pool": POOL,
                "contract": store.sha256_file(contract), "version": VERSION, "draws": subset,
                "rotation": rotation, "evaluationOnly": True, "outcomeInformed": True, "neverGates": True}
    if short:
        draws = _short(draws, bank)
    elif pitch_panel:
        draws = _pitch_panel(draws, bank, book, speakers)
    elif combined_design:
        from qc import combined_design as combined
        draws = combined.draws(layout, draws, bank, book, speakers)
        return {"schema": "vocello.qc.combined-design/1", "briefs": BRIEFS, "pool": POOL,
                "contract": store.sha256_file(contract), "version": combined.VERSION, "draws": draws,
                "evaluationOnly": True, "neverGates": True}
    return {"schema": "vocello.qc.voice-matrix/1", "briefs": BRIEFS, "pool": POOL,
            "contract": store.sha256_file(contract), "version": VERSION, "draws": draws,
            "evaluationOnly": True, "neverGates": True}


def choose(candidates: list[dict], *, transcript: bool) -> str | None:
    """Prefer dual-exact references in fixed order. Never infer a transcript from the script alone."""
    ordered = sorted(candidates, key=lambda r: r["order"])
    count = len(ordered)
    check(count in (3, len(SHORT_ROWS)) and [r["order"] for r in ordered] == list(range(count))
          and len({r["id"] for r in ordered}) == count)
    usable = [r for r in ordered if r["outcome"] == "generated" and r.get("finishReason") == "eos"
              and 1 <= r["seconds"] <= 30]
    exact = [r for r in usable if r["content"] == "dualExact"]
    options = exact if transcript or exact else usable
    return options[0]["id"] if options else None


def selections(draws: list[dict], scores: dict) -> dict:
    refs = [r for r in draws if r["stage"] == "references"]
    check(set(scores) == {r["id"] for r in refs})
    result = {}
    for row in draws:
        if row["stage"] != "reuse":
            continue
        group = [{"id": r["id"], "order": r["order"], **scores[r["id"]]} for r in refs
                 if r["profile"] == row["profile"] and r["language"] == row["refLanguage"]]
        result[row["id"]] = choose(group, transcript=row["route"] == ROUTES[1])
    return result
