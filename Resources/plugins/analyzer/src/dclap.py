"""DCLAP audio and text embeddings for analyzeR.

Audio windows are 10 s with a 5 s hop at 48 kHz (upstream AudioMuse-AI-DCLAP recipe).
Each window is L2-normalised; the stored track vector is the L2-normalised mean of its
windows. Audio inference shares ``sessions.create_ort_session`` with pinned static time
dimension ``s35=1001`` (CoreML MLProgram BNNS/AMX FP32, exact 1.000000 parity). Text
queries run lazily on CPUExecutionProvider because batch size is dynamic.
"""
from __future__ import annotations

import base64
import hashlib
import os
from typing import Any, Iterable

import numpy as np

import sessions

SAMPLE_RATE = 48000
WINDOW = 480_000
HOP = WINDOW // 2
N_FFT, MEL_HOP, N_MELS, FMAX = 2048, 480, 128, 14000
MEL_FRAMES = WINDOW // MEL_HOP + 1  # 1001 frames for a 10 s centered STFT window
PREPROCESSING = "dclap-mel-v1"
MODEL = "dclap-v1-epoch36"
DIMENSIONS = 512
TEXT_LENGTH = 77

FILES = {
    "model_epoch_36.onnx": "17860403f8fc90aff8ac0632a0741eb5e58d8c0b0ad2fce5ced967274b0ea971",
    "model_epoch_36.onnx.data": "2a735b23c2aad7b12d9ffc85334cebcc659c07696d2ff60e2e378da28b6df657",
}
TEXT_FILES = {
    "clap_text_model.onnx": "200d48f3905ff1f272af5006dd9851f94071a7dde4eafd9c07bc09c5ac65a714",
    "tokenizer.json": "847bbeab6174d66a88898f729d52fa8d355fafe1bea101cf960dd404581df70e",
}

# Exported graph names the time axis ``s35``. MLProgram keeps exact FP32 parity via CoreML
# BNNS/AMX while avoiding NeuralNetwork's 45-partition ping-pong regression.
_AUDIO_COREML = sessions.CoreMLSpec(
    model_format="MLProgram",
    cache_key=f"dclap-mlp-{MEL_FRAMES}",
    free_dims=(("s35", MEL_FRAMES),),
    warmup_shape=(1, 1, N_MELS, MEL_FRAMES),
)

_SESSION: sessions.SessionHandle | None = None
_SESSION_DIR: str | None = None
_VERIFIED_DIR: str | None = None
_TEXT_SESSION: sessions.SessionHandle | None = None
_TEXT_TOKENIZER: Any = None
_TEXT_DIR: str | None = None


def _sha256(path: str) -> str:
    digest = hashlib.sha256()
    with open(path, "rb") as handle:
        for chunk in iter(lambda: handle.read(1 << 20), b""):
            digest.update(chunk)
    return digest.hexdigest()


def _verify_files(directory: str, files: dict[str, str]) -> bool:
    for name, expected in files.items():
        path = os.path.join(directory, name)
        if not os.path.isfile(path) or _sha256(path) != expected:
            return False
    return True


def usable(directory: str | None) -> bool:
    global _VERIFIED_DIR
    if not directory or not os.path.isdir(directory):
        return False
    if _VERIFIED_DIR == directory:
        return all(os.path.isfile(os.path.join(directory, name)) for name in FILES)
    if not _verify_files(directory, FILES):
        return False
    _VERIFIED_DIR = directory
    return True


def _session(directory: str, threads: int | None = None) -> sessions.SessionHandle:
    global _SESSION, _SESSION_DIR
    if _SESSION is None or _SESSION_DIR != directory:
        path = os.path.join(directory, "model_epoch_36.onnx")
        _SESSION = sessions.create_ort_session(path, intra_threads=threads, coreml=_AUDIO_COREML)
        _SESSION_DIR = directory
    return _SESSION


def _text_encoder(directory: str, threads: int | None = None) -> tuple[sessions.SessionHandle, Any]:
    global _TEXT_SESSION, _TEXT_TOKENIZER, _TEXT_DIR
    if _TEXT_SESSION is None or _TEXT_DIR != directory:
        if not _verify_files(directory, TEXT_FILES):
            raise RuntimeError("DCLAP text tower files are missing or failed checksum verification")
        from tokenizers import Tokenizer

        _TEXT_SESSION = sessions.create_ort_session(
            os.path.join(directory, "clap_text_model.onnx"),
            intra_threads=threads,
            coreml=None,
        )
        tok = Tokenizer.from_file(os.path.join(directory, "tokenizer.json"))
        tok.enable_padding(length=TEXT_LENGTH, pad_id=1, pad_token="<pad>")
        tok.enable_truncation(max_length=TEXT_LENGTH)
        _TEXT_TOKENIZER = tok
        _TEXT_DIR = directory
    return _TEXT_SESSION, _TEXT_TOKENIZER


def _bounds(n: int) -> list[tuple[int, int]]:
    if n <= WINDOW:
        return [(0, n)]
    bounds = [(s, s + WINDOW) for s in range(0, n - WINDOW + 1, HOP)]
    if bounds[-1][1] < n:
        bounds.append((n - WINDOW, n))
    return bounds


def _log_mel(segment: np.ndarray) -> np.ndarray:
    import librosa

    mel = librosa.feature.melspectrogram(
        y=segment, sr=SAMPLE_RATE, n_fft=N_FFT, hop_length=MEL_HOP, win_length=N_FFT,
        window="hann", center=True, pad_mode="reflect", power=2.0, n_mels=N_MELS, fmin=0, fmax=FMAX,
    )
    spec = librosa.power_to_db(mel, ref=1.0, amin=1e-10, top_db=None)[None, None]
    return np.ascontiguousarray(spec, dtype=np.float32)


def _unit(v: np.ndarray) -> np.ndarray:
    return v / (np.linalg.norm(v, axis=-1, keepdims=True) + 1e-9)


def embed(y_48: np.ndarray, directory: str | None, threads: int | None = None) -> dict[str, Any] | None:
    """Window vectors and their L2-normalised mean. None when the pack is unusable."""
    if not usable(directory) or directory is None:
        return None
    audio = np.clip(np.ascontiguousarray(y_48, dtype=np.float32), -1.0, 1.0)
    audio = (audio * 32767.0).astype(np.int16).astype(np.float32) / 32767.0
    handle = _session(directory, threads=threads)
    out_names = [handle.output_names[0]]
    windows, starts, ends = [], [], []
    for start, end in _bounds(len(audio)):
        segment = audio[start:end]
        if len(segment) < WINDOW:
            segment = np.pad(segment, (0, WINDOW - len(segment)))
        vector = _unit(handle.run_single(_log_mel(segment), output_names=out_names)[0][0])
        windows.append(vector.astype(np.float32))
        starts.append(round(start / SAMPLE_RATE, 3))
        ends.append(round(min(end, len(audio)) / SAMPLE_RATE, 3))
    matrix = np.stack(windows).astype(np.float32)
    mean = _unit(matrix.mean(axis=0)).astype(np.float32)
    return {
        "windows": matrix, "mean": mean, "starts": starts, "ends": ends,
        "model": MODEL, "preprocessing": PREPROCESSING,
    }


def embed_texts(texts: Iterable[str], directory: str, threads: int | None = None) -> dict[str, Any]:
    """Embed text queries into 512-D float16 base64 vectors matching audio windows."""
    items = list(texts)
    if not items:
        return {
            "schema": "embed.text/1", "model": MODEL, "preprocessing": PREPROCESSING,
            "dimensions": DIMENSIONS, "vectors": "",
        }
    handle, tokenizer = _text_encoder(directory, threads=threads)
    encoded = tokenizer.encode_batch(items)
    ids = np.ascontiguousarray([e.ids for e in encoded], dtype=np.int64)
    mask = np.ascontiguousarray([e.attention_mask for e in encoded], dtype=np.int64)
    in_ids = "input_ids" if "input_ids" in handle.input_names else handle.input_names[0]
    in_mask = "attention_mask" if "attention_mask" in handle.input_names else handle.input_names[1]
    vectors = _unit(handle.run_feed({in_ids: ids, in_mask: mask}, output_names=[handle.output_names[0]])[0])
    packed = base64.b64encode(np.asarray(vectors, dtype="<f2").tobytes()).decode("ascii")
    return {
        "schema": "embed.text/1", "model": MODEL, "preprocessing": PREPROCESSING,
        "dimensions": DIMENSIONS, "vectors": packed,
    }


def unload_text() -> None:
    """Release the 501 MB DCLAP text encoder and tokenizer from memory."""
    global _TEXT_SESSION, _TEXT_TOKENIZER, _TEXT_DIR
    import gc
    _TEXT_SESSION = None
    _TEXT_TOKENIZER = None
    _TEXT_DIR = None
    gc.collect()


def reset_for_tests() -> None:
    global _SESSION, _SESSION_DIR, _VERIFIED_DIR
    _SESSION = None
    _SESSION_DIR = None
    _VERIFIED_DIR = None
    unload_text()
