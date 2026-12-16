"""Optional local challenger for a verified public gallery and synthetic voice studies."""
from __future__ import annotations

from qc import clone_repeats, crossed_clone, multimodal, speaker_controls, store, voice_matrix
from qc import verifier_public, verifier_voices, wespeaker_cache
from qc.speech_cache import Cache, check, identity, locked

SCHEMA = "vocello.qc.speaker-verifier/1"
PANELS = ("main", "short", "crossed", "repeated", "pitch", "combined")


def _archives(layout: store.Layout, source: str, names: dict[str, str], head: str) -> dict:
    panels = {k: {} for k in PANELS}
    for label in ("main", "pitch", "combined"):
        voice_matrix._run_locked(layout, source, names[label], "report", "voices", head, False, panels[label],
                                 pitch_panel=label == "pitch", combined_design=label == "combined")
    plan, picks, original, reuse = crossed_clone._panel(layout, source, names["short"], head, panels["short"])
    directory = multimodal.session_dir(layout, names["crossed"])
    data, refs, outcomes, takes = crossed_clone._stage(layout, directory, head, plan, picks, original, reuse, "report")
    # Copies of four short-panel references were already counted. Verify their
    # origin but count only the additional requests in this arm.
    verified = panels["short"]["references"]
    panels["crossed"]["references"] = {"takes": refs, "outcomes": {k: verified["outcomes"][k] for k in refs},
                                       "draws": [], "record": verified["record"]}
    panels["crossed"]["reuse"] = {"takes": takes, "outcomes": outcomes, "record": data["record"],
                                  "draws": [r for r in plan["draws"] if r["stage"] == "reuse"]}
    repeat = clone_repeats._plan(plan["draws"], data, refs, outcomes)
    voice_matrix._run_locked(layout, source, names["repeated"], "report", "reuse", head, True, panels["repeated"],
                             repeat_plan=repeat)
    for stages in panels.values():
        for stage in stages.values():
            check(not stage["record"]["errors"] and not stage["record"]["runnerFailures"])
    return panels


def analyze(layout: store.Layout, source: str, session: str, run: str, speakers: str,
            names: dict[str, str], *, create: bool, all_rivals_session: str | None = None,
            record_sets: bool = False) -> dict:
    check(set(names) == set(PANELS) and len({source, session, speakers, *names.values()}) == len(PANELS) + 3)
    check((all_rivals_session is None and not record_sets)
          or (all_rivals_session is not None and not create
              and all_rivals_session not in (source, session, speakers, *names.values())))
    target = multimodal.session_dir(layout, session)
    prior = multimodal.session_dir(layout, speakers) / "speaker-controls.json"
    path = target / "comparison.json"
    check(path.resolve() == path.absolute() and prior.resolve() == prior.absolute()
          and (not target.exists() if create else path.is_file()))
    with locked(layout, operation="speaker-comparison" if create else "cache-only") as head:
        first, samples, public, _ = speaker_controls._snapshot(layout, run, fill=False, collect=True)
        check(identity(first) == identity(store.read_json(prior)["analysis"]))
        panels = _archives(layout, source, names, head)
        inputs = wespeaker_cache.inputs(layout, public, panels)
        pinned = {k: {tag: identity(v["record"]) for tag, v in p.items()} for k, p in panels.items()}
        if create:
            target.mkdir(mode=0o700, parents=True, exist_ok=False)
        vectors, verification = wespeaker_cache.verify(layout, source, target, inputs, create=create)
        check(wespeaker_cache.inputs(layout, public, panels) == inputs)
        control, assignments = verifier_public.public(samples, vectors, first)
        reports, receipts = {}, {}
        for name in PANELS:
            if name != "combined":
                reports[name], receipts[name] = verifier_voices.report(panels[name], vectors)
        cache = Cache(layout, ("asrA", "asrB", "speaker"))
        reports["combined"], receipts["combined"] = verifier_voices.design(panels["combined"]["voices"], cache, vectors)
        summary = {"public": control, "generated": reports, "uniqueFiles": len(inputs),
                   "perceivedIdentity": "NOT_ASSESSED", "neverGates": True}
        record = {"schema": SCHEMA, "primary": first["model"], "alternative": verification,
                  "speakers": identity(first), "scores": assignments, "sources": pinned, "measurements": receipts,
                  "designInputs": identity(cache.digests), "summary": summary}
        if create:
            store.write_json_atomic(path, {"commit": head, "analysis": record})
        else:
            check(identity(store.read_json(path)["analysis"]) == identity(record))
        if all_rivals_session is not None:
            from qc import rival_sets
            comparison = multimodal.session_dir(layout, all_rivals_session) / "all-rivals.json"
            check(comparison.resolve() == comparison.absolute()
                  and (not comparison.parent.exists() if record_sets else comparison.is_file()))
            evidence = rival_sets.all_sets(samples, vectors, first, record)
            if record_sets:
                comparison.parent.mkdir(mode=0o700, parents=True, exist_ok=False)
                store.write_json_atomic(comparison, {"commit": head, "analysis": evidence})
            else:
                check(identity(store.read_json(comparison)["analysis"]) == identity(evidence))
            return evidence["summary"]
    return summary
