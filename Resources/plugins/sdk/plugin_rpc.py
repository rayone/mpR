"""JSON-RPC 2.0 runtime for local plugins (docs/PLUGINS.md, protocol 1).

Standard library only, so each plugin carries its own copy in its src/ folder.
"""
from __future__ import annotations

from collections.abc import Callable
import json
import os
import queue
import sys
import threading
import traceback
from typing import Any, TextIO

PROTOCOL = 1
PARSE_ERROR, INVALID_REQUEST, METHOD_NOT_FOUND, INVALID_PARAMS = -32700, -32600, -32601, -32602
CANCELLED, NOT_SET_UP, BAD_INPUT, OUT_OF_MEMORY, JOB_FAILED = -32800, -32001, -32002, -32003, -32004


class PluginError(Exception):
    """An error with a JSON-RPC code and a one-sentence message safe to show in a UI."""

    def __init__(self, code: int, message: str) -> None:
        super().__init__(message)
        self.code = code


def claim_stdout() -> TextIO:
    """Keep a private copy of fd 1 for protocol output and point fd 1 at stderr.

    Call first thing in main(): libraries and native code write to fd 1 directly, so
    replacing sys.stdout alone would let their output corrupt the protocol stream."""
    sys.stdout.flush()
    proto = os.fdopen(os.dup(1), "w", buffering=1, encoding="utf-8")
    os.dup2(2, 1)
    # print() now lands on stderr; flush per line so the host's console shows it promptly.
    sys.stdout.reconfigure(line_buffering=True)
    return proto


def short_message(error: BaseException) -> str:
    lines = [line.strip() for line in str(error).splitlines() if line.strip()]
    return (lines[-1] if lines else type(error).__name__)[:240]


class Job:
    """Passed to a handler: progress reporting and cooperative cancellation."""

    def __init__(self, send: Callable[[dict], None], request_id: Any) -> None:
        self._send = send
        self._cancel = threading.Event()
        self.request_id = request_id

    @property
    def cancelled(self) -> bool:
        return self._cancel.is_set()

    def check(self) -> None:
        """Raise the cancellation error if the host has cancelled this request."""
        if self._cancel.is_set():
            raise PluginError(CANCELLED, "Cancelled")

    def progress(self, stage: str, fraction: float | None = None, message: str = "") -> None:
        self.check()
        self._send({"jsonrpc": "2.0", "method": "progress", "params": {
            "request_id": self.request_id, "stage": stage, "fraction": fraction, "message": message}})

    def notify(self, method: str, params: dict[str, Any] | None = None) -> None:
        """Emit an asynchronous JSON-RPC 2.0 server notification."""
        self._send({"jsonrpc": "2.0", "method": method, "params": params or {}})


Handler = Callable[[dict, Job], Any]


def _error(request_id: Any, code: int, message: str) -> dict:
    return {"jsonrpc": "2.0", "id": request_id, "error": {"code": code, "message": message}}


class Server:
    """One JSON-RPC session. Requests run one at a time on the main thread; stdin is read
    on a second thread so `cancel` reaches a running job."""

    def __init__(self, proto: TextIO, info: dict, handlers: dict[str, Handler]) -> None:
        self._proto, self._info, self._handlers = proto, info, handlers
        self._write_lock = threading.Lock()
        self._state_lock = threading.Lock()
        self._inbox: queue.Queue[dict | None] = queue.Queue()
        self._active: Job | None = None
        self._cancelled: set = set()

    def send(self, message: dict) -> None:
        line = json.dumps(message, separators=(",", ":"), default=str)
        with self._write_lock:
            self._proto.write(line + "\n")
            self._proto.flush()

    def notify(self, method: str, params: dict[str, Any] | None = None) -> None:
        """Thread-safe JSON-RPC 2.0 notification from background threads or handlers."""
        self.send({"jsonrpc": "2.0", "method": method, "params": params or {}})

    def _read(self, stream: TextIO) -> None:
        for raw in stream:
            raw = raw.strip()
            if not raw:
                continue
            try:
                msg = json.loads(raw)
            except ValueError:
                self.send(_error(None, PARSE_ERROR, "Parse error"))
                continue
            if not isinstance(msg, dict) or msg.get("jsonrpc") != "2.0" or not isinstance(msg.get("method"), str):
                self.send(_error(msg.get("id") if isinstance(msg, dict) else None, INVALID_REQUEST, "Invalid request"))
                continue
            if msg["method"] == "cancel":
                target = (msg.get("params") or {}).get("request_id")
                with self._state_lock:
                    if self._active is not None and self._active.request_id == target:
                        self._active._cancel.set()
                    else:
                        self._cancelled.add(target)  # still queued
                continue
            self._inbox.put(msg)
        self._inbox.put(None)  # stdin closed: the host has gone away

    def run(self, stream: TextIO | None = None) -> int:
        threading.Thread(target=self._read, args=(stream or sys.stdin,), daemon=True).start()
        while (msg := self._inbox.get()) is not None:
            method, request_id, wants_reply = msg["method"], msg.get("id"), "id" in msg
            if method == "shutdown":
                if "shutdown" in self._handlers:
                    try:
                        self._handlers["shutdown"](msg.get("params") or {}, Job(self.send, request_id))
                    except Exception:  # noqa: BLE001 - cleanup failure must not prevent clean exit
                        traceback.print_exc()
                if wants_reply:
                    self.send({"jsonrpc": "2.0", "id": request_id, "result": {}})
                return 0
            job = Job(self.send, request_id)
            with self._state_lock:
                if request_id in self._cancelled:
                    self._cancelled.discard(request_id)
                    job._cancel.set()
                self._active = job
            try:
                job.check()
                reply = {"jsonrpc": "2.0", "id": request_id,
                         "result": self._dispatch(method, msg.get("params") or {}, job)}
            except PluginError as error:
                reply = _error(request_id, error.code, str(error))
            except MemoryError:
                reply = _error(request_id, OUT_OF_MEMORY, "Out of memory")
            except Exception as error:  # noqa: BLE001 - a plugin bug must not end the session
                traceback.print_exc()
                reply = _error(request_id, JOB_FAILED, short_message(error))
            finally:
                with self._state_lock:
                    self._active = None
            if wants_reply:
                self.send(reply)
        if "shutdown" in self._handlers:
            try:
                self._handlers["shutdown"]({}, Job(self.send, None))
            except Exception:  # noqa: BLE001
                traceback.print_exc()
        return 0

    def _dispatch(self, method: str, params: Any, job: Job) -> Any:
        if method == "initialize":
            return {"protocol": PROTOCOL, **self._info}
        if not isinstance(params, dict):
            raise PluginError(INVALID_PARAMS, "Params must be an object")
        handler = self._handlers.get(method)
        if handler is None:
            if method in ("load", "unload"):
                return {}
            raise PluginError(METHOD_NOT_FOUND, f"Unknown method: {method}")
        return handler(params, job)


def run_once(proto: TextIO, handler: Handler, params: dict) -> int:
    """Standalone command: run one job. Progress goes to stderr as text; the result JSON
    (exactly what the RPC result would be) or an error object goes to `proto`."""
    def show(message: dict) -> None:
        p = message.get("params", {})
        fraction = "" if p.get("fraction") is None else f" {round(100 * p['fraction'])}%"
        print(f"[{p.get('stage')}]{fraction} {p.get('message', '')}".rstrip(), file=sys.stderr, flush=True)

    try:
        result = handler(params, Job(show, None))
    except PluginError as error:
        proto.write(json.dumps({"error": {"code": error.code, "message": str(error)}}) + "\n")
        return 1
    except Exception as error:  # noqa: BLE001
        traceback.print_exc()
        proto.write(json.dumps({"error": {"code": JOB_FAILED, "message": short_message(error)}}) + "\n")
        return 1
    proto.write(json.dumps(result, default=str) + "\n")
    proto.flush()
    return 0
