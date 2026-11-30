# planR

Standalone offline AI DJ request interpreter speaking JSON-RPC 2.0 (protocol 1, `docs/PLUGINS.md`).
`planR` sets up the local AI DJ on Apple MLX and turns plain-language set requests into structured cues without touching audio files or the network after setup.

## Configured LLM & Display Name

`planR` implements the `dj.interpret` capability and displays as **planR** by default:
- The default `config.json` uses Spark-X2.6-1.7B (`"display_name": "planR"`, `"llm_name": "Spark"`), chosen for best JSON formatting in our benchmarks.
- Override `data/config.json` with `{"display_name": "DJ Qwen"}` or `{"llm_name": "Gemini"}` to customize the displayed name without modifying the version folder, or install another plugin advertising `"capabilities": ["dj.interpret"]`.

## Standalone CLI

```bash
venv/bin/python3 src/plugin.py setup [--import-from DIR]
venv/bin/python3 src/plugin.py status
venv/bin/python3 src/plugin.py dj.interpret "45 minutes of dark techno into dreamy ambient" [--trace]
venv/bin/python3 src/plugin.py serve
```
