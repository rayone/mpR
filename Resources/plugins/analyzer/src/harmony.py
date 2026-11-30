"""Key, Camelot, energy, cues and the chroma fingerprint, all from the 22.05 kHz copy.

Key uses Deezer's S-KEY ONNX graph (`skey.onnx`: harmonic VQT + ChromaNet ConvNeXt over
24 major/minor classes, MIT) when present in `models_dir`, falling back to HPSS +
`chroma_cqt` Krumhansl correlation only when `skey.onnx` is absent. `tonal_prob` below
0.5 forces `key_confident` false: an atonal track keeps its best key for the inspector
but must not be written as TKEY. Cues are the novelty boundaries the previous worker
produced; frame numbers are source frames at the file's own rate.
"""
from __future__ import annotations

from pathlib import Path
import numpy as np

SR = 22050
FEATURE_HOP = 8192

_PITCH = ["C", "C#", "D", "D#", "E", "F", "F#", "G", "G#", "A", "A#", "B"]
_ENHARMONIC = {"Db": "C#", "Eb": "D#", "Gb": "F#", "Ab": "G#", "Bb": "A#"}
_SKEY_KEY_MAP = (
    "A Major", "Bb Major", "B Major", "C Major", "C# Major", "D Major",
    "D# Major", "E Major", "F Major", "F# Major", "G Major", "G# Major",
    "B minor", "C minor", "C# minor", "D minor", "D# minor", "E minor",
    "F minor", "F# minor", "G minor", "G# minor", "A minor", "Bb minor",
)
_MAJOR = np.array([6.35, 2.23, 3.48, 2.33, 4.38, 4.09, 2.52, 5.19, 2.39, 3.66, 2.29, 2.88])
_MINOR = np.array([6.33, 2.68, 3.52, 5.38, 2.60, 3.53, 2.54, 4.75, 3.98, 2.69, 3.34, 3.17])
_CAMELOT_MAJOR = {"B": "1B", "F#": "2B", "C#": "3B", "G#": "4B", "D#": "5B", "A#": "6B",
                  "F": "7B", "C": "8B", "G": "9B", "D": "10B", "A": "11B", "E": "12B"}
_CAMELOT_MINOR = {"G#": "1A", "D#": "2A", "A#": "3A", "F": "4A", "C": "5A", "G": "6A",
                  "D": "7A", "A": "8A", "E": "9A", "B": "10A", "F#": "11A", "C#": "12A"}


def _camelot_distance(a: str, b: str) -> int:
    n1, n2 = int(a[:-1]), int(b[:-1])
    d = min(abs(n1 - n2), 12 - abs(n1 - n2))
    return d + (0 if a[-1] == b[-1] else 1)


def _skey_entry(label: str) -> tuple[str, str, str]:
    raw_tonic, raw_mode = label.split()
    tonic = _ENHARMONIC.get(raw_tonic, raw_tonic)
    mode = "minor" if raw_mode.lower().startswith("m") and raw_mode.lower() != "major" else "major"
    camelot = (_CAMELOT_MINOR if mode == "minor" else _CAMELOT_MAJOR)[tonic]
    return tonic, mode, camelot


def detect_key_skey(y: np.ndarray, models_dir: Path, threads: int = 1) -> tuple[str, str, str, float, float, float]:
    """Run S-KEY (`skey.onnx`) on 22.05 kHz mono and recover calibrated probabilities.

    The exported S-KEY graph applies a final `Softmax` to an already-softmaxed 24-class
    probability vector (`q_i = exp(p_i) / sum_j exp(p_j)`), which compresses raw outputs
    into `[1/e, e] / Z` (~0.038..0.105). Taking `log(q_i) - min_j log(q_j)` exactly
    recovers the pre-double-softmax probability distribution `p_i` (`sum_i p_i = 1`),
    so `correlation` (winning key probability) and `margin_far` (lead over the best key
    >1 Camelot step away) sit on their natural `0..1` scale.
    """
    import sessions

    if y.size == 0:
        return "C", "major", "8B", 0.0, 0.0, 0.0
    peak = float(np.max(np.abs(y)))
    normed = (y / peak if peak > 1e-9 else y).astype(np.float32, copy=False)[None, :]
    handle = sessions.session(Path(models_dir), "skey", intra_threads=threads, coreml=None)
    raw = sessions.run(handle, normed)[0].reshape(-1).astype(np.float64)
    labels = sessions.classes("skey") or list(_SKEY_KEY_MAP)
    if len(labels) != 24:
        labels = list(_SKEY_KEY_MAP)

    # Invert the redundant outer softmax: log(q_i) = p_i - log(Z). Since min(p) >= 0 and sum(p) = 1:
    log_q = np.log(np.maximum(raw, 1e-12))
    p = log_q - float(np.min(log_q))
    total = float(np.sum(p))
    if total > 1e-9:
        p = p / total
    else:
        p = raw

    order = np.argsort(p)[::-1]
    top_idx = int(order[0])
    tonic, mode, camelot = _skey_entry(labels[top_idx])
    top1 = float(p[top_idx])
    top2 = float(p[int(order[1])])
    far = next(
        (float(p[int(idx)]) for idx in order[1:] if _camelot_distance(camelot, _skey_entry(labels[int(idx)])[2]) > 1),
        float(p[int(order[-1])]),
    )
    return tonic, mode, camelot, top1, top1 - top2, top1 - far


def detect_key(chroma_mean: np.ndarray):
    """Tonic, mode, camelot, correlation, margin, margin_far. Krumhansl-Schmuckler fallback."""
    scores = []
    for i in range(12):
        for profile, mode in ((_MAJOR, "major"), (_MINOR, "minor")):
            rolled = np.roll(profile, i)
            if chroma_mean.std() < 1e-9 or rolled.std() < 1e-9:
                corr = 0.0
            else:
                corr = float(np.corrcoef(chroma_mean, rolled)[0, 1])
            scores.append((corr, i, mode))
    scores.sort(reverse=True)
    corr, index, mode = scores[0]
    tonic = _PITCH[index]
    camelot = (_CAMELOT_MAJOR if mode == "major" else _CAMELOT_MINOR).get(tonic, "")

    def code(item):
        return (_CAMELOT_MAJOR if item[2] == "major" else _CAMELOT_MINOR)[_PITCH[item[1]]]

    far = next((item[0] for item in scores[1:] if _camelot_distance(camelot, code(item)) > 1), scores[-1][0])
    return tonic, mode, camelot, corr, corr - scores[1][0], corr - far


def harmony(y: np.ndarray, models_dir: Path | None = None, threads: int = 1,
            first_audible: float = 0.0) -> dict:
    """S-KEY key estimate (with Krumhansl fallback), fast STFT tuning, and intro HPSS."""
    import librosa

    hop = 512
    skey_path = Path(models_dir) / "skey.onnx" if models_dir is not None else None
    if skey_path is not None and skey_path.is_file() and y.size >= SR:
        tonic, mode, camelot, corr, margin, margin_far = detect_key_skey(y, Path(models_dir), threads=threads)
        # Only intro_kind inspects `percussive` on the first 12 audible seconds; avoid full-track HPSS (~9 s saved).
        start = int(max(first_audible, 0.0) * SR)
        end = min(len(y), start + 12 * SR)
        if end > start:
            _, perc_slice = librosa.effects.hpss(y[start:end])
        else:
            perc_slice = np.zeros(0, dtype=np.float32)
        harmonic = y[:0]
        percussive = perc_slice
        perc_offset = start
    else:
        harmonic, percussive = librosa.effects.hpss(y)
        chroma_h = librosa.feature.chroma_cqt(y=harmonic, sr=SR, hop_length=hop)
        tonic, mode, camelot, corr, margin, margin_far = detect_key(chroma_h.mean(axis=1))
        perc_offset = 0

    stft_mag = np.abs(librosa.stft(y, n_fft=2048, hop_length=FEATURE_HOP)) if y.size >= 2048 else None
    tuning = 100.0 * float(librosa.estimate_tuning(S=stft_mag, sr=SR, resolution=0.01)) if stft_mag is not None else 0.0
    return {"tonic": tonic, "mode": mode, "camelot": camelot, "correlation": corr,
            "margin": margin, "margin_far": margin_far, "tuning_cents": tuning,
            "harmonic": harmonic, "percussive": percussive, "perc_offset": perc_offset, "hop": hop / SR}


def per_second(y: np.ndarray, sr: int, seconds: int, duration: float) -> dict:
    """Planner series at 1 Hz: rms dB, onset rate, spectral centroid, and the energy blend."""
    import librosa
    hop = 512
    rms = librosa.feature.rms(y=y, hop_length=hop)[0]
    cent = librosa.feature.spectral_centroid(y=y, sr=sr, hop_length=hop)[0]
    onset_env = librosa.onset.onset_strength(y=y, sr=sr, hop_length=hop)
    onsets = librosa.onset.onset_detect(onset_envelope=onset_env, sr=sr, hop_length=hop, units="time")
    fps = sr / hop
    rms_db, onset_rate, centroid, energy = [], [], [], []
    for k in range(seconds):
        a = int(k * fps)
        b = max(int((k + 1) * fps), a + 1)
        level = float(np.mean(rms[a:b])) if a < len(rms) else 0.0
        db = 20.0 * np.log10(level) if level > 1e-6 else -100.0
        rate = float(np.sum((onsets >= k) & (onsets < k + 1)))
        drive = float(np.mean(onset_env[a:b])) if a < len(onset_env) else 0.0
        c = float(np.mean(cent[a:b])) if a < len(cent) else 0.0
        e = (0.35 * min(max((db + 34.0) / 26.0, 0.0), 1.0)
             + 0.25 * min(max(drive / 8.0, 0.0), 1.0)
             + 0.25 * min(rate / 6.0, 1.0)
             + 0.15 * min(c / 4500.0, 1.0))
        rms_db.append(round(float(db), 2))
        onset_rate.append(round(rate, 2))
        centroid.append(round(c, 1))
        energy.append(round(float(e), 4))
    return {"rms_db": rms_db, "onset_rate_hz": onset_rate, "centroid_hz": centroid,
            "energy": energy, "energy_mean": float(np.mean(energy)) if energy else 0.0,
            "onset_env": onset_env}


def features(y: np.ndarray):
    """MFCC and chroma at the cue hop (8192 samples, 0.371 s at 22.05 kHz)."""
    import librosa
    mfcc = librosa.feature.mfcc(y=y, sr=SR, n_mfcc=13, hop_length=FEATURE_HOP)
    chroma = librosa.feature.chroma_stft(y=y, sr=SR, hop_length=FEATURE_HOP)
    n = min(mfcc.shape[1], chroma.shape[1])
    return mfcc[:, :n], chroma[:, :n]


def novelty_curve(mfcc: np.ndarray, chroma: np.ndarray, kernel_s: float, hop_s: float) -> np.ndarray:
    """Checkerboard novelty on a banded diagonal (O(L^2) per step instead of O(N^2) matrix)."""
    stacked = np.vstack([mfcc[1:], chroma * 2.0])
    stacked = (stacked - stacked.mean(axis=1, keepdims=True)) / (stacked.std(axis=1, keepdims=True) + 1e-6)
    n = stacked.shape[1]
    if n < 16:
        return np.zeros(n)
    normed = stacked / (np.linalg.norm(stacked, axis=0, keepdims=True) + 1e-9)
    length = max(int(kernel_s / hop_s) // 2 * 2, 8)
    window = np.hanning(2 * length)
    kernel = np.outer(window, window) * np.sign(
        np.outer(np.arange(2 * length) - length + 0.5, np.arange(2 * length) - length + 0.5))
    offsets = np.arange(-length, length)
    novelty = np.zeros(n)
    for i in range(n):
        idx = np.clip(i + offsets, 0, n - 1)
        patch = normed[:, idx]
        local_sim = patch.T @ patch
        novelty[i] = np.sum(local_sim * kernel)
    novelty = np.maximum(novelty, 0)
    return novelty / (novelty.max() + 1e-9)


def _clip(x: float) -> float:
    return float(min(max(x, 0.0), 1.0))


def sections_and_cues(mfcc, chroma, hop_s, source_sr, duration, downbeats,
                      first_audible, last_audible, energy):
    """Section bounds plus up to 12 entry and 12 exit cues, in source frames."""
    from scipy.signal import find_peaks
    novelty = novelty_curve(mfcc, chroma, 6.0, hop_s)
    min_gap = max(int(8.0 / hop_s), 1)
    peaks, props = find_peaks(novelty, distance=min_gap, prominence=0.08)
    prominences = props.get("prominences", np.array([]))
    peak_max = float(prominences.max()) if len(prominences) else 1.0
    bounds = []
    for peak, prominence in zip(peaks, prominences):
        t = float(peak * hop_s)
        on_down = False
        if len(downbeats):
            nearest = int(np.argmin(np.abs(downbeats - t)))
            if abs(downbeats[nearest] - t) <= 2.0:
                t, on_down = float(downbeats[nearest]), True
        if 4.0 < t < duration - 4.0:
            bounds.append((t, float(prominence / peak_max), on_down))
    bounds.sort()
    kept = []
    for bound in bounds:
        if kept and bound[0] - kept[-1][0] < 6.0:
            if bound[1] > kept[-1][1]:
                kept[-1] = bound
        else:
            kept.append(bound)
    edges = [0.0] + [b[0] for b in kept] + [duration]
    confidences = [1.0] + [b[1] for b in kept]
    sections = []
    for i in range(len(edges) - 1):
        label = None
        if len(edges) > 2 and i == 0:
            label = "intro"
        elif len(edges) > 2 and i == len(edges) - 2:
            label = "outro"
        sections.append({"startFrame": int(edges[i] * source_sr), "endFrame": int(edges[i + 1] * source_sr),
                         "label": label, "confidence": round(confidences[i], 3)})

    def energy_at(t):
        index = int(min(max(t, 0), max(len(energy) - 1, 0)))
        return float(energy[index]) if len(energy) else 0.5

    entries, exits = [], []
    entries.append({"frame": int(first_audible * source_sr), "score": 0.9,
                    "onDownbeat": bool(len(downbeats) and np.min(np.abs(downbeats - first_audible)) < 0.25),
                    "sectionBoundary": False})
    exits.append({"frame": int(last_audible * source_sr), "score": 0.8,
                  "onDownbeat": False, "sectionBoundary": False})
    for t, confidence, on_down in kept:
        before = float(np.mean([energy_at(t - k) for k in (2, 4, 6)]))
        after = float(np.mean([energy_at(t + k) for k in (2, 4, 6)]))
        score_in = 0.35 * confidence + 0.25 * (1.0 if on_down else 0.0) + 0.4 * _clip(0.5 + (after - before))
        score_out = 0.35 * confidence + 0.25 * (1.0 if on_down else 0.0) + 0.4 * _clip(0.5 + (before - after))
        entries.append({"frame": int(t * source_sr), "score": round(_clip(score_in), 3),
                        "onDownbeat": on_down, "sectionBoundary": True})
        exits.append({"frame": int(t * source_sr), "score": round(_clip(score_out), 3),
                      "onDownbeat": on_down, "sectionBoundary": True})
    entries = sorted(entries, key=lambda item: -item["score"])[:12]
    exits = sorted(exits, key=lambda item: -item["score"])[:12]
    return sections, sorted(entries, key=lambda item: item["frame"]), sorted(exits, key=lambda item: item["frame"])


def fingerprint(y: np.ndarray, max_seconds: float = 180.0) -> bytes:
    """Chroma-delta bits, 12 per 0.5 s frame, packed little-endian by np.packbits.

    Replaces the hex fingerprint: the host stores the bytes. The bit rule is unchanged
    (a bit is set when smoothed chroma class i rises), so two takes of one song still match.
    """
    import librosa
    seg = y[:int(max_seconds * SR)]
    hop = int(SR * 0.5) // 64 * 64
    cens = librosa.feature.chroma_cens(y=seg, sr=SR, hop_length=hop, n_chroma=12)
    delta = (cens[:, 1:] > cens[:, :-1]).astype(np.uint8)
    bits = delta.T.reshape(-1)
    pad = (-len(bits)) % 8
    if pad:
        bits = np.concatenate([bits, np.zeros(pad, dtype=np.uint8)])
    return np.packbits(bits).tobytes()


def ending_kind(y: np.ndarray, last_audible_s: float) -> str:
    """resolved | fade | abrupt | unknown, from the last audible 12 seconds."""
    sr = SR
    hop = int(sr * 0.25)
    end = int(min(last_audible_s, len(y) / sr) * sr)
    seg = y[max(0, end - 12 * sr):end]
    if len(seg) < sr * 3 or hop < 1:
        return "unknown"
    n = len(seg) // hop
    rms = np.sqrt(np.mean(seg[:n * hop].reshape(n, hop) ** 2, axis=1))
    db = 20 * np.log10(np.maximum(rms, 1e-6))
    body_region = y[:max(end - 12 * sr, hop)]
    body_rms = float(np.sqrt(np.mean(body_region ** 2))) if end > 12 * sr else float(np.sqrt(np.mean(seg ** 2)))
    body = 20 * np.log10(max(body_rms, 1e-6))
    final = float(np.mean(db[-2:]))
    if final > body - 10:
        return "abrupt"
    start = float(np.mean(db[:4]))
    if start - final > 14 and final < body - 24:
        return "fade" if np.all(np.diff(db[::4]) < 3) else "resolved"
    if final < body - 24:
        return "resolved"
    return "unknown"


def intro_kind(y: np.ndarray, percussive: np.ndarray, first_audible: float, vocal_early: float,
               perc_offset: int = 0) -> str:
    """One of hard_beat, percussive_build, melodic_pad, beatless_ambient, vocal_pickup.

    Looks at the first 12 audible seconds. A vocal probability already high in that window
    is a vocal pickup. Otherwise the percussive share of HPSS and whether the level climbs
    decide between a beat that is already there, a build, a pad and near-silence.
    """
    sr = SR
    start = int(max(first_audible, 0.0) * sr)
    seg = y[start:start + 12 * sr]
    p_start = max(0, start - perc_offset)
    perc = percussive[p_start:p_start + 12 * sr] if len(percussive) > p_start else percussive[:0]
    if len(seg) < sr:
        return "beatless_ambient"
    if vocal_early >= 0.55:
        return "vocal_pickup"
    hop = int(sr * 0.25)
    n = len(seg) // hop
    rms = np.sqrt(np.mean(seg[:n * hop].reshape(n, hop) ** 2, axis=1))
    db = 20.0 * np.log10(np.maximum(rms, 1e-6))
    perc_energy = float(np.mean(perc ** 2)) if perc.size else 0.0
    total_energy = float(np.mean(seg ** 2)) + 1e-12
    ratio = perc_energy / total_energy
    climb = float(np.mean(db[-4:]) - np.mean(db[:4])) if n >= 8 else 0.0
    level = float(np.mean(db))
    if level < -45.0:
        return "beatless_ambient"
    if ratio >= 0.55 and climb < 4.0:
        return "hard_beat"
    if ratio >= 0.35 and climb >= 4.0:
        return "percussive_build"
    if ratio < 0.25 and level < -28.0:
        return "beatless_ambient"
    return "melodic_pad"
