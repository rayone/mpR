"""Atomic portable analysis-tag write-back for analyzeR.

Writes measured BPM, Key, Mood, and `TXXX:MPR_*` frames into MP3 files via a sibling
temp file + atomic `os.replace`, verifying that the audio payload SHA-256 revision is
unchanged and preserving unrelated frames (`APIC`, `COMM`, `POPM`, `TXXX:GEN_STYLE`,
`TXXX:SB_*`). Non-MP3 files are left untouched so their audio revision cannot shift.
"""
from __future__ import annotations

import os
from pathlib import Path
import shutil
import tempfile
from typing import Any

import track as track_mod

APP_PREFIX = "mpR."
TXXX_FIELDS = {
    "approachability": "MPR_APPROACHABILITY",
    "engagement": "MPR_ENGAGEMENT",
    "danceability": "MPR_DANCEABILITY",
    "danceabilityML": "MPR_DANCEABILITY_ML",
    "moodThemes": "MPR_MOOD_THEMES",
    "discogsStyles": "MPR_DISCOGS_STYLES",
    "jamendoGenres": "MPR_JAMENDO_GENRES",
    "mttTags": "MPR_MTT_TAGS",
    "instruments": "MPR_INSTRUMENTS",
    "moodAggressive": "MPR_MOOD_AGGRESSIVE",
    "moodHappy": "MPR_MOOD_HAPPY",
    "moodParty": "MPR_MOOD_PARTY",
    "moodRelaxed": "MPR_MOOD_RELAXED",
    "moodSad": "MPR_MOOD_SAD",
    "vocalPresence": "MPR_VOCAL_PRESENCE",
    "vocalGender": "MPR_VOCAL_GENDER",
    "acoustic": "MPR_ACOUSTIC",
    "electronic": "MPR_ELECTRONIC",
    "timbre": "MPR_TIMBRE",
    "tonal": "MPR_TONAL",
    "analysisVersion": "MPR_ANALYSIS_VERSION",
}


def fields_from_result(result: dict[str, Any]) -> dict[str, str]:
    """Build portable tag key/value pairs from one `analyse.batch` track result."""
    s = result.get("scalars") or {}
    tags = result.get("tags") or []
    out: dict[str, str] = {"analysisVersion": str(result.get("analysis_version", track_mod.ANALYSIS_VERSION))}

    if isinstance(s.get("bpm"), (int, float)) and s["bpm"] > 0:
        out["bpm"] = str(round(s["bpm"]))
    if s.get("key_confident") and s.get("key"):
        out["key"] = f"{s['key']}m" if s.get("scale") == "minor" else str(s["key"])

    moods = sorted((t for t in tags if t.get("facet") == "mood"), key=lambda t: t.get("rank", 99))
    if moods:
        out["mood"] = str(moods[0]["tag"])
        out["moodThemes"] = ", ".join(f"{t['tag']}:{float(t['score']):.3f}" for t in moods[:5])
    styles = sorted((t for t in tags if t.get("facet") == "style"), key=lambda t: t.get("rank", 99))
    if styles:
        out["discogsStyles"] = ", ".join(f"{t['tag']}:{float(t['score']):.3f}" for t in styles[:5])
    genres = sorted((t for t in tags if t.get("facet") == "genre"), key=lambda t: t.get("rank", 99))
    if genres:
        out["jamendoGenres"] = ", ".join(f"{t['tag']}:{float(t['score']):.3f}" for t in genres[:5])
    mtts = sorted((t for t in tags if t.get("facet") == "mtt"), key=lambda t: t.get("rank", 99))
    if mtts:
        out["mttTags"] = ", ".join(f"{t['tag']}:{float(t['score']):.3f}" for t in mtts[:5])
    instruments = sorted((t for t in tags if t.get("facet") == "instrument"), key=lambda t: t.get("rank", 99))
    if instruments:
        out["instruments"] = ", ".join(f"{t['tag']}:{float(t['score']):.3f}" for t in instruments[:5])

    scalar_map = (
        ("approachability", "approachability"), ("engagement", "engagement"),
        ("danceability_dfa", "danceability"), ("danceability_ml", "danceabilityML"),
        ("mood_aggressive", "moodAggressive"), ("mood_happy", "moodHappy"),
        ("mood_party", "moodParty"), ("mood_relaxed", "moodRelaxed"), ("mood_sad", "moodSad"),
        ("acoustic_prob", "acoustic"), ("electronic_prob", "electronic"),
        ("timbre_bright_prob", "timbre"), ("tonal_prob", "tonal"),
    )
    for src_key, dst_key in scalar_map:
        val = s.get(src_key)
        if isinstance(val, (int, float)):
            out[dst_key] = f"{float(val):.3f}"
    if s.get("vocal_class"):
        out["vocalPresence"] = str(s["vocal_class"])
    if s.get("vocal_gender"):
        out["vocalGender"] = str(s["vocal_gender"])
    return out


def write_analysis_tags(audio_path: str, result: dict[str, Any]) -> dict[str, Any]:
    """Atomically write portable analysis tags to an MP3 file, verifying audio identity."""
    path = Path(audio_path)
    if path.suffix.lower() != ".mp3":
        return {"written": False, "reason": "non-mp3"}
    if not os.access(path, os.W_OK):
        return {"written": False, "reason": "read-only"}

    from mutagen.id3 import ID3, ID3NoHeaderError, TBPM, TCON, TKEY, TMOO, TXXX

    before_rev = track_mod.audio_revision(str(path))
    fields = fields_from_result(result)
    fd, tmp_name = tempfile.mkstemp(prefix=f".{path.name}.", suffix=".mprtmp", dir=str(path.parent))
    os.close(fd)
    try:
        shutil.copy2(path, tmp_name)
        try:
            tags = ID3(tmp_name)
        except ID3NoHeaderError:
            tags = ID3()

        def set_std(name: str, frame_cls, frame_id: str, only_when_empty: bool = False) -> None:
            value = fields.get(name)
            if not value:
                return
            existing = str(tags[frame_id].text[0]).strip() if frame_id in tags and tags[frame_id].text else ""
            if only_when_empty and existing:
                return
            if existing and existing != value and frame_id in ("TBPM", "TKEY", "TMOO"):
                tags.add(TXXX(encoding=3, desc=f"{APP_PREFIX}inferred.{name}", text=[value]))
                return
            tags.delall(frame_id)
            tags.add(frame_cls(encoding=3, text=[value]))

        set_std("bpm", TBPM, "TBPM")
        set_std("key", TKEY, "TKEY")
        set_std("mood", TMOO, "TMOO")
        set_std("genre", TCON, "TCON", only_when_empty=True)
        for name, desc in TXXX_FIELDS.items():
            if name in fields and desc != "GEN_STYLE":
                tags.delall(f"TXXX:{desc}")
                tags.add(TXXX(encoding=3, desc=desc, text=[fields[name]]))

        tags.save(tmp_name, v2_version=4)
        if track_mod.audio_revision(tmp_name) != before_rev:
            raise RuntimeError("Audio payload revision changed during tag write")
        os.replace(tmp_name, path)
        return {"written": True, "fields": sorted(fields.keys())}
    except Exception as exc:  # noqa: BLE001
        Path(tmp_name).unlink(missing_ok=True)
        return {"written": False, "reason": str(exc)[:180]}
