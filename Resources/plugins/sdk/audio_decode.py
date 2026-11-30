"""Shared macOS audio decoding helper for mpR plugins.

Prefers soundfile when installed and falls back to macOS's built-in `/usr/bin/afconvert`
so MP3, M4A, AAC, ALAC, FLAC, WAV, and AIFF decode cleanly with zero ffmpeg dependency.
"""
from __future__ import annotations

import os
from pathlib import Path
import subprocess
import tempfile
from typing import Tuple


def decode_to_wav(src: Path, *, sample_rate: int | None = None, channels: int | None = None) -> Path:
    """Transcode any CoreAudio-supported file to a temporary 32-bit float WAV via afconvert."""
    fd, tmp_name = tempfile.mkstemp(prefix="mpr-dec-", suffix=".wav")
    os.close(fd)
    dst = Path(tmp_name)
    data_format = f"LEF32@{sample_rate}" if sample_rate else "LEF32"
    cmd = ["/usr/bin/afconvert", "-f", "WAVE", "-d", data_format]
    if channels is not None:
        cmd += ["-c", str(channels)]
    cmd += [str(src), str(dst)]
    res = subprocess.run(cmd, capture_output=True, text=True, check=False)
    if res.returncode != 0:
        dst.unlink(missing_ok=True)
        raise RuntimeError(f"afconvert failed for {src.name}: {res.stderr.strip()[:200]}")
    return dst


def load_audio_mono(path: Path, *, target_sr: int = 16_000) -> Tuple[object, int]:
    """Load mono float32 audio at `target_sr`, returning `(samples, sample_rate)`."""
    import numpy as np
    import soundfile as sf

    tmp_wav: Path | None = None
    try:
        try:
            audio, sr = sf.read(str(path), dtype="float32", always_2d=False)
        except Exception:
            tmp_wav = decode_to_wav(path, sample_rate=target_sr, channels=1)
            audio, sr = sf.read(str(tmp_wav), dtype="float32", always_2d=False)
        if audio.ndim == 2:
            audio = audio.mean(axis=1, dtype=np.float32)
        if sr != target_sr and audio.size > 0:
            import librosa
            audio = librosa.resample(audio, orig_sr=sr, target_sr=target_sr).astype(np.float32, copy=False)
            sr = target_sr
        return np.ascontiguousarray(audio, dtype=np.float32), int(sr)
    finally:
        if tmp_wav is not None:
            tmp_wav.unlink(missing_ok=True)
