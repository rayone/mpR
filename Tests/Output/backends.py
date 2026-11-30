"""Every module of the netaudio package imports under the bundled interpreter, every backend can be built, and the
controller starts. No network access and no receiver: this guards against a name lost when the sidecar was split into
modules, which would otherwise surface only when a user picks that protocol."""
import asyncio
import importlib
import os
import sys
import tempfile
from pathlib import Path

# argv[1]: the folder that holds the mpr_netaudio package. Default is the source tree; the suite also runs it against
# worker/runtime, the copy the built app launches, so a stale or missing copy there fails here.
root = Path(__file__).resolve().parents[2]
package_dir = Path(sys.argv[1]) if len(sys.argv) > 1 else root / "worker"
sys.path.insert(0, str(package_dir))
os.environ["MPR_HOME"] = tempfile.mkdtemp(prefix="mpr-backends-")
os.environ["MPR_NETAUDIO_PORT"] = "0"

common_mod = "protocol_io" if (package_dir / "mpr_netaudio" / "protocol_io.py").exists() else "common"
MODULES = [common_mod, "model", "pcm", "server", "registry", "controller",
           "backends.airplay", "backends.dlna", "backends.cast", "backends.heos"]
for name in MODULES:
    importlib.import_module("mpr_netaudio." + name)
print(f"PASS: {len(MODULES)} netaudio modules import from {package_dir}")

# The backends import these lazily, so a missing wheel would only show when a user picks that receiver.
for dependency in ("pyatv", "pychromecast", "async_upnp_client.search", "zeroconf", "aiohttp"):
    importlib.import_module(dependency)
print("PASS: receiver dependencies import")

parse_ip_ranges = importlib.import_module("mpr_netaudio." + common_mod).parse_ip_ranges
from mpr_netaudio.model import AIRPLAY, CAST, DLNA, HEOS, OutputBackend
from mpr_netaudio.pcm import FeedFormat, _wav_header
from mpr_netaudio.registry import BACKENDS

assert set(BACKENDS) == {AIRPLAY, DLNA, CAST, HEOS}, "registry lists all four protocols"
for protocol, cls in BACKENDS.items():
    assert issubclass(cls, OutputBackend) and cls.protocol == protocol, f"{cls.__name__} declares protocol {protocol}"
    backend = cls(None)
    for method in ("discover", "connect", "start_stream", "set_volume", "seek", "transport", "release"):
        assert callable(getattr(backend, method, None)), f"{cls.__name__}.{method} exists"
print("PASS: all four backends build and implement the interface")

assert parse_ip_ranges("192.0.2.0/30") == ["192.0.2.1", "192.0.2.2"], parse_ip_ranges("192.0.2.0/30")
assert _wav_header(FeedFormat())[:4] == b"RIFF"
print("PASS: range parsing and the WAV header work")


async def controller_starts():
    from mpr_netaudio.controller import Controller
    controller = Controller(asyncio.get_running_loop())
    await controller.stream.start()
    try:
        assert controller.stream.http_port and controller.stream.feed_port, "the stream server bound its ports"
        assert set(controller.backends) == set(BACKENDS), "the controller built a backend per protocol"
    finally:
        await controller.shutdown()

async def remembers_subnets():
    """A receiver seen once keeps its network in the scan, so receivers on another VLAN come back with no typed range."""
    import json
    from mpr_netaudio.controller import Controller
    controller = Controller(asyncio.get_running_loop())
    with open(controller._cache_path, "w") as f:
        json.dump({"receivers": [{"id": "cast:x", "name": "TV", "protocol": "cast", "host": "192.168.50.46", "port": 8009},
                                 {"id": "heos:1", "name": "AVR", "protocol": "heos", "host": "192.168.50.21", "port": 1255},
                                 {"id": "bad", "name": "No host", "protocol": "dlna", "host": None}]}, f)
    controller.load_cache()
    assert controller.known_subnets == {"192.168.50.0/24"}, controller.known_subnets
    hosts = controller._hosts_to_scan()
    assert "192.168.50.21" in hosts and "192.168.50.46" in hosts and len(hosts) == 254, len(hosts)
    controller.set_scan_ranges("192.168.1.20")
    scanned = controller._hosts_to_scan()
    assert "192.168.1.20" in scanned[:3] and len(set(scanned)) == 255 and len(scanned) == 255, "typed address is prioritized without duplicates"
    controller.save_cache()
    with open(controller._cache_path) as f:
        assert json.load(f)["subnets"] == ["192.168.50.0/24"], "the learned subnet is saved with the receivers"
    # A public address is never turned into a scan range.
    controller.known_subnets.clear(); controller._learn_subnets(["8.8.8.8", "10.0.10.104", "not an ip", None])
    assert controller.known_subnets == {"10.0.10.0/24"}, controller.known_subnets

asyncio.run(remembers_subnets())
print("PASS: seen receivers keep their subnet in later scans")
async def cached_dlna_is_a_clear_error():
    """A receiver loaded from the saved list has no description URL, so choosing it before a scan must say why, not crash."""
    from mpr_netaudio.backends.dlna import DlnaBackend
    from mpr_netaudio.model import Receiver
    try:
        await DlnaBackend(None).connect(Receiver(id="dlna:x", name="Living room", protocol=DLNA, host="192.168.50.30"))
    except RuntimeError as exc:
        assert "not been found by a scan yet" in str(exc), str(exc)
    else:
        raise AssertionError("connecting a cache-only DLNA receiver should fail with a clear message")

asyncio.run(cached_dlna_is_a_clear_error())
print("PASS: a cache-only DLNA receiver gives a clear error")
asyncio.run(controller_starts())
print("PASS: the controller starts, binds its ports and shuts down")
