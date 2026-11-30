from __future__ import annotations

import asyncio
import time
from typing import Optional

from mpr_netaudio.protocol_io import _port_open, log
from mpr_netaudio.model import AIRPLAY, OutputBackend, Receiver
from mpr_netaudio.server import StreamServer


# ---------------------------------------------------------------------------
# AirPlay (pyatv)
# ---------------------------------------------------------------------------

class AirPlayBackend(OutputBackend):
    protocol = AIRPLAY

    def __init__(self, stream: "StreamServer") -> None:
        super().__init__(stream)
        self._atv = None  # connected pyatv interface

    async def discover(self, timeout: float, hosts: Optional[list[str]] = None) -> list[Receiver]:
        try:
            import pyatv
            import ipaddress as _ipaddr
        except ImportError:
            log("pyatv not installed; AirPlay discovery skipped", level="warn")
            return []
        loop = asyncio.get_running_loop()
        configs = {}

        # Multicast scan for same-subnet devices.
        try:
            for conf in await pyatv.scan(loop, timeout=timeout):
                configs[conf.identifier] = conf
        except Exception as exc:
            log(f"AirPlay multicast scan error: {exc}", level="warn")

        # Unicast scan for explicit hosts (other VLANs). pyatv.scan accepts a hosts
        # list, but its unicast path relies on the device answering unicast mDNS on
        # UDP 5353. Many AirPlay receivers (e.g. Marantz/Denon AVRs) do NOT answer
        # unicast mDNS, so pyatv.scan returns nothing even though AirPlay is up. We run
        # pyatv's scan first, then fall back to a direct /info probe on the AirPlay
        # port for any host pyatv missed.
        probe_identifiers: dict[str, Receiver] = {}
        if hosts:
            try:
                addrs = [_ipaddr.ip_address(h) for h in hosts]
                for conf in await pyatv.scan(loop, hosts=addrs, timeout=timeout):
                    configs[conf.identifier] = conf
            except Exception as exc:
                log(f"AirPlay unicast scan error: {exc}", level="warn")

            scanned_hosts = {str(c.address) for c in configs.values() if c.address}
            missing = [h for h in hosts if h not in scanned_hosts]
            sem = asyncio.Semaphore(16)

            async def _bounded_probe(host: str) -> Optional[Receiver]:
                async with sem:
                    return await self._probe_info(host)

            probes = await asyncio.gather(
                *[_bounded_probe(h) for h in missing], return_exceptions=True)
            for res in probes:
                if isinstance(res, Receiver):
                    probe_identifiers[res.id] = res

        receivers: list[Receiver] = []
        for conf in configs.values():
            # Only surface devices that actually expose an audio-streaming service.
            services = {s.protocol for s in conf.services}
            try:
                from pyatv.const import Protocol
                has_stream = Protocol.AirPlay in services or Protocol.RAOP in services
            except Exception:
                has_stream = True
            if not has_stream:
                continue
            model = None
            try:
                model = conf.device_info.model_str or (
                    conf.device_info.model.name if conf.device_info.model else None)
            except Exception:
                pass
            receivers.append(Receiver(
                id=f"airplay:{conf.identifier}",
                name=conf.name,
                protocol=AIRPLAY,
                model=model,
                host=str(conf.address) if conf.address else None,
                available=True,
                volume_supported=True,
                handle=conf,
            ))
        # Add probe-only receivers that pyatv didn't surface, de-duped by device id.
        known = {r.id for r in receivers}
        for recv in probe_identifiers.values():
            if recv.id not in known:
                receivers.append(recv)
        return receivers

    # AirPlay receiver ports, in priority order. 7000 is the modern AirPlay 2 port.
    _AIRPLAY_PORTS = [7000, 7100, 5000]

    async def _probe_info(self, host: str) -> Optional[Receiver]:
        """Directly query an AirPlay receiver's ``GET /info`` endpoint to identify it
        without relying on mDNS. Returns a Receiver if the host speaks AirPlay."""
        import plistlib
        for port in self._AIRPLAY_PORTS:
            if not await _port_open(host, port, timeout=0.5):
                continue
            try:
                reader, writer = await asyncio.wait_for(
                    asyncio.open_connection(host, port), timeout=3.0)
            except Exception:
                continue
            try:
                req = (f"GET /info HTTP/1.1\r\nHost: {host}\r\n"
                       f"User-Agent: AirPlay/1\r\nConnection: close\r\n\r\n")
                writer.write(req.encode())
                await writer.drain()
                data = b""
                while len(data) < 65536:
                    chunk = await asyncio.wait_for(reader.read(8192), timeout=3.0)
                    if not chunk:
                        break
                    data += chunk
            except Exception:
                try:
                    writer.close()
                except Exception:
                    pass
                continue
            try:
                writer.close()
            except Exception:
                pass
            if b"AirTunes" not in data and b"application/x-apple-binary-plist" not in data:
                continue
            try:
                body = data.split(b"\r\n\r\n", 1)[1]
                pl = plistlib.loads(body)
            except Exception:
                continue
            # A stable id: prefer the device's own pi/deviceID over the host address so
            # the selection survives a DHCP lease change.
            ident = pl.get("pi") or pl.get("deviceID") or f"host-{host}"
            return Receiver(
                id=f"airplay:{ident}",
                name=pl.get("name") or f"AirPlay {host}",
                protocol=AIRPLAY,
                model=pl.get("model"),
                host=host,
                port=port,
                available=True,
                volume_supported=True,
                handle=None,  # forces connect() to resolve via pyatv using host
            )
        return None

    async def connect(self, receiver: Receiver) -> None:
        import pyatv
        import ipaddress as _ipaddr
        loop = asyncio.get_running_loop()
        conf = receiver.handle
        if conf is None:
            # Resolve a fresh config. Prefer a host-targeted scan (works for devices
            # that don't answer unicast mDNS, which is how we found them via /info);
            # fall back to an identifier scan for mDNS-discovered devices.
            results = []
            if receiver.host:
                try:
                    results = await pyatv.scan(
                        loop, hosts=[_ipaddr.ip_address(receiver.host)], timeout=5.0)
                except Exception:
                    results = []
            if not results:
                ident = receiver.id.split(":", 1)[1]
                results = await pyatv.scan(loop, identifier=ident, timeout=5.0)
            if not results:
                raise RuntimeError("AirPlay device no longer reachable")
            conf = results[0]
            receiver.handle = conf
        self._atv = await pyatv.connect(conf, loop)

    async def start_stream(self, receiver: Receiver) -> None:
        if self._atv is None:
            await self.connect(receiver)
        # Point pyatv at the selected file (full-rate) or the live tap stream.
        url = self.stream.playback_url()
        await self._atv.stream.stream_file(url)

    async def wait_until_playing(self, receiver: Receiver, timeout: float) -> Optional[float]:
        return time.monotonic()

    async def set_volume(self, receiver: Receiver, level: float) -> None:
        if self._atv is None:
            return
        try:
            await self._atv.audio.set_volume(max(0.0, min(1.0, level)) * 100.0)
            receiver.volume = level
        except Exception as exc:
            log(f"AirPlay volume not supported: {exc}", level="warn")

    async def release(self, receiver: Receiver) -> None:
        atv, self._atv = self._atv, None
        if atv is not None:
            try:
                atv.close()
            except Exception:
                pass
