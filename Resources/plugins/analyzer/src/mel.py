"""Essentia TensorflowInputMusiCNN mel patches for discogs-effnet.

Replicates the training front-end without linking Essentia (AGPL). A 16 kHz mono signal is
cut into 512-sample frames at hop 256, the first frame centred on sample 0 (256 samples of
left zero pad). Each frame is multiplied by an un-normalised Hann window, then rotated so
the window is zero-phase, and its positive-frequency magnitude FFT is taken. 96 triangular
bands span 0..8000 Hz on the Slaney mel scale, weighted linearly and normalised by the
triangle's theoretical area (`unit_tri`). Bands are power (magnitude squared). Compression
is log10(10000 * band + 1).

Patches are 128 frames by 96 bands, hopping 64 frames. The last patch repeats its final
frames when the track does not fill it, which is what Essentia does for `lastPatchMode =
repeat` (the default used by the published bsdynamic graph; the algorithm default is
`discard`, but a dynamic-batch model is trained to see a final partial patch rather than
to drop the tail). Confirmed against the frame geometry in
`tensorflowpredicteffnetdiscogs` and `TensorflowInputMusiCNN`.
"""
from __future__ import annotations

import math

import numpy as np

SR = 16000
FRAME = 512
HOP = 256
BANDS = 96
PATCH = 128
PATCH_HOP = 64
FMAX = 8000.0
_MIN_LOG_HZ = 1000.0
_LIN_SLOPE = 3.0 / 200.0
_LOG_STEP = math.log(6.4) / 27.0


def _hz_to_slaney(hz: float) -> float:
    if hz < _MIN_LOG_HZ:
        return hz * _LIN_SLOPE
    return _MIN_LOG_HZ * _LIN_SLOPE + math.log(hz / _MIN_LOG_HZ) / _LOG_STEP


def _slaney_to_hz(mel: float) -> float:
    min_log_mel = _MIN_LOG_HZ * _LIN_SLOPE
    if mel < min_log_mel:
        return mel / _LIN_SLOPE
    return _MIN_LOG_HZ * math.exp((mel - min_log_mel) * _LOG_STEP)


def _edges() -> np.ndarray:
    low = _hz_to_slaney(0.0)
    high = _hz_to_slaney(FMAX)
    step = (high - low) / (BANDS + 1)
    return np.array([_slaney_to_hz(low + i * step) for i in range(BANDS + 2)], dtype=np.float64)


def _filterbank() -> np.ndarray:
    """(257, 96) power weights. Essentia's unit_tri divides by the triangle area in Hz."""
    edges = _edges()
    spectrum = FRAME // 2 + 1
    scale = (SR / 2.0) / (spectrum - 1)
    weights = np.zeros((spectrum, BANDS), dtype=np.float64)
    for band in range(BANDS):
        left, centre, right = edges[band], edges[band + 1], edges[band + 2]
        width = (right - left) / 2.0
        begin = math.ceil(left / scale - 1e-12)
        end = math.floor(right / scale + 1e-12)
        for bin_index in range(int(begin), int(end) + 1):
            if bin_index < 0 or bin_index >= spectrum:
                continue
            freq = bin_index * scale
            if freq < centre:
                weights[bin_index, band] = (freq - left) / (centre - left) if centre > left else 0.0
            else:
                weights[bin_index, band] = (right - freq) / (right - centre) if right > centre else 0.0
        if width > 0:
            weights[:, band] /= width
    return weights.astype(np.float32)


_HANN = (0.5 - 0.5 * np.cos(2.0 * math.pi * np.arange(FRAME) / (FRAME - 1))).astype(np.float32)
_WEIGHTS = _filterbank()


def mel_frames(y: np.ndarray) -> np.ndarray:
    """Log-mel bands, shape (frames, 96), one row per 512-sample frame (vectorized)."""
    signal = np.ascontiguousarray(y, dtype=np.float32)
    n = signal.shape[0]
    if n == 0:
        return np.zeros((0, BANDS), dtype=np.float32)
    start0 = -(FRAME // 2)
    last_start = max(start0, n - 1 - FRAME // 2)
    n_frames = (last_start - start0) // HOP + 1
    padded = np.pad(signal, (FRAME // 2, FRAME))
    windows = np.lib.stride_tricks.sliding_window_view(padded, FRAME)[::HOP][:n_frames]
    windowed = windows * _HANN[None, :]
    # Zero-phase rotation: second half, then first half.
    rotated = np.concatenate((windowed[:, FRAME // 2:], windowed[:, :FRAME // 2]), axis=1)
    spectrum = np.abs(np.fft.rfft(rotated, n=FRAME, axis=1)).astype(np.float32)
    bands = (spectrum * spectrum) @ _WEIGHTS
    return np.log10(10000.0 * bands + 1.0).astype(np.float32)


def patches(frames: np.ndarray) -> np.ndarray:
    """(N, 128, 96) patches hopping 64 frames. The tail is repeated to fill the last patch."""
    n = frames.shape[0]
    if n == 0:
        return np.zeros((1, PATCH, BANDS), dtype=np.float32)
    if n <= PATCH:
        out = np.zeros((1, PATCH, BANDS), dtype=np.float32)
        out[0, :n] = frames
        if n < PATCH:
            out[0, n:] = frames[-1]
        return out
    starts = list(range(0, n - PATCH + 1, PATCH_HOP))
    if starts[-1] != n - PATCH:
        starts.append(n - PATCH)
    return np.stack([frames[s:s + PATCH] for s in starts]).astype(np.float32, copy=False)
