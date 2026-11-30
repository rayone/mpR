"""Actual mpR stream server on ephemeral loopback ports; no receiver discovery or file access.
A generated continuous two-tone handoff is forwarded through the TCP ingress to two HTTP listeners.
"""
import asyncio
import math
import os
import struct
import sys
from pathlib import Path

root = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(root / "worker"))
from mpr_netaudio.server import StreamServer

async def run():
    os.environ["MPR_NETAUDIO_PORT"] = "0"
    server = StreamServer(asyncio.get_running_loop())
    await server.start()
    writers = []
    try:
        server.set_format(48000, 2, 16)
        readers = []
        for _ in range(2):
            reader, writer = await asyncio.open_connection("127.0.0.1", server.http_port)
            writers.append(writer)
            writer.write(b"GET /stream.wav HTTP/1.1\r\nHost: localhost\r\n\r\n")
            await writer.drain()
            headers = await asyncio.wait_for(reader.readuntil(b"\r\n\r\n"), 3)
            assert b"200 OK" in headers and b"audio/wav" in headers
            header = await asyncio.wait_for(reader.readexactly(44), 3)
            assert header[:4] == b"RIFF" and struct.unpack_from("<I", header, 24)[0] == 48000
            readers.append(reader)
        _, ingress = await asyncio.open_connection("127.0.0.1", server.feed_port)
        writers.append(ingress)
        frames = 4800
        payload = bytearray()
        for n in range(frames):
            u = n / (frames - 1)
            value = int(10000 * (math.cos(math.pi * u / 2) * math.sin(2 * math.pi * 440 * n / 48000) +
                                 math.sin(math.pi * u / 2) * math.sin(2 * math.pi * 660 * n / 48000)))
            payload.extend(struct.pack("<hh", value, value))
        ingress.write(payload)
        await ingress.drain()
        received = await asyncio.gather(*(asyncio.wait_for(r.readexactly(len(payload)), 3) for r in readers))
        assert all(data == payload for data in received), "PCM order/continuity changed across HTTP listeners"
        print("PASS: TCP PCM feed reaches two concurrent HTTP listeners byte-for-byte across a handoff")
        server.buffer.flush()
        assert server._file_path is None, "live cast must never open a source file"
        print("PASS: live streaming is file-independent; seek flush preserves server identity")
    finally:
        for writer in writers:
            writer.close()
        await server.stop()
        server._io_pool.shutdown(wait=False)

asyncio.run(run())
