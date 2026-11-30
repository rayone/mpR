"""Unit tests for analyzeR DSP optimizations, energy contrast, and RAM worker scaling."""
from __future__ import annotations

import math
from pathlib import Path
import sys
import unittest
from unittest import mock

import numpy as np

_SRC = Path(__file__).resolve().parents[1] / "src"
_SDK = Path(__file__).resolve().parents[2] / "sdk"
sys.path.insert(0, str(_SRC))
sys.path.insert(0, str(_SDK))

import decode  # noqa: E402
import harmony  # noqa: E402
import mel  # noqa: E402
import pool  # noqa: E402


def _reference_mel_frames(y: np.ndarray) -> np.ndarray:
    signal = np.ascontiguousarray(y, dtype=np.float32)
    n = signal.shape[0]
    start0 = -(mel.FRAME // 2)
    last_start = max(start0, n - 1 - mel.FRAME // 2)
    n_frames = (last_start - start0) // mel.HOP + 1
    padded = np.pad(signal, (mel.FRAME // 2, mel.FRAME))
    offset = mel.FRAME // 2
    out = np.empty((n_frames, mel.BANDS), dtype=np.float32)
    for i in range(n_frames):
        start = start0 + i * mel.HOP
        windowed = padded[start + offset:start + offset + mel.FRAME] * mel._HANN
        rotated = np.concatenate((windowed[mel.FRAME // 2:], windowed[:mel.FRAME // 2]))
        spec = np.abs(np.fft.rfft(rotated, n=mel.FRAME)).astype(np.float32)
        out[i] = np.log10(10000.0 * ((spec * spec) @ mel._WEIGHTS) + 1.0).astype(np.float32)
    return out


def _reference_novelty(mfcc: np.ndarray, chroma: np.ndarray, kernel_s: float, hop_s: float) -> np.ndarray:
    stacked = np.vstack([mfcc[1:], chroma * 2.0])
    stacked = (stacked - stacked.mean(axis=1, keepdims=True)) / (stacked.std(axis=1, keepdims=True) + 1e-6)
    n = stacked.shape[1]
    if n < 16:
        return np.zeros(n)
    normed = stacked / (np.linalg.norm(stacked, axis=0, keepdims=True) + 1e-9)
    self_sim = normed.T @ normed
    length = max(int(kernel_s / hop_s) // 2 * 2, 8)
    window = np.hanning(2 * length)
    kernel = np.outer(window, window) * np.sign(
        np.outer(np.arange(2 * length) - length + 0.5, np.arange(2 * length) - length + 0.5))
    padded = np.pad(self_sim, length, mode="edge")
    nov = np.array([np.sum(padded[i:i + 2 * length, i:i + 2 * length] * kernel) for i in range(n)])
    nov = np.maximum(nov, 0)
    return nov / (nov.max() + 1e-9)


class AnalyzerDspPerfTests(unittest.TestCase):
    def test_vectorized_mel_frames_matches_reference(self) -> None:
        rng = np.random.default_rng(42)
        audio = rng.standard_normal(mel.SR * 4).astype(np.float32) * 0.25
        got = mel.mel_frames(audio)
        ref = _reference_mel_frames(audio)
        self.assertEqual(got.shape, ref.shape)
        self.assertLess(float(np.max(np.abs(got - ref))), 1e-4)

    def test_banded_novelty_matches_full_matrix(self) -> None:
        rng = np.random.default_rng(7)
        mfcc = rng.standard_normal((13, 120))
        chroma = rng.random((12, 120))
        got = harmony.novelty_curve(mfcc, chroma, 6.0, 0.371)
        ref = _reference_novelty(mfcc, chroma, 6.0, 0.371)
        self.assertLess(float(np.max(np.abs(got - ref))), 1e-6)

    def test_ram_scaled_workers(self) -> None:
        with mock.patch.object(pool, "physical_memory_bytes", return_value=8 << 30):
            self.assertEqual(pool.default_cpu_workers(), 1)
        with mock.patch.object(pool, "physical_memory_bytes", return_value=32 << 30):
            self.assertGreaterEqual(pool.default_cpu_workers(), 2)

    def test_energy_contrast_calm_vs_driving(self) -> None:
        sr = 22050
        t = np.linspace(0, 4.0, sr * 4, endpoint=False, dtype=np.float32)
        calm = 0.04 * np.sin(2 * math.pi * 220 * t)
        pulses = np.zeros_like(t)
        for beat in range(16):
            pos = int(beat * 0.25 * sr)
            pulses[pos:pos + 300] = 0.55
        driving = pulses + 0.15 * np.sin(2 * math.pi * 1800 * t)
        e_calm = harmony.per_second(calm, sr, 4, 4.0)["energy_mean"]
        e_drive = harmony.per_second(driving, sr, 4, 4.0)["energy_mean"]
        self.assertGreater(e_drive - e_calm, 0.25)

    def test_single_pass_loudness_returns_finite_scalars(self) -> None:
        sr = 48000
        t = np.linspace(0, 6.0, sr * 6, endpoint=False, dtype=np.float32)
        sig = 0.25 * np.sin(2 * math.pi * 440 * t)
        stereo = np.stack([sig, sig], axis=1)
        res = decode.loudness(stereo, sr)
        self.assertIsNotNone(res["lufs_integrated"])
        self.assertIsNotNone(res["lufs_body_p90"])


if __name__ == "__main__":
    unittest.main()
