from __future__ import annotations

import asyncio
import ipaddress
import json
import logging
import sys


COMPONENT = "netaudio"

# stdout is the JSON event channel the Swift side parses line by line. The casting
# libraries (pychromecast, zeroconf, async-upnp-client) and some of their deps log via
# the logging module. A stray log line on stdout would corrupt a JSON event, so we
# pin every library logger (and their descendants, e.g. pychromecast.dial) to CRITICAL
# and force all logging output to stderr. Our own diagnostics go through emit().
logging.basicConfig(level=logging.CRITICAL, stream=sys.stderr, force=True)
logging.disable(logging.ERROR)  # drop anything below CRITICAL, logger-tree-wide
for _noisy in ("pychromecast", "zeroconf", "async_upnp_client", "pyatv",
               "aiohttp", "charset_normalizer", "asyncio"):
    _lg = logging.getLogger(_noisy)
    _lg.setLevel(logging.CRITICAL)


_EMIT_SINK = None


def set_emit_sink(sink) -> None:
    """Install a JSON-RPC notification callback `(event, payload)` for `serve` mode."""
    global _EMIT_SINK
    _EMIT_SINK = sink


def emit(event: str, level: str = "info", **kw) -> None:
    """Emit one event via the installed JSON-RPC notification sink, or stdout JSON."""
    payload = {"event": event, "component": COMPONENT, "level": level}
    payload.update(kw)
    if _EMIT_SINK is not None:
        try:
            _EMIT_SINK(event, payload)
        except Exception:  # noqa: BLE001
            pass
        return
    try:
        print(json.dumps(payload), flush=True)
    except (BrokenPipeError, ValueError):
        pass


def log(message: str, level: str = "info", detail: str = "") -> None:
    emit("log", level=level, message=message, detail=detail)


# ===========================================================================
# IP range parsing (cross-VLAN unicast discovery)
# ===========================================================================

# Receivers on a different VLAN/subnet are invisible to multicast mDNS/SSDP unless the
# network runs an mDNS reflector. To reach them we probe an explicit list of hosts the
# user supplies, in addition to the normal multicast scan.

MAX_SCAN_HOSTS = 1024  # safety cap so a /16 typo can't launch 65k probes


def parse_ip_ranges(spec: str) -> list[str]:
    """Expand a user scan spec into a de-duplicated list of host IP strings.

    Accepts comma/space/newline-separated entries, each of which may be:
      * a single address        192.168.20.42
      * a CIDR block            192.168.20.0/24   (network/broadcast excluded)
      * an inclusive range      192.168.20.10-192.168.20.60
      * a short range           192.168.20.10-60  (last octet only)

    Invalid entries are skipped with a warning. The result is capped at
    ``MAX_SCAN_HOSTS`` so a wide mask cannot blow up the scan.
    """
    if not spec or not spec.strip():
        return []
    hosts: list[str] = []
    seen: set[str] = set()

    def _add(ip: str) -> None:
        if ip not in seen:
            seen.add(ip)
            hosts.append(ip)

    tokens = [t for t in spec.replace("\n", ",").replace(" ", ",").split(",") if t]
    for token in tokens:
        if len(hosts) >= MAX_SCAN_HOSTS:
            break
        try:
            if "/" in token:
                net = ipaddress.ip_network(token, strict=False)
                for addr in net.hosts():
                    if len(hosts) >= MAX_SCAN_HOSTS:
                        break
                    _add(str(addr))
            elif "-" in token:
                lo_s, hi_s = token.split("-", 1)
                lo = ipaddress.ip_address(lo_s.strip())
                if "." in hi_s:
                    hi = ipaddress.ip_address(hi_s.strip())
                else:
                    # short form: reuse the low address's first three octets
                    prefix = lo_s.strip().rsplit(".", 1)[0]
                    hi = ipaddress.ip_address(f"{prefix}.{int(hi_s.strip())}")
                if int(hi) < int(lo):
                    lo, hi = hi, lo
                for i in range(int(lo), int(hi) + 1):
                    if len(hosts) >= MAX_SCAN_HOSTS:
                        break
                    _add(str(ipaddress.ip_address(i)))
            else:
                _add(str(ipaddress.ip_address(token.strip())))
        except ValueError:
            log(f"Ignoring invalid scan range entry: {token!r}", level="warn")
    if len(hosts) >= MAX_SCAN_HOSTS:
        log(f"Scan range capped at {MAX_SCAN_HOSTS} hosts", level="warn")
    return hosts


async def _port_open(host: str, port: int, timeout: float = 0.6) -> bool:
    """Fast TCP reachability probe used to pre-filter hosts before an expensive
    protocol handshake."""
    try:
        fut = asyncio.open_connection(host, port)
        reader, writer = await asyncio.wait_for(fut, timeout=timeout)
        writer.close()
        try:
            await writer.wait_closed()
        except Exception:
            pass
        return True
    except Exception:
        return False
