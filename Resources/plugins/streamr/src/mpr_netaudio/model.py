from __future__ import annotations

from dataclasses import dataclass, field, asdict
from typing import Optional

from mpr_netaudio.server import StreamServer


# ===========================================================================
# Receiver model
# ===========================================================================

AIRPLAY = "airplay"
DLNA = "dlna"
CAST = "cast"
HEOS = "heos"

PROTOCOL_LABELS = {AIRPLAY: "AirPlay", DLNA: "DLNA", CAST: "Google Cast",
                   HEOS: "HEOS"}


@dataclass
class Receiver:
    """A discovered network output. ``available`` means discovered and reachable;
    it does NOT by itself mean streaming will succeed — that is only known once a
    ``select`` actually connects and the backend validates playback support."""

    id: str                      # stable per-protocol identity (uuid / identifier / host)
    name: str
    protocol: str                # AIRPLAY | DLNA | CAST
    model: Optional[str] = None
    host: Optional[str] = None
    port: Optional[int] = None
    available: bool = True
    volume: Optional[float] = None       # 0..1, None if unknown/unsupported
    volume_supported: bool = False
    # Backend-specific handle kept out of the wire payload.
    handle: object = field(default=None, repr=False, compare=False)

    def wire(self) -> dict:
        d = asdict(self)
        d.pop("handle", None)
        d["protocol_label"] = PROTOCOL_LABELS.get(self.protocol, self.protocol)
        return d


# ===========================================================================
# Backend interface
# ===========================================================================

class OutputBackend:
    """Shared interface every protocol backend implements. Adding a new output
    (e.g. Sonos) means implementing this and registering it in ``BACKENDS``."""

    protocol = "base"

    def __init__(self, stream: "StreamServer") -> None:
        self.stream = stream

    async def discover(self, timeout: float, hosts: Optional[list[str]] = None) -> list[Receiver]:
        """Return receivers found within ``timeout`` seconds.

        ``hosts`` is an optional list of explicit IP addresses to probe directly
        (unicast), used to reach receivers on other VLANs/subnets that multicast
        discovery cannot see. Backends combine multicast results with unicast probes.
        """
        raise NotImplementedError

    async def connect(self, receiver: Receiver) -> None:
        """Establish a connection to the receiver. Raise on failure."""
        raise NotImplementedError

    async def start_stream(self, receiver: Receiver) -> None:
        """Begin continuous playback of the app's audio on the receiver."""
        raise NotImplementedError

    async def wait_until_playing(self, receiver: Receiver, timeout: float) -> Optional[float]:
        """Wait until the receiver enters active playback and return that monotonic timestamp (or None)."""
        return None

    async def set_volume(self, receiver: Receiver, level: float) -> None:
        """Set volume 0..1 where supported; no-op otherwise."""
        return None

    async def seek(self, receiver: Receiver, position: float) -> None:
        """Seek to ``position`` seconds where the protocol supports it; no-op else."""
        return None

    async def transport(self, receiver: Receiver, action: str) -> None:
        """pause / resume / stop on the receiver where supported."""
        return None

    async def position(self, receiver: Receiver) -> Optional[tuple[float, float]]:
        """Return (current_seconds, duration_seconds) where supported, else None."""
        return None

    async def release(self, receiver: Receiver) -> None:
        """Stop playback and release the connection. Must be idempotent."""
        return None
