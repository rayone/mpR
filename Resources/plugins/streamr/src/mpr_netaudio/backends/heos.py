from __future__ import annotations

import asyncio
import json
import re
import time
from typing import Optional

from mpr_netaudio.protocol_io import _port_open, log
from mpr_netaudio.model import HEOS, OutputBackend, Receiver
from mpr_netaudio.server import StreamServer


# ---------------------------------------------------------------------------
# Denon / Marantz HEOS (raw HEOS CLI over TCP 1255)
# ---------------------------------------------------------------------------

class HeosBackend(OutputBackend):
    """Denon/Marantz AVRs via the HEOS CLI protocol (newline-delimited JSON over
    TCP 1255). This is the reliable control path for these AVRs: AirPlay 2 to them
    needs ALAC (pyatv is PCM-only) and their DLNA MediaRenderer serves intermittently,
    but HEOS 'browse/play_stream' with our HTTP stream URL plays reliably and exposes
    volume/mute. Verified against HEOS-capable AVRs."""

    protocol = HEOS
    HEOS_PORT = 1255
    AVR_CONTROL_PORT = 23

    def __init__(self, stream: "StreamServer") -> None:
        super().__init__(stream)
        self._pid: Optional[int] = None
        self._avr_port_open: bool = False
        self._ev_reader: Optional[asyncio.StreamReader] = None
        self._ev_writer: Optional[asyncio.StreamWriter] = None

    async def _close_event_stream(self) -> None:
        writer, self._ev_writer, self._ev_reader = self._ev_writer, None, None
        if writer is not None:
            writer.close()
            try:
                await writer.wait_closed()
            except Exception:
                pass

    async def _open_event_stream(self, host: Optional[str]) -> None:
        await self._close_event_stream()
        if not host:
            return
        try:
            reader, writer = await asyncio.wait_for(
                asyncio.open_connection(host, self.HEOS_PORT), timeout=2.0)
            writer.write(b"heos://system/register_for_change_events?enable=on\r\n")
            await writer.drain()
            await asyncio.wait_for(reader.readline(), timeout=1.5)
            self._ev_reader, self._ev_writer = reader, writer
        except Exception:
            await self._close_event_stream()

    async def _avr_query(self, host: Optional[str], cmd: bytes, timeout: float = 0.3) -> str:
        """Best-effort Denon/Marantz AVR ASCII status query on TCP 23 (returns '' if unsupported/blocked)."""
        if not host:
            return ""
        try:
            reader, writer = await asyncio.wait_for(
                asyncio.open_connection(host, self.AVR_CONTROL_PORT), timeout=timeout)
        except Exception:
            return ""
        try:
            writer.write(cmd)
            await writer.drain()
            raw = await asyncio.wait_for(reader.readuntil(b"\r"), timeout=timeout)
            return raw.decode("ascii", "replace").strip()
        except Exception:
            return ""
        finally:
            writer.close()
            try:
                await writer.wait_closed()
            except Exception:
                pass

    async def _command(self, host: str, command: str, timeout: float = 5.0) -> str:
        """Open a short-lived HEOS CLI connection, send one command, and return the completed JSON line."""
        reader, writer = await asyncio.wait_for(
            asyncio.open_connection(host, self.HEOS_PORT), timeout=timeout)
        last_line = ""
        deadline = asyncio.get_running_loop().time() + timeout
        try:
            writer.write((command + "\r\n").encode())
            await writer.drain()
            while True:
                remaining = deadline - asyncio.get_running_loop().time()
                if remaining <= 0:
                    break
                try:
                    raw = await asyncio.wait_for(reader.readline(), timeout=remaining)
                except asyncio.TimeoutError:
                    break
                if not raw:
                    break
                line = raw.decode("utf-8", "replace").strip()
                if not line:
                    continue
                last_line = line
                try:
                    parsed = json.loads(line)
                    heos_meta = parsed.get("heos") if isinstance(parsed, dict) else None
                    msg = str((heos_meta or {}).get("message") or "").lower()
                    if "command under process" in msg:
                        continue
                    if isinstance(heos_meta, dict) and "result" in heos_meta:
                        return line
                except ValueError:
                    if '"result"' in line and "command under process" not in line.lower():
                        return line
            return last_line
        finally:
            writer.close()
            try:
                await writer.wait_closed()
            except Exception:
                pass

    async def discover(self, timeout: float, hosts: Optional[list[str]] = None) -> list[Receiver]:
        """Find all HEOS players across every responsive HEOS host in `hosts`."""
        if not hosts:
            return []
        sem = asyncio.Semaphore(128)

        async def _probe(host: str) -> Optional[str]:
            async with sem:
                if await _port_open(host, self.HEOS_PORT, timeout=0.3):
                    return host
            return None

        live = [h for h in await asyncio.gather(*[_probe(h) for h in hosts]) if h is not None]
        if not live:
            return []

        async def _query(host: str) -> list[Receiver]:
            try:
                resp = await self._command(host, "heos://player/get_players", timeout=min(timeout, 5.0))
                if '"result": "success"' not in resp:
                    return []
                payload = json.loads(resp).get("payload", [])
            except Exception as exc:
                log(f"HEOS get_players {host} failed: {exc}", level="warn")
                return []
            out: list[Receiver] = []
            for p in payload:
                pid, ip = p.get("pid"), p.get("ip")
                if pid is None or not ip:
                    continue
                out.append(Receiver(
                    id=f"heos:{pid}", name=p.get("name") or "HEOS player",
                    protocol=HEOS, model=p.get("model"), host=ip, port=self.HEOS_PORT,
                    available=True, volume_supported=True, handle=pid,
                ))
            return out

        groups = await asyncio.gather(*[_query(h) for h in live], return_exceptions=True)
        by_id: dict[str, Receiver] = {}
        for res in groups:
            if isinstance(res, list):
                for recv in res:
                    by_id.setdefault(recv.id, recv)
        return list(by_id.values())

    async def connect(self, receiver: Receiver) -> None:
        self._pid = receiver.handle if isinstance(receiver.handle, int) \
            else int(receiver.id.split(":", 1)[1])
        pw = await self._avr_query(receiver.host, b"PW?\r")
        self._avr_port_open = bool(pw)
        await self._command(receiver.host, "heos://system/register_for_change_events?enable=on")
        try:
            resp = await self._command(receiver.host, f"heos://player/get_volume?pid={self._pid}")
            m = re.search(r"level=(\d+)", resp)
            if m:
                receiver.volume = max(0.0, min(1.0, int(m.group(1)) / 100.0))
        except Exception:
            pass
        try:
            await self._command(receiver.host, f"heos://player/set_play_state?pid={self._pid}&state=stop", timeout=1.5)
        except Exception:
            pass

    async def start_stream(self, receiver: Receiver) -> None:
        if self._pid is None:
            await self.connect(receiver)
        await self._open_event_stream(receiver.host)
        url = self.stream.playback_url()
        resp = await self._command(
            receiver.host,
            f"heos://browse/play_stream?pid={self._pid}&url={url}")
        if '"result": "success"' not in resp:
            await self._close_event_stream()
            raise RuntimeError(f"HEOS refused the stream: {resp[:160]}")

    async def wait_until_playing(self, receiver: Receiver, timeout: float) -> Optional[float]:
        if self._pid is None or not receiver.host:
            return None
        deadline = time.monotonic() + max(0.5, timeout)
        play_at: Optional[float] = None
        pid_tag = f"pid={self._pid}"
        try:
            while time.monotonic() < deadline:
                if self._ev_reader is not None:
                    try:
                        raw = await asyncio.wait_for(
                            self._ev_reader.readline(),
                            timeout=min(0.25, max(0.02, deadline - time.monotonic())),
                        )
                        line = raw.decode("utf-8", "replace")
                        if pid_tag in line and "state=play" in line:
                            play_at = time.monotonic()
                            break
                        if raw:
                            continue
                    except asyncio.TimeoutError:
                        pass
                try:
                    resp = await self._command(
                        receiver.host,
                        f"heos://player/get_play_state?pid={self._pid}",
                        timeout=min(1.5, max(0.25, deadline - time.monotonic())),
                    )
                    if "state=play" in resp:
                        play_at = time.monotonic()
                        break
                except Exception:
                    pass
                if self._ev_reader is None:
                    await asyncio.sleep(0.15)
        finally:
            await self._close_event_stream()

        if self._avr_port_open:
            while time.monotonic() < deadline:
                pw = await self._avr_query(receiver.host, b"PW?\r", timeout=0.25)
                si = await self._avr_query(receiver.host, b"SI?\r", timeout=0.25)
                if (not pw or "PWON" in pw) and (not si or si == "SINET"):
                    break
                await asyncio.sleep(0.2)
                play_at = time.monotonic()
        return play_at or time.monotonic()

    async def set_volume(self, receiver: Receiver, level: float) -> None:
        if self._pid is None:
            return
        lvl = int(round(max(0.0, min(1.0, level)) * 100))
        resp = await self._command(
            receiver.host, f"heos://player/set_volume?pid={self._pid}&level={lvl}")
        if resp and '"result": "fail"' in resp:
            raise RuntimeError(f"HEOS volume refused: {resp[:160]}")
        receiver.volume = lvl / 100.0

    async def seek(self, receiver: Receiver, position: float) -> None:
        if self._pid is None:
            return
        ms = int(max(0.0, position) * 1000)
        # HEOS seeks within the current media by millisecond position.
        await self._command(
            receiver.host,
            f"heos://player/set_play_position?pid={self._pid}&position={ms}")

    async def transport(self, receiver: Receiver, action: str) -> None:
        if self._pid is None:
            return
        state = {"pause": "pause", "resume": "play", "stop": "stop"}.get(action)
        if not state:
            return
        await self._command(
            receiver.host,
            f"heos://player/set_play_state?pid={self._pid}&state={state}")

    async def position(self, receiver: Receiver):
        if self._pid is None:
            return None
        try:
            resp = await self._command(
                receiver.host,
                f"heos://player/get_now_playing_media?pid={self._pid}")
            # Progress arrives as an async event; parse cur_pos/duration if present.
            m = re.search(r"cur_pos=(\d+)&duration=(\d+)", resp)
            if m:
                return int(m.group(1)) / 1000.0, int(m.group(2)) / 1000.0
        except Exception:
            pass
        return None

    async def release(self, receiver: Receiver) -> None:
        await self._close_event_stream()
        pid, self._pid = self._pid, None
        if pid is None:
            return
        try:
            await self._command(
                receiver.host, f"heos://player/set_play_state?pid={pid}&state=stop")
        except Exception:
            pass
