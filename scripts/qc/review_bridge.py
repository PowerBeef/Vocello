"""Reproduce the short, private 3.2.1 / 4.0 development challenge without synthesis."""

from __future__ import annotations

from collections.abc import Sequence
from typing import Any

from qc import detectors, store
from qc.review_contract import MultimodalError

SOURCES = ("config/language-bench-matrix.json", "config/language-bench-corpus.json",
           "Sources/Resources/qwenvoice_production_model_catalog.json")


def requests(seed_set: int) -> list[dict[str, Any]]:
    import quality_screen as screen

    single = screen.build_plan(screen.load_screen("metal4-parity-single-ends"), seed_set)
    clone = screen.build_plan(screen.load_screen("metal4-parity-clone"), seed_set)
    long_form = screen.build_plan(screen.load_screen("long-form"), seed_set, ["custom-korean"])
    voices = {v["voice"]: v for v in clone["voices"]}
    rows = []
    # Ordinals of the repeated December challenge cases. Whole-request hashes
    # below freeze the inputs even if corpus ordering later changes.
    for case, source, index in (
        ("french-cross-a", clone, 3), ("french-cross-b", clone, 31),
        ("french-same-a", clone, 32), ("french-same-b", clone, 33),
        ("japanese-repeat", single, 53), ("design", single, 72),
        ("korean-long", long_form, 0), ("numeric-sequence", single, 0),
    ):
        take = dict(source["takes"][index])
        if case == "numeric-sequence":
            # A diagnostic digit string, deliberately outside the population.
            take["text"] = " ".join(str(n) for n in range(10))
            take["scriptID"] = case
            take["takeID"] = case
        row = {"case": case, "request": take, "variant": source["variant"], "route": source.get("longForm"),
               "seedSet": seed_set}
        if source is clone:
            voice = voices[take["voice"]]
            if store.audio_sha256(voice["audio"]) != voice["audioSHA256"]:
                raise MultimodalError("bridge reference changed")
            row["reference"] = {k: voice[k] for k in ("audioSHA256", "transcript", "clipID", "source")}
        rows.append(row)
    return rows


def fingerprint(layout: store.Layout, rows: Sequence[object]) -> dict[str, Any]:
    return {"sources": {name: store.sha256_file(layout.root / name) for name in SOURCES},
            "scoringSHA256": detectors.scoring_identity(layout)["sha256"],
            "requestsSHA256": store.sha256_text(store.canonical_json(rows))}


def japanese_requests(study: dict) -> list[dict]:
    """Keep the original two sentences and the speaker fixed. Only explicit controls change text."""
    import quality_screen as screen

    rows = []
    for seed in study["wholeSeeds"] + study["sentenceSeeds"]:
        source = screen.build_plan(screen.load_screen("metal4-parity-single-ends"), seed)
        original, control = (source["takes"][n - 1] for n in (study["targetOrdinal"], study["controlOrdinal"]))
        if (original["language"] != "japanese" or source["longForm"] != "never"
                or any(original[k] != control[k] for k in ("speaker", "mode", "language", "variation"))
                or len(original["text"]) != len(control["text"]) or original["text"] == control["text"]):
            raise MultimodalError("Japanese control drift")
        entries = []
        if seed in study["wholeSeeds"]:
            entries.append(("whole", original))
            if seed in study["controlSeeds"]:
                entries.append(("length-control", dict(control, seed=original["seed"])))
        else:
            first, separator, second = original["text"].partition("。")
            if not first or not second or not second.endswith(separator) or second.count(separator) != 1:
                raise MultimodalError("Japanese sentence boundary drift")
            for n, sentence in enumerate((first + separator, second), 1):
                entries.append((f"sentence-{n}", dict(original, text=sentence,
                                                       scriptID=original["scriptID"].split("+")[n - 1])))
        for case, take in entries:
            rows.append({"case": case, "request": take, "variant": source["variant"],
                         "route": source["longForm"], "seedSet": seed})
    return rows


def workload(layout: store.Layout, *, japanese: bool) -> tuple[dict, list[dict]]:
    """Reconstruct both rendering and scoring inputs from checked-in data only."""
    import quality_screen as screen

    base = layout.config / "review-bridge-v1.json"
    contract = store.read_json(base)
    try:
        if japanese:
            study = store.read_json(layout.config / "review-japanese-v1.json")
            if study["baseSHA256"] != store.sha256_file(base):
                raise MultimodalError("Japanese bridge baseline drift")
            rows = japanese_requests(study)
            contract = dict(contract, study=study, seedSets=study["wholeSeeds"] + study["sentenceSeeds"],
                            repeatSeedSet=study["repeatSeedSet"],
                            binding=dict(contract["binding"], requestsSHA256=study["requestsSHA256"]))
        else:
            rows = [row for seed in contract["seedSets"] for row in requests(seed)]
    except screen.ScreenError as error:
        raise MultimodalError("frozen bridge material unavailable") from error
    if fingerprint(layout, rows) != contract["binding"]:
        raise MultimodalError("bridge input or scoring drift, preserve the frozen workload")
    attempts = [dict(row, repeat=i) for row in rows
                for i in range(2 if row["seedSet"] == contract["repeatSeedSet"] else 1)]
    return contract, attempts


def preflight(layout: store.Layout, session: str | None = None, *, japanese: bool = False) -> dict[str, Any]:
    from qc.multimodal import session_dir

    contract, attempts = workload(layout, japanese=japanese)
    if session:
        directory = session_dir(layout, session)
        directory.mkdir(parents=True, exist_ok=False)
        store.write_json_atomic(directory / "bridge.json", {"contract": contract, "attemptsPerArm": attempts})
    release = layout.root / "build/artifacts/quality-promotion/v3.2.1/release"
    evidence = release / "release-evidence.json"
    available = False
    if evidence.is_file():
        receipt = store.read_json(evidence)
        for item in receipt["artifacts"]:
            if item["name"] != "Vocello-macos26-cli.pkg":
                continue
            path = release / item["name"]
            available = (receipt["release"]["commitSHA"] == contract["stableCommit"] and path.is_file()
                         and item["sha256"] == store.sha256_file(path))
    return {"status": "NOT_ASSESSED", "neverGates": True, "cases": len({r["case"] for r in attempts}),
            "plannedAttemptsPerArm": len(attempts), "matchedAttempts": 0, "releasePackageMatchesReceipt": available,
            "binding": contract["binding"], "scope": contract["scope"]}


def paired_outcomes(expected: set[str], left: list[dict[str, Any]], right: list[dict[str, Any]]) -> dict[str, int]:
    """Summarize paired availability without dropping a refusal on either side."""
    def index(rows: list[dict[str, Any]]) -> dict[str, str]:
        by_id = {row["takeID"]: row["outcome"] for row in rows}
        if (not expected or len(by_id) != len(rows) or set(by_id) != expected
                or not set(by_id.values()) <= {"generated", "refused", "failed"}):
            raise MultimodalError("missing, duplicate or unexpected outcome")
        return by_id
    a, b = index(left), index(right)
    counts: dict[str, int] = {}
    for key in sorted(expected):
        pair = a[key] + "/" + b[key]
        counts[pair] = counts.get(pair, 0) + 1
    return counts
