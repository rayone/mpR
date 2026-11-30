"""Single decode, four analysis rates, loudness, silence and the sub-bass curve.

One `soundfile` read (afconvert for m4a/aac, librosa only when both fail) produces the
stereo buffer everything else resamples from. soxr does every rate change. True peak is
a 4x soxr resample of short windows around sample peaks above -3 dBFS, not a full-track
upsample.
"""
from __future__ import annotations

import math
import os
import subprocess
import tempfile

import numpy as np

AFCONVERT = "/usr/bin/afconvert"
SR_44 = 44100
SR_22 = 22050
SR_16 = 16000
SR_48 = 48000
SILENCE_DB = -60.0
SILENCE_WINDOW_S = 0.05
TRUE_PEAK_DB = -3.0
TRUE_PEAK_FACTOR = 4
TRUE_PEAK_PAD_S = 0.02


def decode(path: str) -> tuple[np.ndarray, int]:
    """Float32 audio as (channels, frames) at the file's own rate."""
    import soundfile as sf
    try:
        data, sr = sf.read(path, dtype="float32", always_2d=True)
    except Exception:
        data, sr = _decode_fallback(path)
    if data.shape[0] == 0:
        raise ValueError(f"no audio in {os.path.basename(path)}")
    return np.ascontiguousarray(data.T), int(sr)


def decode_mono(path: str, target_sr: int = SR_22) -> tuple[np.ndarray, int]:
    """Decode straight to mono float32 at `target_sr` without retaining stereo arrays."""
    audio, sr = decode(path)
    mono = audio.mean(axis=0).astype(np.float32, copy=False)
    del audio
    return _resample(mono, sr, target_sr), target_sr


def _decode_fallback(path: str):
    import soundfile as sf
    ext = os.path.splitext(path)[1].lower()
    if ext in {".m4a", ".aac", ".mp4"} and os.path.isfile(AFCONVERT):
        with tempfile.TemporaryDirectory(prefix="mpr-decode-") as folder:
            wav = os.path.join(folder, "decoded.wav")
            done = subprocess.run([AFCONVERT, "-f", "WAVE", "-d", "LEF32", path, wav],
                                  capture_output=True, text=True)
            if done.returncode == 0:
                return sf.read(wav, dtype="float32", always_2d=True)
    import librosa
    y, sr = librosa.load(path, sr=None, mono=False)
    array = np.atleast_2d(np.asarray(y, dtype=np.float32))
    return array.T, sr


def _resample(y: np.ndarray, src: int, dst: int) -> np.ndarray:
    if src == dst:
        return np.ascontiguousarray(y, dtype=np.float32)
    import soxr
    return np.ascontiguousarray(soxr.resample(y, src, dst), dtype=np.float32)


def _k_weighted(meter, stereo_cf: np.ndarray) -> np.ndarray | None:
    """Apply pyloudnorm's ITU-R BS.1770 K-weighting filters once across the whole signal."""
    filters = getattr(meter, "_filters", None)
    if not isinstance(filters, dict) or not filters:
        return None
    out = np.asarray(stereo_cf, dtype=np.float64, order="C").copy()
    for ch in range(out.shape[1]):
        for filt in filters.values():
            if hasattr(filt, "apply_filter"):
                out[:, ch] = filt.apply_filter(out[:, ch])
            else:
                return None
    return out


def loudness(stereo_cf: np.ndarray, sr: int) -> dict:
    """Integrated LUFS, LRA and the 90th percentile of 3 s blocks (body loudness).

    Applies K-weighting in one pass across the track so overlapping 3 s blocks read directly
    from pre-filtered power via cumulative sums instead of re-filtering 200+ windows.
    """
    import pyloudnorm as pyln
    meter = pyln.Meter(sr)
    try:
        integrated = float(meter.integrated_loudness(stereo_cf))
    except Exception:
        integrated = float("-inf")
    try:
        lra = float(meter.loudness_range(stereo_cf))
    except Exception:
        lra = float("nan")
    if not math.isfinite(lra):
        lra = None
    win, hop = int(sr * 3), int(sr)
    blocks: list[float] = []
    if stereo_cf.shape[0] >= win:
        kw = _k_weighted(meter, stereo_cf)
        if kw is not None:
            ch_weights = np.array([1.0, 1.0, 1.0, 1.41, 1.41][:kw.shape[1]], dtype=np.float64)
            power = kw * kw
            csum = np.zeros((power.shape[0] + 1, power.shape[1]), dtype=np.float64)
            np.cumsum(power, axis=0, out=csum[1:])
            starts = np.arange(0, stereo_cf.shape[0] - win + 1, hop)
            if len(starts):
                block_power = ((csum[starts + win] - csum[starts]) / float(win)) @ ch_weights
                with np.errstate(divide="ignore", invalid="ignore"):
                    levels = -0.691 + 10.0 * np.log10(np.maximum(block_power, 1e-30))
                blocks = [float(v) for v in levels if math.isfinite(v) and v > -70.0]
        else:
            for start in range(0, stereo_cf.shape[0] - win + 1, hop):
                block = stereo_cf[start:start + win]
                try:
                    level = float(meter.integrated_loudness(block))
                except Exception:
                    continue
                if math.isfinite(level) and level > -70:
                    blocks.append(level)
    body = float(np.percentile(blocks, 90)) if blocks else None
    return {"lufs_integrated": _finite(integrated), "lra_lu": lra, "lufs_body_p90": body}


def _finite(value: float):
    return float(value) if math.isfinite(value) else None


def sample_stats(audio_cf: np.ndarray) -> tuple[float, int]:
    peak = float(np.max(np.abs(audio_cf))) if audio_cf.size else 0.0
    clipped = int(np.sum(np.abs(audio_cf) >= 0.999))
    db = 20.0 * math.log10(peak) if peak > 0 else -120.0
    return db, clipped

def true_peak_db(audio_cf: np.ndarray, sr: int) -> float:
    """4x soxr true peak, only on windows around samples louder than -3 dBFS.

    `audio_cf` is (channels, frames). A track whose sample peak never crosses the gate
    reports the sample peak: the inter-sample peak cannot exceed it by enough to matter
    below that gate for gain staging, and the full-track upsample is what this replaces.
    """
    import soxr
    if audio_cf.size == 0:
        return -120.0
    sample_peak = float(np.max(np.abs(audio_cf)))
    gate = 10 ** (TRUE_PEAK_DB / 20.0)
    if sample_peak <= gate:
        return 20.0 * math.log10(sample_peak) if sample_peak > 0 else -120.0
    pad = int(sr * TRUE_PEAK_PAD_S)
    worst = sample_peak
    for channel in audio_cf:
        hot = np.flatnonzero(np.abs(channel) > gate)
        if hot.size == 0:
            continue
        # Merge peaks that fall inside one padded window.
        spans = []
        start = int(hot[0])
        prev = start
        for index in hot[1:]:
            index = int(index)
            if index - prev > pad:
                spans.append((start, prev))
                start = index
            prev = index
        spans.append((start, prev))
        for first, last in spans:
            a = max(0, first - pad)
            b = min(channel.shape[0], last + pad + 1)
            up = soxr.resample(np.ascontiguousarray(channel[a:b]), sr, sr * TRUE_PEAK_FACTOR)
            worst = max(worst, float(np.max(np.abs(up))))
    return 20.0 * math.log10(worst) if worst > 0 else -120.0


def silence_edges(y: np.ndarray, sr: int, duration: float) -> tuple[float, float, float, float]:
    """Leading and trailing silence below -60 dBFS in 50 ms windows, in seconds.

    Also returns the first and last audible time, which the cue finder needs.
    """
    window = max(int(sr * SILENCE_WINDOW_S), 1)
    count = len(y) // window
    if count == 0:
        return duration, duration, 0.0, duration
    rms = np.sqrt(np.mean(y[:count * window].reshape(count, window) ** 2, axis=1))
    audible = np.flatnonzero(rms > 10 ** (SILENCE_DB / 20.0))
    if audible.size == 0:
        return duration, duration, 0.0, duration
    lead = float(audible[0] * SILENCE_WINDOW_S)
    trail = float((count - 1 - audible[-1]) * SILENCE_WINDOW_S)
    return lead, trail, lead, duration - trail


def subbass_curve(y: np.ndarray, sr: int, seconds: int) -> np.ndarray:
    """Per-second RMS in dB of a <120 Hz low-pass of `y`, one value per second."""
    from scipy.signal import butter, sosfilt
    if seconds <= 0 or y.size == 0:
        return np.zeros(0, dtype=np.float32)
    sos = butter(4, 120.0, btype="lowpass", fs=sr, output="sos")
    low = sosfilt(sos, y).astype(np.float32, copy=False)
    out = np.empty(seconds, dtype=np.float32)
    for k in range(seconds):
        a = int(k * sr)
        b = min(len(low), int((k + 1) * sr))
        if b <= a:
            out[k] = -100.0
            continue
        rms = float(np.sqrt(np.mean(low[a:b] ** 2)))
        out[k] = 20.0 * math.log10(rms) if rms > 1e-6 else -100.0
    return out


def prepare(path: str) -> dict:
    """Decode once and build the four rate copies plus the loudness scalars."""
    audio, sr = decode(path)
    frames = int(audio.shape[1])
    duration = frames / sr if sr else 0.0
    mono = audio.mean(axis=0).astype(np.float32, copy=False)
    stereo = audio[:2].T if audio.shape[0] >= 2 else np.repeat(audio[:1].T, 2, axis=1)
    levels = loudness(np.ascontiguousarray(stereo, dtype=np.float32), sr)
    peak_db, clipped = sample_stats(audio)
    y_44 = _resample(mono, sr, SR_44)
    lead, trail, first, last = silence_edges(y_44, SR_44, duration)
    seconds = int(math.ceil(duration)) if duration else 0
    return {
        "channels": audio, "sample_rate": sr, "frames": frames, "duration": duration, "mono": mono,
        "y_44": y_44, "y_22": _resample(mono, sr, SR_22), "y_16": _resample(mono, sr, SR_16),
        "y_48": _resample(mono, sr, SR_48),
        "lufs_integrated": levels["lufs_integrated"], "lufs_body_p90": levels["lufs_body_p90"],
        "lra_lu": levels["lra_lu"], "sample_peak_db": peak_db, "clipped_samples": clipped,
        "true_peak_db": true_peak_db(audio, sr),
        "leading_silence_sec": lead, "trailing_silence_sec": trail,
        "first_audible": first, "last_audible": last, "seconds": seconds,
        "subbass": subbass_curve(y_44, SR_44, seconds),
        "decode_count": 1,
    }
