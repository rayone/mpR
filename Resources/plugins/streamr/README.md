# streamR

Standalone local network audio streaming plugin (AirPlay, DLNA/UPnP, HEOS, Google Cast) speaking JSON-RPC 2.0 (protocol 1, `docs/PLUGINS.md`).

Works independently from the command line without mpR, and integrates with mpR via `PluginHost` (`stream.control` + push notifications).

## Standalone CLI

```bash
venv/bin/python3 src/plugin.py status
venv/bin/python3 src/plugin.py stream.discover --timeout 5
venv/bin/python3 src/plugin.py serve
```
