"""Challenge separately recorded synthetic references against complete rival banks."""
from __future__ import annotations

from collections import defaultdict

from qc import fidelity, preference_evidence, verifier_public
from qc.speech_cache import Cache, check


def trial(query: tuple, bank: dict, label, size: int, cuts: tuple) -> dict:
    """Target present and removed. Agreement requires the same unique winner above both cuts."""
    check(size >= 2 and len(bank) == size and label in bank and len(query) == len(cuts) == 2)
    order = [label, *(k for k in bank if k != label)]
    winners, absent, target = [], [], []
    for i, cut in enumerate(cuts):
        values = []
        for key in order:
            value = fidelity.similarity(query[i], bank[key][i])
            if value is None:
                raise ValueError("unavailable speaker vector")
            values.append(round(value, 7))
        target.append(values[0])
        winners.append(verifier_public.winner(values, cut))
        absent.append(verifier_public.winner(values, cut, absent=True))
    return dict(target=target, first=winners[0] == 0, second=winners[1] == 0, both=winners == [0, 0],
                wrong=winners[0] is not None and winners[0] == winners[1] != 0,
                rival=absent[0] is not None and absent[0] == absent[1])


def analyze(cache: Cache, vectors: dict, panels: dict, plans: dict, cuts: tuple) -> dict:
    banks: dict[tuple, dict] = defaultdict(dict)
    gallery, queries, pairs = {}, {}, {}
    for source, stage, cells in (("register", "voices", ("plain", "second")),
                                 ("pilot", "references", (0, 1))):
        part = panels[source][stage]
        for row in plans[source]:
            if row["stage"] != stage or (source == "register" and
                                         (row["mode"] != "custom" or row["cell"] not in cells)):
                continue
            label = row["speaker"] if source == "register" else row["profile"]
            index = cells.index(row["cell"] if source == "register" else row["order"])
            key = row["id"]
            take, outcome = part["takes"][key], part["outcomes"][key]
            s = part["record"]["measurements"][key]
            ok = (s["content"] == "dualExact" and s["finishReason"] == "eos"
                  and 1 <= s["seconds"] <= 30 and s["resolvedLanguage"] == row["language"]
                  and outcome["result"]["audioQC"]["verdict"] == "pass" and not s["missing"])
            group = (source, row["language"], index)
            check(label not in banks[group])
            banks[group][label] = (preference_evidence.vector(cache, take), vectors[take["audioSHA256"]])
            gallery[group, label] = (take["family"], outcome["pcm"], ok)

    def bank_test(source, lang, label, index, query):
        return trial(query, banks[source, lang, index], label, 9 if source == "register" else 2, cuts)

    for (source, lang, index), bank in banks.items():
        if index:
            continue
        for label, query in bank.items():
            other = banks[source, lang, 1][label]
            a, b = (gallery[(source, lang, i), label] for i in (0, 1))
            check(a[0] != b[0] and a[1] != b[1])
            forward = bank_test(source, lang, label, 1, query)
            reverse = bank_test(source, lang, label, 0, other)
            stable = all(v["both"] and not v["rival"] for v in (forward, reverse))
            pairs[f"{source}-{lang}-{label}"] = dict(forward=forward, reverse=reverse, stable=stable,
                                                       clean=a[2] and b[2], eligible=stable and a[2] and b[2])
    check(len(pairs) == 110)
    for row in plans["pilot"]:
        if not row.get("slot") or row["mode"] == "design" or (row["mode"] == "custom" and row["cell"] != "0"):
            continue
        key = row["id"]
        part = panels["pilot"][row["stage"]]
        mode = row["mode"]
        if key not in part["takes"]:
            queries[key] = {"mode": mode, "missing": part["outcomes"][key]["outcome"]}
            continue
        take = part["takes"][key]
        if mode == "custom":
            src, lang, label = "register", row["language"], row["speaker"]
        else:
            src, lang, label = "pilot", row["refLanguage"], row["profile"]
        # Always test against the separate enrollment. Never against Clone conditioning audio.
        text, pcm, _ = gallery[(src, lang, 1), label]
        check(take["family"] != text and part["outcomes"][key]["pcm"] != pcm)
        query = (preference_evidence.vector(cache, take), vectors[take["audioSHA256"]])
        pair = f"{src}-{lang}-{label}"
        queries[key] = dict(mode=mode, pair=pair, **bank_test(src, lang, label, 1, query))
    check(len(queries) == 120)
    return {"pairs": pairs, "queries": queries}
