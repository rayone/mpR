"""Discogs-EffNet backbone, the 16 heads, and the scalars and tags derived from them.

The backbone runs once per track, fetching both 400 style activations and 1280-d
embeddings in a single ONNX Runtime call. On Apple Silicon it compiles as a static
batch=16 CoreML NeuralNetwork graph (CPUAndNeuralEngine, ~12.6x faster than CPU with
>=0.9997 cosine parity); on CPU fallback it chunks at 64 patches to bound arena RAM.
The 16 tiny MLP heads always stay on CPUExecutionProvider in chunks of 256.
"""
from __future__ import annotations

from pathlib import Path
from typing import Any

import numpy as np

from artifact import BACKBONE
import sessions

# Per-label minimum for an auto tag. Guessed from the published base rates, not fit on
# this library: common Jamendo moods sit higher, rare ones lower. Documented in the README.
MOOD_THRESHOLDS = {
    "action": 0.35, "adventure": 0.30, "advertising": 0.40, "background": 0.45,
    "ballad": 0.25, "calm": 0.40, "children": 0.30, "christmas": 0.25,
    "commercial": 0.40, "cool": 0.35, "corporate": 0.40, "dark": 0.30,
    "deep": 0.35, "documentary": 0.35, "drama": 0.35, "dramatic": 0.35,
    "dream": 0.28, "emotional": 0.40, "energetic": 0.55, "epic": 0.35,
    "fast": 0.45, "film": 0.40, "fun": 0.40, "funny": 0.25,
    "game": 0.35, "groovy": 0.40, "happy": 0.40, "heavy": 0.35,
    "holiday": 0.25, "hopeful": 0.40, "inspiring": 0.40, "love": 0.30,
    "meditative": 0.30, "melancholic": 0.25, "melodic": 0.50, "motivational": 0.40,
    "movie": 0.40, "nature": 0.30, "party": 0.35, "positive": 0.45,
    "powerful": 0.40, "relaxing": 0.40, "retro": 0.30, "romantic": 0.30,
    "sad": 0.25, "sexy": 0.25, "slow": 0.40, "soft": 0.40,
    "soundscape": 0.30, "space": 0.28, "sport": 0.35, "summer": 0.35,
    "trailer": 0.35, "travel": 0.35, "upbeat": 0.45, "uplifting": 0.40,
}
INSTRUMENT_THRESHOLD = 0.35
GENRE_THRESHOLD = 0.15
MTT_THRESHOLD = 0.20
STYLE_THRESHOLD = 0.15
TAG_CAP = 5
VOICE_GATE = 0.55
GENDER_GATE = 0.60
DUET_SHARE = 0.25
# Patch length at 16 kHz: 128 frames * 256 hop / 16000 = 2.048 s. Hop is half of that.
PATCH_SECONDS = 128 * 256 / 16000
PATCH_HOP_SECONDS = PATCH_SECONDS / 2

# Which column of a 2-class head is the positive class. Read from the model JSON and
# checked here so a swapped label order cannot silently invert a probability.
# Note: in Essentia's exported tonal_atonal-discogs-effnet-1.onnx weights, column 0
# (labelled "atonal" in the JSON metadata) is the tonal activation (~0.996 on a pure
# C-major triad vs ~0.004 in column 1).
POSITIVE = {
    "danceability-discogs-effnet-1": "danceable",
    "mood_aggressive-discogs-effnet-1": "aggressive",
    "mood_happy-discogs-effnet-1": "happy",
    "mood_party-discogs-effnet-1": "party",
    "mood_relaxed-discogs-effnet-1": "relaxed",
    "mood_sad-discogs-effnet-1": "sad",
    "voice_instrumental-discogs-effnet-1": "voice",
    "gender-discogs-effnet-1": "female",
    "mood_acoustic-discogs-effnet-1": "acoustic",
    "mood_electronic-discogs-effnet-1": "electronic",
    "timbre-discogs-effnet-1": "bright",
    "tonal_atonal-discogs-effnet-1": "atonal",
}

_ANE_BATCH = 16
_CPU_BACKBONE_CHUNK = 64
_HEAD_CHUNK = 256
_BACKBONE_COREML = sessions.CoreMLSpec(
    model_format="NeuralNetwork",
    cache_key="effnet-nn-b16",
    free_dims=(("batch_size", _ANE_BATCH),),
    warmup_shape=(_ANE_BATCH, 128, 96),
)


def _column(name: str, labels: list[str], wanted: str) -> int:
    if wanted not in labels:
        raise RuntimeError(f"{name} has no '{wanted}' class (got {labels})")
    return labels.index(wanted)


def _backbone_outputs(handle: sessions.SessionHandle) -> list[str]:
    """Resolve [style_400_out, embed_1280_out] dynamically from cached output metadata."""
    style_out, embed_out = None, None
    for name, shape in zip(handle.output_names, handle.output_shapes):
        last = shape[-1] if shape else None
        if last == 400:
            style_out = name
        elif last == 1280:
            embed_out = name
    if style_out and embed_out:
        return [style_out, embed_out]
    return list(handle.output_names[:2])


def _run_backbone(models: Path, batch: np.ndarray, threads: int) -> tuple[np.ndarray, np.ndarray]:
    """Run Discogs-EffNet once, padding to static batch=16 on CoreML ANE or chunking at 64 on CPU."""
    if len(batch) == 0:
        return np.zeros((0, 400), dtype=np.float32), np.zeros((0, 1280), dtype=np.float32)
    backbone = sessions.session(models, BACKBONE, threads, coreml=_BACKBONE_COREML)
    out_names = _backbone_outputs(backbone)
    use_static = backbone.provider == "CoreMLExecutionProvider"
    step = _ANE_BATCH if use_static else _CPU_BACKBONE_CHUNK
    styles_parts, embed_parts = [], []
    for start in range(0, len(batch), step):
        part = batch[start:start + step]
        count = len(part)
        if use_static and count < step:
            padded = np.zeros((step, batch.shape[1], batch.shape[2]), dtype=np.float32)
            padded[:count] = part
            chunk = padded
        else:
            chunk = np.ascontiguousarray(part, dtype=np.float32)
        activations, embeddings = sessions.run(backbone, chunk, output_names=out_names)
        styles_parts.append(np.asarray(activations[:count], dtype=np.float32))
        embed_parts.append(np.asarray(embeddings[:count], dtype=np.float32))
    return (
        np.ascontiguousarray(np.concatenate(styles_parts, axis=0), dtype=np.float32),
        np.ascontiguousarray(np.concatenate(embed_parts, axis=0), dtype=np.float32),
    )


def _head(models: Path, name: str, embeddings: np.ndarray, threads: int) -> np.ndarray:
    """Tiny MLP classification/regression head: strictly on CPUExecutionProvider."""
    handle = sessions.session(models, name, threads, coreml=None)
    pred_out = [handle.output_names[0]]
    outputs = []
    for start in range(0, len(embeddings), _HEAD_CHUNK):
        chunk = np.ascontiguousarray(embeddings[start:start + _HEAD_CHUNK], dtype=np.float32)
        result = sessions.run(handle, chunk, output_names=pred_out)
        outputs.append(np.asarray(result[0], dtype=np.float32))
    return np.concatenate(outputs, axis=0) if outputs else np.zeros((0, 1), dtype=np.float32)


def _mean_positive(models: Path, name: str, embeddings: np.ndarray, threads: int) -> tuple[float, np.ndarray]:
    """Mean probability of the positive class, and the per-patch vector of it."""
    probs = _head(models, name, embeddings, threads)
    if name in ("approachability_regression-discogs-effnet-1", "engagement_regression-discogs-effnet-1"):
        column = probs[:, 0]
        return float(np.mean(column)) if len(column) else 0.0, column
    labels = sessions.classes(name)
    index = _column(name, labels, POSITIVE[name])
    column = probs[:, index]
    return float(np.mean(column)) if len(column) else 0.0, column


def _rank(scores: dict[str, float], thresholds: dict[str, float], default: float) -> list[dict[str, Any]]:
    ranked = sorted(scores.items(), key=lambda item: item[1], reverse=True)
    kept = [(label, score) for label, score in ranked if score >= thresholds.get(label, default)]
    if not kept and ranked:
        kept = ranked[:1]
    return [
        {"facet": "", "tag": _slug(label), "score": round(float(score), 4), "rank": rank}
        for rank, (label, score) in enumerate(kept[:TAG_CAP], start=1)
    ]


def _slug(label: str) -> str:
    return label.strip().lower().replace("_", " ").replace("---", " ")


def _band(value: float, low: float, high: float) -> str:
    if value < low:
        return "low"
    if value < high:
        return "mid"
    return "high"


def _vocal_class(pct: float) -> str:
    if pct < 0.05:
        return "instrumental"
    if pct < 0.40:
        return "sparse"
    return "vocal"


def _gender(voice: np.ndarray, female: np.ndarray) -> str:
    """Gender only on patches where voice >= 0.55. Instrumental patches never vote."""
    vocal = voice >= VOICE_GATE
    if not len(voice) or vocal.mean() < 0.05 or not np.any(vocal):
        return "instrumental"
    f = female[vocal]
    female_share = float(np.mean(f >= GENDER_GATE))
    male_share = float(np.mean((1.0 - f) >= GENDER_GATE))
    if female_share >= DUET_SHARE and male_share >= DUET_SHARE:
        return "duet"
    return "female" if float(np.mean(f)) >= 0.5 else "male"


def _style_tags(labels: list[str], mean_scores: np.ndarray) -> tuple[list[dict[str, Any]], str, str]:
    order = np.argsort(mean_scores)[::-1]
    tags: list[dict[str, Any]] = []
    primary_genre, primary_style = "", ""
    for index in order:
        score = float(mean_scores[index])
        if score < STYLE_THRESHOLD and tags:
            break
        genre, _, style = labels[index].partition("---")
        slug = _slug(style or genre)
        if not primary_genre:
            primary_genre = genre.strip()
            primary_style = style.strip() or genre.strip()
        tags.append({"facet": "style", "tag": slug, "score": round(score, 4), "rank": len(tags) + 1})
        if len(tags) >= TAG_CAP:
            break
    return tags, primary_genre, primary_style


def _run_scalar_heads(models: Path, embeddings: np.ndarray, threads: int) -> tuple[dict[str, float], np.ndarray, np.ndarray]:
    """Run the 14 scalar/binary heads on cached embeddings."""
    head_specs = (
        ("approachability", "approachability_regression-discogs-effnet-1"),
        ("engagement", "engagement_regression-discogs-effnet-1"),
        ("danceable", "danceability-discogs-effnet-1"),
        ("aggressive", "mood_aggressive-discogs-effnet-1"),
        ("happy", "mood_happy-discogs-effnet-1"),
        ("party", "mood_party-discogs-effnet-1"),
        ("relaxed", "mood_relaxed-discogs-effnet-1"),
        ("sad", "mood_sad-discogs-effnet-1"),
        ("acoustic", "mood_acoustic-discogs-effnet-1"),
        ("electronic", "mood_electronic-discogs-effnet-1"),
        ("bright", "timbre-discogs-effnet-1"),
        ("tonal", "tonal_atonal-discogs-effnet-1"),
    )
    vals = {key: _mean_positive(models, name, embeddings, threads)[0] for key, name in head_specs}
    _, voice = _mean_positive(models, "voice_instrumental-discogs-effnet-1", embeddings, threads)
    _, female = _mean_positive(models, "gender-discogs-effnet-1", embeddings, threads)
    vals["voice_mean"] = float(np.mean(voice)) if len(voice) else 0.0
    return vals, voice, female


def _facet_tags(
    models: Path,
    head_name: str,
    facet: str,
    embeddings: np.ndarray,
    threads: int,
    thresholds: dict[str, float],
    default: float,
) -> tuple[dict[str, float], list[dict[str, Any]]]:
    probs = _head(models, head_name, embeddings, threads)
    labels = sessions.classes(head_name)
    mean_vec = probs.mean(axis=0) if len(probs) else np.zeros(len(labels))
    scores = {label: float(mean_vec[i]) for i, label in enumerate(labels)}
    tags = _rank(scores, thresholds, default)
    for tag in tags:
        tag["facet"] = facet
    return scores, tags


def _vocal_summary(voice: np.ndarray, female: np.ndarray) -> dict[str, Any]:
    vocal_pct = float(np.mean(voice >= VOICE_GATE)) if len(voice) else 0.0
    vocal_idx = np.flatnonzero(voice >= VOICE_GATE)
    first_vocal = float(vocal_idx[0] * PATCH_HOP_SECONDS) if vocal_idx.size else None
    last_vocal = float(vocal_idx[-1] * PATCH_HOP_SECONDS + PATCH_SECONDS) if vocal_idx.size else None
    return {
        "vocal_class": _vocal_class(vocal_pct),
        "vocal_gender": _gender(voice, female),
        "vocal_pct": vocal_pct,
        "first_vocal_sec": first_vocal,
        "last_vocal_sec": last_vocal,
    }


def _texture_and_timbre(electronic: float, acoustic: float, bright: float) -> tuple[str, str]:
    if electronic >= 0.6 and acoustic < 0.4:
        texture = "electronic"
    elif acoustic >= 0.6 and electronic < 0.4:
        texture = "acoustic"
    else:
        texture = "hybrid"
    timbre = "bright" if bright >= 0.6 else ("dark" if bright <= 0.4 else "neutral")
    return texture, timbre


def analyse(models: Path, y_16: np.ndarray, threads: int) -> dict[str, Any]:
    """One backbone pass and every head. Returns scalars, tags, curves and the embedding."""
    import mel

    batch = np.ascontiguousarray(mel.patches(mel.mel_frames(y_16)), dtype=np.float32)
    styles, embeddings = _run_backbone(models, batch, threads)
    mean_styles = styles.mean(axis=0) if len(styles) else np.zeros(400, dtype=np.float32)
    style_labels = sessions.classes(BACKBONE)
    style_tags, primary_genre, primary_style = _style_tags(style_labels, mean_styles)
    order = np.argsort(mean_styles)[::-1][:50]
    styles_full = {style_labels[i]: round(float(mean_styles[i]), 4) for i in order if style_labels}

    heads, voice, female = _run_scalar_heads(models, embeddings, threads)
    genres, genre_tags = _facet_tags(
        models, "mtg_jamendo_genre-discogs-effnet-1", "genre", embeddings, threads, {}, GENRE_THRESHOLD
    )
    moods, mood_tags = _facet_tags(
        models, "mtg_jamendo_moodtheme-discogs-effnet-1", "mood", embeddings, threads, MOOD_THRESHOLDS, 0.35
    )
    mtts, mtt_tags = _facet_tags(
        models, "mtt-discogs-effnet-1", "mtt", embeddings, threads, {}, MTT_THRESHOLD
    )
    instruments, instrument_tags = _facet_tags(
        models, "mtg_jamendo_instrument-discogs-effnet-1", "instrument", embeddings, threads, {}, INSTRUMENT_THRESHOLD
    )
    texture, timbre_bucket = _texture_and_timbre(heads["electronic"], heads["acoustic"], heads["bright"])
    early = voice[:6]

    scalars = {
        "approachability": heads["approachability"], "engagement": heads["engagement"],
        "danceability_ml": heads["danceable"], "mood_aggressive": heads["aggressive"],
        "mood_happy": heads["happy"], "mood_party": heads["party"],
        "mood_relaxed": heads["relaxed"], "mood_sad": heads["sad"],
        "acoustic_prob": heads["acoustic"], "electronic_prob": heads["electronic"],
        "timbre_bright_prob": heads["bright"], "tonal_prob": heads["tonal"],
        **_vocal_summary(voice, female),
        "primary_genre": primary_genre, "primary_style": primary_style,
        "primary_mood": mood_tags[0]["tag"] if mood_tags else "",
        "timbre_bucket": timbre_bucket, "texture_bucket": texture,
    }
    return {
        "embeddings": embeddings, "styles_mean": mean_styles,
        "backbone_runs": 1, "patches": int(len(batch)),
        "tags": style_tags + genre_tags + mood_tags + mtt_tags + instrument_tags,
        "full_styles": styles_full,
        "full_genres": {label: round(float(score), 4) for label, score in genres.items()},
        "full_moods": {label: round(float(score), 4) for label, score in moods.items()},
        "full_mtt": {label: round(float(score), 4) for label, score in mtts.items()},
        "full_instruments": {label: round(float(score), 4) for label, score in instruments.items()},
        "heads": heads, "scalars": scalars,
        "voice_curve": voice.astype(np.float32, copy=False),
        "vocal_early": float(np.mean(early)) if len(early) else 0.0,
        "top_styles_note": {t["tag"]: t["score"] for t in style_tags[:50]},
    }


def energy_band(energy_mean: float) -> str:
    return _band(energy_mean, 0.35, 0.6)


def dance_band(dfa: float, ml: float) -> str:
    return _band(0.5 * dfa + 0.5 * ml, 0.35, 0.6)
