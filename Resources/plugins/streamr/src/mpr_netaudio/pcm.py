from __future__ import annotations

import threading
import time
from dataclasses import dataclass


# ===========================================================================
# PCM ingress + HTTP stream server
# ===========================================================================

@dataclass
class FeedFormat:
    sample_rate: int = 48000
    channels: int = 2
    bits: int = 24          # samples arriving from Swift are int24/int16 interleaved

    @property
    def block_align(self) -> int:
        return self.channels * (self.bits // 8)

    @property
    def byte_rate(self) -> int:
        return self.sample_rate * self.block_align


class PcmBuffer:
    """Thread-safe ring of recent PCM bytes fed by the Swift audio tap.

    The Swift AudioEngine opens a loopback TCP connection to ``feed_port`` and writes
    raw interleaved little-endian PCM. One producer (the feed socket), many consumers
    (one per active HTTP stream request). Each consumer gets a monotonically growing
    read cursor; we only retain a bounded tail so a slow/absent receiver cannot grow
    memory without limit.
    """

    def __init__(self, max_seconds: float, fmt: FeedFormat) -> None:
        self.fmt = fmt
        self._max_seconds = max_seconds
        self._lock = threading.Condition()
        self._chunks: list[bytes] = []
        self._base_offset = 0          # bytes discarded before _chunks[0]
        self._total = 0                # total bytes ever appended
        self._closed = False
        self._max_bytes = int(max_seconds * fmt.sample_rate
                              * fmt.channels * (fmt.bits // 8))

    def set_format(self, fmt: FeedFormat) -> None:
        """Update the format and recompute the byte budget in place. Does NOT swap the
        buffer object or drop the feed connection, so a format change can't break a
        live producer/consumer (which was a real bug when this replaced the object)."""
        with self._lock:
            self.fmt = fmt
            self._max_bytes = int(self._max_seconds * fmt.sample_rate
                                  * fmt.channels * (fmt.bits // 8))

    def total_bytes(self) -> int:
        with self._lock:
            return self._total

    def append(self, data: bytes) -> None:
        with self._lock:
            if self._closed:
                return
            self._chunks.append(data)
            self._total += len(data)
            # Trim the front to stay within the bounded tail.
            buffered = self._total - self._base_offset
            while buffered > self._max_bytes and len(self._chunks) > 1:
                dropped = self._chunks.pop(0)
                self._base_offset += len(dropped)
                buffered -= len(dropped)
            self._lock.notify_all()

    def read_from(self, cursor: int, timeout: float = 1.0) -> tuple[bytes, int]:
        """Return (bytes, new_cursor) at or after ``cursor``. Blocks up to ``timeout``
        for new data. If the consumer fell behind the retained tail, it is fast-
        forwarded to the oldest available byte (a glitch, but keeps the stream live)."""
        with self._lock:
            if cursor < self._base_offset:
                cursor = self._base_offset
            end = time.monotonic() + timeout
            while cursor >= self._total and not self._closed:
                remaining = end - time.monotonic()
                if remaining <= 0:
                    return b"", cursor
                self._lock.wait(remaining)
            if self._closed and cursor >= self._total:
                return b"", cursor
            # Assemble everything from cursor to the current end.
            out = bytearray()
            pos = self._base_offset
            for chunk in self._chunks:
                chunk_end = pos + len(chunk)
                if chunk_end <= cursor:
                    pos = chunk_end
                    continue
                start = max(0, cursor - pos)
                out += chunk[start:]
                pos = chunk_end
            return bytes(out), self._total

    def close(self) -> None:
        with self._lock:
            self._closed = True
            self._lock.notify_all()

    def flush(self) -> None:
        """Discard all queued audio and advance the base offset to 'now'. Used on seek:
        the engine has moved the tapped PCM, so stale pre-seek samples must be dropped.
        Consumers reading after a flush see only fresh post-seek audio."""
        with self._lock:
            self._chunks.clear()
            self._base_offset = self._total
            self._lock.notify_all()


# A fake file size for the live stream, kept BELOW 2^31. Many renderer firmwares
# (Marantz/HEOS, older smart TVs) compute file sizes with signed 32-bit math and
# reject anything >= 2^31 (it reads as negative), which makes them report duration=0
# and stop. This value and the Range-request handling are the hard-won recipe from
# the mirrorcast-macos project, confirmed against the same class of devices.
FAKE_STREAM_SIZE = 1_900_000_000


def aligned_stream_size(fmt: FeedFormat) -> int:
    """Return a <2^31 WAV file size whose data payload is an exact multiple of block_align."""
    align = max(1, fmt.block_align)
    data_bytes = ((FAKE_STREAM_SIZE - 44) // align) * align
    return 44 + data_bytes


def _wav_header(fmt: FeedFormat, data_size: int | None = None) -> bytes:
    """A streaming WAV header. The declared size is a large-but-finite value under 2^31
    so renderers treat it as a long playable file (not an endless/zero-length stream)
    without tripping signed-32-bit size math."""
    import struct
    if data_size is None:
        data_size = aligned_stream_size(fmt) - 44
    byte_rate = fmt.byte_rate
    block_align = fmt.block_align
    return b"".join([
        b"RIFF", struct.pack("<I", data_size + 36), b"WAVE",
        b"fmt ", struct.pack("<IHHIIHH", 16, 1, fmt.channels,
                             fmt.sample_rate, byte_rate, block_align, fmt.bits),
        b"data", struct.pack("<I", data_size),
    ])
