from __future__ import annotations

import asyncio
import ipaddress
import json
import os
import time
from typing import Optional

from mpr_netaudio.protocol_io import MAX_SCAN_HOSTS, emit, log, parse_ip_ranges
from mpr_netaudio.model import AIRPLAY, CAST, DLNA, HEOS, OutputBackend, PROTOCOL_LABELS, Receiver
from mpr_netaudio.registry import BACKENDS
from mpr_netaudio.server import StreamServer


# ===========================================================================
# Controller
# ===========================================================================

class Controller:
    """Owns discovery, the active backend/receiver, status, and reconnection."""

    MAX_RECONNECT = 3
    RECONNECT_BACKOFF = [1.0, 2.0, 4.0]
    # How long a play/resume waits for the receiver to accept freshly written live audio
    # before treating the session as dead. A healthy receiver drains within one 0.25 s
    # chunk.
    LIVE_VERIFY_SECONDS = 2.5
    # How long initial select waits for the receiver to power on, open /stream.wav, and drain steadily.
    SELECT_VERIFY_SECONDS = 16.0

    def __init__(self, loop: asyncio.AbstractEventLoop) -> None:
        self.loop = loop
        self.stream = StreamServer(loop)
        self.backends = {proto: cls(self.stream) for proto, cls in BACKENDS.items()}
        self.receivers: dict[str, Receiver] = {}
        self.active: Optional[Receiver] = None
        self.active_backend: Optional[OutputBackend] = None
        self.state = "idle"
        self.current_title: str = ""       # title of the track being cast
        self.stream_lead: float = 0.0      # measured receiver buffer lead in seconds
        self.scan_hosts: list[str] = []      # explicit unicast targets (cross-VLAN)
        self.scan_spec: str = ""             # raw user spec, for echoing back
        self._discover_task: Optional[asyncio.Task] = None
        self._monitor_task: Optional[asyncio.Task] = None
        # Subnets (as "192.168.1.0/24") where a receiver was seen before. They are scanned again on every pass, so receivers on
        # another VLAN come back without anyone typing a range. HEOS has no multicast discovery and is found only this way.
        self.known_subnets: set[str] = set()
        # Disk cache of the last-seen receivers so the UI can show the list instantly
        # on launch instead of waiting ~30-50s for a fresh cross-VLAN scan (point 1).
        home = os.environ.get("MPR_HOME") or os.path.expanduser("~/.mpR")
        self._cache_path = os.path.join(home, "netaudio-receivers.json")

    def load_cache(self) -> None:
        """Publish the cached receiver list immediately (marked from cache) so the user
        sees receivers at launch while a fresh scan runs in the background."""
        try:
            with open(self._cache_path) as f:
                data = json.load(f)
        except Exception:
            return
        cached: dict[str, Receiver] = {}
        for d in data.get("receivers", []):
            try:
                cached[d["id"]] = Receiver(
                    id=d["id"], name=d["name"], protocol=d["protocol"],
                    model=d.get("model"), host=d.get("host"), port=d.get("port"),
                    available=d.get("available", True),
                    volume_supported=d.get("volume_supported", False),
                    handle=d.get("handle"))
            except Exception:
                continue
        self.known_subnets.update(s for s in data.get("subnets", []) if isinstance(s, str))
        self._learn_subnets(d.get("host") for d in data.get("receivers", []) if isinstance(d, dict))
        if cached:
            self.receivers = cached
            self.publish_receivers()
            log(f"Loaded {len(cached)} receiver(s) from cache")

    def save_cache(self) -> None:
        try:
            os.makedirs(os.path.dirname(self._cache_path), exist_ok=True)
            entries = []
            for r in self.receivers.values():
                wire = r.wire()
                if isinstance(r.handle, (str, int)):
                    wire["handle"] = r.handle
                entries.append(wire)
            with open(self._cache_path, "w") as f:
                json.dump({"receivers": entries, "subnets": sorted(self.known_subnets)}, f)
        except Exception as exc:
            log(f"receiver cache save failed: {exc}", level="debug")

    def _learn_subnets(self, hosts) -> None:
        """Remembers the /24 around each private IPv4 receiver address."""
        for h in hosts:
            try:
                ip = ipaddress.ip_address(h)
            except (ValueError, TypeError):
                continue
            if ip.version == 4 and ip.is_private:
                self.known_subnets.add(str(ipaddress.ip_network(f"{ip}/24", strict=False)))

    def _hosts_to_scan(self) -> list[str]:
        """Known receiver hosts first, then user ranges, then remaining /24 subnet hosts up to the cap."""
        hosts: list[str] = []
        seen: set[str] = set()
        for candidate in [*(r.host for r in self.receivers.values() if r.host), *self.scan_hosts]:
            if candidate not in seen and len(hosts) < MAX_SCAN_HOSTS:
                seen.add(candidate)
                hosts.append(candidate)
        for cidr in sorted(self.known_subnets):
            for addr in ipaddress.ip_network(cidr).hosts():
                if len(hosts) >= MAX_SCAN_HOSTS:
                    return hosts
                ip = str(addr)
                if ip not in seen:
                    seen.add(ip)
                    hosts.append(ip)
        return hosts

    def set_scan_ranges(self, spec: str) -> None:
        self.scan_spec = spec or ""
        self.scan_hosts = parse_ip_ranges(self.scan_spec)
        if self.scan_hosts:
            log(f"Scan range set: {len(self.scan_hosts)} host(s) across VLANs")
        else:
            log("Scan range cleared; multicast (same-subnet) discovery only")

    # --- status ---------------------------------------------------------------
    def set_state(self, state: str, detail: str = "") -> None:
        self.state = state
        # Rich status so the player bar can show exactly what's casting: the receiver
        # name/model, the protocol in use, the track title, and volume. (UI point 5.)
        r = self.active
        emit("status", state=state,
             receiver_id=r.id if r else None,
             receiver_name=r.name if r else None,
             receiver_model=(r.model if r else None),
             protocol=(r.protocol if r else None),
             protocol_label=(PROTOCOL_LABELS.get(r.protocol, r.protocol) if r else None),
             host=(r.host if r else None),
             title=self.current_title,
             detail=detail,
             volume=r.volume if r else None,
             lead_seconds=round(self.stream_lead, 3) if (r and self.stream_lead > 0) else None)

    def publish_receivers(self) -> None:
        emit("receivers",
             receivers=[r.wire() for r in self.receivers.values()])

    # --- discovery ------------------------------------------------------------
    def discover(self, timeout: float = 5.0, force: bool = False) -> None:
        """Kick off a discovery pass as a background task. Never blocks the caller, so
        the command loop stays responsive to select/stop/volume while a scan (which can
        take tens of seconds across a /24) runs. If a scan is already in flight and
        ``force`` is set, it is superseded by a fresh one."""
        if self._discover_task and not self._discover_task.done():
            if not force:
                return
            self._discover_task.cancel()
        self._discover_task = asyncio.ensure_future(self._discover(timeout))

    async def _discover(self, timeout: float) -> None:
        hosts = self._hosts_to_scan()
        scope = (f"multicast + {len(hosts)} unicast host(s)" if hosts else "multicast (same subnet)")
        if not self.active:
            self.set_state(self.state, detail=f"Scanning for receivers ({scope})…")
        try:
            results = await asyncio.gather(
                *[self._safe_discover(b, timeout) for b in self.backends.values()],
                return_exceptions=True,
            )
            found: dict[str, Receiver] = {}
            for res in results:
                if isinstance(res, Exception):
                    log(f"discovery backend failed: {res}", level="warn")
                    continue
                for recv in res:
                    found[recv.id] = recv
            # Preserve the active receiver even if this scan round missed it, but mark it
            # unavailable so the UI can show it's gone without dropping the selection.
            if self.active and self.active.id not in found:
                self.active.available = False
                found[self.active.id] = self.active
            self.receivers = self._dedup_by_device(found)
            self._learn_subnets(r.host for r in self.receivers.values())
            self.publish_receivers()
            self.save_cache()
            log(f"Discovery complete: {len(self.receivers)} receiver(s)")
            if not self.active:
                n = len(self.receivers)
                self.set_state(self.state, detail=f"{n} receiver{'s' if n != 1 else ''} found")
        except asyncio.CancelledError:
            return
        finally:
            emit("discover_done")

    # A physical device can be discovered on several protocols (a Marantz shows up as
    # AirPlay + HEOS + sometimes DLNA; the Sony as Cast + DLNA). Only some of those
    # actually stream. Collapse duplicates by host, keeping the protocol most likely
    # to work so the UI never offers a receiver that silently fails.
    _PROTOCOL_PREFERENCE = {HEOS: 0, CAST: 1, DLNA: 2, AIRPLAY: 3}

    def _dedup_by_device(self, found: dict[str, Receiver]) -> dict[str, Receiver]:
        # Never collapse the active receiver away; keep whatever the user is using.
        active_id = self.active.id if self.active else None
        by_host: dict[str, Receiver] = {}
        passthrough: dict[str, Receiver] = {}
        for recv in found.values():
            if not recv.host:
                passthrough[recv.id] = recv
                continue
            best = by_host.get(recv.host)
            if best is None:
                by_host[recv.host] = recv
                continue
            # Prefer the active receiver, else the better-ranked protocol.
            if recv.id == active_id:
                by_host[recv.host] = recv
            elif best.id != active_id and (
                    self._PROTOCOL_PREFERENCE.get(recv.protocol, 9)
                    < self._PROTOCOL_PREFERENCE.get(best.protocol, 9)):
                by_host[recv.host] = recv
        result: dict[str, Receiver] = {}
        for recv in list(by_host.values()) + list(passthrough.values()):
            result[recv.id] = recv
        return result

    async def _safe_discover(self, backend: OutputBackend, timeout: float):
        try:
            return await asyncio.wait_for(
                backend.discover(timeout, hosts=self._hosts_to_scan() or None),
                timeout=max(timeout + 3.0, 10.0),
            )
        except Exception as exc:
            log(f"{backend.protocol} discovery error: {exc}", level="warn")
            return []

    @staticmethod
    def _friendly_error(name: str, exc: Exception) -> str:
        msg = str(exc)
        low = f"{type(exc).__name__} {msg}".lower()
        if "reset by peer" in low or "clientoserror" in low or "disconnected" in low:
            return f"{name} closed the connection. Make sure it is awake and try again."
        if "timeout" in low or isinstance(exc, (TimeoutError, asyncio.TimeoutError)):
            return f"Timed out connecting to {name}."
        if "refused" in low:
            return f"{name} refused the connection."
        return f"Streaming to {name} failed: {msg}"

    # --- selection / streaming ------------------------------------------------
    async def select(self, receiver_id: str, path: Optional[str] = None,
                     title: str = "") -> None:
        receiver = self.receivers.get(receiver_id)
        if receiver is None:
            emit("error", message=f"Unknown receiver {receiver_id}")
            return
        await self.stop(publish=False)
        self.active = receiver
        self.active_backend = self.backends[receiver.protocol]
        self.stream_lead = 0.0
        self.stream.measured_lead = 0.0
        if path:
            self.stream.set_file(path)
            self.current_title = title or os.path.basename(path)
        self.stream.buffer.flush()
        self.set_state("connecting", detail=f"Connecting to {receiver.name}…")
        log(f"[{receiver.protocol}] connect {receiver.name} @ {receiver.host}")
        last_exc: Optional[Exception] = None
        for attempt in range(2):
            try:
                await self.active_backend.connect(receiver)
                log(f"[{receiver.protocol}] connected; starting stream → {self.stream.playback_url()}")
                since = time.monotonic()
                deadline = since + self.SELECT_VERIFY_SECONDS
                await self.active_backend.start_stream(receiver)
                if self.stream._file_path is None:
                    self.set_state("connecting", detail=f"Starting {receiver.name}…")
                    play_at = await self.active_backend.wait_until_playing(
                        receiver, max(0.2, deadline - time.monotonic()))
                    if not await self.stream.wait_for_live_progress(
                            since, max(0.05, deadline - time.monotonic()),
                            steady=True, play_started_at=play_at):
                        raise RuntimeError(
                            f"{receiver.name} did not connect to {self.stream.wav_url()} "
                            f"(check firewall on port {self.stream.http_port})"
                        )
                    self.stream_lead = self.stream.measured_lead
                    self.stream.buffer.flush()
                last_exc = None
                break
            except Exception as exc:
                last_exc = exc
                if attempt == 0:
                    log(f"[{receiver.protocol}] initial connect failed ({exc}); retrying once", level="warn")
                    try:
                        await self.active_backend.release(receiver)
                    except Exception:
                        pass
                    await asyncio.sleep(0.25)
        if last_exc is not None:
            friendly = self._friendly_error(receiver.name, last_exc)
            self.set_state("error", detail=friendly)
            emit("error", message=friendly)
            self.active = None
            self.active_backend = None
            return
        self.set_state("streaming", detail=f"Streaming to {receiver.name}")
        self._start_monitor()

    async def play_file(self, path: Optional[str], title: str = "") -> None:
        """Change the track on the already-active receiver. Live-PCM transitions stay on the open stream."""
        was_file = self.stream._file_path is not None
        self.stream.set_file(path)
        self.current_title = title or (os.path.basename(path) if path else "")
        if self.active is None or self.active_backend is None:
            return
        if path is None and not was_file:
            self.set_state(self.state, detail=f"Streaming to {self.active.name}")
            return
        log(f"[{self.active.protocol}] play_file → {self.stream.playback_url()}")
        await self._reactivate()

    async def _reactivate(self, verify_live: bool = False) -> None:
        """Restart the stream on the existing session. If that throws (stale session,
        e.g. renderer slept) or, with ``verify_live``, the receiver still does not pull
        the live stream, rebuild the pipeline (release → connect → start_stream) once,
        the same as re-selecting the receiver. Ends in ``streaming`` or ``error``."""
        receiver, backend = self.active, self.active_backend
        if receiver is None or backend is None:
            return
        try:
            since = time.monotonic()
            await backend.start_stream(receiver)
            if verify_live and not await self.stream.wait_for_live_progress(
                    since, self.LIVE_VERIFY_SECONDS):
                raise RuntimeError("receiver did not pull the restarted stream")
            self.set_state("streaming", detail=f"Streaming to {receiver.name}")
            return
        except Exception as exc:
            log(f"[{receiver.protocol}] stream restart failed on existing session "
                f"({exc}); reactivating pipeline", level="warn")
        self.set_state("connecting", detail=f"Reconnecting to {receiver.name}…")
        try:
            await backend.release(receiver)
        except Exception as rel_exc:
            log(f"[{receiver.protocol}] release before retry failed: {rel_exc}", level="warn")
        try:
            await backend.connect(receiver)
            await backend.start_stream(receiver)
            self.set_state("streaming", detail=f"Streaming to {receiver.name}")
        except Exception as exc2:
            self.set_state("error", detail=f"Playback failed: {exc2}")
            emit("error", message=f"Could not play on {receiver.name}: {exc2}")

    async def ensure_playing(self) -> None:
        """Make the active receiver play and verify audio actually reaches it.

        Receivers drop an idle session on their own (Cast/DLNA media session times out,
        a renderer sleeps) while their control ports stay open, so a plain resume
        "succeeds" and nothing plays. For the live tap stream we resume, then wait for
        the receiver to accept freshly written audio; if it doesn't, the session is
        restarted (and rebuilt if needed). A healthy paused session is only resumed."""
        receiver, backend = self.active, self.active_backend
        if receiver is None or backend is None:
            return
        # connecting/reconnecting: select or the monitor already owns the session.
        if self.state not in ("streaming", "paused"):
            return
        since = time.monotonic()
        if self.state == "paused":
            try:
                await backend.transport(receiver, "resume")
            except Exception as exc:
                log(f"[{receiver.protocol}] resume failed: {exc}", level="warn")
        live = self.stream._file_path is None
        if live and not await self.stream.wait_for_live_progress(
                since, self.LIVE_VERIFY_SECONDS):
            log(f"[{receiver.protocol}] {receiver.name} is not pulling the stream; "
                f"restarting session", level="warn")
            await self._reactivate(verify_live=True)
        else:
            self.set_state("streaming", detail=f"Streaming to {receiver.name}")
        # The monitor exits while paused; restart it so reconnection works again.
        if self.state == "streaming":
            self._start_monitor()

    async def seek(self, position: float, token: int = 0) -> None:
        """Seek the active session. For a file-backed receiver this is a native seek.
        For a LIVE tap stream there is no seekable media on the receiver: the engine
        has already moved the tapped PCM, so we flush the bounded buffer (discard
        stale pre-seek samples) and restart the receiver session so it pulls fresh
        audio from the new position. Emits seek_ack(token) on completion."""
        if self.active is None or self.active_backend is None:
            emit("seek_ack", token=token)
            return
        is_live = self.stream._file_path is None
        try:
            if is_live:
                # Discard stale pre-seek samples in place; restarting start_stream on every skip makes HEOS drop playback.
                self.stream.buffer.flush()
            else:
                await self.active_backend.seek(self.active, position)
        except Exception as exc:
            log(f"seek failed: {exc}", level="warn")
        emit("seek_ack", token=token)

    async def transport(self, action: str) -> None:
        """pause / resume / stop on the active remote session. Resume verifies the
        stream and reactivates it if the receiver dropped it (``ensure_playing``)."""
        if self.active is None or self.active_backend is None:
            return
        if action == "resume":
            await self.ensure_playing()
            return
        try:
            if action == "pause" and self.stream._file_path is None:
                self.stream.buffer.flush()
            await self.active_backend.transport(self.active, action)
            if action == "pause":
                self.set_state("paused", detail=f"Paused on {self.active.name}")
        except Exception as exc:
            log(f"transport {action} failed: {exc}", level="warn")

    def _start_monitor(self) -> None:
        if self._monitor_task and not self._monitor_task.done():
            self._monitor_task.cancel()
        self._monitor_task = asyncio.ensure_future(self._monitor())

    async def _monitor(self) -> None:
        """Watch the active receiver; attempt bounded reconnection on failure."""
        attempt = 0
        while self.active is not None and self.state == "streaming":
            await asyncio.sleep(3.0)
            if self.active is None:
                return
            alive = await self._check_alive()
            if alive and self.stream._file_path is None:
                alive = self.stream.has_live_clients()
            if alive:
                attempt = 0
                continue
            if attempt >= self.MAX_RECONNECT:
                self.set_state("error",
                               detail=f"Lost {self.active.name}; giving up after "
                                      f"{self.MAX_RECONNECT} attempts")
                await self.stop()
                return
            backoff = self.RECONNECT_BACKOFF[min(attempt, len(self.RECONNECT_BACKOFF) - 1)]
            attempt += 1
            self.set_state("reconnecting",
                           detail=f"Reconnecting to {self.active.name} "
                                  f"(attempt {attempt}/{self.MAX_RECONNECT})…")
            await asyncio.sleep(backoff)
            try:
                await self.active_backend.release(self.active)
                await self.active_backend.connect(self.active)
                await self.active_backend.start_stream(self.active)
                self.set_state("streaming", detail=f"Reconnected to {self.active.name}")
                attempt = 0
            except Exception as exc:
                log(f"reconnect attempt {attempt} failed: {exc}", level="warn")

    async def _check_alive(self) -> bool:
        if self.active is None or self.active_backend is None:
            return False
        host = self.active.host
        if not host:
            return True  # can't probe; assume alive
        # Probe a protocol-appropriate port. A None/Cast-default port was making DLNA
        # and AirPlay sessions look dead every cycle, causing a reconnect flap.
        port = self._probe_port()
        if port is None:
            return True
        try:
            fut = asyncio.open_connection(host, port)
            _, writer = await asyncio.wait_for(fut, timeout=2.0)
            writer.close()
            try:
                await writer.wait_closed()
            except Exception:
                pass
            return True
        except Exception:
            return False

    def _probe_port(self) -> Optional[int]:
        """The TCP port that indicates the active receiver is still reachable."""
        r = self.active
        if r is None:
            return None
        if r.protocol == CAST:
            return r.port or 8009
        if r.protocol == AIRPLAY:
            return r.port or 7000
        if r.protocol == HEOS:
            return r.port or 1255
        if r.protocol == DLNA:
            # Use the port from the device description URL (the handle), e.g. 60006 for
            # HEOS/Marantz. Fall back to the explicit port or skip probing.
            if isinstance(r.handle, str) and r.handle.startswith("http"):
                try:
                    from urllib.parse import urlparse
                    p = urlparse(r.handle).port
                    if p:
                        return p
                except Exception:
                    pass
            return r.port
        return r.port

    async def set_volume(self, level: float) -> None:
        if self.active is None or self.active_backend is None:
            return
        try:
            await self.active_backend.set_volume(self.active, level)
            self.set_state(self.state, detail=f"Volume {int(round(level * 100))}%")
        except Exception as exc:
            log(f"set volume failed: {exc}", level="warn")
            emit("error", message=f"Could not set volume on {self.active.name}: {self._friendly_error(self.active.name, exc)}")

    async def stop(self, publish: bool = True) -> None:
        if self._monitor_task:
            self._monitor_task.cancel()
            self._monitor_task = None
        if self.active and self.active_backend:
            try:
                await self.active_backend.release(self.active)
            except Exception as exc:
                log(f"release failed: {exc}", level="warn")
        self.active = None
        self.active_backend = None
        if publish:
            self.set_state("stopped", detail="Output stopped")

    async def shutdown(self) -> None:
        if self._discover_task and not self._discover_task.done():
            self._discover_task.cancel()
            try:
                await self._discover_task
            except asyncio.CancelledError:
                pass
        self._discover_task = None
        await self.stop(publish=False)
        await self.stream.stop()
