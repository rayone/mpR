"""A stand-in plugin for the host tests. It speaks the protocol through the same plugin_rpc.py every plugin carries.

`songbench` mode (PLUGIN_STUB=songbench) answers `evaluate.song` with fixed scores but writes them with the real
`score_tags.py`, so the host and library are tested against the real tag writer without the 1.3 GB of weights."""
import os
from pathlib import Path
import sys
import time

_SRC = Path(__file__).resolve().parent
sys.path.insert(0, str(_SRC))
if os.environ.get("MPR_TEST_SITE"):   # mutagen lives in the app runtime, which the host does not put on PYTHONPATH
    sys.path.insert(0, os.environ["MPR_TEST_SITE"])

import plugin_rpc as rpc  # noqa: E402


def main() -> int:
    proto = rpc.claim_stdout()
    marker = Path(os.environ["PLUGIN_DATA"]) / "calls.log"

    def note(name: str) -> None:
        with marker.open("a") as handle:
            handle.write(name + "\n")

    def echo(params: dict, job: rpc.Job) -> dict:
        note("stub.echo")
        os.write(1, b"native library noise on fd 1\n")          # lands on stderr: claim_stdout moved fd 1
        proto.write("this line is not json\n")                   # a plugin bug the host must survive
        job.progress("work", 0.5, "half way")
        return {"schema": "stub.echo/1", "value": params.get("value"),
                "offline": os.environ.get("HF_HUB_OFFLINE"), "network": os.environ.get("PLUGIN_ALLOW_NETWORK"),
                "data": os.environ.get("PLUGIN_DATA"), "pid": os.getpid()}

    def slow(_params: dict, job: rpc.Job) -> dict:
        for _ in range(200):
            time.sleep(0.05)
            job.check()
        return {"schema": "stub.slow/1"}

    def bad(_params: dict, _job: rpc.Job) -> dict:
        raise rpc.PluginError(rpc.BAD_INPUT, "That file is not music")

    def big(_params: dict, _job: rpc.Job) -> dict:
        block = bytearray(200 * 1024 * 1024)                    # touch real pages so the footprint peak is visible
        for index in range(0, len(block), 4096):
            block[index] = 1
        return {"schema": "stub.big/1", "size": len(block)}

    def setup(_params: dict, _job: rpc.Job) -> dict:
        if (_SRC / "fail_setup").exists():          # the host test plants this to make a download fail
            raise rpc.PluginError(rpc.JOB_FAILED, "Download failed for model.safetensors")
        return {"ready": True}

    def evaluate(params: dict, job: rpc.Job) -> dict:
        import score_tags
        note("evaluate.song")
        path = Path(params["audio_path"])
        scores = {name: 7.0 for name in ("melody", "arrangement", "musicality", "vocal",
                                         "instrumental", "mixing", "structure")}
        result = {"schema": "evaluate.song/2", "audio_path": str(path), "scores": scores, "overall": 7.0,
                  "evaluator_version": "stub-v1", "device": "cpu"}
        job.progress("save")
        result["tags"] = score_tags.tag_values(result)
        try:
            score_tags.write(path, result["tags"])
            result["tags_written"] = True
        except rpc.PluginError as error:
            result["tags_written"] = False
            result["tag_error"] = str(error)
        return result

    info = {"id": os.environ.get("PLUGIN_STUB", "stub"), "version": "1.0.0",
            "capabilities": ["stub.echo", "evaluate.song"], "models": []}
    handlers = {"stub.echo": echo, "stub.slow": slow, "stub.bad": bad, "stub.big": big,
                "setup": setup, "evaluate.song": evaluate}
    return rpc.Server(proto, info, handlers).run()


if __name__ == "__main__":
    sys.exit(main())
