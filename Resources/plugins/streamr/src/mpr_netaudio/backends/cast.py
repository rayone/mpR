from __future__ import annotations

import asyncio
import time
from typing import Optional

from mpr_netaudio.protocol_io import _port_open, log
from mpr_netaudio.model import CAST, OutputBackend, Receiver
from mpr_netaudio.server import StreamServer


# ---------------------------------------------------------------------------
# Google Cast (pychromecast)
# ---------------------------------------------------------------------------

class CastBackend(OutputBackend):
    protocol = CAST

    def __init__(self, stream: "StreamServer") -> None:
        super().__init__(stream)
        self._cast = None
        self._browser = None

    async def discover(self, timeout: float, hosts: Optional[list[str]] = None) -> list[Receiver]:
        try:
            import pychromecast
        except ImportError:
            log("pychromecast not installed; Cast discovery skipped", level="warn")
            return []
        loop = asyncio.get_running_loop()

        def _blocking_scan():
            services, browser = pychromecast.discovery.discover_chromecasts(
                timeout=timeout)
            try:
                browser.stop_discovery()
            except Exception:
                pass
            return services

        found: dict[str, Receiver] = {}

        # Run multicast mDNS and unicast cross-VLAN probing in parallel so scanning a /24
        # never gets cut off by the discovery timeout after mDNS finishes.
        async def _multicast() -> list[Receiver]:
            try:
                services = await loop.run_in_executor(None, _blocking_scan)
                return [r for svc in services if (r := self._receiver_from_service(svc)) is not None]
            except Exception as exc:
                log(f"Cast multicast scan error: {exc}", level="warn")
                return []

        mcast_list, ucast_list = await asyncio.gather(
            _multicast(),
            self._probe_hosts(hosts) if hosts else asyncio.sleep(0, result=[]),
        )
        for recv in mcast_list:
            found[recv.id] = recv
        for recv in ucast_list:
            found.setdefault(recv.id, recv)

        return list(found.values())

    @staticmethod
    def _receiver_from_service(svc) -> Optional[Receiver]:
        try:
            if not svc.uuid:
                return None
            return Receiver(
                id=f"cast:{svc.uuid}",
                name=svc.friendly_name or f"Cast device ({svc.host})",
                protocol=CAST,
                model=svc.model_name,
                host=svc.host,
                port=svc.port,
                available=True,
                volume_supported=True,
                handle=str(svc.uuid),
            )
        except AttributeError:
            return None

    @staticmethod
    async def _fetch_cast_http_info(host: str) -> Optional[tuple[str, Optional[str], Optional[str]]]:
        """Read Cast identity from port 8008 (/setup/eureka_info and /ssdp/device-desc.xml).
        Newer pychromecast leaves uuid/friendly_name/model_name as None on host-only probes,
        while port 8008 returns all three in <20 ms and rejects non-Cast hosts immediately."""
        import json
        import xml.etree.ElementTree as ET
        import aiohttp

        uuid_str: Optional[str] = None
        name: Optional[str] = None
        model: Optional[str] = None
        timeout = aiohttp.ClientTimeout(total=1.5)
        try:
            async with aiohttp.ClientSession(timeout=timeout) as session:
                try:
                    async with session.get(f"http://{host}:8008/setup/eureka_info?options=detail") as resp:
                        if resp.status == 200:
                            data = json.loads(await resp.text())
                            uuid_str = data.get("ssdp_udn") or uuid_str
                            name = data.get("name") or name
                            model = data.get("model_name") or model
                except Exception:
                    pass
                try:
                    async with session.get(f"http://{host}:8008/ssdp/device-desc.xml") as resp:
                        if resp.status == 200:
                            root = ET.fromstring(await resp.text())
                            for elem in root.iter():
                                tag = elem.tag.rsplit("}", 1)[-1]
                                text = (elem.text or "").strip()
                                if not text:
                                    continue
                                if tag == "UDN" and not uuid_str:
                                    uuid_str = text
                                elif tag == "friendlyName" and not name:
                                    name = text
                                elif tag == "modelName" and not model:
                                    model = text
                except Exception:
                    pass
        except Exception:
            return None
        if not uuid_str:
            return None
        if uuid_str.lower().startswith("uuid:"):
            uuid_str = uuid_str[5:]
        return uuid_str, name, model

    async def _probe_hosts(self, hosts: list[str]) -> list[Receiver]:
        sem = asyncio.Semaphore(128)
        CAST_PORT = 8009

        async def _probe(host: str) -> Optional[Receiver]:
            async with sem:
                if not await _port_open(host, CAST_PORT, timeout=0.35):
                    return None
                info = await self._fetch_cast_http_info(host)
                if info is None:
                    return None
                uuid_str, friendly, model = info
                return Receiver(
                    id=f"cast:{uuid_str}",
                    name=friendly or f"Cast device ({host})",
                    protocol=CAST,
                    model=model,
                    host=host,
                    port=CAST_PORT,
                    available=True,
                    volume_supported=True,
                    handle=str(uuid_str),
                )

        results = await asyncio.gather(*[_probe(h) for h in hosts],
                                       return_exceptions=True)
        return [r for r in results if isinstance(r, Receiver)]

    async def connect(self, receiver: Receiver) -> None:
        import pychromecast
        loop = asyncio.get_running_loop()
        uuid = receiver.id.split(":", 1)[1]

        def _blocking_connect():
            import uuid as uuidlib
            # Prefer a direct host connection when we know the host (works across VLANs
            # where mDNS-based get_listed_chromecasts would find nothing).
            if receiver.host:
                cc = None
                try:
                    from pychromecast import get_chromecast_from_host
                    cc = get_chromecast_from_host(
                        (receiver.host, receiver.port or 8009,
                         uuidlib.UUID(uuid), receiver.model, receiver.name))
                    cc.wait(timeout=10)
                    return cc, None
                except Exception as exc:
                    if cc is not None:
                        try:
                            cc.disconnect(timeout=3)
                        except Exception:
                            pass
                    log(f"Cast direct connect failed, trying mDNS: {exc}", level="warn")
            chromecasts, browser = pychromecast.get_listed_chromecasts(
                uuids=[uuidlib.UUID(uuid)])
            if not chromecasts:
                browser.stop_discovery()
                raise RuntimeError("Cast device no longer reachable")
            cc = chromecasts[0]
            try:
                cc.wait(timeout=10)
            except Exception:
                try:
                    cc.disconnect(timeout=3)
                except Exception:
                    pass
                try:
                    browser.stop_discovery()
                except Exception:
                    pass
                raise
            return cc, browser

        self._cast, self._browser = await loop.run_in_executor(None, _blocking_connect)

    async def start_stream(self, receiver: Receiver) -> None:
        if self._cast is None:
            await self.connect(receiver)
        loop = asyncio.get_running_loop()
        url = self.stream.playback_url()
        mime = self.stream.playback_mime()
        is_file = self.stream._file_path is not None

        def _blocking_play():
            mc = self._cast.media_controller
            # A selected file is a normal (seekable) track; the live tap is a LIVE
            # stream the receiver keeps pulling.
            mc.play_media(url, mime,
                          stream_type="BUFFERED" if is_file else "LIVE")
            mc.block_until_active(timeout=10)

        await loop.run_in_executor(None, _blocking_play)

    async def wait_until_playing(self, receiver: Receiver, timeout: float) -> Optional[float]:
        if self._cast is None:
            return None
        deadline = time.monotonic() + max(0.5, timeout)
        while time.monotonic() < deadline:
            try:
                st = self._cast.media_controller.status
                if st and str(getattr(st, "player_state", "")).upper() == "PLAYING":
                    return time.monotonic()
            except Exception:
                pass
            await asyncio.sleep(0.10)
        return time.monotonic()

    async def set_volume(self, receiver: Receiver, level: float) -> None:
        if self._cast is None:
            return
        loop = asyncio.get_running_loop()
        lvl = max(0.0, min(1.0, level))
        await loop.run_in_executor(None, self._cast.set_volume, lvl)
        receiver.volume = lvl

    async def seek(self, receiver: Receiver, position: float) -> None:
        if self._cast is None:
            return
        loop = asyncio.get_running_loop()
        await loop.run_in_executor(None, self._cast.media_controller.seek,
                                   max(0.0, position))

    async def transport(self, receiver: Receiver, action: str) -> None:
        if self._cast is None:
            return
        loop = asyncio.get_running_loop()
        mc = self._cast.media_controller
        fn = {"pause": mc.pause, "resume": mc.play, "stop": mc.stop}.get(action)
        if fn:
            await loop.run_in_executor(None, fn)

    async def position(self, receiver: Receiver):
        if self._cast is None:
            return None
        try:
            st = self._cast.media_controller.status
            if st and st.duration:
                return float(st.adjusted_current_time or st.current_time or 0), \
                    float(st.duration)
        except Exception:
            pass
        return None

    async def release(self, receiver: Receiver) -> None:
        cast, self._cast = self._cast, None
        browser, self._browser = self._browser, None
        loop = asyncio.get_running_loop()

        def _blocking_release():
            if cast is not None:
                try:
                    cast.media_controller.stop()
                except Exception:
                    pass
                try:
                    cast.quit_app()
                except Exception:
                    pass
                try:
                    cast.disconnect(timeout=5)
                except Exception:
                    pass
            if browser is not None:
                try:
                    browser.stop_discovery()
                except Exception:
                    pass

        await loop.run_in_executor(None, _blocking_release)
