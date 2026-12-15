"""Blind Korean endings and planned joins. No playback, scoring or publication."""

from __future__ import annotations

from collections import Counter
import hashlib
import io
from pathlib import Path
import random
import secrets
import wave

import quality_screen as screen
from qc import bridge_segments, korean_block, long_form_spans, multimodal, project_evidence, review_panel, store
from qc.speech_cache import Cache, check, identity, locked

RATE = 24_000
WIDTH = RATE * 16


def _clip(full: bytes, center: int | None) -> tuple[bytes, int, int]:
    """Fixed length for every item. Keep the unmodified full context for each focus copy."""
    with wave.open(io.BytesIO(full), "rb") as src:
        frames = src.getnframes()
        start = frames - WIDTH if center is None else center - WIDTH // 2
        check(src.getparams()[:3] == (1, 2, RATE) and 0 <= start <= frames - WIDTH)
        src.setpos(start)
        raw = src.readframes(WIDTH)
        check(len(raw) == WIDTH * 2)
    buf = io.BytesIO()
    with wave.open(buf, "wb") as out:
        out.setparams((1, 2, RATE, 0, "NONE", ""))
        out.writeframes(raw)
    return buf.getvalue(), start, frames


def _sources(layout: store.Layout, original: str, run: str, control: str, secondary: str) -> tuple[list, str]:
    """Six original segments, four same-script contrasts and four real joins in two other scripts."""
    directory = multimodal.session_dir(layout, original)
    check(directory.resolve() == directory.absolute())
    cache = Cache(layout)
    origin, probes = cache.retained(run, "korean-segments")
    _, parts, _, repeated, bound = bridge_segments._rebind(layout, directory, probes)
    check(len(parts) == 6 and len(repeated) == 2 and all(r["sameOutcomeAndPCM"] for r in repeated))
    rows = []
    for label, take in parts:
        path = Path(take["audio"])
        check(take["mode"] == "custom" and path.resolve() == path.absolute()
              and path.resolve().is_relative_to(directory))
        rows.append({"take": take, "kind": "original", "center": None, "outcome": label["outcome"],
                     "case": identity(label)})
    home, _, _, templates, _ = korean_block.control_view(layout, control)
    other, takes = cache.retained(secondary, "korean-secondary")
    lookup = {t["takeID"]: t for t in takes}
    check(len(takes) == len(lookup) == 4)
    definition = screen.load_screen("long-form-korean-reset")
    group, joins, inputs = set(), set(), []
    for n, arm in ((40, "control"), (50, "noise")):
        base = home.parents[2] / str(n)
        location = base / "arms" / arm
        check(location.resolve() == location.absolute())
        for path in (base / "plan.json", location / "arm.json", location / "takes.json"):
            check(path.resolve() == path.absolute())
        plan = screen.checked_plan(base / "plan.json")
        check(plan == screen.korean_plan(definition, n))
        view = screen.arm_view(base, arm, plan, read_scores=False)
        inputs.append([plan["planSHA256"], view["arm"]["projectEvidenceSHA256"]])
        for i in (3, 7, 1, 6):
            spec = plan["takes"][i]
            row = view["rows"][spec["takeID"]]
            path = location / "wav" / (spec["takeID"] + ".wav")
            check(path.resolve() == path.absolute() and spec["language"] == "korean" and spec["mode"] == "custom")
            saved = project_evidence.read_saved(path)
            check(saved.snapshot == row["evidence"]["project"])
            spans = long_form_spans.bind(saved.document.get("plan") or templates[spec["scriptID"]],
                                         spec["text"], "korean", spec["seed"], saved)
            check(len(spans) == 2)
            if i in (3, 7):
                item = lookup.pop(f"second-{n}-{i//4}")
                part = saved.paths[1]
                check(row["outcome"] in ("generated", "refused") and part.resolve() == part.absolute()
                      and part.resolve().is_relative_to(location)
                      and item["audio"] == str(part) and item["audioSHA256"] == store.audio_sha256(part)
                      and item["text"] == spans[1].text and item["seed"] == spans[1].seed
                      and item["mode"] == "custom" and item["language"] == "korean"
                      and item["voice"] == spec["voice"] and "reference" not in item and "referenceSHA256" not in item)
                group.add((spec["scriptID"], spans[1].text, spec["speaker"]))
                kind, center = "secondary", None
            else:
                check(row["outcome"] == "generated" and path == location / row["wav"]
                      and row["evidence"]["finalSHA256"] == store.audio_sha256(path))
                a, b = long_form_spans.verify_assembly(saved, path)[0]
                check(b - a == 7200)
                item = {"audio": str(path), "audioSHA256": store.audio_sha256(path), "text": spec["text"]}
                joins.add(spec["scriptID"])
                kind, center = "join", (a + b) // 2
            rows.append({"take": item, "kind": kind, "center": center, "outcome": row["outcome"],
                         "case": identity([arm, i, spec["seed"]])})
    check(not lookup and len(group) == 1 and len(joins) == 2
          and all(x[0] not in joins for x in group)
          and len({r["take"]["audioSHA256"] for r in rows}) == len(rows) == 14)
    return rows, identity([origin, bound, other, inputs])


def _votes(root: Path, items: dict, binding: dict, *, prepare: bool, fidelity: bool,
           reader: review_panel.BallotReader | None = None) -> tuple[list, list]:
    directory = root / ("fidelity" if fidelity else "blind")
    check(not directory.is_symlink())
    if prepare:
        directory.mkdir(mode=0o700)
    votes, hashes = [], []
    for slot in review_panel.RATERS:
        prompts = []
        for token, item in sorted(items.items()):
            context = f"context/{token}.wav"
            if fidelity:
                if item["kind"] != "join":
                    prompts.append({"token": token, "audio": context, "intendedText": item["take"]["text"],
                                    "language": "korean", "vote": None})
            else:
                prompts.append({"token": token, "audio": f"focus/{token}.wav", "context": context, "vote": None})
        random.Random(identity(binding) + slot).shuffle(prompts)
        ballot = {"schema": "vocello.qc.korean-ballot/1", "slot": slot, **binding, "items": prompts,
                  "choices": list(review_panel.FIDELITY if fidelity else review_panel.CHOICES)}
        path = directory / f"{slot}.json"
        check(not path.is_symlink())
        if reader:
            reader(path, ballot)
        elif prepare:
            store.write_json_atomic(path, ballot)
            check(store.read_json(path) == ballot)
        else:
            saved = store.read_json(path)
            votes.append(review_panel._votes(ballot, saved))
            hashes.append(identity(saved))
    return votes, hashes


def _summary(items: dict, votes: list) -> dict:
    groups = {}
    for token in votes[0]:
        tally = Counter(v[token] for v in votes)
        groups.setdefault(items[token]["kind"], []).append(tally)
    return {k: {**review_panel._agreement(tallies),
                "majority": dict(Counter(review_panel._majority(t) for t in tallies))}
            for k, tallies in groups.items()}


def _study(root: Path | None, rows: list, receipt: str, step: str, *,
           reader: review_panel.BallotReader | None = None) -> dict:
    """Bind blind, optional full context and subsequent full-text ballots to the same native samples."""
    prepare = step == "blind" and reader is None
    key = root / "key.json" if root else None
    if root and key:
        check(root.resolve() == root.absolute() and not key.is_symlink())
        if prepare:
            root.mkdir(parents=True, mode=0o700)
    salt = secrets.token_hex(32) if prepare or key is None else store.read_json(key)["salt"]
    manifest, items = {}, {}
    total = 0
    for row in rows:
        take = row["take"]
        file = Path(take["audio"])
        check(not file.is_symlink())
        data = review_panel._native_wave(file, take["audioSHA256"])
        focus, start, frames = _clip(data, row["center"])
        token = identity([salt, row["case"]])[:24]
        check(token not in items)
        items[token] = row
        if row["kind"] != "join":
            total += frames
        meta = {k: v for k, v in row.items() if k != "take"}
        meta.update(sourceSHA256=take["audioSHA256"], textSHA256=store.sha256_text(take["text"]),
                    start=start, frames=frames)
        for name, raw in (("context", data), ("focus", focus)):
            digest = hashlib.sha256(raw).hexdigest()
            meta[name + "SHA256"] = digest
            if root:
                path = root / name / f"{token}.wav"
                check(not path.parent.is_symlink() and not path.is_symlink())
                if prepare:
                    path.parent.mkdir(mode=0o700, exist_ok=True)
                    with path.open("xb") as stream:
                        stream.write(raw)
                check(store.sha256_file(path) == digest)
        manifest[token] = meta
    result = {"neverGates": True, "step": step, "items": len(items),
              "focusSeconds": len(items) * WIDTH // RATE, "fullFidelitySeconds": round(total / RATE, 3),
              "independentEvaluation": "NOT_ASSESSED"}
    if root and key:
        bound = {"schema": "vocello.qc.korean-packet/1", "salt": salt, "items": manifest, "source": receipt}
        if prepare:
            store.write_json_atomic(key, bound)
        check(bound == store.read_json(key))
        binding: dict = {"packetSHA256": identity(bound)}
        blind, hashes = _votes(root, items, binding, prepare=prepare, fidelity=False,
                               reader=reader if step == "blind" else None)
        if step != "blind":
            binding["blindBallotSHA256"] = hashes
            script, receipts = _votes(root, items, binding, prepare=step == "fidelity" and reader is None,
                                      fidelity=True, reader=reader)
            if step == "report":
                result.update(blind=_summary(items, blind), fidelity=_summary(items, script),
                              fidelityBallotSHA256=receipts)
        result.update(binding)
    return result


def analyze(layout: store.Layout, original: str, run: str, control: str, secondary: str,
            step: str, session: str | None) -> dict:
    check(step in ("plan", "blind", "fidelity", "report") and (step == "plan") == (session is None))
    root = multimodal.session_dir(layout, session) if session else None
    check(root is not None or step == "plan")
    with locked(layout):
        rows, receipt = _sources(layout, original, run, control, secondary)
        try:
            return _study(root, rows, receipt, step)
        except (wave.Error, EOFError) as error:
            raise ValueError("invalid Korean review format") from error
