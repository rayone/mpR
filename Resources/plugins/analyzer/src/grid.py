"""Beat grid from Beat This! times: BPM, confidence, and the cues that depend on it.

BPM is the energy-weighted median inter-beat interval, folded into 75..150. Intervals
outside 0.25..1.5 s are dropped so a breakdown does not drag the median. Confidence is
the share of kept intervals within 2% of that median. This replaces the least-squares
slope, which a single dropped beat in a breakdown used to bias.
"""
from __future__ import annotations

import numpy as np

import harmony


def grid_stability(beats: np.ndarray):
    ibi = np.diff(np.asarray(beats, dtype=np.float64))
    if len(ibi) < 8 or float(np.mean(ibi)) <= 0:
        return None
    return float(max(0.0, 1.0 - np.std(ibi) / np.mean(ibi)))


def reconcile(beats: np.ndarray, downbeats: np.ndarray, energy: np.ndarray):
    """(bpm, beats_seconds, downbeats, meter, confidence, stability)."""
    beats = np.asarray(beats, dtype=np.float64)
    downbeats = np.asarray(downbeats, dtype=np.float64)
    if len(beats) < 8:
        return None, beats, downbeats, None, 0.0, None
    ibi = np.diff(beats)
    keep = (ibi >= 0.25) & (ibi <= 1.5)
    if int(keep.sum()) < 4:
        keep = np.ones(len(ibi), dtype=bool)
    kept = ibi[keep]
    if len(energy):
        mids = (beats[:-1] + beats[1:]) / 2.0
        idx = np.clip(mids.astype(int), 0, len(energy) - 1)
        weights = np.maximum(np.asarray(energy, dtype=np.float64)[idx][keep], 1e-3)
    else:
        weights = np.ones(len(kept), dtype=np.float64)
    order = np.argsort(kept)
    cumulative = np.cumsum(weights[order])
    median = float(kept[order][min(np.searchsorted(cumulative, cumulative[-1] / 2.0), len(kept) - 1)])
    if median <= 0:
        return None, beats, downbeats, None, 0.0, None
    bpm = 60.0 / median
    octave = 1.0
    while bpm < 75.0:
        bpm *= 2.0
        octave *= 2.0
    while bpm > 150.0:
        bpm /= 2.0
        octave /= 2.0
    out = beats
    if octave >= 2.0:
        pieces = [beats]
        current = beats
        steps = int(round(np.log2(octave)))
        for _ in range(max(steps, 1)):
            mids = (current[:-1] + current[1:]) / 2.0
            pieces.append(mids)
            current = np.sort(np.concatenate([current, mids]))
        out = np.sort(np.concatenate(pieces))
    elif octave <= 0.5:
        out = beats[::int(round(1.0 / octave))]
        # The dropped beats are no longer in the reported grid, so a downbeat that sat on one of them would
        # describe a position the planner cannot seek to.
        if len(downbeats):
            downbeats = np.asarray([d for d in downbeats if np.min(np.abs(out - d)) <= 0.05], dtype=np.float64)
    within = np.abs(kept / median - 1.0) <= 0.02
    confidence = float(np.average(within, weights=weights))
    # Spans are counted on the reported grid, not the raw detector output: folding the tempo octave changes how
    # many reported beats sit between two downbeats, and the meter is a property of the reported grid.
    meter = None
    if len(downbeats) >= 3 and len(out):
        spans = [int(((out >= a - 1e-3) & (out < b - 1e-3)).sum())
                 for a, b in zip(downbeats[:-1], downbeats[1:])]
        modal = int(np.median(spans)) if spans else 0
        agreed = sum(1 for span in spans if span == modal) / len(spans) if spans else 0.0
        # A bar of 1 beat is not a meter: with post-processing off, Beat This! sometimes marks half-bar
        # positions, and a wrong meter changes the planner's bar length. Only a plausible, consistent bar is
        # reported; otherwise the field stays empty and the planner uses its own default.
        meter = modal if modal in (2, 3, 4, 6, 8, 12) and agreed >= 0.5 else None
    return float(bpm), out, downbeats, meter, confidence, grid_stability(out)


def apply_grid(track: dict, beat_times, source_sr: int, y22: np.ndarray, duration: float,
               first_audible: float, last_audible: float, energy: list) -> dict:
    """Fill bpm, the beat blobs and the cues from a finished CPU result and beat times."""
    import base64
    if beat_times is None:
        bpm = beat_s = down_s = meter = stability = None
        confidence, device = 0.0, None
        beat_s = np.zeros(0)
        down_s = np.zeros(0)
    else:
        raw_beats, raw_downs, device = beat_times
        bpm, beat_s, down_s, meter, confidence, stability = reconcile(
            raw_beats, raw_downs, np.asarray(energy, dtype=np.float64))
    mfcc, chroma = harmony.features(y22)
    sections, entries, exits = harmony.sections_and_cues(
        mfcc, chroma, harmony.FEATURE_HOP / harmony.SR, source_sr, duration,
        down_s, first_audible, last_audible, energy)
    scalars = track["scalars"]
    scalars["bpm"] = None if bpm is None else round(float(bpm), 2)
    scalars["bpm_confidence"] = round(float(confidence), 4)
    scalars["grid_stability"] = None if stability is None else round(float(stability), 4)
    scalars["meter"] = meter
    scalars["beat_count"] = int(len(beat_s))
    blobs = track["blobs"]
    blobs["beats_f32"] = base64.b64encode(np.ascontiguousarray(beat_s, dtype="<f4").tobytes()).decode("ascii")
    blobs["downbeats_f32"] = base64.b64encode(np.ascontiguousarray(down_s, dtype="<f4").tobytes()).decode("ascii")
    track["cues"] = {"sections": sections, "entryCues": entries, "exitCues": exits}
    track["beat_frames_source"] = [int(round(float(t) * source_sr)) for t in beat_s]
    track["full_scores"]["shapes"]["beats_f32"] = [int(len(beat_s))]
    track["full_scores"]["shapes"]["downbeats_f32"] = [int(len(down_s))]
    track["full_scores"]["beat_model"] = ({"name": "beat_this-final0", "device": device} if device else None)
    return track
