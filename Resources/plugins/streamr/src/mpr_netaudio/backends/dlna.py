from __future__ import annotations

import asyncio
import time
from typing import Optional

from mpr_netaudio.protocol_io import _port_open, log
from mpr_netaudio.model import DLNA, OutputBackend, Receiver
from mpr_netaudio.server import StreamServer


# ---------------------------------------------------------------------------
# DLNA / UPnP (async-upnp-client)
# ---------------------------------------------------------------------------

class DlnaBackend(OutputBackend):
    protocol = DLNA

    MEDIA_RENDERER = "urn:schemas-upnp-org:device:MediaRenderer:1"

    def __init__(self, stream: "StreamServer") -> None:
        super().__init__(stream)
        self._device = None
        self._profile = None
        self._requester = None

    async def discover(self, timeout: float, hosts: Optional[list[str]] = None) -> list[Receiver]:
        try:
            from async_upnp_client.search import async_search
            from async_upnp_client.utils import CaseInsensitiveDict  # noqa: F401
        except ImportError:
            log("async-upnp-client not installed; DLNA discovery skipped", level="warn")
            return []

        receivers: dict[str, Receiver] = {}

        async def _on_response(headers) -> None:
            location = headers.get("location") or headers.get("LOCATION")
            usn = headers.get("usn") or headers.get("USN") or location
            if not location or not usn:
                return
            udn = usn.split("::", 1)[0]
            if udn in receivers:
                return
            name, model, host, udn_desc = await self._describe(location)
            key = udn_desc or udn
            receivers[key] = Receiver(
                id=f"dlna:{key}",
                name=name or "DLNA Renderer",
                protocol=DLNA,
                model=model,
                host=host,
                available=True,
                volume_supported=True,
                handle=location,
            )

        # Multicast SSDP search for same-subnet renderers.
        try:
            await async_search(
                async_callback=_on_response,
                timeout=int(max(2, timeout)),
                search_target=self.MEDIA_RENDERER,
            )
        except Exception as exc:
            log(f"DLNA search error: {exc}", level="warn")

        # Unicast probing of explicit hosts (other VLANs). SSDP is multicast-only, so we
        # fetch the device description directly from the common UPnP description ports.
        if hosts:
            unicast = await self._probe_hosts(hosts, timeout)
            for recv in unicast:
                receivers.setdefault(recv.id, recv)

        return list(receivers.values())

    # Ports/paths commonly used to serve the UPnP root device description.
    # Ports commonly used to serve the UPnP root device description. 60006 and 8080 are
    # the Denon/Marantz HEOS description ports; AVRs nest a MediaRenderer under an
    # AiosDevice root served there.
    _DESC_PORTS = [60006, 8080, 8008, 49152, 49153, 49154, 1400, 80, 2869, 5000, 7676]
    _DESC_PATHS = [
        "/description.xml", "/dmr.xml", "/MediaRenderer.xml",
        "/upnp/desc/aios_device/aios_device.xml", "/rootDesc.xml",
        "/device/description.xml", "/",
    ]

    async def _probe_hosts(self, hosts: list[str], timeout: float) -> list[Receiver]:
        sem = asyncio.Semaphore(128)

        async def _probe(host: str) -> Optional[Receiver]:
            async with sem:
                open_ports = []
                for port in self._DESC_PORTS:
                    if await _port_open(host, port, timeout=0.25):
                        open_ports.append(port)
                for port in open_ports:
                    for path in self._DESC_PATHS:
                        location = f"http://{host}:{port}{path}"
                        name, model, dev_host, udn = await self._describe(
                            location, want_renderer=True)
                        if name:
                            return Receiver(
                                id=f"dlna:{udn or host}",
                                name=name,
                                protocol=DLNA,
                                model=model,
                                host=host,
                                available=True,
                                volume_supported=True,
                                handle=location,
                            )
                return None

        results = await asyncio.gather(*[_probe(h) for h in hosts],
                                       return_exceptions=True)
        return [res for res in results if isinstance(res, Receiver)]

    @staticmethod
    def _make_requester(timeout: int = 5):
        from async_upnp_client.aiohttp import AiohttpRequester
        return AiohttpRequester(timeout=timeout, http_headers={"Connection": "close"})

    @staticmethod
    async def _close_requester(requester) -> None:
        if requester is None:
            return
        try:
            async_close = getattr(requester, "async_close", None)
            if callable(async_close):
                await async_close()
                return
            session = getattr(requester, "_session", None)
            if session is not None and not getattr(session, "closed", True):
                await session.close()
        except Exception:
            pass

    async def _describe(self, location: str, want_renderer: bool = False):
        """Fetch the device description to get name, model, host, and UDN."""
        requester = None
        try:
            from async_upnp_client.client_factory import UpnpFactory
            requester = self._make_requester(timeout=4)
            factory = UpnpFactory(requester)
            device = await factory.async_create_device(location)
            if want_renderer and not self._has_media_renderer(device):
                return None, None, None, None
            host = None
            try:
                from urllib.parse import urlparse
                host = urlparse(location).hostname
            except Exception:
                pass
            udn = getattr(device, "udn", None)
            return device.friendly_name, device.model_name, host, udn
        except Exception:
            return None, None, None, None
        finally:
            await self._close_requester(requester)

    @staticmethod
    def _has_media_renderer(device) -> bool:
        """True if the device itself is a MediaRenderer or embeds one (recursively)."""
        if "MediaRenderer" in (getattr(device, "device_type", "") or ""):
            return True
        # Some stacks expose AVTransport/RenderingControl as services directly.
        try:
            for svc in getattr(device, "services", {}) or {}:
                if "AVTransport" in svc or "RenderingControl" in svc:
                    return True
        except Exception:
            pass
        for embedded in getattr(device, "embedded_devices", {}).values() \
                if isinstance(getattr(device, "embedded_devices", None), dict) \
                else (getattr(device, "embedded_devices", []) or []):
            if DlnaBackend._has_media_renderer(embedded):
                return True
        return False

    async def connect(self, receiver: Receiver) -> None:
        from async_upnp_client.client_factory import UpnpFactory
        from async_upnp_client.profiles.dlna import DmrDevice

        await self._close_requester(self._requester)
        requester = self._make_requester(timeout=6)
        self._requester = requester
        factory = UpnpFactory(requester)
        if not receiver.handle:
            # A receiver loaded from the saved list has no device description URL until a scan finds it again.
            raise RuntimeError(f"{receiver.name} has not been found by a scan yet. Wait for the scan to finish, then choose it again.")
        device = await factory.async_create_device(receiver.handle)
        self._device = device
        # The description root may be a container (e.g. HEOS AiosDevice) that embeds the
        # MediaRenderer. DmrDevice must wrap the actual renderer, so drill into it.
        renderer = self._find_renderer(device)
        if renderer is None:
            raise RuntimeError("No MediaRenderer in device description")
        self._profile = DmrDevice(renderer, event_handler=None)
        try:
            await self._profile.async_update(do_ping=False)
            if self._profile.volume_level is not None:
                receiver.volume = max(0.0, min(1.0, float(self._profile.volume_level)))
        except Exception:
            pass

    @staticmethod
    def _find_renderer(device):
        if "MediaRenderer" in (getattr(device, "device_type", "") or ""):
            return device
        emb = getattr(device, "embedded_devices", None)
        items = emb.values() if isinstance(emb, dict) else (emb or [])
        for child in items:
            found = DlnaBackend._find_renderer(child)
            if found is not None:
                return found
        return None

    async def start_stream(self, receiver: Receiver) -> None:
        if self._profile is None:
            await self.connect(receiver)
        url = self.stream.playback_url()
        didl = self.stream.playback_didl()
        for attempt in range(2):
            try:
                await self._profile.async_set_transport_uri(url, "mpR", meta_data=didl)
                await self._profile.async_play()
                return
            except Exception as exc:
                if attempt == 0 and self._is_connection_error(exc):
                    await asyncio.sleep(0.2)
                    await self.connect(receiver)
                    continue
                raise

    async def wait_until_playing(self, receiver: Receiver, timeout: float) -> Optional[float]:
        if self._profile is None:
            return None
        deadline = time.monotonic() + max(0.5, timeout)
        while time.monotonic() < deadline:
            try:
                await self._profile.async_update(do_ping=False)
                state = str(getattr(self._profile, "transport_state", "") or "").upper()
                if state == "PLAYING":
                    return time.monotonic()
            except Exception:
                pass
            await asyncio.sleep(0.12)
        return time.monotonic()

    async def _apply_volume(self, level: float) -> None:
        try:
            await self._profile.async_set_volume_level(level)
            return
        except Exception:
            action = self._profile._action("RC", "SetVolume") if hasattr(self._profile, "_action") else None
            if not action:
                raise
            await action.async_call(InstanceID=0, Channel="Master", DesiredVolume=int(round(level * 100)))

    async def set_volume(self, receiver: Receiver, level: float) -> None:
        if self._profile is None:
            return
        level = max(0.0, min(1.0, level))
        for attempt in range(2):
            try:
                await self._apply_volume(level)
                receiver.volume = level
                return
            except Exception as exc:
                if attempt == 0 and self._is_connection_error(exc):
                    await self.connect(receiver)
                    continue
                log(f"DLNA volume failed: {exc}", level="warn")
                raise

    @staticmethod
    def _is_connection_error(exc: Exception) -> bool:
        text = f"{type(exc).__name__} {exc}".lower()
        return any(s in text for s in (
            "reset by peer", "clientoserror", "connection", "disconnected",
            "server disconnected", "timeout"))

    async def seek(self, receiver: Receiver, position: float) -> None:
        if self._profile is None:
            return
        # DLNA AVTransport Seek with REL_TIME in HH:MM:SS.
        h = int(position // 3600); m = int((position % 3600) // 60); s = int(position % 60)
        target = f"{h:02d}:{m:02d}:{s:02d}"
        try:
            await self._profile.async_seek_rel_time(
                __import__("datetime").timedelta(seconds=int(position)))
        except Exception:
            try:
                # Fall back to the raw Seek action if the helper isn't available.
                svc = self._profile._action("AVT", "Seek") if hasattr(self._profile, "_action") else None
                if svc:
                    await svc.async_call(InstanceID=0, Unit="REL_TIME", Target=target)
            except Exception as exc:
                log(f"DLNA seek not supported: {exc}", level="warn")

    async def transport(self, receiver: Receiver, action: str) -> None:
        if self._profile is None:
            return
        try:
            if action == "pause":
                await self._profile.async_pause()
            elif action == "resume":
                await self._profile.async_play()
            elif action == "stop":
                await self._profile.async_stop()
        except Exception as exc:
            log(f"DLNA transport {action} failed: {exc}", level="warn")

    async def position(self, receiver: Receiver):
        if self._profile is None:
            return None
        try:
            await self._profile.async_update()
            cur = self._profile.media_position
            dur = self._profile.media_duration
            if dur:
                return float(cur or 0), float(dur)
        except Exception:
            pass
        return None

    async def release(self, receiver: Receiver) -> None:
        profile, self._profile = self._profile, None
        requester, self._requester = self._requester, None
        self._device = None
        if profile is not None:
            try:
                await profile.async_stop()
            except Exception:
                pass
        await self._close_requester(requester)
