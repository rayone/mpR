"""Pinned SongBench and MuQ weights using the shared content-addressed artifact store."""
from __future__ import annotations

from pathlib import Path

from artifact_store import ensure_artifact, verify_marker, write_marker
from plugin_rpc import NOT_SET_UP, Job, PluginError

SONGBENCH_REVISION = "9361b55ebff3fffcefbbc9a4653936ae6789c3c8"
MUQ_REPO = "OpenMuQ/MuQ-large-msd-iter"
MUQ_REVISION = "0562a57814f6f8bbd9fdea0a25921a2fce1a841a"

WEIGHTS = {
    "songbench.safetensors": (
        f"https://raw.githubusercontent.com/Tencent/SongBench/{SONGBENCH_REVISION}/ckpt/songbench.safetensors",
        100_808_636, "ca27966a6d2b3312587b9e1d53ee3adf6bde8ac68a7d339e6f962206cbfde312"),
    "model.safetensors": (
        f"https://huggingface.co/{MUQ_REPO}/resolve/{MUQ_REVISION}/model.safetensors",
        1_333_825_096, "273febab2be02872c37d2c37e48a9d6c52c1c9392f3eeeabd498efa281ccb7a6"),
}
CONFIG_NAME = "config.json"
CONFIG_URL = f"https://huggingface.co/{MUQ_REPO}/resolve/{MUQ_REVISION}/config.json"
CONFIG_GIT_BLOB_SHA = "fec6c73f7b811281b440462fcf4d98c7953c3d94"
MARKER = "verified.json"
MODELS = [
    {"repo": "Tencent/SongBench", "revision": SONGBENCH_REVISION, "file": "ckpt/songbench.safetensors"},
    {"repo": MUQ_REPO, "revision": MUQ_REVISION, "file": "model.safetensors"},
]
_FILES = [*WEIGHTS, CONFIG_NAME]


def status(data: Path) -> dict:
    """Ready once setup has verified every file and none has changed since."""
    missing = verify_marker(data, _FILES, MARKER)
    ready = not missing
    return {
        "ready": ready, "missing": missing, "data": str(data),
        "message": "SongBench is ready" if ready else "SongBench weights are not set up",
    }


def require_ready(data: Path) -> None:
    if not status(data)["ready"]:
        raise PluginError(NOT_SET_UP, "SongBench weights are not set up")


def _backup_roots(data: Path) -> list[Path]:
    """Return sibling mpR.backup-* directories under Application Support, newest first."""
    candidates: list[Path] = []
    app_support = data.parent.parent.parent.parent
    roots = [app_support, Path.home() / "Library" / "Application Support"]
    seen: set[Path] = set()
    for base in roots:
        if not base.is_dir():
            continue
        for entry in sorted(base.glob("mpR.backup-*"), reverse=True):
            if entry.is_dir() and entry not in seen:
                seen.add(entry)
                candidates.append(entry)
    return candidates


def _search_paths(name: str, data: Path, import_from: Path | None) -> list[Path]:
    """Build candidate local paths for `name`, including explicit import_from and backup directories."""
    roots: list[Path] = []
    if import_from is not None:
        roots.extend([import_from, import_from / "data", import_from / "artifact"])
    for backup in _backup_roots(data):
        roots.extend([backup / "plugins" / "songbench" / "data", backup / "songbench" / "artifact"])
    app_support = Path.home() / "Library" / "Application Support" / "mpR"
    roots.extend([app_support / "songbench" / "artifact", app_support / "plugins" / "songbench" / "data"])
    return [root / name for root in roots]


def setup(data: Path, job: Job, import_from: Path | None = None) -> dict:
    """Fetch every file into data/, verified against its pinned digest."""
    data.mkdir(parents=True, exist_ok=True)
    for name, (url, size, digest) in WEIGHTS.items():
        ensure_artifact(
            url, data / name, data_dir=data, size=size, sha256=digest,
            search_paths=_search_paths(name, data, import_from), job=job, user_agent="songbench-plugin/1",
        )
    ensure_artifact(
        CONFIG_URL, data / CONFIG_NAME, data_dir=data, git_sha=CONFIG_GIT_BLOB_SHA,
        search_paths=_search_paths(CONFIG_NAME, data, import_from), job=job, user_agent="songbench-plugin/1",
    )
    write_marker(data, _FILES, MARKER)
    job.progress("done", 1.0)
    return status(data)
