# mpR

An offline-capable, open-source automatic DJ and local music player for macOS (Apple silicon, macOS 26+). The main app is a lean, pure-Swift Library + Player + Metal Visualizer Suite + Native ID3 Tagger with **zero bundled Python runtimes or ML models**. Optional features ship as standalone JSON-RPC 2.0 plugins that install on first use after explicit confirmation and work both inside mpR and standalone from the command line. 

<img width="1512" height="949" alt="image" src="https://github.com/user-attachments/assets/247386c1-5345-4892-b976-7d7c81f951ff" />


Once optional plugins are installed, everything runs offline on the Mac: audio analysis (`analyzeR`), the local AI DJ interpreter (`planR`), network casting (`streamR`), VST3/AU hosting (`Pedalboard`), and quality scoring (`SongBench`).

- Architecture (as-built truth): [`ARCHITECTURE.md`](ARCHITECTURE.md)
- Product specification (v1.2 baseline): [`Auto-DJ-Specification.md`](Auto-DJ-Specification.md)
- Plugin specification (JSON-RPC 2.0): [`docs/PLUGINS.md`](docs/PLUGINS.md)
- Measured song metrics, storage and planner wiring: [`docs/ANALYSIS-METRICS.md`](docs/ANALYSIS-METRICS.md)
- Library columns and metadata writers: [`docs/LIBRARY-COLUMNS.md`](docs/LIBRARY-COLUMNS.md)
- Third-party components and licences: [`THIRD_PARTY_NOTICES.md`](THIRD_PARTY_NOTICES.md)

## Standardized JSON-RPC 2.0 Plugins

All 5 plugins live under `Resources/plugins/`, share `Resources/plugins/sdk/` (`plugin_rpc.py`, `artifact_store.py`, `audio_decode.py`), use Cargo-style content-addressed environment & model caching (`_store/envs/<sha256>` and `_store/blobs/<sha256>`), and run standalone from CLI without mpR:

| Plugin | ID | Capabilities | Purpose |
|---|---|---|---|
| **analyzeR** | `analyzer` | `analyse.batch`, `embed.text` | Essentia Discogs-EffNet + 18 heads, S-KEY, Beat This! `final0`, DCLAP audio/text embeddings, and atomic ID3 tag write-back |
| **planR** | `planr` | `dj.interpret` | Local Apple MLX AI DJ interpreter; names the DJ after whichever LLM is configured (default: Spark-X2.6-1.7B → `DJ Spark`; supports `DJ Gemini`, `DJ Qwen`, etc.) |
| **streamR** | `streamr` | `stream.control` | Lazy AirPlay, DLNA/UPnP, HEOS and Google Cast receiver discovery and live PCM streaming |
| **Pedalboard** | `pedalboard` | `effects.list`, `effects.inspect`, `effects.process` | Spotify Pedalboard (`v0.9.26`, `GPL-3.0-only`) out-of-process VST3/AU inspection and DSP processing |
| **SongBench** | `songbench` | `evaluate.song` | Optional MuQ + SongBench 1–10 MP3 quality scorer (`SB_*` tags) |

## Requirements

- Apple silicon (arm64) Mac on macOS 26 or later. Intel Macs and older macOS are not supported. Developed on an M5 Max class Mac; the 8 GB M3 is the performance and memory qualification target and has **not** been measured yet.
- Xcode 26.6 command line tools (`swiftc`). The shipping app is assembled by `./build.command` with `swiftc` over `Sources/`.
- [`uv`](https://github.com/astral-sh/uv) (bundled inside `mpR.app/Contents/Resources/uv` when present at build time) for on-demand plugin environment provisioning.

## Build, deploy and run

```bash
./build.command                       # assembles an ad-hoc signed lean native mpR.app (bundle id "mpr")
./dmg.command                         # packages and verifies dist/mpR-<version>.dmg (drag-to-Applications)
MPR_DEPLOY_QUIT=1 ./deploy.command    # bumps VERSION, builds, installs to /Applications/mpR.app, verifies and relaunches
```

`CFBundleVersion` increases on every build (`.build-number`, gitignored). `VERSION` holds the marketing version. Set `VERSION=` or `BUILD=` to override.

## Tests

```bash
./layers.command          # checks strict zero-exception architectural layer dependencies
./test.command            # every suite in Tests/
./test.command Planner    # one suite
```

## Using it

1. **Launch as a pure media player.** mpR opens immediately with zero sidecars, zero Python processes, and zero network scans.
2. **Add a library.** Files and folders are indexed in place and never copied. Identity is a SHA-256 of the audio payload (ID3 blocks excluded for MP3). When adding a library before `analyzeR` is installed, a first-use setup sheet explains analysis benefits, download sizes and licences, and on confirmation installs `analyzeR` → analyses the library (saving metadata to SQLite and audio files) → installs `planR`.
3. **Auto DJ (`planR`).** Describe a set in plain language ("45 minutes of dark techno into dreamy ambient, no vocals, until 00:30"). `planR` extracts structured cues using the configured local LLM; deterministic Swift (`SetSpec.resolve` + `Planner`) resolves deadlines, vocal policies, energy arcs, style/mood/DCLAP similarity and transitions into a `MixPlan`.
4. **Play.** Two decks on one sample clock, equal-power or beat-matched blends, three-band EQ, master Audio Unit / Pedalboard slot, dynamic 2-line transport status readout, and 7 Metal visualizers (3D Waterfall, Orbital Tunnel, 3D EQ Towers, 3D Stereo Phase translucent glass membrane sphere with gimbal rings, 3D Harmonic Aurora curtains, Mirrored Horizon, and Lava-Lamp Spectrum + History).
5. **Cast (`streamR`) & VST3 (`Pedalboard`).** Opening Cast or clicking a VST3 without an Audio Unit twin presents the same consistent first-use confirmation sheet before installing.
6. **Export.** Music, `.m3u8` playlist and the versioned mix plan, staged and published atomically.

## Keyboard shortcuts

Search everything inside the app anytime with **`⌘?`** (*Help ▸ mpR Help*).

| Shortcut | Action |
|---|---|
| `Space` | Play or pause (outside text inputs/dialogs) |
| `↑` / `↓` | Move previous/next through Queue (click bottom bar first to clear Library selection) |
| `←` / `→` (`⇧←` / `⇧→`) | Scan timeline ±5 s (±30 s with Shift) |
| `Return` | Queue selected analysed Library tracks |
| `⌫` | Remove selected rows from Library (without deleting files on disk) |
| `⌘F` | Focus Library Search box (reveals Library if collapsed) |
| `⇧⌘F` / `⇧⌘⌫` | Open Filters panel / clear all active filters |
| `⌘L` / `⌘O` | Reveal On Air track in Library / open selected or On Air files in Finder |
| `⌘D` / `⌘↩` | Open/close DJ Spark (`planR`) / build or rebuild set from prompt |
| `⌥⌘1` / `⌘I` / `⌥⌘3` | Toggle Visualizer / Cover Art backdrop / Queue list |
| `⌘V` / `⇧⌘V` | Cycle forward/backward through all 7 Metal visualizers and Off |
| `Esc` | Dismiss open panels, context menus, or modal sheets |
| `⌘,` / `⌘?` | Open Settings (plugins) / open searchable mpR Help |

In 3D visualizer modes: **drag** to orbit, **`⇧`-drag** or **right-drag** to pan, **scroll/pinch** to zoom, and **double-click** to reset smoothly.

## Known limits

- No listening test of the planner has been done; checks are on plans and rendered fixtures, not subjective listening.
- Casting to a real physical receiver, receiver latency, and the M3 8 GB hardware qualification target are unverified.
- A tag edit on non-MP3 containers changes the audio revision (M4A and FLAC are hashed whole).

## Licence

MIT, see [`LICENSE`](LICENSE). Optional plugins and downloaded models keep their own licences (Essentia ONNX weights CC BY-NC-SA 4.0, DCLAP AGPL-3.0, Spotify Pedalboard v0.9.26 GPL-3.0-only, Spark-X2.6-1.7B Apache-2.0, SongBench academic-use-only). See [`THIRD_PARTY_NOTICES.md`](THIRD_PARTY_NOTICES.md) for every component, pinned revision and obligation.
