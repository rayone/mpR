# analyzeR

Standalone local audio analysis and sound-similarity plugin speaking JSON-RPC 2.0 (protocol 1, `docs/PLUGINS.md`).

Works independently from the command line without mpR, and integrates seamlessly with mpR via `PluginHost`.

## Capabilities

- `analyse.batch`: measures tempo, beat grid, key/Camelot, loudness (BS.1770-4 / EBU R128), vocals, mood, style, instruments, cues, and DCLAP audio embeddings. Optionally writes portable analysis tags back to MP3 files atomically (`write_tags: true`).
- `embed.text`: embeds text queries into the 512-D DCLAP sound space for semantic track search.

## Standalone CLI

```bash
venv/bin/python3 src/plugin.py setup [--import-from DIR]
venv/bin/python3 src/plugin.py status
venv/bin/python3 src/plugin.py analyse.batch /path/to/track.mp3 [--no-write-tags]
venv/bin/python3 src/plugin.py embed.text "dark driving techno" "dreamy ambient"
venv/bin/python3 src/plugin.py serve
```
