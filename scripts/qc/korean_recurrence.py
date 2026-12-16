"""Link complete Korean project receipts, sentence alignments and two phone-placement checks."""
from __future__ import annotations

from collections import Counter, defaultdict
from functools import partial

from qc import korean_challenge, korean_content, korean_locations, korean_projects, korean_subsets
from qc import long_phones, multimodal, store
from qc.speech_cache import check, identity, locked

FILES = {"windows": "sections/sentences.json", "omissions": "contrast.json", "subsets": "subsets.json",
         "fixed": "placement.json", "relative": "placement.json"}


def placement(record: dict | None, position: int) -> str:
    if record is None:
        return "unavailable"
    options = [label for label in ("found", "absent", "mixed") if position in record[label]]
    check(len(options) == 1)
    return options[0]


def link(plan: dict, takes: list, subjects: dict) -> list:
    """Use the verified original order. A refused attempt can never shift a paired sentence."""
    planned = {r["takeID"]: r for r in plan["takes"]}
    index = [planned[t["takeID"]] for t in takes]
    delivered = {t["takeID"] for t in takes}
    check(len(planned) == len(plan["takes"]) and len(index) == len(delivered)
          and index == [spec for spec in plan["takes"] if spec["takeID"] in delivered])
    for spec, row in zip(index, takes, strict=True):
        check(row["seed"] == spec["seed"] and row["text"] == spec["text"] and row["family"] == spec["scriptID"])
    blocks, counts, rows = Counter(), Counter(), []
    price = korean_subsets.PRICES.index(50)
    fixed, relative = (subjects[k]["examples"] for k in ("fixed", "relative"))
    links = subjects["subsets"]["rows"]
    previous = -1
    for section, first, second in zip(subjects["windows"]["rows"], fixed, relative, strict=True):
        project = section["ordinal"]
        check(0 <= project < len(index) and previous <= project <= previous + 1
              and section["segment"] == blocks[project])
        previous = project
        blocks[project] += 1
        take = index[project]
        for j, (a, b) in enumerate(zip(section["joined"], section["isolated"], strict=True)):
            key = (project+1, section["segment"]+1, j+1)
            words = [korean_content.sentence_review(v) for v in (a, b)]
            check("unavailable" not in words)
            link_row = links[len(rows)]
            location = subjects["omissions"]["rows"][len(rows)]
            for saved in (link_row, location):
                check(key == (saved["project"], saved["section"], saved["sentence"])
                      and saved["alert"] == ("review" in words))
            check(location["both"] == (words == ["review", "review"])
                  and location["ending"] == (j+1 == len(section["joined"]))
                  and location["wav"] == section["sha256"])
            votes = link_row["votes"]
            rows.append({"project": project, "script": take["scriptID"], "seedSet": take["replicate"],
                         "position": counts[project], "segment": section["segment"],
                         "last": j + 1 == len(section["joined"]),
                         "alert": "review" in words, "joined": words[0] == "review", "isolated": words[1] == "review",
                         "fixed": placement(first, j), "relative": placement(second, j),
                         "targetVote": votes["target"][price], "foilVote": votes["rival"][price]})
            counts[project] += 1
    check(len(rows) == len(links) == len(subjects["omissions"]["rows"]) and
          all(blocks[p] >= 2 and counts[p] == plan["rule"]["sentencesPerProject"] for p in range(len(index))))
    return rows


def summarize(rows: list, planned: int) -> dict:
    groups = defaultdict(dict)
    for r in rows:
        pair = groups[r["script"], r["position"]]
        check(r["seedSet"] in (1, 2) and r["seedSet"] not in pair)
        pair[r["seedSet"]] = r
    check(len(groups) <= planned and all(0 <= row["position"] < planned for row in rows))
    pairs = [list(g.values()) for g in groups.values() if len(g) == 2]

    def distribution(items):
        return {"sentences": len(items), "projects": len({r["project"] for r in items}),
                "scripts": len({r["script"] for r in items}), "ending": sum(r["last"] for r in items),
                "bothContexts": sum(r["joined"] and r["isolated"] for r in items),
                "joinedOnly": sum(r["joined"] and not r["isolated"] for r in items),
                "isolatedOnly": sum(not r["joined"] and r["isolated"] for r in items),
                **{key: dict(Counter(r[key] for r in items)) for key in ("fixed", "relative", "targetVote", "foilVote")}}

    def replicated(test, *, phone=False):
        eligible = [p for p in pairs if not phone or all(r["relative"] != "unavailable" for r in p)]
        counts = Counter(sum(test(r) for r in pair) for pair in eligible)
        return {"both": counts[2], "one": counts[1], "neither": counts[0], "unpairedOrUnavailable": planned-len(eligible)}

    alerts = [r for r in rows if r["alert"]]
    flagged = {(r["project"], r["position"]) for r in alerts}
    return {"delivered": distribution(rows), "alerts": distribution(alerts),
            "rest": distribution([r for r in rows if not r["alert"]]),
            "alertPairsNextToEachOther": sum((k, i+1) in flagged for k, i in flagged),
            "endingAlerts": sum(r["last"] for r in alerts),
            "paired": len(pairs), "plannedPositions": planned,
            "bySeed": {str(k): distribution([r for r in alerts if r["seedSet"] == k]) for k in (1, 2)},
            "repeatAlert": replicated(lambda r: r["alert"]),
            "repeatAbsence": replicated(lambda r: r["relative"] == "absent", phone=True),
            "repeatJoint": replicated(lambda r: r["alert"] and r["relative"] == "absent", phone=True),
            "omissionTruth": "NOT_ASSESSED", "neverGates": True}


def analyze(layout: store.Layout, session: str, phone_reference: str, *, record: bool) -> dict:
    """Only collect missing stages. Each downstream stage reconstructs all of its parents."""
    folder = multimodal.session_dir(layout, session)
    target = folder / "recurrence.json"
    names = {key: multimodal.validate_session_name(session + "-" + key) for key in FILES}
    documents = {k: multimodal.session_dir(layout, names[k]) / v for k, v in FILES.items()}
    check(bool(phone_reference) and phone_reference not in (session, *names.values()) and
          all(p.resolve() == p.absolute() for p in [target, *documents.values()])
          and (not target.exists() if record else target.is_file()))
    main = korean_projects.analyze(layout, session, "report")
    check(main["delivered"] > 0)
    run = main["quality"]["run"]
    common = (layout, run, names["windows"])
    omissions = partial(long_phones.analyze, *common, sentences="report", omission_session=names["omissions"])
    subsets = partial(omissions, subset_session=names["subsets"])
    if record:
        if not documents["windows"].parent.parent.exists():
            long_phones.analyze(*common, fill=True)
        if not documents["windows"].exists():
            long_phones.analyze(*common, sentences="score")
        if not documents["omissions"].exists():
            omissions(score_omissions=True)
        if not documents["subsets"].exists():
            subsets(record_subsets=True)
    checks = {}
    for method in ("fixed", "relative"):
        reference = phone_reference if method == "relative" else None
        create = record and not documents[method].exists()
        checks[method] = subsets(placement_session=names[method], record_placement=create, phone_reference=reference)
    with locked(layout) as head:
        check(target.absolute() == target.resolve() and (not record or not target.exists()))
        saved = store.read_json(folder / "plan.json")
        evidence, manifest = korean_projects._evidence(folder / korean_projects.ARM, saved)
        check(korean_projects._score(layout, folder, manifest, evidence, create=False) == main["quality"])
        subjects = {k: store.read_json(v)["analysis"] for k, v in documents.items()}
        for k, report in checks.items():
            check(report == subjects[k]["summary"] and subjects[k]["source"] == identity(subjects["subsets"]))
        check(subjects["subsets"]["analysis"] == identity(subjects["omissions"])
              and subjects["omissions"]["parent"] == identity(subjects["windows"]))
        rows = link(saved["plan"], manifest["takes"], subjects)
        results = summarize(rows, len(saved["plan"]["material"]["rows"]))
        directory = multimodal.session_dir(layout, names["windows"])
        challenge = korean_challenge.exercise(layout, directory, run, subjects)
        for k, report in checks.items():
            for category, title in (("alerts", "alerts"), ("others", "rest")):
                check({key: n for key, n in report[category].items() if n} == results[title][k])
        content = {"schema": "vocello.qc.korean-recurrence/1", "inputs": identity(evidence), "study": identity(main),
                   "parents": {k: identity(v) for k, v in subjects.items()}, "rows": rows, "results": results,
                   "extraText": challenge}
        # Derived after the first study. Recompute from verified inputs without changing its frozen record.
        flags = layout.runs / run / "flags.json"
        check(store.sha256_file(flags) == main["quality"]["documents"]["flags.json"])
        places = korean_locations.inspect(rows, evidence["facts"], manifest["takes"], store.read_json(flags)["takes"])
        if record:
            store.write_json_atomic(target, {"analysis": content, "commit": head})
        else:
            check(identity(store.read_json(target)["analysis"]) == identity(content))
        return {"projects": main, "sentences": results, "extraText": challenge["summary"],
                "exploratoryLocations": places, "neverGates": True}
