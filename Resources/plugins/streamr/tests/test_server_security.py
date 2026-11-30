"""Regression tests for streamR HTTP hardening and Controller task shutdown."""
from __future__ import annotations

import asyncio
from pathlib import Path
import sys
import tempfile
import unittest

_SRC = Path(__file__).resolve().parents[1] / "src"
sys.path.insert(0, str(_SRC))

from mpr_netaudio.server import StreamServer  # noqa: E402
from mpr_netaudio.controller import Controller  # noqa: E402


class StreamServerHardeningTests(unittest.TestCase):
    def test_http_bounds_and_controller_shutdown(self) -> None:
        async def run() -> None:
            loop = asyncio.get_running_loop()
            srv = StreamServer(loop)
            srv.preferred_port = 0
            await srv.start()
            try:
                # Empty file safety -> 200 Content-Length: 0
                with tempfile.NamedTemporaryFile(suffix=".mp3", delete=False) as tf:
                    empty_path = tf.name
                srv.set_file(empty_path)
                url_path = srv.file_url().split(f":{srv.http_port}", 1)[1]

                r1, w1 = await asyncio.open_connection("127.0.0.1", srv.http_port)
                w1.write(f"GET {url_path} HTTP/1.1\r\nHost: localhost\r\n\r\n".encode())
                await w1.drain()
                resp = await asyncio.wait_for(r1.read(1024), timeout=2.0)
                w1.close()
                self.assertIn(b"200 OK", resp)
                self.assertIn(b"Content-Length: 0", resp)

                # Invalid Range (end < start) -> 416
                Path(empty_path).write_bytes(b"0123456789")
                r2, w2 = await asyncio.open_connection("127.0.0.1", srv.http_port)
                w2.write(f"GET {url_path} HTTP/1.1\r\nHost: localhost\r\nRange: bytes=8-2\r\n\r\n".encode())
                await w2.drain()
                resp2 = await asyncio.wait_for(r2.read(1024), timeout=2.0)
                w2.close()
                self.assertIn(b"416 Range Not Satisfiable", resp2)

                # Oversized headers (> 64 headers) -> 431
                r3, w3 = await asyncio.open_connection("127.0.0.1", srv.http_port)
                hdrs = "".join(f"X-H-{i}: v\r\n" for i in range(70))
                w3.write(f"GET /stream.wav HTTP/1.1\r\n{hdrs}\r\n".encode())
                await w3.drain()
                resp3 = await asyncio.wait_for(r3.read(1024), timeout=2.0)
                w3.close()
                self.assertIn(b"431 Request Header Fields Too Large", resp3)
                Path(empty_path).unlink(missing_ok=True)
            finally:
                await srv.stop()

            # Controller shutdown cancels running discover task cleanly.
            ctrl = Controller(loop)
            ctrl._discover_task = asyncio.create_task(asyncio.sleep(30))
            await ctrl.shutdown()
            self.assertIsNone(ctrl._discover_task)

        asyncio.run(run())


if __name__ == "__main__":
    unittest.main()
