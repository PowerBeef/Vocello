"""Prospective text only. Never inspect scores, open audio, synthesize, or change the AQ-02 pool."""
from __future__ import annotations

from collections import Counter
import hashlib
import json
from typing import Any

import audio_qc_script_pool as pool
from qc import store
from qc.review_contract import MultimodalError

AXES = ("content", "localArtifact", "delivery", "speaker")
PANELS = {"challenge": 48, "surveillance": 96}
INPUTS = ("audio-qc-script-pool-sources.json", "audio-qc-script-pool.json", "language-bench-corpus.json")


def contract(layout: store.Layout) -> dict[str, Any]:
    spec = store.read_json(layout.config / "review-reserve-v1.json")
    if (spec["schema"] != "vocello.qc.review-text/1" or spec["seed"] != "vocello-qc-reserve-1"
            or type(spec["framePerLanguage"]) is not int or spec["framePerLanguage"] != 64
            or set(spec["sourceSHA256"]) != set(INPUTS)):
        raise MultimodalError("invalid text reserve contract")
    for name, count in PANELS.items():
        quotas = spec[name]
        if (set(quotas) != set(store.LANGUAGES) or any(type(n) is not int or n <= 0 for n in quotas.values())
                or sum(quotas.values()) != count):
            raise MultimodalError("invalid text reserve quotas")
    return spec


def _compact(text: str, language: str) -> str:
    if not isinstance(text, str) or not text.strip() or language not in store.LANGUAGES:
        raise MultimodalError("missing or invalid historical text or language")
    return "".join(pool.lm.normalized_tokens(text, language))


def _texts(doc: dict[str, Any], *, bridge: bool) -> set[str]:
    if bridge:
        rows = doc["attemptsPerArm"]
    elif doc["schema"] == store.TAKES_SCHEMA:
        rows = doc["takes"]
    else:
        raise MultimodalError("unsupported exposure manifest")
    if not isinstance(rows, list):
        raise MultimodalError("invalid exposure manifest")
    texts = set()
    for item in rows:
        take = item["request"] if bridge else item
        ref = item.get("reference", {}) if bridge else {}
        for source in (item, take, ref):
            if (source.get("personal") or source.get("referencePersonal")
                    or str(source.get("privacy")).lower() == "personal"):
                raise MultimodalError("personal material is excluded from the text reserve")
        language = take["language"]
        texts.add(_compact(take["text"], language))
        transcript = ref.get("transcript") if bridge else take.get("referenceText")
        if transcript:
            texts.add(_compact(transcript, take.get("referenceLanguage") or language))
    return texts - {""}


def _archive(layout: store.Layout, frozen: list[str] | None) -> tuple[list[str], set[str], set[str]]:
    """Recreate the original draw frame. New material can invalidate it, never redraw it."""
    remaining = Counter(frozen or [])
    digests, prior, later = [], set(), set()
    for pattern in ("runs/*/takes.json", "manifests/*.json", "multimodal/*/bridge.json"):
        for path in layout.private.glob(pattern):
            if not path.resolve().is_relative_to(layout.private.resolve()):
                raise MultimodalError("exposure manifest outside private QC storage")
            raw = path.read_bytes()
            digest = hashlib.sha256(raw).hexdigest()
            texts = _texts(json.loads(raw), bridge=path.name == "bridge.json")
            if frozen is None or remaining[digest] > 0:
                digests.append(digest)
                remaining[digest] -= 1
                prior.update(texts)
            else:
                later.update(texts)
    if any(n > 0 for n in remaining.values()) or not prior:
        raise MultimodalError("missing or changed historical text manifests")
    return sorted(digests), prior, later - prior


def _frame(layout: store.Layout, spec: dict[str, Any]) -> tuple[set[str], list[dict[str, Any]]]:
    config = layout.root / "config"
    if any(store.sha256_file(config / name) != spec["sourceSHA256"][name] for name in INPUTS):
        raise MultimodalError("text source identity changed")
    sources, original, legacy = [store.read_json(config / name) for name in INPUTS]
    directory = pool.source_directory(sources)
    if (pool.sources_issues(sources) or sources["license"]["spdx"] != "CC0-1.0"
            or not pool.verified_file(directory / sources["license"]["path"], sources["license"])):
        raise MultimodalError("missing or invalid local CC0 text sources or license")
    exposed = {_compact(e["text"], e["language"]) for e in original["entries"]}
    frame = []
    try:
        for entry, _, ranked in pool.ranked_candidates(sources, directory, legacy,
                                                       limit=pool.PER_LANGUAGE + spec["framePerLanguage"]):
            language = entry["language"]
            rows = list(ranked.values())
            prefix = [(e["sourceLine"], e["text"]) for e in original["entries"] if e["language"] == language]
            if len(prefix) != pool.PER_LANGUAGE or rows[:pool.PER_LANGUAGE] != prefix:
                raise MultimodalError("the pinned script pool no longer reproduces")
            for line, text in rows[pool.PER_LANGUAGE:]:
                frame.append({"language": language, "sourceLine": line, "sourceSHA256": entry["sha256"],
                              "text": text, "textSHA256": pool.lm.text_sha256(text),
                              "length": len(pool.normalized_units(text, language)), "unit": pool.unit_for(language)})
    except pool.ScriptPoolError:
        raise MultimodalError("missing or changed local sentence cache") from None
    return exposed, frame

def _overlap(left: str, right: str) -> bool:
    """Reject containment or a shared contiguous block covering 80% of the longer string."""
    if left in right or right in left:
        return True
    short, long = (left, right) if len(left) <= len(right) else (right, left)
    size = (4 * len(long) + 4) // 5
    return len(short) >= size and any(short[i:i + size] in long for i in range(len(short) - size + 1))


def _draw(spec: dict[str, Any], frame: list[dict[str, Any]], known: set[str]) -> tuple[list, dict]:
    keys = [_compact(r["text"], r["language"]) for r in frame]
    eligible = {lang: [] for lang in store.LANGUAGES}
    for i, (key, row) in enumerate(zip(keys, frame)):
        if (not key or any(_overlap(key, text) for text in known)
                or any(i != j and _overlap(key, other) for j, other in enumerate(keys))):
            continue
        eligible[row["language"]].append((pool.order_hash(row["language"], key, spec["seed"]), row))
    selected, counts = [], {}
    axis = 0
    for lang, group in eligible.items():
        group.sort(key=lambda pair: pair[0])
        quotas = {name: spec[name][lang] for name in PANELS}
        if len(group) < sum(quotas.values()):
            raise MultimodalError(f"insufficient disjoint text for {lang}")
        counts[lang] = {"frame": sum(r["language"] == lang for r in frame), "eligible": len(group), **quotas}
        index = 0
        for name, count in quotas.items():
            for _, row in group[index:index + count]:
                draw = {**row, "cohort": name, "inclusion": {"numerator": count, "denominator": len(group)}}
                if name == "challenge":
                    draw["plannedAxis"] = AXES[axis % len(AXES)]
                    axis += 1
                selected.append(draw)
            index += count
    return selected, counts


def design(rows: list[dict]) -> dict:
    """Assign text to proposed modes only. No speakers, audio, labels or traffic assumptions."""
    if (Counter(row["cohort"] for row in rows) != PANELS
            or len({r["textSHA256"] for r in rows}) != len(rows)
            or Counter(r["plannedAxis"] for r in rows if r["cohort"] == "challenge") != dict.fromkeys(AXES, 12)):
        raise MultimodalError("inconsistent design cohorts")
    modes = ("custom", "design", "clone")
    fixed = {"speaker": "clone", "delivery": "design", "content": "custom"}
    assignments = []
    totals = {name: Counter() for name in PANELS}
    sources = {name: set() for name in PANELS}
    by_language = {}
    for lang in store.LANGUAGES:
        group = sorted((r for r in rows if r["language"] == lang), key=lambda r: (r["length"], r["textSHA256"]))
        if not group or len({r["unit"] for r in group}) != 1:
            raise MultimodalError("missing language or mixed length units")
        local = {name: Counter() for name in PANELS}
        # Count fixed challenges first. Break remaining length-block ties by
        # a text hash so the shortest item does not always get the same mode.
        for row in sorted(group, key=lambda r: r.get("plannedAxis") not in fixed):
            cohort = row["cohort"]
            axis = row.get("plannedAxis")
            mode = fixed.get(axis) if axis is not None else None
            if mode is None:
                # Prefer balance within each language before breaking ties across languages.
                mode = min(modes, key=lambda m: (local[cohort][m], totals[cohort][m],
                                                 store.sha256_text(row["textSHA256"] + m)))
            local[cohort][mode] += 1
            totals[cohort][mode] += 1
            sources[cohort].add(row["sourceSHA256"])
            assignments.append((row["textSHA256"], lang, cohort, axis, mode, row["length"], row["unit"]))
        by_language[lang] = {"unit": group[0]["unit"], "shortest": group[0]["length"],
                             "longest": group[-1]["length"], "modes": local}
    if len(assignments) != len(rows):
        raise MultimodalError("unassigned text")
    return {"modeTotals": totals, "languages": by_language,
            "sourceFilesInBothCohorts": len(sources["challenge"] & sources["surveillance"]),
            "assignmentSHA256": store.sha256_text(store.canonical_json(assignments)),
            "unverified": ["promptFamilies", "speakers", "references", "recordings", "independentVotes"],
            "status": "NOT_ASSESSED", "neverGates": True}


def reserve(layout: store.Layout, session: str | None = None, *, verify: str | None = None,
            plan_modes: bool = False) -> dict[str, Any]:
    from qc.multimodal import session_dir

    if plan_modes and not verify:
        raise MultimodalError("mode planning requires a verified text reserve")
    if session is not None and verify is not None:
        raise MultimodalError("choose either freezing or verification")
    name = session if session is not None else verify
    directory = session_dir(layout, name) if name is not None else None
    if directory and (not directory.resolve().is_relative_to(layout.private.resolve())
                      or (directory / "reserve.json").is_symlink()):
        raise MultimodalError("text reserve must stay in private storage")
    if session and directory and directory.exists():
        raise MultimodalError("text reserve session already exists")
    saved = store.read_json(directory / "reserve.json") if verify and directory else None
    spec = contract(layout)
    digests, prior, later = _archive(layout, saved["manifests"] if saved is not None else None)
    pool_keys, frame = _frame(layout, spec)
    rows, counts = _draw(spec, frame, prior | pool_keys)
    summary = {
        "status": "NOT_ASSESSED", "neverGates": True, "textOnly": True, "plannedTexts": PANELS,
        "priorManifests": len(digests), "knownPoolTexts": len(prior & pool_keys), "poolTexts": len(pool_keys),
        "strata": counts, "contractSHA256": store.sha256_text(store.canonical_json(spec)),
        "selectionSHA256": store.sha256_text(store.canonical_json(rows)),
    }
    packet = {"contract": spec, "manifests": digests, "rows": rows, "summary": summary}
    if verify:
        if store.canonical_json(saved) != store.canonical_json(packet):
            raise MultimodalError("frozen text selection or archive binding changed")
        if any(_overlap(key, t) for key in (_compact(r["text"], r["language"]) for r in rows) for t in later):
            raise MultimodalError("reserved text overlaps a later QC manifest")
    elif session and directory:
        directory.mkdir(mode=0o700, parents=True, exist_ok=False)
        store.write_json_atomic(directory / "reserve.json", packet)
    result = {**summary, "operation": "verified" if verify else "frozen" if session else "preview"}
    if plan_modes:
        result["design"] = design(rows)
    return result
