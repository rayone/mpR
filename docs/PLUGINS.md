# Plugin specification

Protocol version: 1

A plugin is an optional feature that runs as its own process, with its own Python environment and model weights. A host is the app that installs, starts and schedules plugins. The host works without any plugin installed. When a plugin is installed and switched on, the host sends it jobs.

A plugin depends only on this specification. It never knows which app sent a job. Its input is files and options; its output is a JSON result and, where the capability says so, files.

## Layout

The host chooses a root folder for plugins. Each plugin gets its own folder under it, alongside Cargo-style content-addressed stores shared across plugins and versions:

```
<root>/
  _uv/                 shared uv wheel cache & managed Python installs
  _store/
    envs/<sha256>/     content-addressed Python venvs keyed by (python version, requirements.txt)
    blobs/<sha256>/    content-addressed verified model weights (APFS-cloned / hard-linked into data/)
  <plugin-id>/
    data/              weights, caches and user settings, kept across versions
    <version>/
      plugin.json      manifest
      src/             plugin code + shared SDK (plugin_rpc.py, artifact_store.py, audio_decode.py)
      requirements.txt pinned Python packages
      venv -> ../../_store/envs/<sha256>
      measurements.json memory measured on this machine (written by the host)
```

Because `venv` points into `_store/envs/<sha256>`, code-only plugin updates reuse the exact environment in milliseconds without reinstalling PyTorch or MLX. Because `artifact_store.py` caches verified weights under `_store/blobs/<sha256>` (passed via `PLUGIN_BLOB_STORE`) and APFS-clones (`cp -c`) or hard-links them into `data/`, plugin upgrades and reinstalls never duplicate disk blocks or re-download gigabytes of weights.

Everything a plugin downloads or that a user may edit belongs in `data/`, so an update does not download it again or overwrite the user's changes. The version folder is replaced on update and must hold only what ships with the plugin.

## Manifest (`plugin.json`)

```json
{
  "id": "example-plugin",
  "name": "Example Plugin",
  "version": "1.0.0",
  "protocol": 1,
  "description": "One sentence shown to the user before install.",
  "capabilities": ["example.process"],
  "run": ["venv/bin/python3", "src/plugin.py", "serve"],
  "python": "3.12",
  "platform": {"os": "macos", "arch": "arm64", "min_os": "26.0"},
  "license": {
    "name": "Apache License 2.0",
    "file": "LICENSE.txt",
    "commercial_use": true,
    "summary": "One line shown next to the install button."
  },
  "models": [{"repo": "org/model", "revision": "<commit sha>", "bytes": 1333825096}],
  "memory_estimate_bytes": 6000000000
}
```

| Field | Meaning |
|---|---|
| `id` | Folder name and stable identifier. Lowercase letters, digits and `-`. Never changes between versions. |
| `version` | Semantic version. The host offers an update when the bundled version differs from the installed one. |
| `protocol` | The protocol version this plugin speaks. A host ignores a plugin whose protocol it does not speak. |
| `capabilities` | Capability methods the plugin answers (see Capabilities). |
| `run` | Command that starts a JSON-RPC session, relative to the version folder. |
| `python` | Python version for the plugin's environment. |
| `license` | Shown before install. `commercial_use: false` must be accepted explicitly by the user. |
| `models` | Weights `setup` downloads, pinned to a revision, with their size for the download estimate. |
| `memory_estimate_bytes` | Peak memory of one job, used until the host has measured a real job (see Memory). |

## Transport

- The host starts `run` with the version folder as working directory and these environment variables set: `PLUGIN_HOME` (the version folder), `PLUGIN_DATA` (the `data/` folder), `PYTHONUNBUFFERED=1`, `HF_HUB_DISABLE_PROGRESS_BARS=1`, `TQDM_DISABLE=1`.
- Messages are [JSON-RPC 2.0](https://www.jsonrpc.org/specification), one per line: UTF-8, ending in `\n`, with no newline inside a message. Requests go to the plugin's stdin; responses and notifications come from its stdout.
- **stdout carries only protocol messages.** Libraries and native code write to file descriptor 1 directly, so replacing `sys.stdout` is not enough. First thing in `main()`, before parsing arguments, keep a private copy of fd 1 for messages and point fd 1 at stderr:

  ```python
  proto = os.fdopen(os.dup(1), "w", buffering=1, encoding="utf-8")
  os.dup2(2, 1)
  ```

  Use the same handle in server mode and in the standalone commands.
- stderr is free text. The host shows it in its console and never parses it.
- A non-JSON line on stdout is a plugin bug. The host logs it as an error and keeps reading.
- A plugin runs one request at a time and reads stdin on its own thread, so a `cancel` reaches a running job.

`plugin_rpc.py` (standard library only) implements this transport, the lifecycle methods, progress, cancellation and the standalone command runner. A plugin may use it or implement the protocol itself.

## Lifecycle methods

Requests from host to plugin:

| Method | Params | Result | Notes |
|---|---|---|---|
| `initialize` | `{"protocol": 1, "host": {"name", "version"}}` | `{"protocol", "id", "version", "capabilities", "models"}` | Always first. Must not load weights. The host ends the session if `protocol` differs. |
| `setup` | `{"import_from"?: "/abs/path"}` | status object | Downloads weights into `data/` and verifies each file against a pinned digest. Files already present and valid are kept. `import_from` names a folder holding the same files to reuse instead of downloading. |
| `status` | `{}` | `{"ready": bool, "missing": [...], "message"}` | Cheap: must not hash large files on every call. |
| `load` | `{}` | `{}` | Optional warm-up so the next job starts loaded. |
| `unload` | `{}` | `{}` | Optional. Frees weights and keeps the process. Ending the process is the reliable way to free memory. |
| `shutdown` | `{}` | `{}` | The plugin then exits with status 0. If it is still running 10 s later, the host kills it. |

Notifications:

| Direction | Method | Params |
|---|---|---|
| plugin → host | `progress` | `{"request_id", "stage", "fraction" (0–1 or null), "message"}` |
| plugin → host | `<domain>.<event>` | Server-push notification (no `id`), e.g. `stream.ready`, `stream.receivers`, `stream.status`, `stream.error` |
| host → plugin | `cancel` | `{"request_id"}` |

On `cancel` the plugin stops as soon as it can and answers that request with error `-32800`. If it has not answered within 10 s, the host kills the process.

`stage` is a short lowercase word (`download`, `load`, `process`, `save`). The host may show it to the user.

## Errors

Standard JSON-RPC codes, plus these:

| Code | Meaning | Host action |
|---|---|---|
| `-32800` | Cancelled | Discard the request |
| `-32001` | Not set up (weights or environment missing) | Offer setup; never install silently |
| `-32002` | Bad input (missing file, unsupported format, nothing usable in it) | Show the message; do not retry |
| `-32003` | Out of memory | Show the message |
| `-32004` | Job failed | Show the message |

`error.message` is one short sentence safe to show in a UI: no stack traces, and no paths other than files the host passed in.

## Capabilities

A capability is a request method named `<domain>.<action>`, for example `example.process`. Each plugin documents its capabilities in its own README with:

1. **Params**: input file paths (absolute) and options, each with its default.
2. **Result**: a JSON object with a `schema` field (see Result versions) and every other field.
3. **Files written**: every file the job creates or changes.
4. **Errors**: which codes it returns and when.

Rules every capability follows:

- **Inputs are files.** The host passes absolute paths, not file contents. A plugin reads what it needs from the file itself (audio, tags, images) so it also works without a host.
- **Outputs go only where the params say.** A plugin writes to paths the host passed in, or into an input file when the capability is defined to change it. It never writes elsewhere outside `data/`.
- **Changing an input file is atomic.** Write to a copy next to the original, read the copy back to confirm the change and that nothing else changed (for audio: same duration, sample rate and channels), then replace the original with one rename. On any failure the original stays untouched and no temporary file is left behind.
- **Use standard containers.** Metadata goes into the format's standard fields so other software reads it, for example a front-cover image in an ID3v2.4 `APIC` frame (type 3), an MP4 `covr` atom or a FLAC `PICTURE` block.
- **Deterministic where possible.** The same input and options (including any `seed`) give the same result.
- **Settings a user may edit** (prompts, style lists, thresholds) live in a config file shipped in the version folder. A copy of that file in `data/` overrides it, so updates never overwrite user changes. Document every key.

## Result versions

Every capability result carries `"schema": "<capability>/<n>"`, for example `"example.process/1"`. Increase `n` whenever a param or result field is removed or changes meaning; adding an optional field does not change it. A host rejects a schema it does not know rather than misreading it.

## Standalone commands

Every plugin also runs from a terminal, without a host:

| Command | Does | stdout |
|---|---|---|
| `plugin.py serve` | JSON-RPC session on stdin/stdout (what `run` starts) | protocol messages |
| `plugin.py setup [--import-from DIR]` | Same as the `setup` method | final status JSON |
| `plugin.py status` | Same as the `status` method; exit status 0 when ready | status JSON |
| `plugin.py <capability> ARGS` | Runs one job, for example `plugin.py example.process input.wav` | the result JSON, exactly as the RPC result would be |

The standalone command for a capability calls the same handler as the RPC method, so the result for the same input must be identical. Progress goes to stderr as text. On failure stdout holds `{"error": {"code", "message"}}` and the exit status is 1.

## Install and update

1. The host shows the manifest: name, description, download size (sum of `models`), `memory_estimate_bytes` and the licence. A licence with `commercial_use: false` must be accepted explicitly.
2. It copies the plugin into a staging folder, creates `venv/` with the requested Python and installs `requirements.txt`.
3. It moves the staging folder to `<root>/<id>/<version>/`, starts a session and calls `setup`, relaying progress.
4. It switches the plugin on.

An install that fails leaves no version folder behind. Files `setup` already verified in `data/` are kept, so a retry does not download them again. An update installs the new version folder and keeps `data/`. Uninstalling removes `<root>/<id>/`, including `data/`.

## Memory

After every job the host reads the plugin process's physical footprint and keeps the largest peak seen in `measurements.json`:

```json
{"job_peak_bytes": 15000000000, "idle_resident_bytes": 6300000000,
 "measured_at": "2026-11-21T05:00:00Z", "machine": "Mac16,6"}
```

A job needs its measured peak, or `memory_estimate_bytes` until a job has run on that machine. The host schedules jobs like this:

- One plugin job runs at a time.
- A host may hold plugin jobs while it runs heavy work of its own, and may end idle plugin processes when that work starts.
- If a job needs more memory than is free, the host first ends other plugins' idle processes. The job then starts even if it still does not fit, and a plugin that really runs out answers `-32003`.
- After a job the process exits immediately when no batch is open (`lingerSeconds = 0` by default in mpR so heavy models never sit idle in memory), or stays loaded for the host's configured linger period when set.
- Peak memory is measured across the plugin's entire process tree (including any spawned child workers).

A plugin must therefore start quickly without weights loaded, load them on its first job, and tolerate being ended between any two jobs.
