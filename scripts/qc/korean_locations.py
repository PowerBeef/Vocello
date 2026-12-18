"""Exploratory overlap of existing Korean alerts. A shared alert is not an omission label."""
from __future__ import annotations

from collections import defaultdict
from itertools import groupby

from qc.speech_cache import check, identity


def _overlap(row: dict) -> bool:
    """Both text contexts, four reference-relative tracks and the 50% subset comparison."""
    return row["joined"] and row["isolated"] and row["relative"] == "absent" and row["targetVote"] == "omit"


def _runs(rows: list[dict]) -> list[list[dict]]:
    """Contiguous alert runs within one verified section only."""
    return [list(group) for alert, group in groupby(rows, lambda r: r["alert"]) if alert]


def _sections(items: list[tuple]) -> dict:
    rows = [r for _, section in items for r in section]
    groups = [group for _, section in items for group in _runs(section)]
    endings = [group for group in groups if group[-1]["last"]]
    return {"sections": len(items), "sentences": len(rows), "alerts": sum(r["alert"] for r in rows),
            "withAlert": sum(any(r["alert"] for r in section) for _, section in items),
            "overlap": sum(_overlap(r) for r in rows), "runs": len(groups),
            "longest": max(map(len, groups), default=0), "runsToSectionEnd": len(endings),
            "alertsInEndingRuns": sum(map(len, endings))}


def _paired(sections: list[tuple]) -> dict:
    """A moved boundary is not a repeat of the same section. Keep unmatched positions visible."""
    paired = defaultdict(dict)
    for _, group in sections:
        first, last = group[0], group[-1]
        key = first["script"], first["position"], last["position"]
        seed = first["seedSet"]
        check(seed in (1, 2) and seed not in paired[key])
        paired[key][seed] = group
    matched = unmatched = positions = 0
    repeated = []
    for (_, left, right), attempts in paired.items():
        if len(attempts) != 2:
            unmatched += 1
            continue
        matched += 1
        positions += right-left+1
        rows = []
        for a, b in zip(attempts[1], attempts[2], strict=True):
            check(a["position"] == b["position"] and a["last"] == b["last"])
            rows.append(dict(a, alert=_overlap(a) and _overlap(b)))
        for run in _runs(rows):
            repeated.append({"deliveries": [attempts[i][0]["project"]+1 for i in (1, 2)],
                             "startSentence": run[0]["position"]+1, "endSentence": run[-1]["position"]+1,
                             "atSectionEnd": run[-1]["last"]})
    return {"pairedSections": matched, "unpairedSections": unmatched,
            "pairedPositions": positions, "repeatedOverlap": repeated}


def _selection(rows: list, facts: list) -> dict:
    """Apply the two-section Korean rule after inspect binds deliveries to the original requests."""
    requests = [i for i, fact in enumerate(facts) if fact["outcome"] == "generated"]
    refused = [i for i, fact in enumerate(facts) if fact["outcome"] == "refused"]
    check(len(requests) + len(refused) == len(facts))
    selected, unsupported = [], []
    pairs = defaultdict(dict)
    covered, missed = [], []
    for project, request in enumerate(requests):
        parts = facts[request]["segments"]
        block = [r for r in rows if r["project"] == project]
        first = [r for r in block if r["segment"] == 0]
        suffix = block[len(first):]
        common = {r["position"] for r in first if r["joined"] and r["isolated"]}
        choose = (len(parts) == 2 and any(i+1 in common for i in common)
                  and not any(r["alert"] for r in suffix))
        if len(parts) != 2:
            unsupported.append(request)
        else:
            key = first[0]["script"], len(first), len(suffix)
            seed = first[0]["seedSet"]
            check(seed in (1, 2) and seed not in pairs[key])
            pairs[key][seed] = choose
        if choose:
            selected.append(request)
            covered.extend(first)
            missed.extend(suffix)
        else:
            missed.extend(block)

    def coverage(group):
        return {"sentences": len(group), "joined": sum(r["joined"] for r in group),
                "isolated": sum(r["isolated"] for r in group), "overlap": sum(_overlap(r) for r in group),
                "alertedSections": len({(r["project"], r["segment"]) for r in group if r["alert"]}),
                "joinedAfterFirst": sum(r["joined"] and r["segment"] > 0 for r in group)}

    paired = [sum(item.values()) for item in pairs.values() if len(item) == 2]
    return {"selectedRequests": selected, "refusedRequests": refused, "unsupportedRequests": unsupported,
            "covered": coverage(covered), "missed": coverage(missed),
            "bothSeeds": paired.count(2), "oneSeed": paired.count(1), "neitherSeed": paired.count(0),
            "unpairedDeliveries": len(pairs) - len(paired)}


def _omission_review(sections: list[tuple], facts: list) -> dict:
    """Localize individual signals independently of the first-section replacement experiment."""
    requests = [i for i, fact in enumerate(facts) if fact["outcome"] == "generated"]
    queue, incomplete = [], 0

    def signal(row):
        if _overlap(row):
            return "overlap"
        if row["alert"]:
            return "wordAlert"
        if row["relative"] == "absent" and row["targetVote"] == "omit":
            return "phonesOnly"
        return None

    for verdict, section in sections:
        for row in section:
            check(row["alert"] == (row["joined"] or row["isolated"]))
            incomplete += int(row["relative"] == "unavailable" or row["targetVote"] == "missing")
        # Split on changes in evidence as well as boundaries. Never promote a weak neighbour.
        for kind, group in groupby(section, signal):
            if kind is None:
                continue
            run = list(group)
            first, last = run[0], run[-1]
            queue.append({"signal": kind, "requestIndex": requests[first["project"]],
                          "seedSet": first["seedSet"], "section": first["segment"] + 1,
                          "startSentence": first["position"] + 1, "endSentence": last["position"] + 1,
                          "atSectionEnd": last["last"], "writtenQC": verdict,
                          "evidence": [{k: r[k] for k in ("joined", "isolated", "fixed", "relative", "targetVote")}
                                       for r in run]})
    return {"sectionsChecked": len(sections), "incompletePhonePositions": incomplete,
            "refusedRequests": [i for i, fact in enumerate(facts) if fact["outcome"] == "refused"],
            "runs": queue, "omissionTruth": "NOT_ASSESSED", "neverGates": True}


def inspect(rows: list, facts: list, takes: list, scores: list) -> dict:
    """Bind every row to its delivered section, original Fast QC and whole-file warning state."""
    delivered = [f for f in facts if f["outcome"] == "generated"]
    sections, projects, used = [], set(), 0
    check(len(takes) == len(delivered) == len(scores) > 0)
    check(len(set(t["token"] for t in takes)) == len(takes))
    for j, (item, take, score) in enumerate(zip(delivered, takes, scores, strict=True)):
        check(take["token"] == score["token"] and item["script"] == take["family"])
        block = [r for r in rows if r["project"] == j]
        check([r["position"] for r in block] == list(range(len(block)))
              and all(r["script"] == item["script"] and r["seedSet"] == item["replicate"] for r in block))
        if any(r["alert"] for r in block):
            projects.add(j)
        offset = 0
        for index, part in enumerate(item["segments"]):
            group = [r for r in block if r["segment"] == index]
            check(bool(group) and part["index"] == index and part["writtenQC"] in ("pass", "warn")
                  and group == block[offset:offset+len(group)] and group[-1]["last"]
                  and not any(r["last"] for r in group[:-1]))
            sections.append((part["writtenQC"], group))
            offset += len(group)
        check(offset == len(block) > 0)
        used += offset
    check(used == len(rows))
    whole = {}
    for name in ("content.asr", "content.phoneme", "boundary.cutoff"):
        warned = {j for j, t in enumerate(scores) if any(
            f["detector"] == name and f["level"] in ("warn", "fail") for f in t["flags"])}
        whole[name] = {"warnOrFail": len(warned), "alsoAlerted": len(warned & projects),
                       "alertedWithoutWarning": len(projects - warned)}
    return {"all": _sections(sections), "byWrittenQC": {
                key: _sections([(k, s) for k, s in sections if k == key]) for key in ("pass", "warn")},
            "bySection": {str(i+1): _sections([(k, s) for k, s in sections if s[0]["segment"] == i])
                          for i in sorted({r["segment"] for r in rows})},
            "whole": whole, "paired": _paired(sections), "selection": _selection(rows, facts),
            "omissionReview": _omission_review(sections, facts),
            "source": identity([rows, facts, scores]),
            "neverGates": True, "omissionTruth": "NOT_ASSESSED"}
