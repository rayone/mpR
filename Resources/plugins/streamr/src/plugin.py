"""streamR plugin: AirPlay / DLNA / HEOS / Cast output over JSON-RPC 2.0 (protocol 1).

    plugin.py serve                               JSON-RPC 2.0 session with push notifications
    plugin.py setup                               verify network streaming packages
    plugin.py status                              ready or not
    plugin.py stream.discover [--timeout 5]       discover receivers standalone
"""
from __future__ import annotations

import argparse
import asyncio
import json
import os
from pathlib import Path
import sys
import threading
from typing import Any, TextIO

_SRC = Path(__file__).resolve().parent
sys.path.insert(0, str(_SRC))
if not (_SRC / "plugin_rpc.py").is_file():
    sys.path.insert(0, str(_SRC.parent.parent / "sdk"))

import plugin_rpc as rpc  # noqa: E402

PLUGIN_ID = "streamr"
VERSION = "1.2.7"
CAPABILITY = "stream.control"


def _status() -> dict[str, Any]:
    missing: list[str] = []
    for mod in ("aiohttp", "zeroconf", "pyatv", "pychromecast", "async_upnp_client"):
        try:
            __import__(mod)
        except Exception:  # noqa: BLE001
            missing.append(mod)
    ready = not missing
    return {
        "ready": ready,
        "missing": missing,
        "message": "streamR is ready" if ready else f"streamR missing packages: {', '.join(missing)}",
    }


def _make_writer(proto: TextIO):
    lock = threading.Lock()

    def write(msg: dict[str, Any]) -> None:
        line = json.dumps(msg, separators=(",", ":"), default=str)
        with lock:
            try:
                proto.write(line + "\n")
                proto.flush()
            except (BrokenPipeError, ValueError):
                pass

    return write


async def _serve_async(proto: TextIO) -> int:
    from mpr_netaudio.controller import Controller
    from mpr_netaudio.protocol_io import emit, set_emit_sink

    data_dir = Path(os.environ.get("PLUGIN_DATA", _SRC.parent / "data")).expanduser().resolve()
    data_dir.mkdir(parents=True, exist_ok=True)
    os.environ.setdefault("MPR_HOME", str(data_dir))
    os.environ.setdefault("MPR_NETAUDIO_PORT", "45655")

    write = _make_writer(proto)

    def notify_sink(event: str, payload: dict[str, Any]) -> None:
        write({"jsonrpc": "2.0", "method": f"stream.{event}", "params": payload})

    set_emit_sink(notify_sink)
    loop = asyncio.get_running_loop()
    controller: Controller | None = None
    pending_volume: float | None = None
    volume_task: asyncio.Task[None] | None = None

    async def ensure_started() -> Controller:
        nonlocal controller
        if controller is None:
            controller = Controller(loop)
            await controller.stream.start()
            controller.load_cache()
            emit("ready", stream_port=controller.stream.http_port, feed_port=controller.stream.feed_port)
        return controller

    async def drain_volume(ctrl: Controller) -> None:
        nonlocal pending_volume, volume_task
        try:
            while pending_volume is not None:
                lvl = pending_volume
                pending_volume = None
                await ctrl.set_volume(lvl)
        finally:
            volume_task = None

    reader = asyncio.StreamReader()
    protocol = asyncio.StreamReaderProtocol(reader)
    await loop.connect_read_pipe(lambda: protocol, sys.stdin)

    info = {"protocol": rpc.PROTOCOL, "id": PLUGIN_ID, "name": "streamR",
            "display_name": "streamR", "version": VERSION, "capabilities": [CAPABILITY], "models": []}

    try:
        while True:
            raw = await reader.readline()
            if not raw:
                break
            text = raw.decode("utf-8", "replace").strip()
            if not text:
                continue
            try:
                msg = json.loads(text)
            except ValueError:
                write({"jsonrpc": "2.0", "id": None, "error": {"code": rpc.PARSE_ERROR, "message": "Parse error"}})
                continue
            if not isinstance(msg, dict) or msg.get("jsonrpc") != "2.0" or not isinstance(msg.get("method"), str):
                write({"jsonrpc": "2.0", "id": msg.get("id") if isinstance(msg, dict) else None,
                       "error": {"code": rpc.INVALID_REQUEST, "message": "Invalid request"}})
                continue

            method = msg["method"]
            req_id = msg.get("id")
            wants_reply = "id" in msg
            params = msg.get("params") or {}
            if not isinstance(params, dict):
                if wants_reply:
                    write({"jsonrpc": "2.0", "id": req_id,
                           "error": {"code": rpc.INVALID_PARAMS, "message": "Params must be an object"}})
                continue

            if method == "shutdown":
                if wants_reply:
                    write({"jsonrpc": "2.0", "id": req_id, "result": {}})
                break

            try:
                result: dict[str, Any] = {}
                if method == "initialize":
                    result = info
                elif method in ("status", "setup"):
                    result = _status()
                elif method in ("load", "unload"):
                    result = {}
                elif method == "stream.start":
                    c = await ensure_started()
                    result = {"stream_port": c.stream.http_port, "feed_port": c.stream.feed_port}
                elif method == "stream.discover":
                    c = await ensure_started()
                    if "ranges" in params:
                        c.set_scan_ranges(str(params.get("ranges") or ""))
                    c.discover(float(params.get("timeout", 5.0)), force=True)
                    result = {"started": True}
                elif method == "stream.scan_ranges":
                    c = await ensure_started()
                    c.set_scan_ranges(str(params.get("ranges") or ""))
                    result = {"ok": True}
                elif method == "stream.select":
                    c = await ensure_started()
                    await c.select(str(params["id"]), params.get("path"), str(params.get("title") or ""))
                    result = {"ok": True}
                elif method == "stream.play_file":
                    c = await ensure_started()
                    await c.play_file(params.get("path"), str(params.get("title") or ""))
                    result = {"ok": True}
                elif method == "stream.seek":
                    c = await ensure_started()
                    await c.seek(float(params.get("position", 0.0)), int(params.get("token", 0)))
                    result = {"ok": True}
                elif method == "stream.transport":
                    c = await ensure_started()
                    await c.transport(str(params.get("action", "")))
                    result = {"ok": True}
                elif method == "stream.set_title":
                    c = await ensure_started()
                    c.current_title = str(params.get("title") or "")
                    c.set_state(c.state)
                    result = {"ok": True}
                elif method == "stream.stop":
                    c = await ensure_started()
                    await c.stop()
                    result = {"ok": True}
                elif method == "stream.set_volume":
                    c = await ensure_started()
                    pending_volume = float(params.get("level", 0.5))
                    if volume_task is None or volume_task.done():
                        volume_task = asyncio.ensure_future(drain_volume(c))
                    result = {"ok": True}
                elif method == "stream.feed_format":
                    c = await ensure_started()
                    c.stream.set_format(
                        int(params.get("sample_rate", 48000)),
                        int(params.get("channels", 2)),
                        int(params.get("bits", 16)),
                    )
                    emit("ready", stream_port=c.stream.http_port, feed_port=c.stream.feed_port)
                    result = {"stream_port": c.stream.http_port, "feed_port": c.stream.feed_port}
                else:
                    raise rpc.PluginError(rpc.METHOD_NOT_FOUND, f"Unknown method: {method}")

                if wants_reply:
                    write({"jsonrpc": "2.0", "id": req_id, "result": result})
            except rpc.PluginError as err:
                if wants_reply:
                    write({"jsonrpc": "2.0", "id": req_id, "error": {"code": err.code, "message": str(err)}})
            except Exception as exc:  # noqa: BLE001
                if wants_reply:
                    write({"jsonrpc": "2.0", "id": req_id,
                           "error": {"code": rpc.JOB_FAILED, "message": rpc.short_message(exc)}})
    finally:
        if volume_task is not None and not volume_task.done():
            volume_task.cancel()
            try:
                await volume_task
            except asyncio.CancelledError:
                pass
        if controller is not None:
            await controller.shutdown()
    return 0


async def _discover_once(timeout: float, ranges: str) -> dict[str, Any]:
    from mpr_netaudio.controller import Controller
    from mpr_netaudio.protocol_io import set_emit_sink

    latest: list[dict[str, Any]] = []

    def sink(event: str, payload: dict[str, Any]) -> None:
        if event == "receivers":
            latest[:] = list(payload.get("receivers") or [])

    set_emit_sink(sink)
    loop = asyncio.get_running_loop()
    controller = Controller(loop)
    try:
        if ranges:
            controller.set_scan_ranges(ranges)
        await controller._discover(timeout)
        return {"schema": "stream.discover/1", "receivers": latest}
    finally:
        await controller.shutdown()


def main() -> int:
    proto = rpc.claim_stdout()
    parser = argparse.ArgumentParser(prog="streamR")
    sub = parser.add_subparsers(dest="command", required=True)
    sub.add_parser("serve")
    sub.add_parser("setup")
    sub.add_parser("status")
    p_disc = sub.add_parser("stream.discover")
    p_disc.add_argument("--timeout", type=float, default=5.0)
    p_disc.add_argument("--ranges", default="")
    args = parser.parse_args()

    if args.command == "serve":
        try:
            return asyncio.run(_serve_async(proto))
        except KeyboardInterrupt:
            return 0
    if args.command == "status":
        st = _status()
        proto.write(json.dumps(st) + "\n")
        return 0 if st["ready"] else 1
    if args.command == "setup":
        st = _status()
        proto.write(json.dumps(st) + "\n")
        return 0 if st["ready"] else 1
    result = asyncio.run(_discover_once(args.timeout, args.ranges))
    proto.write(json.dumps(result) + "\n")
    proto.flush()
    return 0


if __name__ == "__main__":
    sys.exit(main())
