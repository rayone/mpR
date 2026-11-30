"""Detrended Fluctuation Analysis (DFA) danceability (Peng et al. 1994; Streich & Herrera 2005).

Computes a 10 ms amplitude-envelope fluctuation series, integrates the mean-centred
series, and measures linear-detrended RMS fluctuations across logarithmically spaced
window lengths from 310 ms to 8800 ms. The inverse mean log-log slope (1 / alpha) is
scaled by 1/4 and clipped to 0..1 to align with probability-valued descriptors.
"""
from __future__ import annotations

import math

import numpy as np
from numba import njit

MIN_TAU_MS = 310.0
MAX_TAU_MS = 8800.0
TAU_MULTIPLIER = 1.1
FRAME_SECONDS = 0.01


def _tau_steps() -> np.ndarray:
    taus: list[int] = []
    tau = MIN_TAU_MS
    while tau <= MAX_TAU_MS + 1e-9:
        taus.append(int(tau / 10.0))
        tau *= TAU_MULTIPLIER
    return np.asarray(taus, dtype=np.int32)


_TAUS = _tau_steps()


@njit(cache=True)
def _window_std(signal: np.ndarray, start: int, end: int) -> float:
    """Sample standard deviation of one 10 ms audio frame."""
    count = end - start
    if count < 2:
        return 0.0
    mean = 0.0
    for idx in range(start, end):
        mean += signal[idx]
    mean /= count
    acc = 0.0
    for idx in range(start, end):
        diff = signal[idx] - mean
        acc += diff * diff
    return math.sqrt(acc / (count - 1.0))


@njit(cache=True)
def _detrended_mse(profile: np.ndarray, start: int, length: int) -> float:
    """Mean squared error of subtracting an ordinary least-squares line over [start, start + length)."""
    if length < 2:
        return 0.0
    mean_x = 0.5 * (length - 1.0)
    mean_y = 0.0
    for i in range(length):
        mean_y += profile[start + i]
    mean_y /= length
    s_xx = 0.0
    s_xy = 0.0
    for i in range(length):
        dx = i - mean_x
        s_xx += dx * dx
        s_xy += dx * (profile[start + i] - mean_y)
    slope = s_xy / s_xx if s_xx > 0.0 else 0.0
    intercept = mean_y - slope * mean_x
    mse = 0.0
    for i in range(length):
        residual = profile[start + i] - (slope * i + intercept)
        mse += residual * residual
    return mse / length


@njit(cache=True)
def _dfa_danceability(signal: np.ndarray, sample_rate: float, taus: np.ndarray) -> float:
    frame = int(FRAME_SECONDS * sample_rate)
    if frame < 1 or signal.shape[0] < frame * 2:
        return 0.0
    n_frames = signal.shape[0] // frame
    profile = np.empty(n_frames, dtype=np.float64)
    mean_env = 0.0
    for i in range(n_frames):
        val = _window_std(signal, i * frame, min((i + 1) * frame, signal.shape[0]))
        profile[i] = val
        mean_env += val
    mean_env /= n_frames
    running = 0.0
    for i in range(n_frames):
        running += profile[i] - mean_env
        profile[i] = running

    n_tau = taus.shape[0]
    fluct = np.zeros(n_tau, dtype=np.float64)
    valid = 0
    for i in range(n_tau):
        tau = int(taus[i])
        if n_frames < tau:
            break
        step = max(tau // 50, 1)
        if n_frames > tau:
            acc = 0.0
            windows = 0
            pos = 0
            while pos < n_frames - tau:
                acc += _detrended_mse(profile, pos, tau)
                pos += step
                windows += 1
            fluct[i] = math.sqrt(acc / windows) if windows > 0 else 0.0
        valid += 1

    if valid <= 1:
        return 0.0
    slope_sum = 0.0
    for i in range(valid - 1):
        if fluct[i] <= 0.0 or fluct[i + 1] <= 0.0:
            return 0.0
        slope_sum += math.log10(fluct[i + 1] / fluct[i]) / math.log10(
            (taus[i + 1] + 3.0) / (taus[i] + 3.0))
    alpha = slope_sum / (valid - 1)
    return 1.0 / alpha if alpha > 0.0 else 0.0


def danceability(signal: np.ndarray, sample_rate: float) -> float:
    """DFA danceability (1 / alpha) divided by 4, clipped to 0..1."""
    raw = float(_dfa_danceability(np.ascontiguousarray(signal, dtype=np.float64),
                                  float(sample_rate), _TAUS))
    scaled = raw / 4.0
    if scaled < 0.0:
        return 0.0
    if scaled > 1.0:
        return 1.0
    return scaled
