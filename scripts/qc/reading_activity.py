"""Private fixed-history Korean diagnostics. Energy can include noise and cannot prove speech."""

from __future__ import annotations

from statistics import median

import numpy as np

from lib.audio_qc import FASTQC
from qc.speech_support import SCREEN
from qwen3_reading import detect_progress

_GROUP = 1920  # One emitted codec group, 80 ms at 24 kHz. EOS has no samples.


def activity(samples: np.ndarray, sample_rate: int, *, rms_dbfs: int | None = -55) -> np.ndarray:
    """Return one energy observation per group of normalized, mono, unmarked decoder PCM.

    The three RMS settings use the loudest 10 ms cell. None selects the Fast QC peak floor.
    Never pad, trim, normalize gain or align a marked waveform to the original history.
    """
    if (type(sample_rate) is not int or sample_rate != 24_000 or not isinstance(samples, np.ndarray)
            or samples.ndim != 1 or samples.dtype.kind != "f" or not samples.size or samples.size % _GROUP
            or not np.all(np.isfinite(samples) & (np.abs(samples) <= 1))):
        raise ValueError("expected complete 24 kHz normalized mono decoder groups")
    if rms_dbfs is None:
        return np.max(np.abs(samples.reshape(-1, _GROUP)), axis=1) >= FASTQC["silenceFloor"]
    if type(rms_dbfs) is not int or rms_dbfs not in (-50, -55, -60):
        raise ValueError("unknown activity floor")
    cells = samples.astype(np.float64, copy=False).reshape(-1, 8, _GROUP // 8)
    return np.max(np.mean(cells * cells, axis=2), axis=1) >= 10 ** (rms_dbfs / 10)


def _ratios(counts: list[int], units: list[int], peers: list[int]) -> list[float | None]:
    rates = [n / u for n, u in zip(counts, units, strict=True)]
    result: list[float | None] = []
    for i, rate in enumerate(rates):
        others = [rates[j] for j in peers if j != i]
        typical = median(others) if len(others) >= 3 else 0
        result.append(rate / typical if typical > 0 else None)
    return result


def compare(
    positions: np.ndarray, token_widths: list[int], units: list[int], active: np.ndarray, *,
    trailing: bool, finished: bool, offset: int = 0,
) -> dict:
    """Compare visits, elapsed groups and active groups on the same completed history.

    Positions are votes in model tokens. Units are normalized script lengths in sentence
    order. Positive offsets inspect later audio. Drop out-of-range indices without wrapping.
    Require the existing terminal support and separate leave-one-out pace estimates.
    The ratios do not establish an omission and must never control stopping or Fast QC.
    """
    if (not isinstance(positions, np.ndarray) or positions.ndim != 1 or positions.dtype.kind not in "fiu"
            or not isinstance(active, np.ndarray) or active.dtype.kind != "b" or active.shape != positions.shape
            or type(offset) is not int or not -2 <= offset <= 2 or len(token_widths) != len(units)
            or any(type(u) is not int or u <= 0 for u in units)):
        raise ValueError("invalid sentence activity inputs")
    terminal = detect_progress(positions, token_widths, trailing=trailing, finished=finished)["terminal"]
    indices = np.flatnonzero(np.isfinite(positions))
    indices = indices[(indices + offset >= 0) & (indices + offset < len(positions))]
    sentences = np.searchsorted(np.cumsum(token_widths), positions[indices], side="right")
    total = np.bincount(sentences, minlength=len(units)).tolist()
    sounding = np.bincount(sentences[active[indices + offset]], minlength=len(units)).tolist()
    result = {"neverGates": True, "groups": total, "activeGroups": sounding, "terminal": terminal}
    if terminal is None:
        return result
    missing = set(terminal["unvisitedSentences"])
    peers = [i for i, n in enumerate(units) if n >= SCREEN["minimumUnmatched"] and i not in missing]
    terminal["referenceSentences"] = peers
    terminal["groupsPerUnitRatio"] = _ratios(total, units, peers)
    terminal["activePerUnitRatio"] = _ratios(sounding, units, peers)
    return result
