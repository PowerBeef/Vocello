"""Guardrails, independent enrollment and same-seed delivery comparisons."""
from __future__ import annotations

from collections import Counter, defaultdict

from qc import features, multimodal, store, voice_measure, voice_render
from qc.speech_cache import Cache, check

CUT = .4787978  # frozen whole-clip threshold from dec16-speakers-03, advisory only


def bank(layout: store.Layout, references: dict) -> dict:
    """Use the verified second-reading gallery for Built-in and separate new Design anchors for Clone."""
    folder = multimodal.session_dir(layout, "dec16-register-01")
    saved = store.read_json(folder / "plan.json")
    _, takes = voice_render.retained(folder, "voices", saved["plan"]["draws"], saved["pins"], {}, {})
    cache = Cache(layout)
    anchors: dict[str, dict] = defaultdict(dict)
    for row in saved["plan"]["draws"]:
        if row["cell"] == "second":
            anchors[row["language"]][row["speaker"]] = vector(cache, takes[row["id"]])
    check(len(anchors) == 10 and all(len(x) == 9 for x in anchors.values()))
    for name, take in references.items():
        if name.endswith("-1"):
            anchors["new-" + take["language"]][int(name.split("-")[-2])] = vector(cache, take)
    return dict(anchors)


def vector(cache: Cache, take: dict):
    pcm, rate = features.read_wav(take["audio"])
    outputs = cache.read(take, len(pcm)/rate, roles=("speaker",))
    return outputs.get("speaker", {}).get("whole")


def rank(layout: store.Layout, draws: list[dict], takes: dict, anchors: dict) -> dict:
    cache = Cache(layout)
    ranks = {}
    for row in draws:
        key = row["id"]
        if key not in takes or row["mode"] == "design":
            continue
        if row["mode"] == "clone":
            expected, target, name = 2, row["profile"], "new-" + row["refLanguage"]
        else:
            expected, target, name = 9, row["speaker"], row["language"]
        ranks[key] = voice_measure._rank(vector(cache, takes[key]), target, anchors.get(name, {}), expected)
    return ranks


def matches(r) -> bool:
    return bool(r and r["result"] == "correct" and r["target"] > CUT)


def selections(draws: list[dict], measurements: dict) -> dict:
    """Use only the predetermined source. Keep unsupported enrollments as missing attempts."""
    picks = {}
    for row in draws:
        if row["mode"] != "clone":
            continue
        stem = f"{row['refLanguage']}-source-{row['profile']}-"
        ref, enrollment = (measurements[stem + k] for k in ("0", "1"))
        ok = (all(v.get("finishReason") == "eos" and 1 <= v["seconds"] <= 30 for v in (ref, enrollment))
              and matches(enrollment.get("rank")) and ref["content"] == "dualExact")
        picks[row["id"]] = stem+"0" if ok else None
    return picks


def sample(row: dict, record: dict, m: dict, rank) -> dict:
    sample = dict(slot=row["slot"], group=row["group"], cell=row["language"]+"-"+row["mode"])
    if record["outcome"] != "generated":
        return dict(sample, status="refused" if record["outcome"] == "refused" else "missing")
    fast = record["result"]["audioQC"]
    ok = (m["finishReason"] == "eos" and fast["verdict"] == "pass"
          and m["resolvedLanguage"] == row["language"])
    safe = row["mode"] == "design" or matches(rank)
    if row["mode"] == "clone":
        safe = safe and m["overlap"]["result"] == "noSharedPhrase"
    rec = m["coverage"]["recognizers"]
    return dict(sample, status="ok" if ok else "blocked", guard=safe and not m["missing"],
                seconds=m["seconds"], pcm=m["pcm"], a=(rec.get("asrA") or {}).get("edits"),
                b=(rec.get("asrB") or {}).get("edits"))


def delivery(draws: list[dict], scores: dict) -> dict:
    """Inspect requested contrasts within seed, separately from the wording selector."""
    pairs: dict[tuple, dict] = defaultdict(dict)
    counts: dict[str, Counter] = defaultdict(Counter)
    for r in draws:
        if r["stage"] == "voices" and r["slot"]:
            pairs[r["pair"], r["slot"]][r["cell"]] = r
    for pair in pairs.values():
        left, right = pair["0"], pair["1"]
        a, b = scores[left["id"]], scores[right["id"]]
        custom = left["mode"] == "custom"
        sign = -1 if custom and not left["family"] else 1
        trait = "pace" if not custom and left["family"] else "pitch"
        tally = counts[left["mode"]+"-"+trait]
        tally["planned"] += 1
        diff = voice_measure._difference(a, b, trait)
        if diff is None:
            tally["unavailable"] += 1
        else:
            delta = sign * diff
            margin = 1 if trait == "pitch" else 10
            tally["requested" if delta >= margin else "reverse" if delta <= -margin else "small"] += 1
    return dict(counts)
