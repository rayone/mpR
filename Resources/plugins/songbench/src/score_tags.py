"""Writes SongBench scores into the audio file as SB_* tags:
MP3/WAV ID3v2.4 TXXX frames, M4A freeform atoms, FLAC Vorbis comments.

Works on a copy and swaps it in only after the audio reads back unchanged and every tag
reads back, so a failure never damages the original."""
from __future__ import annotations

import os
from pathlib import Path
import shutil

from plugin_rpc import BAD_INPUT, JOB_FAILED, PluginError

SUPPORTED = ("mp3", "wav", "m4a", "mp4", "aac", "flac")
_MP4 = "----:com.apple.iTunes:"


def tag_values(result: dict) -> dict[str, str]:
    """{"SB_SCORE_OVERALL": "6.593", "SB_MELODY": ..., "SB_EVALUATOR_VERSION": ...}"""
    values = {"SB_SCORE_OVERALL": f"{round(result['overall'], 3):g}"}
    for name, score in result["scores"].items():
        values[f"SB_{name.upper()}"] = f"{round(score, 3):g}"
    values["SB_EVALUATOR_VERSION"] = str(result["evaluator_version"])
    return values


def _signature(path: Path) -> tuple | None:
    from mutagen import File as MutagenFile
    info = getattr(MutagenFile(str(path)), "info", None)
    if info is None:
        return None
    return (round(float(getattr(info, "length", 0) or 0), 3),
            getattr(info, "sample_rate", None), getattr(info, "channels", None))


def read(path: Path) -> dict[str, str]:
    """The SB_* tags in a file."""
    ext = path.suffix.lower().lstrip(".")
    if ext in ("mp3", "wav"):
        if ext == "wav":
            from mutagen.wave import WAVE
            tags = WAVE(str(path)).tags
        else:
            from mutagen.id3 import ID3, ID3NoHeaderError
            try:
                tags = ID3(str(path))
            except ID3NoHeaderError:
                return {}
        return {f.desc: str(f.text[0]) for f in (tags.getall("TXXX") if tags else [])
                if f.desc.startswith("SB_") and f.text}
    if ext in ("m4a", "mp4", "aac"):
        from mutagen.mp4 import MP4
        return {atom[len(_MP4):]: bytes(v[0]).decode("utf-8", "ignore")
                for atom, v in MP4(str(path)).items() if atom.startswith(_MP4 + "SB_") and v}
    from mutagen.flac import FLAC
    return {k.upper(): v[0] for k, v in FLAC(str(path)).items() if k.upper().startswith("SB_") and v}


def _write(work: Path, ext: str, values: dict[str, str]) -> None:
    if ext in ("mp3", "wav"):
        from mutagen.id3 import ID3, ID3NoHeaderError, TXXX
        if ext == "wav":
            from mutagen.wave import WAVE
            audio = WAVE(str(work))
            if audio.tags is None:
                audio.add_tags()
            tags = audio.tags
        else:
            try:
                tags = ID3(str(work))
            except ID3NoHeaderError:
                tags = ID3()
        for frame in [f for f in tags.getall("TXXX") if f.desc.startswith("SB_")]:
            tags.delall(frame.HashKey)
        for desc, text in values.items():
            tags.add(TXXX(encoding=3, desc=desc, text=text))
        if ext == "wav":
            audio.save()
        else:
            tags.save(str(work), v2_version=4)
    elif ext in ("m4a", "mp4", "aac"):
        from mutagen.mp4 import MP4
        audio = MP4(str(work))
        for atom in [a for a in audio.keys() if a.startswith(_MP4 + "SB_")]:
            del audio[atom]
        for desc, text in values.items():
            audio[_MP4 + desc] = text.encode("utf-8")
        audio.save()
    else:
        from mutagen.flac import FLAC
        audio = FLAC(str(work))
        for key in [k for k in audio.keys() if k.upper().startswith("SB_")]:
            del audio[key]
        for desc, text in values.items():
            audio[desc.lower()] = text
        audio.save()


def write(audio_path: Path, values: dict[str, str]) -> None:
    ext = audio_path.suffix.lower().lstrip(".")
    if ext not in SUPPORTED:
        raise PluginError(BAD_INPUT, f"Tags are not supported for .{ext} files")
    work = audio_path.with_name(f".{audio_path.stem}.sb-tmp{audio_path.suffix}")
    try:
        before = _signature(audio_path)
        if before is None:
            raise PluginError(BAD_INPUT, f"{audio_path.name} is not readable audio")
        shutil.copy2(audio_path, work)
        _write(work, ext, values)
        if _signature(work) != before:
            raise PluginError(JOB_FAILED, "Audio changed while writing the scores; original kept")
        if read(work) != values:
            raise PluginError(JOB_FAILED, "Scores did not read back; original kept")
        os.replace(work, audio_path)
    except PluginError:
        raise
    except Exception as error:  # noqa: BLE001 - OSError, MutagenError and others
        reason = ("permission denied" if isinstance(error, PermissionError)
                  else (error.strerror.lower() if isinstance(error, OSError) and error.strerror
                        else type(error).__name__))
        raise PluginError(JOB_FAILED, f"Could not write the scores into {audio_path.name}: {reason}") from error
    finally:
        try:
            work.unlink(missing_ok=True)
        except OSError:
            pass
