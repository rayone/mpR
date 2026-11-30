"""SongBench plugin: scores a song on seven dimensions (docs/PLUGINS.md, protocol 1).

    plugin.py serve                       JSON-RPC session on stdin/stdout (what the host runs)
    plugin.py setup [--import-from DIR]   fetch and verify the pinned weights into data/
    plugin.py status                      is it ready
    plugin.py evaluate.song AUDIO         score one file; stdout holds only the result JSON
"""
from __future__ import annotations

import argparse
import json
import os
from pathlib import Path
import sys

_SRC = Path(__file__).resolve().parent
sys.path.insert(0, str(_SRC))
if not (_SRC / "plugin_rpc.py").is_file():  # running from the source tree, not an install
    sys.path.insert(0, str(_SRC.parent.parent / "sdk"))

import plugin_rpc as rpc  # noqa: E402
import artifact  # noqa: E402
import scorer  # noqa: E402

VERSION = "1.1.0"


def _data_dir() -> Path:
    home = Path(os.environ.get("PLUGIN_HOME", _SRC.parent))
    return Path(os.environ.get("PLUGIN_DATA", home / "data")).expanduser().resolve()


def main() -> int:
    proto = rpc.claim_stdout()  # before anything that might print
    parser = argparse.ArgumentParser(prog="songbench-plugin")
    sub = parser.add_subparsers(dest="command", required=True)
    sub.add_parser("serve")
    sub.add_parser("status")
    p_setup = sub.add_parser("setup")
    p_setup.add_argument("--import-from", default=None,
                         help="folder of an earlier install whose verified files can be reused")
    p_eval = sub.add_parser("evaluate.song", help="score one file (the evaluate.song capability)")
    p_eval.add_argument("audio_path")
    args = parser.parse_args()

    data = _data_dir()
    songbench = scorer.Scorer(data)

    def setup(params: dict, job: rpc.Job) -> dict:
        source = params.get("import_from")
        return artifact.setup(data, job, Path(source).expanduser().resolve() if source else None)

    def status(_params: dict, _job: rpc.Job) -> dict:
        return artifact.status(data)

    def evaluate(params: dict, job: rpc.Job) -> dict:
        path = params.get("audio_path")
        if not isinstance(path, str) or not path:
            raise rpc.PluginError(rpc.INVALID_PARAMS, "audio_path is required")
        artifact.require_ready(data)
        return songbench.evaluate(Path(path).expanduser().resolve(), job)

    def load(_params: dict, _job: rpc.Job) -> dict:
        artifact.require_ready(data)
        songbench.load()
        return {}

    def unload(_params: dict, _job: rpc.Job) -> dict:
        songbench.unload()
        return {}

    if args.command == "serve":
        info = {"id": "songbench", "version": VERSION, "capabilities": ["evaluate.song"],
                "models": artifact.MODELS}
        handlers = {"setup": setup, "status": status, "evaluate.song": evaluate,
                    "load": load, "unload": unload}
        return rpc.Server(proto, info, handlers).run()
    if args.command == "status":
        state = artifact.status(data)
        proto.write(json.dumps(state) + "\n")
        return 0 if state["ready"] else 1
    if args.command == "setup":
        return rpc.run_once(proto, setup, {"import_from": args.import_from})
    return rpc.run_once(proto, evaluate, {"audio_path": args.audio_path})


if __name__ == "__main__":
    sys.exit(main())
