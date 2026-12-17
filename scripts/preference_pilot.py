"""Mac-only preference feasibility. Preserve independent audit, missing inputs and exact repeat evidence."""
from __future__ import annotations

import argparse
from collections import Counter, defaultdict
import json
from pathlib import Path
import shutil
import signal
import sys
import time

from qc import multimodal, preference, preference_controls, preference_evidence as evidence
from qc import preference_plan as design, store, voice_matrix, voice_plan, voice_render
from qc.speech_cache import check, identity, locked

LIMIT = 5400


def prepare(layout: store.Layout, folder: Path, head: str, source: str, controls: str) -> dict:
    screen = store.read_json(layout.root / "config/quality-screens.json")["diagnostics"]["preference-opportunity"]
    check(screen["name"] == design.VERSION["name"] and screen["version"] == design.VERSION["version"]
          and screen["seconds"] == LIMIT)
    challenge = multimodal.session_dir(layout, controls) / "challenge.json"
    book = layout.private / multimodal.validate_session_name(source) / "briefs.json"
    check(book.resolve() == book.absolute() and challenge.resolve() == challenge.absolute()
          and store.sha256_file(book) == voice_plan.BRIEFS
          and store.sha256_file(book.with_name("chinese.json")) == screen["chineseSHA256"]
          and store.sha256_file(challenge) == screen["challengeSHA256"])
    check(set(design.SPEAKERS) == set(store.read_json(layout.root /
          "Sources/Resources/qwenvoice_contract.json")["speakers"]["Built-in"]))
    tests = store.read_json(challenge)["record"]["results"]
    check(all(row["false"] == 0 for row in tests["total"].values()) and tests["total"]["different"].get("original", 0) > 0)
    check(not folder.exists())
    texts, manifests = design.inputs(layout, source)
    plan = {"unsupported": [lang for lang in store.LANGUAGES if not tests[lang]["different"].get("original")],
            "source": source, "controls": controls,
            "evaluationOnly": True, "neverGates": True, "rule": screen, "manifests": manifests,
            "briefs": voice_plan.BRIEFS, "draws": design.draws(texts, store.read_json(book))}
    saved = {"plan": plan, "pins": voice_render.build(layout, head)[1]}
    folder.mkdir(parents=True, mode=0o700, exist_ok=False)
    store.write_json_atomic(folder / "plan.json", saved)
    return saved


def repeat_check(draws: list[dict], outcomes: dict) -> dict:
    counts: Counter = Counter()
    for row in draws:
        if row.get("slot") != 0:
            continue
        one, again = [outcomes[row["group"]+"-"+str(i)] for i in (1, 0)]
        check(one["outcome"] == again["outcome"])
        kind = one["outcome"]
        if kind == "generated":
            check(one["pcm"] == again["pcm"] and one["result"]["generationID"] != again["result"]["generationID"])
        elif kind == "refused":
            check(one["evidence"]["reason"] == again["evidence"]["reason"])
        else:
            check(kind == "missingReference")
        counts[kind] += 1
    check(sum(counts.values()) == 30)
    return dict(counts)


def stage(layout: store.Layout, folder: Path, name: str, draws: list[dict], pins: dict, plan: dict,
          refs: dict, picks: dict, create: bool, progress) -> tuple[dict, dict, dict]:
    target = folder / name / "analysis.json"
    check(target.absolute() == target.resolve() and (not create or not target.exists()))
    if create:
        voice_render.render(layout, folder, name, draws, pins["commit"], pins, picks, refs, progress=progress)
    outcomes, takes = voice_render.retained(folder, name, draws, pins, picks, refs)
    check(all(r["result"]["finalModelLanguage"] == r["result"]["storedLanguageSelection"]
              for r in outcomes.values() if r["outcome"] == "generated"))
    if not takes:
        check(all(r["outcome"] in ("missingReference", "refused") for r in outcomes.values()))
        record = {"plan": identity(plan), "run": None, "render": store.sha256_file(target.parent/"render.json"),
                  "measurements": {k: {"outcome": v["outcome"]} for k, v in outcomes.items()}}
    else:
        record = voice_matrix._score(layout, folder, name, takes, outcomes, plan, refs, create=create)
    if create:
        store.write_json_atomic(target, {"commit": pins["commit"], "record": record})
    else:
        check(store.read_json(target) == {"commit": pins["commit"], "record": record})
    print(name, record["run"], len(takes), flush=True, file=sys.stderr)
    check(not record.get("runnerFailures") and not record.get("errors"))
    return outcomes, takes, record


def report(layout: store.Layout, folder: Path, saved: dict, *, create: bool, start: float) -> dict:
    plan, pins = saved["plan"], saved["pins"]
    rows = plan["draws"]
    counted = 0

    def progress():
        nonlocal counted
        counted += 1
        if counted == 31:
            elapsed = time.monotonic() - start
            print("30 requests in", round(elapsed, 1), "seconds", file=sys.stderr, flush=True)
            check(elapsed * 310 / 30 < LIMIT)

    source_rows = [r for r in rows if r["stage"] == "references"]
    outcomes, refs, reference = stage(layout, folder, "references", source_rows, pins, plan, {}, {}, create, progress)
    picks = evidence.selections(rows, reference["measurements"])
    anchors = evidence.bank(layout, refs)
    runs = [reference["run"]]
    scores, ranks, observed = {}, {}, []
    summary = {}
    result_file = folder / "result.json"
    previous = {} if create else store.read_json(result_file)
    for wave in (1, 2):
        active = folder if wave == 1 else folder/"additional"
        if wave == 2:
            # Keep the exact source WAVs. No new references or edits to the original stage.
            if create:
                active.mkdir(mode=0o700, exist_ok=False)
                (active/"references").mkdir(mode=0o700)
            refs = {k: dict(v) for k, v in refs.items()}
            for key, take in refs.items():
                target = active/"references"/(key+".wav")
                check(target.resolve() == target.absolute())
                if create:
                    shutil.copyfile(take["audio"], target)
                check(store.audio_sha256(target) == take["audioSHA256"])
                take["audio"] = str(target)
        targets = [r for r in rows if "slot" in r and (r["slot"] <= 2) == (wave == 1)]
        subset = source_rows + targets
        for name in ("voices", "reuse"):
            reference_takes = refs if name == "reuse" else {}
            records, takes, analysis = stage(layout, active, name, subset, pins, plan, reference_takes,
                                              picks if name == "reuse" else {}, create, progress)
            runs.append(analysis["run"])
            outcomes.update(records)
            scores.update(analysis["measurements"])
            ranks.update(evidence.rank(layout, targets, takes, anchors))
        observed.extend(targets)
        repeats = repeat_check(observed, outcomes)
        groups: dict[str, list] = defaultdict(list)
        for row in observed:
            if row["slot"]:
                k = row["id"]
                item = evidence.sample(row, outcomes[k], scores[k], ranks.get(k))
                if row["language"] in plan["unsupported"]:
                    item["guard"] = False
                groups[row["group"]].append(item)
        check(len(groups) == 120 and all(len(v) == 2*wave for v in groups.values()))
        pick = preference.summarize(groups)
        summary[str(wave)] = {**pick, "delivery": evidence.delivery(observed, scores), "repeat": repeats}
        if create:
            store.write_json_atomic(active / "wave.json", summary[str(wave)])
        else:
            check(store.read_json(active / "wave.json") == summary[str(wave)])
        if wave == 1:
            eligible = not plan["unsupported"] and all(picks.values()) and repeats.get("generated") == 30
            if not create:
                check("2" not in previous["waves"] or eligible)
                if "2" not in previous["waves"]:
                    break
            elif not eligible or (time.monotonic()-start)*550/310 >= LIMIT:
                break
    result = {"waves": summary, "runs": runs, "plan": identity(saved), "scores": identity(scores),
              "ranks": ranks, "usableReferences": len(set(picks.values()) - {None}),
              "outcomes": dict(Counter(r["outcome"] for r in outcomes.values())), "human": "NOT_ASSESSED"}
    if create:
        store.write_json_atomic(result_file, result)
    else:
        check(previous == result)
    return {**result, "waves": {w: {k: v for k, v in data.items() if k != "groups"} for w, data in summary.items()},
            "ranks": len(ranks)}


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("action", choices=("controls", "verify-controls", "collect", "replay"))
    parser.add_argument("--session", required=True)
    parser.add_argument("--source")
    parser.add_argument("--controls")
    args = parser.parse_args()
    layout = store.Layout()
    folder = multimodal.session_dir(layout, args.session)
    check(folder.resolve() == folder.absolute())
    if args.action in ("controls", "verify-controls"):
        check(args.source and not args.controls)
        result = preference_controls.run(layout, args.session, args.source, create=args.action == "controls")
    else:
        create = args.action == "collect"
        start = time.monotonic()
        if create:
            def expire(*_):
                raise TimeoutError("private pilot budget reached")
            signal.signal(signal.SIGALRM, expire)
            signal.alarm(LIMIT)
        with locked(layout, operation="voice-matrix" if create else "cache-only") as head:
            if create:
                check(args.source and args.controls)
                saved = prepare(layout, folder, head, args.source, args.controls)
            else:
                check(not args.source and not args.controls)
                plan_file = folder / "plan.json"
                check(not plan_file.is_symlink())
                saved = store.read_json(plan_file)
                plan = saved["plan"]
                check(plan["rule"] == store.read_json(layout.root /
                      "config/quality-screens.json")["diagnostics"]["preference-opportunity"])
                challenge = multimodal.session_dir(layout, plan["controls"]) / "challenge.json"
                check(challenge.absolute() == challenge.resolve() and
                      store.sha256_file(challenge) == plan["rule"]["challengeSHA256"])
                check(identity(saved) == store.read_json(folder / "result.json")["plan"])
            result = report(layout, folder, saved, create=create, start=start)
            if create:
                store.write_json_atomic(folder/"elapsed.json", {"seconds": round(time.monotonic()-start, 2)})
        signal.alarm(0)
    print(json.dumps(result, sort_keys=True))


if __name__ == "__main__":
    main()
