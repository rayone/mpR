# Pedalboard

Standalone VST3 / Audio Unit hosting and offline DSP plugin powered by Spotify Pedalboard (`v0.9.26`), speaking JSON-RPC 2.0 (protocol 1, `docs/PLUGINS.md`).

Works independently from the command line without mpR, and integrates with mpR via `PluginHost`.

## Capabilities

- `effects.list`: discovers installed `.vst3` and `.component` (Audio Unit) bundles on macOS and lists built-in Pedalboard DSP effects.
- `effects.inspect`: loads a `.vst3` or `.component` bundle and returns its parameters, ranges, defaults, and current values.
- `effects.process`: processes an audio file through a VST3/AU plugin or built-in Pedalboard effect chain, writing the result atomically.

## Standalone CLI

```bash
venv/bin/python3 src/plugin.py status
venv/bin/python3 src/plugin.py effects.list
venv/bin/python3 src/plugin.py effects.inspect "/Library/Audio/Plug-Ins/VST3/ValhallaSupermassive.vst3"
venv/bin/python3 src/plugin.py effects.process in.wav out.wav --plugin "/Library/Audio/Plug-Ins/VST3/Wider.vst3"
venv/bin/python3 src/plugin.py serve
```
