"""Prospective Japanese readings on fresh public text and a separate known-case replay."""
from __future__ import annotations

from collections import defaultdict
import csv
from pathlib import Path

import quality_screen as screen
from qc import fleurs, fresh_text, multimodal, prosodic_inputs, review_reserve as reserve, store
from qc import voice_matrix, voice_plan, voice_render, word_panel_plan as marked
from qc.speech_cache import check, identity

LANG = "japanese"
SPLIT = "train"


def choose(rows: list[list[str]], blocked: set[str], seen: set[str], rule: dict) -> list[dict]:
    """File and group order use disjoint hashes. The signal and duration never select an example."""
    grouped = defaultdict(list)
    for group, name, text, _, _, frames, _ in rows:
        if group not in seen and fresh_text.eligible(text) and not any(c.isascii() and c.isalpha() for c in text):
            grouped[group, text].append((name, int(frames)))
    candidates = []
    for (group, text), files in grouped.items():
        order = sorted((identity([fleurs.REVISION, LANG, name]), name, count) for name, count in files)
        if len(order) < rule["recordings"]:
            continue
        key = identity([fleurs.REVISION, LANG, group])
        evidence = [{"id": digest, "file": name, "samples": count} for digest, name, count in order[:rule["recordings"]]]
        candidates.append({"group": key, "text": text, "language": LANG, "files": evidence,
                           "length": len(reserve._compact(text, LANG)), "textSHA256": store.sha256_text(text)})
    selected = fresh_text.select(sorted(candidates, key=lambda r: (r["group"], r["textSHA256"])), blocked, rule["quotas"])
    check(len({r["group"] for r in selected}) == len(selected))
    return selected


def material(layout: store.Layout, source: str) -> tuple[Path, Path]:
    path = layout.private / multimodal.validate_session_name(source) / "fleurs/data/ja_jp"
    table = path / "train.tsv"
    archive = path / "audio/train.tar.gz"
    check(all(p.resolve() == p.absolute() for p in (table, archive)))
    return table, archive


def fresh(layout: store.Layout, source: str, rule: dict, excluded: set[str], frozen: list[str] | None) -> dict:
    table, _ = material(layout, source)
    pins = fleurs.PINS["ja_jp", SPLIT]
    check(store.sha256_file(table) == pins[0])
    with table.open(encoding="utf-8", newline="") as stream:
        rows = list(csv.reader(stream, delimiter="\t", quoting=csv.QUOTE_NONE))
    # Reconstruct all prior FLEURS selections, including groups that did not reach scoring.
    prior = fleurs._select(rows, LANG, excluded, fleurs.PER_SPLIT + fleurs.ADDITIONAL_JA[SPLIT])
    manifests, history, _ = reserve._archive(layout, frozen)
    blocked = excluded | history | {reserve._compact(r["text"], LANG) for r in prior.values()}
    return {"pins": list(pins), "manifests": manifests, "excluded": identity(sorted(blocked)),
            "rows": choose(rows, blocked, {r["group"] for r in prior.values()}, rule)}


def known(layout: store.Layout, source: str, controls: str, original: str, excluded: set[str]) -> tuple[list, dict]:
    """Recover the entire marked Built-in stratum, including ordinary deliveries."""
    public = multimodal.session_dir(layout, controls)
    parent = multimodal.session_dir(layout, original)
    indexed, _ = prosodic_inputs.records(layout, source, public, "", step="report")
    groups = marked.select(marked.lines(layout, source, indexed["rows"]), excluded)[LANG]
    expected = []
    for i, pair in enumerate(groups):
        prefix = f"{LANG}-{i:02d}"
        for j, side in enumerate(pair):
            key = prefix + f"-{j}-custom"
            expected.append(dict(side, name=key, id=key, pair=prefix, cell="custom", mode="custom",
                                 speaker=marked.BUILTIN[LANG], hint=LANG, seed=screen.take_seed(marked.VERSION, 1, prefix),
                                 profile=i % 2, stage="voices"))
    saved = store.read_json(parent / "plan.json")
    check(saved["plan"]["source"] == indexed["pins"] and len(expected) == 16 and
          [r for r in saved["plan"]["draws"] if r["language"] == LANG and r["mode"] == "custom"] == expected)
    results, _ = voice_render.retained(parent, "voices", saved["plan"]["draws"], saved["pins"], {}, {})
    return expected, {r["id"]: results[r["id"]]["pcm"] for r in expected}


def new_requests(rows: list[dict], anchors: list[dict], rule: dict) -> list[dict]:
    draws = []
    for i, row in enumerate(rows):
        profile = i % 2
        pair = f"ja-{i:02d}"
        briefs = {r["brief"] for r in anchors if r["language"] == LANG and r["profile"] == profile}
        check(len(briefs) == 1 and row["textSHA256"] == store.sha256_text(row["text"]) and row["language"] == LANG)
        for cell in marked.ROUTES:
            mode = cell if cell in ("custom", "design") else "clone"
            key = pair + "-" + cell
            draw = dict(id=key, name=key, pair=pair, cell=cell, profile=profile, language=LANG, hint=LANG,
                        mode=mode, text=row["text"], script=[row["textSHA256"]], stage="reuse" if mode == "clone" else "voices",
                        seed=screen.take_seed(rule, rule["seedSet"], pair))
            if mode == "custom":
                draw["speaker"] = marked.BUILTIN[LANG]
            elif mode == "design":
                draw["brief"] = next(iter(briefs))
            else:
                draw.update(route=cell, refLanguage=LANG, cross=False)
            draws.append(draw)
    check(len(draws) == len(rows)*4 == len({r["id"] for r in draws}) and len({r["seed"] for r in draws}) == len(rows))
    return draws


def plan(layout: store.Layout, source: str, short: str, controls: str, original: str, head: str, rule: dict,
         frozen: list[str] | None) -> tuple[dict, dict]:
    exposed, frame = reserve._frame(layout, reserve.contract(layout))
    excluded = exposed | {reserve._compact(r["text"], r["language"]) for r in frame}
    prior, pcm = known(layout, source, controls, original, excluded)
    subset = fresh(layout, source, rule, excluded, frozen)
    archive = {}
    voice_matrix._run_locked(layout, source, short, "report", "references", head, True, archive)
    stage = archive["references"]
    record = stage["record"]
    check(not record["errors"] and not record["runnerFailures"])
    draws = new_requests(subset["rows"], stage["draws"], rule)
    picks = voice_plan.selections(stage["draws"] + draws, record["measurements"])
    needed = set(picks.values())
    chosen = [r for r in stage["draws"] if r["id"] in needed]
    refs = {r["id"]: stage["takes"][r["id"]] for r in chosen}
    check(len(chosen) == len(needed) == len({t["audioSHA256"] for t in refs.values()}) == 2
          and all(r["language"] == LANG and record["measurements"][r["id"]]["content"] == "dualExact" for r in chosen))
    return {"schema": "vocello.qc.ja-reading/1", "material": subset, "knownPCM": pcm, "rule": rule,
            "source": identity(record), "picks": picks, "draws": chosen + draws + prior, "neverGates": True}, refs


def subset(plan: dict, arm: str) -> list[dict]:
    if arm == "base":
        return plan["draws"]
    rows = [r for r in plan["draws"] if r["mode"] == "custom"]
    if arm == "noise":
        rule = plan["rule"]
        noise = [dict(r, seed=screen.take_seed(rule, rule["noiseSeedSet"], r["pair"])) for r in rows]
        check({r["seed"] for r in rows}.isdisjoint(r["seed"] for r in noise))
        return noise
    check(arm in ("repeat", "trial"))
    return rows
