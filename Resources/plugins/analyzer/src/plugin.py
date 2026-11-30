"""analyzeR plugin: EffNet, Beat This!, DCLAP audio/text embeddings & atomic tag write-back (protocol 1).

    plugin.py serve                                            JSON-RPC 2.0 session
    plugin.py setup [--import-from DIR]                        verify or fetch pinned weights
    plugin.py status                                           ready or not
    plugin.py analyse.batch AUDIO [AUDIO ...] [--no-write-tags]
    plugin.py embed.text TEXT [TEXT ...]                       512-D DCLAP query embeddings
"""
from __future__ import annotations

import argparse
import atexit
import json
import os
from pathlib import Path
import sys

_SRC = Path(__file__).resolve().parent
sys.path.insert(0, str(_SRC))
if not (_SRC / "plugin_rpc.py").is_file():
    sys.path.insert(0, str(_SRC.parent.parent / "sdk"))

import artifact  # noqa: E402
import plugin_rpc as rpc  # noqa: E402

PLUGIN_ID = "analyzer"
VERSION = "2.0.0"
CAPABILITIES = ["analyse.batch", "embed.text"]
ANALYSIS_VERSION = 4


def _data_dir() -> Path:
    home = Path(os.environ.get("PLUGIN_HOME", _SRC.parent))
    return Path(os.environ.get("PLUGIN_DATA", home / "data")).expanduser().resolve()


def _versions() -> dict:
    import importlib.metadata as meta

    def ver(name: str) -> str | None:
        try:
            return meta.version(name)
        except meta.PackageNotFoundError:
            return None

    return {
        "analysis": ANALYSIS_VERSION,
        "onnxruntime": ver("onnxruntime"),
        "librosa": ver("librosa"),
        "numpy": ver("numpy"),
        "torch": ver("torch"),
        "beat_this": ver("beat-this"),
        "tokenizers": ver("tokenizers"),
        "preprocessing": {
            "effnet": "musicnn-mel-v1 (512 hop 256, 96 slaney bands 0-8 kHz, log10(10000x+1), patch 128 hop 64)",
            "dclap": "dclap-mel-v1",
            "danceability": "streich-herrera-dfa / 4",
            "loudness": "bs1770-4 + ebu-r128 lra",
        },
        "models": artifact.MODEL_NAMES,
    }


def _analyse(data: Path, params: dict, job: rpc.Job) -> dict:
    import pool as pool_mod
    import sessions as sessions_mod
    import tag_writer
    import track as track_mod

    tracks = params.get("tracks")
    if not isinstance(tracks, list) or not tracks:
        raise rpc.PluginError(rpc.INVALID_PARAMS, "tracks must be a non-empty list")
    artifact.require_ready(data)
    workers = params.get("cpu_workers")
    if workers is None:
        workers = pool_mod.default_cpu_workers()
    if not isinstance(workers, int) or not 1 <= workers <= 6:
        raise rpc.PluginError(rpc.INVALID_PARAMS, "cpu_workers must be an integer from 1 to 6")
    dclap_dir = params.get("dclap_dir")
    if dclap_dir is None:
        dclap_dir = str(artifact.dclap_dir(data))
    elif not isinstance(dclap_dir, str):
        raise rpc.PluginError(rpc.INVALID_PARAMS, "dclap_dir must be a path")
    write_tags = bool(params.get("write_tags", True))
    cache_dir = str(data / "cache")
    os.environ.setdefault("MPR_ORT_CACHE_DIR", cache_dir)
    ort_threads = sessions_mod.thread_budget(workers)

    clean = []
    missing_failures = []
    rev_to_path: dict[str, str] = {}
    versions = _versions()
    for index, item in enumerate(tracks):
        if not isinstance(item, dict):
            raise rpc.PluginError(rpc.INVALID_PARAMS, "each track must be an object")
        path, rev = item.get("audio_path"), item.get("audio_rev")
        if not isinstance(path, str) or not path or not isinstance(rev, str) or not rev:
            raise rpc.PluginError(rpc.INVALID_PARAMS, "each track needs audio_path and audio_rev")
        if not os.path.isfile(path):
            missing_failures.append({"audio_rev": rev, "message": "No audio file at the path given"})
            continue
        rev_to_path[rev] = path
        clean.append({
            "audio_path": path, "audio_rev": rev, "token": index,
            "models": str(artifact.models_dir(data)), "dclap_dir": dclap_dir,
            "threads": ort_threads, "versions": versions,
        })
    if not clean:
        return {
            "schema": "analyse.batch/1", "analysis_version": track_mod.ANALYSIS_VERSION,
            "results": [], "failures": missing_failures,
            "timing": {"seconds": 0.0, "tracks": 0, "tracks_per_second": None,
                       "beat_device": "none", "cpu_workers": workers,
                       "ort_threads": ort_threads, "perf_cores": sessions_mod.perf_core_count(),
                       "decode_runs": 0, "backbone_runs": 0, "sessions_loaded_total": 0},
        }
    checkpoint = str(artifact.models_dir(data) / "beat_this-final0.ckpt")
    try:
        running = pool_mod.get_pool(checkpoint, workers, cache_dir=cache_dir)
    except Exception as error:  # noqa: BLE001
        raise rpc.PluginError(rpc.JOB_FAILED, rpc.short_message(error)) from error
    total = len(clean)

    def progress(done: int) -> None:
        name = os.path.basename(clean[min(done, total) - 1]["audio_path"]) if done else ""
        job.progress("analyse", done / total, name)

    job.check()
    results, failures, timing = running.map_tracks(clean, progress, cancel_check=job.check)
    failures = missing_failures + failures
    for result in results:
        result["full_scores"]["versions"] = versions
        if write_tags:
            audio_path = rev_to_path.get(result.get("audio_rev", ""))
            if audio_path:
                result["tag_write"] = tag_writer.write_analysis_tags(audio_path, result)
    timing["sessions_loaded_total"] = sum(timing.get("sessions_per_worker") or [])
    return {
        "schema": "analyse.batch/1",
        "analysis_version": track_mod.ANALYSIS_VERSION,
        "results": results,
        "failures": failures,
        "timing": timing,
    }


def _embed_text(data: Path, params: dict, job: rpc.Job) -> dict:
    import dclap as dclap_mod

    texts = params.get("texts")
    if not isinstance(texts, list) or not all(isinstance(t, str) for t in texts):
        raise rpc.PluginError(rpc.INVALID_PARAMS, "texts must be a list of strings")
    dclap_dir = params.get("dclap_dir") or str(artifact.dclap_dir(data))
    job.check()
    try:
        return dclap_mod.embed_texts(texts, dclap_dir)
    except Exception as error:  # noqa: BLE001
        raise rpc.PluginError(rpc.JOB_FAILED, rpc.short_message(error)) from error


def main() -> int:
    proto = rpc.claim_stdout()
    parser = argparse.ArgumentParser(prog="analyzeR")
    sub = parser.add_subparsers(dest="command", required=True)
    sub.add_parser("serve")
    sub.add_parser("status")
    p_setup = sub.add_parser("setup")
    p_setup.add_argument("--import-from", default=None)
    p_batch = sub.add_parser("analyse.batch")
    p_batch.add_argument("audio", nargs="+")
    p_batch.add_argument("--dclap-dir", default=None)
    p_batch.add_argument("--cpu-workers", type=int, default=None)
    p_batch.add_argument("--no-write-tags", action="store_true")
    p_embed = sub.add_parser("embed.text")
    p_embed.add_argument("texts", nargs="+")
    p_embed.add_argument("--dclap-dir", default=None)
    args = parser.parse_args()

    data = _data_dir()

    def setup(params: dict, job: rpc.Job) -> dict:
        source = params.get("import_from")
        return artifact.setup(data, job, Path(source).expanduser().resolve() if source else None)

    def status(_params: dict, _job: rpc.Job) -> dict:
        return artifact.status(data)

    def analyse(params: dict, job: rpc.Job) -> dict:
        return _analyse(data, params, job)

    def embed_text(params: dict, job: rpc.Job) -> dict:
        return _embed_text(data, params, job)

    def _cleanup_resources() -> None:
        if "pool" in sys.modules:
            sys.modules["pool"].shutdown()
        if "dclap" in sys.modules:
            sys.modules["dclap"].unload_text()
        if "sessions" in sys.modules:
            sys.modules["sessions"].flush_profiles()

    atexit.register(_cleanup_resources)

    def unload(params: dict, _job: rpc.Job) -> dict:
        if "dclap" in sys.modules:
            sys.modules["dclap"].unload_text()
        if params.get("all") and "pool" in sys.modules:
            sys.modules["pool"].shutdown()
        return {"loaded": False}

    def shutdown(_params: dict, _job: rpc.Job) -> dict:
        _cleanup_resources()
        return {}

    if args.command == "serve":
        info = {"id": PLUGIN_ID, "name": "analyzeR", "version": VERSION,
                "capabilities": CAPABILITIES, "models": artifact.MODELS}
        return rpc.Server(proto, info, {
            "setup": setup, "status": status, "analyse.batch": analyse,
            "embed.text": embed_text, "unload": unload, "shutdown": shutdown,
        }).run()
    if args.command == "status":
        state = artifact.status(data)
        proto.write(json.dumps(state) + "\n")
        return 0 if state["ready"] else 1
    if args.command == "setup":
        return rpc.run_once(proto, setup, {"import_from": args.import_from})
    if args.command == "embed.text":
        return rpc.run_once(proto, embed_text, {"texts": args.texts, "dclap_dir": args.dclap_dir})
    import track as track_mod
    tracks = []
    for path in args.audio:
        full = str(Path(path).expanduser().resolve())
        tracks.append({"audio_path": full, "audio_rev": track_mod.audio_revision(full)})
    return rpc.run_once(proto, analyse, {
        "tracks": tracks, "dclap_dir": args.dclap_dir,
        "cpu_workers": args.cpu_workers, "write_tags": not args.no_write_tags,
    })


if __name__ == "__main__":
    sys.exit(main())
