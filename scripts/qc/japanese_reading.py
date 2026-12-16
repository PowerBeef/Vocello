"""Local evaluation only. Compare fresh recorded and synthesized Japanese on the same text."""
from __future__ import annotations

from pathlib import Path

from qc import crossed_clone, detectors, fleurs, french_layout, japanese_comparison as comparison
from qc import japanese_observations as observed, japanese_panel as panel, lanes, models, multimodal
from qc import reading_screen, store, voice_matrix, voice_measure, voice_render
from qc.speech_cache import Cache, check, identity, locked

ARMS = ("base", "repeat", "noise")
TRAILING = {"QWENVOICE_FULL_TEXT_CONDITIONING": "off"}


def _seal(target: Path, record: dict, *, create: bool) -> None:
    check(target.absolute() == target.resolve())
    if create:
        check(not target.exists())
        store.write_json_atomic(target, record)
    else:
        check(identity(record) == identity(store.read_json(target)))


def _natural(layout: store.Layout, source: str, folder: Path, plan: dict, *, create: bool) -> dict:
    root = folder / "natural"
    target = root / "analysis.json"
    check(target.absolute() == target.resolve())
    material = plan["material"]
    selected = {f["file"]: {**f, "text": row["text"]} for row in material["rows"] for f in row["files"]}
    check(len(selected) == len(material["rows"])*2)
    if create:
        _, path = panel.material(layout, source)
        check(store.sha256_file(path) == material["pins"][1])
        root.mkdir(mode=0o700, exist_ok=False)
        fleurs._copy(path, panel.SPLIT, selected, root)
    takes = []
    for data in selected.values():
        clip = root / (data["id"]+".wav")
        key = data["id"][:16]
        check(clip.absolute() == clip.resolve())
        takes.append({"takeID": key, "token": store.take_token(fleurs.LANE, key), "language": panel.LANG,
                      "audio": str(clip), "audioSHA256": store.audio_sha256(clip), "mode": "human", "text": data["text"],
                      "family": "fleurs:" + panel.SPLIT, "cell": "control", "voice": "unknown", "control": True,
                      "split": panel.SPLIT})
    check(all(len({t[k] for t in takes}) == len(takes) for k in ("token", "audioSHA256")))
    manifest = {"schema": store.TAKES_SCHEMA, "source": "google/fleurs@" + fleurs.REVISION, "takes": takes}
    document = root / "takes.json"
    _seal(document, manifest, create=create)
    if create:
        config = detectors.load_config(layout)
        roles = detectors.lane_roles(config, "controls") + ["pitchA", "pitchB"]
        registry = {m["id"]: m for m in models.load_registry(layout)}
        verified = models.verify_models(layout, [registry[config["models"][key]] for key in roles])
        check(bool(verified) and all(v["status"] == "ok" for v in verified))
        run = lanes.run(layout, str(document), fleurs.LANE, roles=roles, echo=lambda _: None).name
    else:
        run = store.read_json(target)["run"]
    cache = Cache(layout, observed.ASR)
    witness, saved = cache.retained(run, fleurs.LANE)
    check(saved == takes)
    jobs = []
    rows = {t["takeID"]: observed.observe(cache, t, jobs) for t in takes}
    observed.annotate(layout, rows, jobs)
    result = {"run": run, "source": witness, "material": identity(material), "runners": cache.runners,
              "inputs": identity(cache.digests), "rows": rows, "summary": observed.summary(list(rows.values()), len(takes))}
    _seal(target, result, create=create)
    return result


def _collect(layout: store.Layout, folder: Path, head: str, bundle: dict, arm: str, originals: dict,
             natural: dict, *, create: bool, design_draws: list[dict] | None = None) -> dict:
    directory = folder / (folder.name + "-" + arm)
    target = directory / "analysis.json"
    check(target.absolute() == target.resolve())
    plan, pins = bundle["plan"], bundle["pins"]
    if create:
        check(reading_screen._pins(layout, head, plan["rule"]) == pins)
        directory.mkdir(mode=0o700, exist_ok=False)
    draws = panel.subset(plan, arm) if design_draws is None else design_draws
    if design_draws is not None:
        check("diagnostic" in bundle and arm not in ("base", "trial") and bool(draws)
              and all(d["mode"] == "design" and d["language"] == "japanese" and d["stage"] == "voices" for d in draws))
    overrides = french_layout.TRACE | (TRAILING if arm == "trial" else {})
    bindings, runs, rows, jobs = {}, {}, {}, []
    cache = Cache(layout, voice_measure.EVALUATORS)
    check(natural["runners"] == {k: cache.runners[k] for k in observed.ASR})
    for stage in (("voices", "reuse") if arm == "base" else ("voices",)):
        picks, refs = {}, {}
        if stage == "reuse":
            picks = plan["picks"]
            refs = crossed_clone._copies(directory / "references", originals, create=create)
        if create:
            voice_render.render(layout, directory, stage, draws, head, pins["build"], picks, refs, diagnostics=overrides)
        outcomes, takes = voice_render.retained(directory, stage, draws, pins["build"], picks, refs)
        bindings.update(reading_screen._bindings(directory / stage, draws, outcomes, overrides))
        if arm != "repeat":
            scoring = {"draws": draws, "study": identity(bundle), "arm": arm}
            scores = voice_matrix._score(layout, directory, stage, takes, outcomes, scoring, refs, create=create)
            check(not scores["errors"] and not scores["runnerFailures"] and scores["runners"] == cache.runners)
            runs[stage] = {"run": scores["run"], "analysis": identity(scores)}
            for key, take in takes.items():
                rows[key] = observed.observe(cache, take, jobs)
                check(rows[key]["words"] == scores["measurements"][key]["content"])
    check(set(bindings) == {r["id"] for r in draws if r["stage"] != "references"})
    observed.annotate(layout, rows, jobs)
    summary = observed.group(plan, rows, draws, natural["rows"]) if arm != "repeat" else {}
    record = {"arm": arm, "plan": identity(bundle), "bindings": bindings, "runs": runs, "inputs": identity(cache.digests),
              "rows": rows, "summary": summary, "natural": identity(natural)}
    _seal(target, record, create=create)
    return record


def analyze(layout: store.Layout, source: str, short: str, controls: str, original: str,
            session: str, step: str, *, relative_time: bool = False) -> dict:
    check(not relative_time or step in ("report", "compare"))
    folder = multimodal.session_dir(layout, session)
    path = folder / "plan.json"
    check(len({session, source, short, controls, original}) == 5 and path.resolve() == path.absolute()
          and step in ("plan", "collect", "report", "trial", "compare"))
    rule = store.read_json(layout.root / "config/quality-screens.json")["diagnostics"]["japanese-reading"]
    check(rule["recorded"] and rule["requiresSelfTest"] is True and rule["seedSet"] != rule["noiseSeedSet"])
    read = step in ("report", "compare")
    with locked(layout, operation="cache-only" if read else "voice-matrix") as head:
        saved = store.read_json(path) if step != "plan" else None
        frozen = saved["plan"]["material"]["manifests"] if saved else None
        plan, originals = panel.plan(layout, source, short, controls, original, head, rule, frozen)
        if saved is None:
            pins = reading_screen._pins(layout, head, rule)
            folder.mkdir(mode=0o700, parents=True, exist_ok=False)
            _seal(path, {"plan": plan, "pins": pins}, create=True)
            return {"plan": identity(plan), "new": len(plan["material"]["rows"]), "known": len(plan["knownPCM"]),
                    "neverGates": True}
        check(plan == saved["plan"])
        if not read:
            check(reading_screen._pins(layout, head, rule) == saved["pins"])
        create = step == "collect"
        natural = _natural(layout, source, folder, plan, create=create and not (folder / "natural").exists())
        arms = {}
        for arm in ARMS:
            if arm == "noise":
                base = arms["base"]["bindings"]
                check(all(base[k] == v for k, v in arms["repeat"]["bindings"].items()))
            new = create and not (folder / (session + "-" + arm)).exists()
            arms[arm] = _collect(layout, folder, head, saved, arm, originals, natural, create=new)
        floor = comparison.controls(plan, **arms)
        result = {"floor": floor, "natural": natural["summary"], "originals": natural["run"], "neverGates": True,
                  "preference": "NOT_ASSESSED", "pronunciation": "NOT_ASSESSED"}
        result["scripts"] = observed.scripts(plan, natural["rows"], arms["base"]["rows"])
        if step in ("trial", "compare"):
            check(floor["investigate"])
            trial = _collect(layout, folder, head, saved, "trial", originals, natural, create=step == "trial")
            result["trial"] = comparison.compare(arms["base"], trial, floor)
            arms["trial"] = trial
        if relative_time:
            from qc import japanese_tempo
            result["timing"] = japanese_tempo.inspect(layout, folder, plan, natural, arms)
        result["arms"] = {k: {"runs": [v["run"] for v in a["runs"].values()], "summary": a["summary"],
                              "refused": sum("refused" in v for v in a["bindings"].values())} for k, a in arms.items()}
        return result
