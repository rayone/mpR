"""One track, from a decoded buffer to the analyse.batch/1 result object.

The CPU worker calls `analyse_decoded`. It does not import torch. Beat times arrive
already computed by the GPU process; when they are missing the track is still returned,
with bpm null and bpm_confidence 0, so the planner can see that the grid is absent.
"""
from __future__ import annotations

import base64
import hashlib
import time

import numpy as np

import dance
import dclap
import decode
import effnet
import harmony
import grid
ANALYSIS_VERSION = 4
SCHEMA = "analyse.batch/1"

SCALAR_NAMES = (
    "duration_seconds", "sample_rate", "frames",
    "bpm", "bpm_confidence", "grid_stability", "meter", "beat_count",
    "key", "scale", "camelot", "key_correlation", "key_margin_far", "key_confident", "tonal_prob",
    "lufs_integrated", "lufs_body_p90", "true_peak_db", "lra_lu", "sample_peak_db", "clipped_samples",
    "leading_silence_sec", "trailing_silence_sec", "intro_kind", "ending_kind",
    "danceability_dfa", "danceability_ml", "energy_mean", "approachability", "engagement",
    "acoustic_prob", "electronic_prob", "timbre_bright_prob",
    "vocal_class", "vocal_gender", "vocal_pct", "first_vocal_sec", "last_vocal_sec",
    "primary_genre", "primary_style", "primary_mood", "timbre_bucket", "texture_bucket",
    "energy_band", "dance_band",
    "mood_aggressive", "mood_happy", "mood_party", "mood_relaxed", "mood_sad",
)


def audio_revision(path: str) -> str:
    """SHA-256 of the audio payload. MP3 skips the ID3v2 header and ID3v1 tail, matching Indexer."""
    size = os_size(path)
    with open(path, "rb") as handle:
        start, end = 0, size
        if path.lower().endswith(".mp3"):
            head = handle.read(10)
            if len(head) == 10 and head[:3] == b"ID3":
                n = 0
                for byte in head[6:10]:
                    n = (n << 7) | (byte & 0x7F)
                footer = 10 if head[5] & 0x10 else 0
                start = min(size, 10 + n + footer)
            if size - start >= 128:
                handle.seek(size - 128)
                if handle.read(3) == b"TAG":
                    end = size - 128
        handle.seek(start)
        digest = hashlib.sha256()
        left = end - start
        while left > 0:
            block = handle.read(min(left, 1 << 20))
            if not block:
                break
            digest.update(block)
            left -= len(block)
    return digest.hexdigest()


def os_size(path: str) -> int:
    import os
    return os.path.getsize(path)


def _f16(array: np.ndarray) -> str:
    return base64.b64encode(np.ascontiguousarray(array, dtype="<f2").tobytes()).decode("ascii")


def _f32(array: np.ndarray) -> str:
    return base64.b64encode(np.ascontiguousarray(array, dtype="<f4").tobytes()).decode("ascii")


def _round(value, digits=4):
    if value is None:
        return None
    return round(float(value), digits)


def _window_embeddings(embeddings: np.ndarray, patch_hop: float, window_s: float = 5.0) -> np.ndarray:
    """Mean embedding over ~5 s groups, L2-normalised, for cue-level comparison."""
    if len(embeddings) == 0:
        return np.zeros((0, embeddings.shape[1] if embeddings.ndim == 2 else 1280), dtype=np.float32)
    per = max(int(round(window_s / patch_hop)), 1)
    rows = []
    for start in range(0, len(embeddings), per):
        block = embeddings[start:start + per].mean(axis=0)
        rows.append(block / (np.linalg.norm(block) + 1e-9))
    return np.stack(rows).astype(np.float32)


def analyse_decoded(prepared: dict, models_dir, dclap_dir, beat_times, threads: int,
                    versions: dict) -> dict:
    """`prepared` is decode.prepare's dict. `beat_times` is (beats_s, downs_s, device) or None."""
    started = time.perf_counter()
    y22 = prepared["y_22"]
    tonal = harmony.harmony(y22, models_dir=models_dir, threads=threads,
                            first_audible=prepared["first_audible"])
    series = harmony.per_second(y22, harmony.SR, prepared["seconds"], prepared["duration"])
    eff = effnet.analyse(models_dir, prepared["y_16"], threads)
    dfa = dance.danceability(prepared["y_44"], decode.SR_44)

    beat_device = None
    if beat_times is None:
        bpm, beat_s, down_s, meter, confidence, stability = None, np.zeros(0), np.zeros(0), None, 0.0, None
    else:
        beat_s_raw, down_s_raw, beat_device = beat_times
        energy = np.asarray(series["energy"], dtype=np.float64)
        bpm, beat_s, down_s, meter, confidence, stability = grid.reconcile(beat_s_raw, down_s_raw, energy)

    tonal_prob = eff["scalars"]["tonal_prob"]
    key_confident = bool(tonal_prob >= 0.5 and tonal["margin_far"] >= 0.05 and tonal["correlation"] >= 0.4)

    mfcc, chroma_s = harmony.features(y22)
    sections, entries, exits = harmony.sections_and_cues(
        mfcc, chroma_s, harmony.FEATURE_HOP / harmony.SR, prepared["sample_rate"], prepared["duration"],
        down_s, prepared["first_audible"], prepared["last_audible"], series["energy"])
    ending = harmony.ending_kind(y22, prepared["last_audible"])
    intro = harmony.intro_kind(y22, tonal["percussive"], prepared["first_audible"],
                               eff["vocal_early"], perc_offset=tonal.get("perc_offset", 0))
    cens = harmony.fingerprint(y22)

    clap = dclap.embed(prepared["y_48"], dclap_dir, threads=threads)
    mean_embed = eff["embeddings"].mean(axis=0) if len(eff["embeddings"]) else np.zeros(1280, dtype=np.float32)
    mean_embed = mean_embed / (np.linalg.norm(mean_embed) + 1e-9)
    windows = _window_embeddings(eff["embeddings"], effnet.PATCH_HOP_SECONDS)

    source_sr = prepared["sample_rate"]
    scalars = {name: None for name in SCALAR_NAMES}
    scalars.update({
        "duration_seconds": round(prepared["duration"], 6),
        "sample_rate": source_sr, "frames": prepared["frames"],
        "bpm": _round(bpm, 2), "bpm_confidence": _round(confidence, 4),
        "grid_stability": _round(stability, 4), "meter": meter, "beat_count": int(len(beat_s)),
        "key": tonal["tonic"], "scale": tonal["mode"], "camelot": tonal["camelot"],
        "key_correlation": _round(tonal["correlation"], 4),
        "key_margin_far": _round(tonal["margin_far"], 4),
        "key_confident": key_confident, "tonal_prob": _round(tonal_prob, 4),
        "lufs_integrated": _round(prepared["lufs_integrated"], 2),
        "lufs_body_p90": _round(prepared["lufs_body_p90"], 2),
        "true_peak_db": _round(prepared["true_peak_db"], 2),
        "lra_lu": _round(prepared["lra_lu"], 2),
        "sample_peak_db": _round(prepared["sample_peak_db"], 2),
        "clipped_samples": prepared["clipped_samples"],
        "leading_silence_sec": round(prepared["leading_silence_sec"], 3),
        "trailing_silence_sec": round(prepared["trailing_silence_sec"], 3),
        "intro_kind": intro, "ending_kind": ending,
        "danceability_dfa": _round(dfa, 4),
        "danceability_ml": _round(eff["scalars"]["danceability_ml"], 4),
        "energy_mean": _round(series["energy_mean"], 4),
        "approachability": _round(eff["scalars"]["approachability"], 4),
        "engagement": _round(eff["scalars"]["engagement"], 4),
        "acoustic_prob": _round(eff["scalars"]["acoustic_prob"], 4),
        "electronic_prob": _round(eff["scalars"]["electronic_prob"], 4),
        "timbre_bright_prob": _round(eff["scalars"]["timbre_bright_prob"], 4),
        "vocal_class": eff["scalars"]["vocal_class"], "vocal_gender": eff["scalars"]["vocal_gender"],
        "vocal_pct": _round(eff["scalars"]["vocal_pct"], 4),
        "first_vocal_sec": _round(eff["scalars"]["first_vocal_sec"], 3),
        "last_vocal_sec": _round(eff["scalars"]["last_vocal_sec"], 3),
        "primary_genre": eff["scalars"]["primary_genre"],
        "primary_style": eff["scalars"]["primary_style"],
        "primary_mood": eff["scalars"]["primary_mood"],
        "timbre_bucket": eff["scalars"]["timbre_bucket"],
        "texture_bucket": eff["scalars"]["texture_bucket"],
        "energy_band": effnet.energy_band(series["energy_mean"]),
        "dance_band": effnet.dance_band(dfa, eff["scalars"]["danceability_ml"]),
        "mood_aggressive": _round(eff["scalars"]["mood_aggressive"], 4),
        "mood_happy": _round(eff["scalars"]["mood_happy"], 4),
        "mood_party": _round(eff["scalars"]["mood_party"], 4),
        "mood_relaxed": _round(eff["scalars"]["mood_relaxed"], 4),
        "mood_sad": _round(eff["scalars"]["mood_sad"], 4),
    })
    blobs = {
        "effnet_mean_f16": _f16(mean_embed),
        "effnet_windows_f16": _f16(windows),
        "dclap_mean_f16": _f16(clap["mean"]) if clap else "",
        "dclap_windows_f16": _f16(clap["windows"]) if clap else "",
        "beats_f32": _f32(beat_s.astype(np.float32)),
        "downbeats_f32": _f32(down_s.astype(np.float32)),
        "cens_fingerprint": base64.b64encode(cens).decode("ascii"),
        "vocal_curve_f16": _f16(eff["voice_curve"]),
        "energy_curve_f16": _f16(np.asarray(series["energy"], dtype=np.float32)),
        "subbass_curve_f16": _f16(prepared["subbass"]),
    }
    shapes = {
        "effnet_mean_f16": [1280], "effnet_windows_f16": [int(len(windows)), 1280],
        "dclap_mean_f16": [512] if clap else None,
        "dclap_windows_f16": [int(len(clap["windows"])), 512] if clap else None,
        "beats_f32": [int(len(beat_s))], "downbeats_f32": [int(len(down_s))],
        "cens_fingerprint": [len(cens)],
        "vocal_curve_f16": [int(len(eff["voice_curve"]))],
        "energy_curve_f16": [prepared["seconds"]],
        "subbass_curve_f16": [prepared["seconds"]],
    }
    elapsed = time.perf_counter() - started
    full = {
        "styles": eff["full_styles"], "genres": eff.get("full_genres", {}),
        "moods": eff["full_moods"], "mtt": eff.get("full_mtt", {}),
        "instruments": eff["full_instruments"],
        "heads": {k: _round(v, 4) for k, v in eff["heads"].items()},
        "dclap": None if clap is None else {
            "model": clap["model"], "preprocessing": clap["preprocessing"],
            "starts": clap["starts"], "ends": clap["ends"]},
        "versions": versions,
        "timings": {"cpu_seconds": round(elapsed, 3)},
        "tuning_cents": _round(tonal["tuning_cents"], 2),
        "beat_model": {"name": "beat_this-final0", "device": beat_device} if beat_device else None,
        "shapes": shapes,
        "backbone_runs": eff["backbone_runs"], "patches": eff["patches"],
        "sessions_loaded": None,
    }
    return {
        "analysis_version": ANALYSIS_VERSION,
        "scalars": scalars,
        "tags": eff["tags"],
        "series": {"hop_seconds": 1.0, "energy": series["energy"], "rms_db": series["rms_db"],
                   "onset_rate_hz": series["onset_rate_hz"], "centroid_hz": series["centroid_hz"]},
        "blobs": blobs,
        "cues": {"sections": sections, "entryCues": entries, "exitCues": exits},
        "full_scores": full,
        "beat_frames_source": [int(round(t * source_sr)) for t in beat_s],
        "_stats": {"decode": prepared["decode_count"], "backbone": eff["backbone_runs"],
                   "cpu_seconds": elapsed},
    }
