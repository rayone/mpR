from __future__ import annotations

import asyncio
import json
import os
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import AsyncMock, patch

_SRC = Path(__file__).resolve().parents[1] / "src"
if str(_SRC) not in sys.path:
    sys.path.insert(0, str(_SRC))

from mpr_netaudio.backends.heos import HeosBackend  # noqa: E402
from mpr_netaudio.controller import Controller  # noqa: E402
from mpr_netaudio.model import HEOS, OutputBackend, Receiver  # noqa: E402
from mpr_netaudio.protocol_io import set_emit_sink  # noqa: E402


class _FakeReader:
    def __init__(self, lines: list[bytes]) -> None:
        self._lines = list(lines)

    async def readline(self) -> bytes:
        return self._lines.pop(0) if self._lines else b""


class _FakeWriter:
    def __init__(self) -> None:
        self.written = bytearray()
        self.closed = False

    def write(self, data: bytes) -> None:
        self.written += data

    async def drain(self) -> None:
        return None

    def close(self) -> None:
        self.closed = True

    async def wait_closed(self) -> None:
        return None


class StreamRTests(unittest.IsolatedAsyncioTestCase):
    async def test_heos_skips_command_under_process(self) -> None:
        interim = json.dumps({"heos": {"command": "player/get_players", "message": "command under process"}}).encode() + b"\n"
        final = json.dumps({"heos": {"command": "player/get_players", "result": "success"}, "payload": []}).encode() + b"\n"
        reader = _FakeReader([interim, final])
        writer = _FakeWriter()

        backend = HeosBackend(stream=None)  # type: ignore[arg-type]
        with patch("asyncio.open_connection", new=AsyncMock(return_value=(reader, writer))):
            out = await backend._command("192.0.2.21", "heos://player/get_players", timeout=2.0)

        self.assertIn('"result": "success"', out)
        self.assertNotIn("command under process", out)

    async def test_heos_discover_queries_all_hosts(self) -> None:
        backend = HeosBackend(stream=None)  # type: ignore[arg-type]
        responses = {
            "192.0.2.21": json.dumps({
                "heos": {"result": "success"},
                "payload": [{"pid": 101, "name": "Living Room AVR", "model": "AVR-1", "ip": "192.0.2.21"}],
            }),
            "192.0.2.22": json.dumps({
                "heos": {"result": "success"},
                "payload": [{"pid": 202, "name": "Studio AVR", "model": "AVR-2", "ip": "192.0.2.22"}],
            }),
        }

        async def fake_cmd(host: str, cmd: str, timeout: float = 5.0) -> str:
            return responses[host]

        with patch("mpr_netaudio.backends.heos._port_open", new=AsyncMock(return_value=True)), \
             patch.object(backend, "_command", side_effect=fake_cmd):
            found = await backend.discover(2.0, hosts=["192.0.2.21", "192.0.2.22"])

        names = {r.name for r in found}
        self.assertEqual(names, {"Living Room AVR", "Studio AVR"})

    async def test_play_file_none_skips_reactivate_on_live_pcm(self) -> None:
        loop = asyncio.get_running_loop()
        with tempfile.TemporaryDirectory() as tmp:
            os.environ["MPR_HOME"] = tmp
            ctrl = Controller(loop)
            ctrl.active = Receiver(id="heos:1", name="Living Room AVR", protocol=HEOS, host="192.0.2.21")
            ctrl.active_backend = OutputBackend(ctrl.stream)
            reactivate = AsyncMock()
            ctrl._reactivate = reactivate  # type: ignore[method-assign]

            ctrl.stream.set_file(None)
            await ctrl.play_file(None, "Track 1")
            reactivate.assert_not_awaited()

            ctrl.stream.set_file("/tmp/song.mp3")
            await ctrl.play_file(None, "Track 2")
            reactivate.assert_awaited_once()

    async def test_discover_emits_discover_done_even_on_backend_failure(self) -> None:
        loop = asyncio.get_running_loop()
        events: list[tuple[str, dict]] = []
        set_emit_sink(lambda ev, pl: events.append((ev, pl)))
        try:
            with tempfile.TemporaryDirectory() as tmp:
                os.environ["MPR_HOME"] = tmp
                ctrl = Controller(loop)
                ctrl.backends = {HEOS: AsyncMock()}
                ctrl.backends[HEOS].protocol = HEOS
                ctrl.backends[HEOS].discover = AsyncMock(side_effect=RuntimeError("boom"))
                await ctrl._discover(1.0)
        finally:
            set_emit_sink(None)

        self.assertIn("discover_done", [e for e, _ in events])

    async def test_cache_round_trip_keeps_handle_and_friendly_error(self) -> None:
        loop = asyncio.get_running_loop()
        with tempfile.TemporaryDirectory() as tmp:
            os.environ["MPR_HOME"] = tmp
            ctrl = Controller(loop)
            ctrl.receivers = {
                "dlna:abc": Receiver(id="dlna:abc", name="AVR-1", protocol="dlna", host="192.0.2.21",
                                     volume_supported=True, handle="http://192.0.2.21:60006/upnp/desc.xml"),
                "heos:42": Receiver(id="heos:42", name="AVR-2", protocol=HEOS, host="192.0.2.22",
                                    volume_supported=True, handle=42),
            }
            ctrl.save_cache()

            ctrl2 = Controller(loop)
            set_emit_sink(lambda _ev, _pl: None)
            try:
                ctrl2.load_cache()
            finally:
                set_emit_sink(None)

            self.assertEqual(ctrl2.receivers["dlna:abc"].handle, "http://192.0.2.21:60006/upnp/desc.xml")
            self.assertEqual(ctrl2.receivers["heos:42"].handle, 42)
            msg = ctrl2._friendly_error("Living Room AVR", OSError("ClientOSError(54, 'Connection reset by peer')"))
            self.assertEqual(msg, "Living Room AVR closed the connection. Make sure it is awake and try again.")

    def test_plugin_default_port_is_45655(self) -> None:
        plugin_src = (_SRC / "plugin.py").read_text(encoding="utf-8")
        self.assertIn('os.environ.setdefault("MPR_NETAUDIO_PORT", "45655")', plugin_src)
        self.assertNotIn("45656", plugin_src)

    async def test_select_waits_for_live_progress_and_errors_if_unpulled(self) -> None:
        loop = asyncio.get_running_loop()
        events: list[tuple[str, dict]] = []
        set_emit_sink(lambda ev, pl: events.append((ev, pl)))
        try:
            with tempfile.TemporaryDirectory() as tmp:
                os.environ["MPR_HOME"] = tmp
                ctrl = Controller(loop)
                ctrl.SELECT_VERIFY_SECONDS = 0.05
                recv = Receiver(id="heos:1", name="Living Room AVR", protocol=HEOS, host="192.0.2.21", port=1255)
                ctrl.receivers = {recv.id: recv}
                backend = AsyncMock()
                backend.connect = AsyncMock()
                backend.start_stream = AsyncMock()
                backend.release = AsyncMock()
                ctrl.backends[HEOS] = backend

                # Never pulls /stream.wav -> must fail with error, never emit streaming.
                ctrl.stream.wait_for_live_progress = AsyncMock(return_value=False)  # type: ignore[method-assign]
                await ctrl.select(recv.id, None, "Track")
                states = [p["state"] for e, p in events if e == "status"]
                self.assertNotIn("streaming", states)
                self.assertEqual(states[-1], "error")
                errs = [p["message"] for e, p in events if e == "error"]
                self.assertTrue(any("did not connect" in m for m in errs))

                # Pulls /stream.wav -> transitions from connecting to streaming.
                events.clear()
                ctrl.stream.wait_for_live_progress = AsyncMock(return_value=True)  # type: ignore[method-assign]
                await ctrl.select(recv.id, None, "Track")
                states = [p["state"] for e, p in events if e == "status"]
                self.assertIn("connecting", states)
                self.assertEqual(states[-1], "streaming")
                await ctrl.stop(publish=False)
        finally:
            set_emit_sink(None)

    async def test_discover_does_not_overwrite_active_status(self) -> None:
        loop = asyncio.get_running_loop()
        events: list[tuple[str, dict]] = []
        set_emit_sink(lambda ev, pl: events.append((ev, pl)))
        try:
            with tempfile.TemporaryDirectory() as tmp:
                os.environ["MPR_HOME"] = tmp
                ctrl = Controller(loop)
                recv = Receiver(id="heos:1", name="Living Room AVR", protocol=HEOS, host="192.0.2.21", port=1255)
                ctrl.active = recv
                ctrl.state = "connecting"
                ctrl.backends = {HEOS: AsyncMock()}
                ctrl.backends[HEOS].protocol = HEOS
                ctrl.backends[HEOS].discover = AsyncMock(return_value=[recv])
                await ctrl._discover(0.5)
                statuses = [p for e, p in events if e == "status"]
                self.assertEqual(statuses, [])
        finally:
            set_emit_sink(None)

    def test_24bit_wav_header_is_frame_aligned(self) -> None:
        import struct
        from mpr_netaudio.pcm import FeedFormat, _wav_header, aligned_stream_size
        fmt = FeedFormat(sample_rate=48000, channels=2, bits=24)
        self.assertEqual(fmt.block_align, 6)
        self.assertEqual(fmt.byte_rate, 288000)
        total = aligned_stream_size(fmt)
        self.assertEqual((total - 44) % 6, 0)
        hdr = _wav_header(fmt)
        self.assertEqual(len(hdr), 44)
        self.assertEqual(struct.unpack_from("<IHHIIHH", hdr, 16), (16, 1, 2, 48000, 288000, 6, 24))
        data_size = struct.unpack_from("<I", hdr, 40)[0]
        self.assertEqual(data_size % 6, 0)

    async def test_24bit_stream_no_silence_on_100ms_tap_and_unaligned_tcp(self) -> None:
        import struct
        from mpr_netaudio.server import StreamServer
        os.environ["MPR_NETAUDIO_PORT"] = "0"
        srv = StreamServer(asyncio.get_running_loop())
        await srv.start()
        writers = []
        try:
            srv.set_format(48000, 2, 24)
            reader, http_writer = await asyncio.open_connection("127.0.0.1", srv.http_port)
            writers.append(http_writer)
            http_writer.write(b"GET /stream.wav HTTP/1.1\r\nHost: localhost\r\n\r\n")
            await http_writer.drain()
            headers = await asyncio.wait_for(reader.readuntil(b"\r\n\r\n"), 3)
            self.assertIn(b"200 OK", headers)
            hdr = await asyncio.wait_for(reader.readexactly(44), 3)
            self.assertEqual(struct.unpack_from("<H", hdr, 34)[0], 24)

            _, ingress = await asyncio.open_connection("127.0.0.1", srv.feed_port)
            writers.append(ingress)
            # Send three 100 ms 24-bit stereo chunks separated by 100 ms (matching AVAudioNode tap cadence),
            # split across unaligned TCP fragments (5 bytes then remainder) to test carry alignment.
            chunk = b"\x01\x02\x03\x04\x05\x06" * 4800
            expected = chunk * 3
            for i in range(3):
                if i > 0:
                    await asyncio.sleep(0.10)
                ingress.write(chunk[:5])
                await ingress.drain()
                await asyncio.sleep(0.01)
                ingress.write(chunk[5:])
                await ingress.drain()
            got = await asyncio.wait_for(reader.readexactly(len(expected)), 3)
            self.assertEqual(got, expected)
        finally:
            for w in writers:
                w.close()
            await srv.stop()

    async def test_24bit_range_resume_preserves_frame_alignment(self) -> None:
        from mpr_netaudio.server import StreamServer
        os.environ["MPR_NETAUDIO_PORT"] = "0"
        srv = StreamServer(asyncio.get_running_loop())
        await srv.start()
        writers = []
        try:
            srv.set_format(48000, 2, 24)
            reader, http_writer = await asyncio.open_connection("127.0.0.1", srv.http_port)
            writers.append(http_writer)
            http_writer.write(b"GET /stream.wav HTTP/1.1\r\nHost: localhost\r\nRange: bytes=4096-\r\n\r\n")
            await http_writer.drain()
            headers = await asyncio.wait_for(reader.readuntil(b"\r\n\r\n"), 3)
            self.assertIn(b"206 Partial Content", headers)

            _, ingress = await asyncio.open_connection("127.0.0.1", srv.feed_port)
            writers.append(ingress)
            pattern = b"\x11\x22\x33\x44\x55\x66" * 100
            ingress.write(pattern)
            await ingress.drain()

            got = await asyncio.wait_for(reader.readexactly(4 + len(pattern)), 3)
            self.assertEqual(got[:4], b"\x00" * 4)
            self.assertEqual(got[4:], pattern)
        finally:
            for w in writers:
                w.close()
            await srv.stop()

    async def test_live_seek_flushes_without_restarting_stream(self) -> None:
        loop = asyncio.get_running_loop()
        with tempfile.TemporaryDirectory() as tmp:
            os.environ["MPR_HOME"] = tmp
            ctrl = Controller(loop)
            recv = Receiver(id="heos:1", name="Living Room AVR", protocol=HEOS, host="192.0.2.21", port=1255)
            backend = AsyncMock()
            backend.start_stream = AsyncMock()
            ctrl.active = recv
            ctrl.active_backend = backend
            ctrl.stream.set_file(None)
            ctrl.stream.buffer.append(b"\x01\x02\x03\x04\x05\x06" * 100)
            before_total = ctrl.stream.buffer.total_bytes()
            await ctrl.seek(12.5, token=7)
            backend.start_stream.assert_not_awaited()
            data, _ = ctrl.stream.buffer.read_from(0, timeout=0.01)
            self.assertEqual(data, b"")
            self.assertEqual(ctrl.stream.buffer.total_bytes(), before_total)

    async def test_idle_timeout_paces_realtime_silence(self) -> None:
        from mpr_netaudio.server import StreamServer
        os.environ["MPR_NETAUDIO_PORT"] = "0"
        srv = StreamServer(asyncio.get_running_loop())
        await srv.start()
        writers = []
        try:
            srv.set_format(48000, 2, 24)
            self.assertFalse(srv.has_live_clients())
            reader, http_writer = await asyncio.open_connection("127.0.0.1", srv.http_port)
            writers.append(http_writer)
            http_writer.write(b"GET /stream.wav HTTP/1.1\r\nHost: localhost\r\n\r\n")
            await http_writer.drain()
            await asyncio.wait_for(reader.readuntil(b"\r\n\r\n"), 3)
            await asyncio.wait_for(reader.readexactly(44), 3)

            # Wait for the idle silence flush; verify >= 0.2 s of 24-bit/48 kHz stereo zero bytes arrived.
            want = int(0.2 * 48000 * 6)
            chunk = await asyncio.wait_for(reader.readexactly(want), 2.0)
            self.assertEqual(len(chunk) % 6, 0)
            self.assertEqual(chunk, b"\x00" * want)
            self.assertTrue(srv.has_live_clients())
        finally:
            for w in writers:
                w.close()
            await srv.stop()

    async def test_steady_live_progress_waits_for_sustained_drain(self) -> None:
        from mpr_netaudio.server import StreamServer
        os.environ["MPR_NETAUDIO_PORT"] = "0"
        srv = StreamServer(asyncio.get_running_loop())
        await srv.start()
        writers = []
        try:
            srv.set_format(8000, 2, 16)
            t0 = asyncio.get_running_loop().time()
            import time as _time
            since = _time.monotonic()
            reader, http_writer = await asyncio.open_connection("127.0.0.1", srv.http_port)
            writers.append(http_writer)
            http_writer.write(b"GET /stream.wav HTTP/1.1\r\nHost: localhost\r\n\r\n")
            await http_writer.drain()
            await asyncio.wait_for(reader.readuntil(b"\r\n\r\n"), 2)
            await asyncio.wait_for(reader.readexactly(44), 2)

            # Simulate a receiver that buffers 0.85 s rapidly before entering PLAYING, then drains at 1.0x.
            async def _drain_consumer() -> float:
                prebuffer = int(0.85 * srv.fmt.byte_rate)
                got = 0
                while got < prebuffer:
                    part = await reader.read(4096)
                    if not part:
                        break
                    got += len(part)
                play_started = _time.monotonic()
                post = int(0.35 * srv.fmt.byte_rate)
                after = 0
                while after < post:
                    part = await reader.read(1024)
                    if not part:
                        break
                    after += len(part)
                return play_started

            consumer = asyncio.create_task(_drain_consumer())
            await asyncio.sleep(0.90)
            play_at = since + 0.85
            ok = await srv.wait_for_live_progress(since, 4.0, steady=True, play_started_at=play_at)
            await consumer
            self.assertTrue(ok)
            self.assertGreater(srv.measured_lead, 0.65)
            self.assertLess(srv.measured_lead, 1.15)
        finally:
            for w in writers:
                w.close()
            await srv.stop()

    async def test_cast_probe_hosts_uses_http_8008_identity(self) -> None:
        from mpr_netaudio.backends.cast import CastBackend
        backend = CastBackend(stream=None)  # type: ignore[arg-type]

        async def fake_port_open(host: str, port: int, timeout: float = 0.35) -> bool:
            return host == "192.0.2.46" and port == 8009

        async def fake_fetch(host: str):
            if host == "192.0.2.46":
                return ("00000000-0000-4000-8000-000000000001", "Living Room TV", "Cast TV 4K")
            return None

        with patch("mpr_netaudio.backends.cast._port_open", side_effect=fake_port_open), \
             patch.object(CastBackend, "_fetch_cast_http_info", side_effect=fake_fetch):
            found = await backend._probe_hosts(["192.0.2.41", "192.0.2.46"])

        self.assertEqual(len(found), 1)
        self.assertEqual(found[0].id, "cast:00000000-0000-4000-8000-000000000001")
        self.assertEqual(found[0].name, "Living Room TV")
        self.assertEqual(found[0].model, "Cast TV 4K")
        self.assertEqual(found[0].host, "192.0.2.46")


if __name__ == "__main__":
    unittest.main()
