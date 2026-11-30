"""Pedalboard plugin: Spotify Pedalboard (v0.9.26) VST3/AU hosting & DSP chains (protocol 1).

    plugin.py serve                                              JSON-RPC 2.0 session
    plugin.py setup                                              verify Pedalboard installation
    plugin.py status                                             ready or not
    plugin.py effects.list                                       list VST3, AU & built-in effects
    plugin.py effects.inspect <path>                             inspect VST3/AU parameters
    plugin.py effects.process <in> <out> --plugin <path> [--param k=v ...]
"""
from __future__ import annotations

import argparse
import json
import os
from pathlib import Path
import sys
import tempfile
from typing import Any

_SRC = Path(__file__).resolve().parent
sys.path.insert(0, str(_SRC))
if not (_SRC / "plugin_rpc.py").is_file():
    sys.path.insert(0, str(_SRC.parent.parent / "sdk"))

import audio_decode  # noqa: E402
import plugin_rpc as rpc  # noqa: E402

PLUGIN_ID = "pedalboard"
VERSION = "1.0.0"
CAPABILITIES = ["effects.list", "effects.inspect", "effects.process"]

BUILTIN_EFFECTS = (
    "Chorus", "Clipping", "Compressor", "Convolution", "Delay", "Distortion",
    "Gain", "HighpassFilter", "HighShelfFilter", "LadderFilter", "Limiter",
    "LowpassFilter", "LowShelfFilter", "NoiseGate", "PeakFilter", "Phaser",
    "PitchShift", "Reverb",
)


def _status() -> dict[str, Any]:
    try:
        import pedalboard
        ver = getattr(pedalboard, "__version__", "unknown")
        return {"ready": True, "version": ver, "message": f"Pedalboard {ver} is ready"}
    except Exception as exc:  # noqa: BLE001
        return {"ready": False, "version": None, "message": f"Pedalboard is not installed: {exc}"}


def _scan_dir(folder: Path, ext: str, kind: str) -> list[dict[str, str]]:
    if not folder.is_dir():
        return []
    found: list[dict[str, str]] = []
    for entry in sorted(folder.iterdir(), key=lambda p: p.name.lower()):
        if entry.suffix.lower() == ext:
            found.append({"name": entry.stem, "path": str(entry), "format": kind})
    return found


def _effects_list(_params: dict[str, Any], _job: rpc.Job) -> dict[str, Any]:
    home = Path.home()
    vst3 = _scan_dir(Path("/Library/Audio/Plug-Ins/VST3"), ".vst3", "vst3") + _scan_dir(
        home / "Library/Audio/Plug-Ins/VST3", ".vst3", "vst3"
    )
    au = _scan_dir(Path("/Library/Audio/Plug-Ins/Components"), ".component", "au") + _scan_dir(
        home / "Library/Audio/Plug-Ins/Components", ".component", "au"
    )
    return {
        "schema": "effects.list/1",
        "vst3": vst3,
        "audio_units": au,
        "builtins": list(BUILTIN_EFFECTS),
    }


def _serialize_parameter(name: str, param: Any) -> dict[str, Any]:
    return {
        "name": name,
        "raw_value": getattr(param, "raw_value", None),
        "string_value": getattr(param, "string_value", None),
        "min_value": getattr(param, "min_value", None),
        "max_value": getattr(param, "max_value", None),
        "units": getattr(param, "units", None),
        "valid_values": list(getattr(param, "valid_values", []) or []),
        "type": getattr(getattr(param, "type", None), "__name__", None),
    }


_ALLOWED_PLUGIN_SUFFIXES = {".vst3", ".component"}


def _validate_plugin_path(path: Any) -> Path:
    if not isinstance(path, str) or not path:
        raise rpc.PluginError(rpc.BAD_INPUT, "Plugin path does not exist")
    resolved = Path(path).expanduser()
    if resolved.suffix.lower() not in _ALLOWED_PLUGIN_SUFFIXES:
        raise rpc.PluginError(rpc.INVALID_PARAMS, "Plugin path must be a .vst3 or .component bundle")
    if not resolved.exists():
        raise rpc.PluginError(rpc.BAD_INPUT, f"Plugin path does not exist: {path}")
    return resolved


def _effects_inspect(params: dict[str, Any], job: rpc.Job) -> dict[str, Any]:
    path = params.get("path")
    plugin_file = _validate_plugin_path(path)
    job.check()
    try:
        from pedalboard import load_plugin
        plugin = load_plugin(str(plugin_file))
    except Exception as exc:  # noqa: BLE001
        raise rpc.PluginError(rpc.JOB_FAILED, f"Could not load plugin: {rpc.short_message(exc)}") from exc

    parameters = [
        _serialize_parameter(name, param)
        for name, param in sorted(plugin.parameters.items(), key=lambda kv: kv[0].lower())
    ]
    return {
        "schema": "effects.inspect/1",
        "name": getattr(plugin, "name", plugin_file.stem),
        "path": str(plugin_file),
        "is_effect": bool(getattr(plugin, "is_effect", True)),
        "is_instrument": bool(getattr(plugin, "is_instrument", False)),
        "parameters": parameters,
    }


def _build_board(params: dict[str, Any]):
    import pedalboard
    from pedalboard import Pedalboard, load_plugin

    effects: list[Any] = []
    plugin_path = params.get("plugin_path")
    if isinstance(plugin_path, str) and plugin_path:
        plugin_file = _validate_plugin_path(plugin_path)
        plugin = load_plugin(str(plugin_file))
        overrides = params.get("parameters") or {}
        if isinstance(overrides, dict):
            valid_params = getattr(plugin, "parameters", {})
            for key, val in overrides.items():
                if key not in valid_params:
                    raise rpc.PluginError(rpc.INVALID_PARAMS, f"Unknown plugin parameter: {key}")
                setattr(plugin, key, val)
        effects.append(plugin)

    chain = params.get("chain") or []
    if isinstance(chain, list):
        for item in chain:
            if not isinstance(item, dict):
                continue
            kind = item.get("type")
            if kind not in BUILTIN_EFFECTS or not hasattr(pedalboard, kind):
                raise rpc.PluginError(rpc.INVALID_PARAMS, f"Unknown built-in effect: {kind}")
            cls = getattr(pedalboard, kind)
            kwargs = item.get("params") if isinstance(item.get("params"), dict) else {}
            effects.append(cls(**kwargs))

    if not effects:
        raise rpc.PluginError(rpc.INVALID_PARAMS, "Provide plugin_path or a non-empty chain")
    return Pedalboard(effects)


def _effects_process(params: dict[str, Any], job: rpc.Job) -> dict[str, Any]:
    input_path = params.get("input_path")
    output_path = params.get("output_path")
    if not isinstance(input_path, str) or not os.path.isfile(input_path):
        raise rpc.PluginError(rpc.BAD_INPUT, "input_path must be an existing audio file")
    if not isinstance(output_path, str) or not output_path:
        raise rpc.PluginError(rpc.INVALID_PARAMS, "output_path is required")

    from pedalboard.io import AudioFile

    src_file = Path(input_path).expanduser().resolve()
    out_file = Path(output_path).expanduser().resolve()
    if out_file == src_file:
        raise rpc.PluginError(rpc.INVALID_PARAMS, "output_path must differ from input_path")
    board = _build_board(params)
    out_file.parent.mkdir(parents=True, exist_ok=True)
    tmp_wav: Path | None = None
    fd, tmp_out_name = tempfile.mkstemp(prefix=f".{out_file.name}.", suffix=out_file.suffix or ".wav",
                                        dir=str(out_file.parent))
    os.close(fd)
    tmp_out = Path(tmp_out_name)
    try:
        src_path = Path(input_path)
        try:
            reader = AudioFile(str(src_path))
        except Exception:
            tmp_wav = audio_decode.decode_to_wav(src_path)
            reader = AudioFile(str(tmp_wav))
        with reader as f:
            sr = f.samplerate
            channels = f.num_channels
            total_frames = max(f.frames, 1)
            processed_frames = 0
            chunk_size = int(sr * 2)
            with AudioFile(str(tmp_out), "w", sr, channels) as out:
                while f.tell() < f.frames:
                    job.check()
                    chunk = f.read(chunk_size)
                    if chunk.size == 0:
                        break
                    effected = board(chunk, sr, reset=False)
                    out.write(effected)
                    processed_frames += chunk.shape[-1]
                    job.progress("process", min(processed_frames / total_frames, 1.0), out_file.name)
        os.replace(tmp_out, out_file)
        return {
            "schema": "effects.process/1",
            "output_path": str(out_file),
            "sample_rate": sr,
            "channels": channels,
            "frames": processed_frames,
            "duration_seconds": round(processed_frames / max(sr, 1), 3),
        }
    except rpc.PluginError:
        tmp_out.unlink(missing_ok=True)
        raise
    except Exception as exc:  # noqa: BLE001
        tmp_out.unlink(missing_ok=True)
        raise rpc.PluginError(rpc.JOB_FAILED, rpc.short_message(exc)) from exc
    finally:
        if tmp_wav is not None:
            tmp_wav.unlink(missing_ok=True)


def _parse_kv(items: list[str]) -> dict[str, Any]:
    out: dict[str, Any] = {}
    for item in items:
        if "=" not in item:
            continue
        k, v = item.split("=", 1)
        try:
            out[k] = float(v)
        except ValueError:
            out[k] = v
    return out


def main() -> int:
    proto = rpc.claim_stdout()
    parser = argparse.ArgumentParser(prog="Pedalboard")
    sub = parser.add_subparsers(dest="command", required=True)
    sub.add_parser("serve")
    sub.add_parser("setup")
    sub.add_parser("status")
    sub.add_parser("effects.list")
    p_insp = sub.add_parser("effects.inspect")
    p_insp.add_argument("path")
    p_proc = sub.add_parser("effects.process")
    p_proc.add_argument("input_path")
    p_proc.add_argument("output_path")
    p_proc.add_argument("--plugin", dest="plugin_path", default=None)
    p_proc.add_argument("--param", action="append", default=[])
    args = parser.parse_args()

    def setup(_params: dict, job: rpc.Job) -> dict:
        job.progress("verify", 1.0, "Checking Pedalboard")
        return _status()

    def status(_params: dict, _job: rpc.Job) -> dict:
        return _status()

    if args.command == "serve":
        info = {"id": PLUGIN_ID, "name": "Pedalboard", "display_name": "Pedalboard",
                "version": VERSION, "capabilities": CAPABILITIES, "models": []}
        return rpc.Server(proto, info, {
            "setup": setup, "status": status,
            "effects.list": _effects_list, "effects.inspect": _effects_inspect,
            "effects.process": _effects_process,
        }).run()
    if args.command == "status":
        st = _status()
        proto.write(json.dumps(st) + "\n")
        return 0 if st["ready"] else 1
    if args.command == "setup":
        return rpc.run_once(proto, setup, {})
    if args.command == "effects.list":
        return rpc.run_once(proto, _effects_list, {})
    if args.command == "effects.inspect":
        return rpc.run_once(proto, _effects_inspect, {"path": args.path})
    return rpc.run_once(proto, _effects_process, {
        "input_path": args.input_path,
        "output_path": args.output_path,
        "plugin_path": args.plugin_path,
        "parameters": _parse_kv(args.param),
    })


if __name__ == "__main__":
    sys.exit(main())
