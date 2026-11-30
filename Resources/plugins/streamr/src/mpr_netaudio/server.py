from __future__ import annotations

import asyncio
import os
import re
from dataclasses import dataclass, field
import socket
import threading
import time
from typing import Optional

from mpr_netaudio.protocol_io import emit, log
from mpr_netaudio.pcm import FeedFormat, PcmBuffer, _wav_header, aligned_stream_size

_SO_NWRITE = 0x1024  # Darwin XNU: unacknowledged bytes in kernel TCP send buffer


@dataclass
class _ClientMetrics:
    opened_at: float
    last_drain_at: float
    written_bytes: int = 0
    acked_bytes: int = 0
    history: list[tuple[float, int, int]] = field(default_factory=list)  # (time, acked, written)


class StreamServer:
    """Owns the PCM ingress socket and an aiohttp server exposing ``/stream.wav``.

    DLNA and Cast receivers pull this URL. AirPlay is pointed at the same URL via
    pyatv. The URL host is the machine's LAN IP so receivers on the network can reach
    it (loopback would not be routable from the device)."""

    def __init__(self, loop: asyncio.AbstractEventLoop) -> None:
        self.loop = loop
        self.fmt = FeedFormat()
        self.buffer = PcmBuffer(max_seconds=3.0, fmt=self.fmt)
        # Pin the HTTP stream port so a firewall rule (e.g. OPNsense allowing the IoT
        # VLAN to reach this Mac) stays valid across launches. Overridable via env.
        try:
            self.preferred_port = int(os.environ.get("MPR_NETAUDIO_PORT", "45655"))
        except ValueError:
            self.preferred_port = 45655
        self.http_port = 0
        self.feed_port = 0
        self._http_server: Optional[asyncio.AbstractServer] = None
        self._silence_cache: dict[int, bytes] = {}
        self._feed_thread: Optional[threading.Thread] = None
        self._feed_server: Optional[socket.socket] = None
        self._stop = threading.Event()
        from concurrent.futures import ThreadPoolExecutor
        self._io_pool = ThreadPoolExecutor(max_workers=8, thread_name_prefix="stream-io")
        # When set, the stream endpoint serves this file (file-based casting) instead
        # of the live PCM tap. This is the primary path: it plays an actual track at
        # full rate so the receiver never underruns, and local playback can be stopped.
        self._file_path: Optional[str] = None
        self._file_mime: str = "audio/mpeg"
        self._file_token: int = 0  # bumped per file so stale stream URLs 404
        # Live /stream clients: token -> per-client drain and byte telemetry used to
        # verify active playback and measure each receiver's actual stream buffer depth.
        self._live_clients: dict[object, float] = {}
        self._client_metrics: dict[object, _ClientMetrics] = {}
        self.measured_lead: float = 0.0

    @staticmethod
    def _unacked_send_bytes(sock: Optional[socket.socket]) -> int:
        if sock is None:
            return 0
        try:
            return max(0, int(sock.getsockopt(socket.SOL_SOCKET, _SO_NWRITE)))
        except OSError:
            return 0

    # --- LAN address discovery ------------------------------------------------
    @staticmethod
    def lan_ip() -> str:
        s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        try:
            # No packets are actually sent; this just picks the default-route iface.
            s.connect(("8.8.8.8", 80))
            return s.getsockname()[0]
        except Exception:
            return "127.0.0.1"
        finally:
            s.close()

    def wav_url(self) -> str:
        return f"http://{self.lan_ip()}:{self.http_port}/stream.wav"

    # --- file-based casting ---------------------------------------------------
    _MIME_BY_EXT = {
        ".mp3": "audio/mpeg", ".m4a": "audio/mp4", ".aac": "audio/aac",
        ".flac": "audio/flac", ".wav": "audio/wav", ".ogg": "audio/ogg",
    }

    def set_file(self, path: Optional[str]) -> None:
        """Serve ``path`` at /track from now on, or clear it. Bumps a token so a new
        selection invalidates any previous stream URL the receiver might retry."""
        self._file_path = path
        self._file_token += 1
        if path:
            import os as _os
            ext = _os.path.splitext(path)[1].lower()
            self._file_mime = self._MIME_BY_EXT.get(ext, "audio/mpeg")

    def file_url(self) -> str:
        return (f"http://{self.lan_ip()}:{self.http_port}"
                f"/track{self._file_token}{self._current_ext()}")

    def _current_ext(self) -> str:
        if not self._file_path:
            return ""
        import os as _os
        return _os.path.splitext(self._file_path)[1].lower()

    def file_didl(self, title: str) -> str:
        url = self.file_url()
        safe = (title.replace("&", "&amp;").replace("<", "&lt;")
                .replace(">", "&gt;"))
        return (
            '<DIDL-Lite xmlns="urn:schemas-upnp-org:metadata-1-0/DIDL-Lite/" '
            'xmlns:dc="http://purl.org/dc/elements/1.1/" '
            'xmlns:upnp="urn:schemas-upnp-org:metadata-1-0/upnp/">'
            '<item id="0" parentID="0" restricted="1">'
            f'<dc:title>{safe}</dc:title>'
            '<upnp:class>object.item.audioItem.musicTrack</upnp:class>'
            f'<res protocolInfo="http-get:*:{self._file_mime}:*">{url}</res>'
            '</item></DIDL-Lite>'
        )

    def didl_metadata(self) -> str:
        """Minimal DIDL-Lite so DLNA renderers accept the stream."""
        url = self.wav_url()
        return (
            '<DIDL-Lite xmlns="urn:schemas-upnp-org:metadata-1-0/DIDL-Lite/" '
            'xmlns:dc="http://purl.org/dc/elements/1.1/" '
            'xmlns:upnp="urn:schemas-upnp-org:metadata-1-0/upnp/">'
            '<item id="0" parentID="0" restricted="1">'
            '<dc:title>mpR</dc:title>'
            '<upnp:class>object.item.audioItem.musicTrack</upnp:class>'
            f'<res protocolInfo="http-get:*:audio/wav:*">{url}</res>'
            '</item></DIDL-Lite>'
        )

    # --- unified playback URL/metadata ---------------------------------------
    def playback_url(self) -> str:
        """The URL a receiver should play: the selected file if one is set (primary,
        full-rate file casting), otherwise the live PCM tap stream (fallback)."""
        return self.file_url() if self._file_path else self.wav_url()

    def playback_mime(self) -> str:
        return self._file_mime if self._file_path else "audio/wav"

    def playback_didl(self, title: str = "mpR") -> str:
        return self.file_didl(title) if self._file_path else self.didl_metadata()

    # --- feed socket (producer) ----------------------------------------------
    def set_format(self, sample_rate: int, channels: int, bits: int = 24) -> None:
        # Update format in place; never swap or close the buffer, so a format change
        # cannot tear the feed connection out from under a connected producer.
        self.fmt = FeedFormat(sample_rate=sample_rate, channels=channels, bits=bits)
        self.buffer.set_format(self.fmt)

    def _run_feed_server(self) -> None:
        srv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        srv.bind(("127.0.0.1", 0))
        srv.listen(1)
        self.feed_port = srv.getsockname()[1]
        self._feed_server = srv
        srv.settimeout(1.0)
        log(f"PCM feed listening on 127.0.0.1:{self.feed_port}")
        while not self._stop.is_set():
            try:
                conn, _ = srv.accept()
            except socket.timeout:
                continue
            except OSError:
                break
            with conn:
                try:
                    conn.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
                except OSError:
                    pass
                conn.settimeout(2.0)
                carry = b""
                while not self._stop.is_set():
                    try:
                        data = conn.recv(16384)
                    except socket.timeout:
                        continue
                    except OSError:
                        break
                    if not data:
                        break
                    chunk = carry + data
                    align = max(1, self.fmt.block_align)
                    usable = (len(chunk) // align) * align
                    if usable:
                        self.buffer.append(chunk[:usable])
                    carry = chunk[usable:]

    async def start(self) -> None:
        # Start the feed socket thread.
        self._feed_thread = threading.Thread(
            target=self._run_feed_server, name="pcm-feed", daemon=True)
        self._feed_thread.start()
        # Wait briefly for the port to be assigned.
        for _ in range(50):
            if self.feed_port:
                break
            await asyncio.sleep(0.02)

        # Raw asyncio HTTP server rather than aiohttp. aiohttp insists on chunked
        # transfer encoding for an unbounded StreamResponse, and HEOS/Marantz cannot
        # parse chunked audio (verified: it connects, reports duration=0, and stops).
        # A plain close-delimited HTTP/1.0-style response - exactly what
        # `python -m http.server` sent for the WAV that played - is what works, so we
        # write the response bytes ourselves with full control over framing.
        server = None
        for port in (self.preferred_port, 0):
            try:
                server = await asyncio.start_server(
                    self._handle_http_client, "0.0.0.0", port, reuse_address=True)
                break
            except OSError as exc:
                log(f"stream port {port} unavailable ({exc}); trying fallback",
                    level="warn")
        if server is None:
            raise RuntimeError("could not bind HTTP stream server")
        self._http_server = server
        self.http_port = server.sockets[0].getsockname()[1]
        log(f"HTTP stream on {self.wav_url()}")

    async def _handle_http_client(self, reader: asyncio.StreamReader,
                                  writer: asyncio.StreamWriter) -> None:
        """Serve one receiver's GET /stream.wav as a close-delimited audio/wav body."""
        try:
            sock = writer.get_extra_info("socket")
            if sock is not None:
                try:
                    sock.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
                    # Small kernel TCP send buffer (~56 ms at 24-bit/48 kHz) for fine-grained drain telemetry.
                    sock.setsockopt(socket.SOL_SOCKET, socket.SO_SNDBUF, 16384)
                except OSError:
                    pass
            # Read the request line + headers (bounded against unbounded allocations/lines).
            try:
                request_line = await asyncio.wait_for(reader.readline(), timeout=5)
            except asyncio.TimeoutError:
                writer.close(); return
            if not request_line or len(request_line) > 4096:
                writer.close(); return
            headers = {}
            header_bytes = 0
            header_count = 0
            while True:
                line = await asyncio.wait_for(reader.readline(), timeout=5)
                if line in (b"\r\n", b"\n", b""):
                    break
                header_bytes += len(line)
                header_count += 1
                if header_count > 64 or header_bytes > 16384:
                    writer.write(b"HTTP/1.1 431 Request Header Fields Too Large\r\n"
                                 b"Content-Length: 0\r\nConnection: close\r\n\r\n")
                    await writer.drain(); writer.close(); return
                if b":" in line:
                    k, _, v = line.partition(b":")
                    headers[k.strip().lower()] = v.strip()
            parts = request_line.split()
            method = parts[0] if parts else b"GET"
            path = parts[1] if len(parts) >= 2 else b""

            # Handshake logging (point 5): record every request a receiver makes to the
            # stream server, including Range probes, so the console shows the full
            # client<->server conversation.
            peer = writer.get_extra_info("peername")
            peer_s = f"{peer[0]}:{peer[1]}" if peer else "?"
            rng_hdr = headers.get(b"range", b"-").decode("latin1", "replace")
            ua = headers.get(b"user-agent", b"").decode("latin1", "replace")
            log(f"HTTP {method.decode('latin1','replace')} "
                f"{path.decode('latin1','replace')} from {peer_s} "
                f"Range={rng_hdr}" + (f" UA={ua}" if ua else ""),
                level="debug")

            # Range header (shared by both the file and live-stream paths).
            start, end = 0, None
            invalid_range = False
            rng = headers.get(b"range")
            if rng:
                m = re.match(rb"^bytes=(\d+)-(\d*)$", rng.strip())
                if m:
                    start = int(m.group(1))
                    end = int(m.group(2)) if m.group(2) else None
                    if end is not None and end < start:
                        invalid_range = True
                else:
                    invalid_range = True

            # File-based casting: /track<token><ext> serves only the currently selected
            # audio file with matching token, so stale or unauthenticated requests 404.
            if path.startswith(b"/track"):
                expected = f"/track{self._file_token}".encode("latin1")
                clean_path = path.split(b"?", 1)[0]
                if not self._file_path or not (clean_path == expected or clean_path.startswith(expected + b".")):
                    writer.write(b"HTTP/1.1 404 Not Found\r\n"
                                 b"Content-Length: 0\r\nConnection: close\r\n\r\n")
                    await writer.drain(); writer.close(); return
                if invalid_range:
                    writer.write(b"HTTP/1.1 416 Range Not Satisfiable\r\n"
                                 b"Content-Length: 0\r\nConnection: close\r\n\r\n")
                    await writer.drain(); writer.close(); return
                await self._serve_file(method, start, end, writer)
                return

            if not path.startswith(b"/stream"):
                writer.write(b"HTTP/1.1 404 Not Found\r\n"
                             b"Content-Length: 0\r\nConnection: close\r\n\r\n")
                await writer.drain(); writer.close(); return

            stream_size = aligned_stream_size(self.fmt)
            if invalid_range or (rng and start >= stream_size):
                writer.write(f"HTTP/1.1 416 Range Not Satisfiable\r\nContent-Range: bytes */{stream_size}\r\n"
                             f"Content-Length: 0\r\nConnection: close\r\n\r\n".encode("latin1"))
                await writer.drain(); writer.close(); return

            common = (
                "Content-Type: audio/wav\r\n"
                "Accept-Ranges: bytes\r\n"
                "Cache-Control: no-cache, no-store\r\n"
                "Connection: close\r\n"
                "transferMode.dlna.org: Streaming\r\n"
                "contentFeatures.dlna.org: "
                "DLNA.ORG_OP=01;DLNA.ORG_CI=0;DLNA.ORG_FLAGS="
                "01700000000000000000000000000000\r\n"
            )
            if rng:
                eff_end = min(end, stream_size - 1) if end is not None else stream_size - 1
                head = (
                    f"HTTP/1.1 206 Partial Content\r\n"
                    f"Content-Range: bytes {start}-{eff_end}/{stream_size}\r\n"
                    f"Content-Length: {eff_end - start + 1}\r\n" + common + "\r\n"
                ).encode("latin1")
            else:
                eff_end = None
                head = (
                    f"HTTP/1.1 200 OK\r\n"
                    f"Content-Length: {stream_size}\r\n" + common + "\r\n"
                ).encode("latin1")
            writer.write(head)
            if method == b"HEAD":
                await writer.drain(); writer.close(); return

            # Small bounded probe read: answer quickly near the live edge with header + tail/silence.
            if eff_end is not None and (eff_end - start + 1) <= 4 * 1024 * 1024:
                n = eff_end - start + 1
                header = _wav_header(self.fmt)
                align = max(1, self.fmt.block_align)
                edge = max(0, ((self.buffer.total_bytes() - min(n, 16384)) // align) * align)
                tail, _ = await self.loop.run_in_executor(self._io_pool, self.buffer.read_from, edge, 0.05)
                if start < 44:
                    prefix = header[start:]
                else:
                    rem = (start - 44) % align
                    pad = (align - rem) % align
                    prefix = b"\x00" * pad
                payload = prefix + tail
                if len(payload) >= n:
                    payload = payload[:n]
                else:
                    payload = payload + b"\x00" * (n - len(payload))
                writer.write(payload)
                await writer.drain(); writer.close(); return

            # Full stream. The WAV header counts as the first 44 bytes of the body, so
            # only send it when the device is requesting from byte 0.
            align = max(1, self.fmt.block_align)
            if start < 44:
                writer.write(_wav_header(self.fmt)[start:])
            else:
                pad = (align - ((start - 44) % align)) % align
                if pad:
                    writer.write(b"\x00" * pad)
            await writer.drain()

            client = object()
            now0 = time.monotonic()
            metrics = _ClientMetrics(opened_at=now0, last_drain_at=now0)
            self._client_metrics[client] = metrics
            try:
                prefill = int(0.04 * self.fmt.byte_rate)
                cursor = max(0, ((self.buffer.total_bytes() - prefill) // align) * align)
                tick = 0.02
                idle_detect = 0.13
                in_silence = False
                next_silence_at = now0 + idle_detect
                last_clock_emit = now0
                while not self._stop.is_set():
                    target_lead = self.measured_lead if self.measured_lead > 0 else 1.2
                    max_lag = int((target_lead + 0.9) * self.fmt.byte_rate)
                    total = self.buffer.total_bytes()
                    if total - cursor > max_lag:
                        cursor = max(0, ((total - int(target_lead * self.fmt.byte_rate)) // align) * align)
                    wait = max(0.004, min(tick, next_silence_at - time.monotonic())) if in_silence else idle_detect
                    t_wait = time.monotonic()
                    data, cursor = await self.loop.run_in_executor(
                        self._io_pool, self.buffer.read_from, cursor, wait)
                    if not data:
                        # Engine paused/connecting: switch to 20 ms real-time silence ticks without catch-up bursts.
                        now_pre = time.monotonic()
                        dur = tick if in_silence else min(max(now_pre - t_wait, tick), idle_detect)
                        data = self._silence(dur)
                        in_silence = True
                        next_silence_at = max(next_silence_at + tick, now_pre) if dur == tick else (now_pre + tick)
                    else:
                        in_silence = False
                        next_silence_at = time.monotonic() + idle_detect
                    writer.write(data)
                    await writer.drain()
                    now = time.monotonic()
                    metrics.written_bytes += len(data)
                    unacked = self._unacked_send_bytes(sock)
                    metrics.acked_bytes = max(metrics.acked_bytes, metrics.written_bytes - unacked)
                    metrics.last_drain_at = now
                    metrics.history.append((now, metrics.acked_bytes, metrics.written_bytes))
                    if len(metrics.history) > 300:
                        del metrics.history[:len(metrics.history) - 240]
                    self._live_clients[client] = now
                    if not in_silence and (now - last_clock_emit) >= 1.0:
                        last_clock_emit = now
                        buf_frames = max(0, (self.buffer.total_bytes() - cursor) // align)
                        emit("clock",
                             acked_frames=metrics.acked_bytes // align,
                             buffer_frames=buf_frames,
                             sample_rate=self.fmt.sample_rate)
            finally:
                self._live_clients.pop(client, None)
                self._client_metrics.pop(client, None)
        except (ConnectionResetError, BrokenPipeError, asyncio.CancelledError):
            pass
        except Exception as exc:
            log(f"stream client error: {exc}", level="warn")
        finally:
            try:
                writer.close()
            except Exception:
                pass

    def _estimate_client_lead(self, m: _ClientMetrics, now: float,
                              play_started_at: Optional[float]) -> Optional[float]:
        """Compute buffered seconds in the pipe once the client is draining steadily at ~1.0x."""
        hist = m.history
        if len(hist) < 4 or (now - m.last_drain_at) > 0.25:
            return None
        # Confirm steady real-time ACK progress across the latest >= 0.24 s window.
        t_end, ack_end, wr_end = hist[-1]
        win_idx = -1
        for idx in range(len(hist) - 2, -1, -1):
            if t_end - hist[idx][0] >= 0.24:
                win_idx = idx
                break
        if win_idx < 0:
            return None
        dt = t_end - hist[win_idx][0]
        rate = (ack_end - hist[win_idx][1]) / max(dt, 1e-3)
        if rate < 0.65 * self.fmt.byte_rate:
            return None
        # Find the start of uninterrupted draining (after any cold-boot TCP stall).
        valid_play = play_started_at if isinstance(play_started_at, (int, float)) else None
        t_clock = valid_play if valid_play is not None else hist[0][0]
        for idx in range(len(hist) - 1, 0, -1):
            gap = hist[idx][0] - hist[idx - 1][0]
            if gap > 0.18 and hist[idx][1] == hist[idx - 1][1]:
                t_clock = max(t_clock, hist[idx][0])
                break
        played_bytes = self.fmt.byte_rate * max(0.0, t_end - t_clock)
        pipe_sec = (wr_end - played_bytes) / max(1, self.fmt.byte_rate)
        return min(max(pipe_sec, 0.08), 6.0)

    async def wait_for_live_progress(self, since: float, timeout: float,
                                     steady: bool = False,
                                     play_started_at: Optional[float] = None) -> bool:
        """True once a live /stream client accepts audio written after ``since``.
        When ``steady`` is True, waits until real-time consumption is active and records
        ``self.measured_lead`` directly from that receiver's actual buffered bytes."""
        deadline = time.monotonic() + timeout
        while True:
            now = time.monotonic()
            if not steady:
                if any(t > since for t in self._live_clients.values()):
                    return True
            else:
                for client, t in list(self._live_clients.items()):
                    if t <= since:
                        continue
                    m = self._client_metrics.get(client)
                    if m is None:
                        continue
                    lead = self._estimate_client_lead(m, now, play_started_at)
                    if lead is not None:
                        self.measured_lead = lead
                        log(f"Measured stream buffer lead: {lead:.3f} s")
                        return True
            if now >= deadline:
                return False
            await asyncio.sleep(0.04)

    def has_live_clients(self) -> bool:
        return bool(self._live_clients)

    def _silence(self, seconds: float) -> bytes:
        frames = max(1, int(round(seconds * self.fmt.sample_rate)))
        n = frames * self.fmt.block_align
        buf = self._silence_cache.get(n)
        if buf is None:
            buf = b"\x00" * n
            self._silence_cache[n] = buf
        return buf

    async def _serve_file(self, method: bytes, start: int, end: Optional[int],
                          writer: asyncio.StreamWriter) -> None:
        """Serve the selected audio file with real HTTP Range support so the receiver
        gets a full-rate, seekable track (no underrun, no silence)."""
        import os as _os
        path = self._file_path
        if not path or not _os.path.isfile(path):
            writer.write(b"HTTP/1.1 404 Not Found\r\n"
                         b"Content-Length: 0\r\nConnection: close\r\n\r\n")
            await writer.drain(); writer.close(); return
        size = _os.path.getsize(path)
        if size == 0:
            writer.write(
                f"HTTP/1.1 200 OK\r\nContent-Type: {self._file_mime}\r\n"
                "Content-Length: 0\r\nAccept-Ranges: bytes\r\nConnection: close\r\n\r\n".encode("latin1")
            )
            await writer.drain(); writer.close(); return
        if end is None or end >= size:
            end = size - 1
        if start >= size or end < start:
            writer.write(
                f"HTTP/1.1 416 Range Not Satisfiable\r\nContent-Range: bytes */{size}\r\n"
                "Content-Length: 0\r\nConnection: close\r\n\r\n".encode("latin1")
            )
            await writer.drain(); writer.close(); return
        length = end - start + 1
        # Always answer Range requests as 206; plain GET as 200.
        is_partial = start != 0 or end != size - 1
        head = (
            f"HTTP/1.1 {'206 Partial Content' if is_partial else '200 OK'}\r\n"
            f"Content-Type: {self._file_mime}\r\n"
            f"Content-Length: {length}\r\n"
            "Accept-Ranges: bytes\r\n"
            "Connection: close\r\n"
            "transferMode.dlna.org: Streaming\r\n"
            f"contentFeatures.dlna.org: http-get:*:{self._file_mime}:"
            "DLNA.ORG_OP=01;DLNA.ORG_CI=0;DLNA.ORG_FLAGS="
            "01700000000000000000000000000000\r\n"
        )
        if is_partial:
            head += f"Content-Range: bytes {start}-{end}/{size}\r\n"
        head += "\r\n"
        writer.write(head.encode("latin1"))
        if method == b"HEAD":
            await writer.drain(); writer.close(); return
        try:
            sent = 0
            t0 = time.monotonic()
            last_report = t0
            with open(path, "rb") as f:
                f.seek(start)
                remaining = length
                while remaining > 0 and not self._stop.is_set():
                    chunk = await self.loop.run_in_executor(self._io_pool, f.read, min(65536, remaining))
                    if not chunk:
                        break
                    writer.write(chunk)
                    await writer.drain()
                    remaining -= len(chunk)
                    sent += len(chunk)
                    # Emit transfer stats ~1/s so the UI can show real throughput and
                    # progress (point 5): bytes sent, rate, and percent of the file.
                    now = time.monotonic()
                    if now - last_report >= 1.0:
                        elapsed = now - t0
                        rate = sent / elapsed if elapsed > 0 else 0
                        emit("stats",
                             bytes_sent=sent,
                             total_bytes=length,
                             bytes_per_sec=int(rate),
                             percent=round(100.0 * (length - remaining) / length, 1),
                             mime=self._file_mime)
                        last_report = now
            # Final stat on completion.
            elapsed = max(1e-6, time.monotonic() - t0)
            emit("stats", bytes_sent=sent, total_bytes=length,
                 bytes_per_sec=int(sent / elapsed), percent=100.0,
                 mime=self._file_mime)
            log(f"file served: {sent} bytes in {elapsed:.1f}s "
                f"({sent/elapsed/1024:.0f} KiB/s)")
        except (ConnectionResetError, BrokenPipeError, asyncio.CancelledError):
            pass
        except Exception as exc:
            log(f"file serve error: {exc}", level="warn")
        finally:
            try:
                writer.close()
            except Exception:
                pass

    async def stop(self) -> None:
        self._stop.set()
        self.buffer.close()
        if self._feed_server is not None:
            try:
                self._feed_server.close()
            except Exception:
                pass
        if self._http_server is not None:
            try:
                self._http_server.close()
                await self._http_server.wait_closed()
            except Exception:
                pass
        self._io_pool.shutdown(wait=False, cancel_futures=True)
