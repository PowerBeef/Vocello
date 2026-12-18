"""Report-only isolated prediction errors in 24 kHz mono speech.

Predict each sample from the twelve samples on either side. A sustained
sibilant can have large adjacent steps but a locally predictable spectrum.
An isolated impulse breaks that pattern. No event here certifies audibility.
"""
from __future__ import annotations

import numpy as np

RATE = 24_000
_FRAME = 96
_ORDER = 12
_CONTEXT = 60


def _errors(x: np.ndarray) -> np.ndarray:
    """Symmetric least squares predictor, trained off the frame under test."""
    size, order = _FRAME, _ORDER
    hop = size // 2
    # Only return the central half of each frame. The predictor never wraps.
    left = 4 * size + hop // 2
    padded = np.pad(x, (left, left + (-len(x)) % hop), mode="reflect")
    frames = np.lib.stride_tricks.sliding_window_view(padded, size)[::hop]
    window = np.hanning(size)
    lag = np.arange(1, order + 1)
    diff = np.abs(lag[:, None] - lag)
    total = lag[:, None] + lag
    count = (len(x) + hop - 1) // hop
    result = np.empty(count * hop)
    # Bound the temporary linear systems even for long recordings.
    for start in range(0, count, 256):
        stop = min(start + 256, count)
        index = np.arange(start, stop) + 8
        context = frames[index[0] - 5:index[-1] + 6]
        power = np.abs(np.fft.rfft(context * window)) ** 2
        # Four frames on each side, none overlapping the target.
        spectrum = sum(power[j:j + len(index)] for j in (0, 1, 2, 3, 7, 8, 9, 10)) / 8
        r = np.fft.irfft(spectrum)
        r[:, 0] += .0005 * r[:, 0] + 1.e-7
        # Covariance of symmetric sample pairs is proportional to
        # R[|i-j|] + R[i+j]. Ridge stabilization also covers silence.
        matrix = r[:, diff] + r[:, total]
        weights = np.linalg.solve(matrix, -r[:, lag, None])[:, :, 0]
        kernel = np.zeros_like(r)
        kernel[:, 0] = 1
        kernel[:, 1:order + 1] = weights
        kernel[:, -order:] = weights[:, ::-1]
        errors = np.fft.irfft(np.fft.rfft(frames[index]) * np.fft.rfft(kernel))
        result[start * hop:stop * hop] = errors[:, hop // 2:-hop // 2].ravel()
    return result[:len(x)]


def locate(samples: np.ndarray, rate: int) -> list[int]:
    """Return sample offsets. Leave edges without 2.5 ms of context unassessed."""
    if (rate != RATE or samples.ndim != 1 or samples.dtype.kind != "f"
            or not np.isfinite(samples).all() or np.any(np.abs(samples) > 1)
            or samples.size <= 2 * _CONTEXT):
        raise ValueError("expected finite normalized 24 kHz mono samples with context")
    residual = np.abs(_errors(samples.astype(np.float64, copy=False)))
    power = np.cumsum(np.r_[0., residual ** 2])
    indices = np.arange(_CONTEXT, len(samples) - _CONTEXT)

    # An impulse also enters the predictor for the twelve samples on
    # either side. Exclude those responses from both local noise checks.
    side = power[indices + _CONTEXT + 1] - power[indices + _ORDER + 1]
    side += power[indices - _ORDER] - power[indices - _CONTEXT]
    energy = side / (2 * (_CONTEXT - _ORDER))
    isolated = residual[indices] ** 2 > 9 ** 2 * (energy + .01 ** 2)
    events = []
    for i in indices[isolated]:
        k = int(i)
        if np.argmax(residual[k - _ORDER:k + _ORDER + 1]) != _ORDER:
            continue
        background = max(np.max(residual[k - _CONTEXT:k - _ORDER]),
                         np.max(residual[k + _ORDER + 1:k + _CONTEXT + 1]))
        if residual[k] > 3 * background:
            events.append(k)
    return events
