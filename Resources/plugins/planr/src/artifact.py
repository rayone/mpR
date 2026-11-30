"""Pinned MLX model weight management for planR (default configured LLM: Spark-X2.6-1.7B).

Reuses an already-converted local model via APFS clone/hardlink from the shared
content-addressed blob store or an existing install when present; otherwise downloads
XHToken/Spark-X2.6-1.7B-INT4 at its pinned revision and converts it to MLX locally.
"""
from __future__ import annotations

import os
from pathlib import Path
import shutil
import tempfile

from artifact_store import blob_store_dir, place_file, sha256_file, verify_marker, write_marker
from plugin_rpc import JOB_FAILED, NOT_SET_UP, Job, PluginError

HF_REPO = "XHToken/Spark-X2.6-1.7B-INT4"
HF_REVISION = "895c76f813d5fb24f6517b281a9f357482b6717e"
MODEL_NAME = "Spark-X2.6-1.7B"
MODEL_SAFETENSORS_SHA = "254cb330041a8672ab5c19c5280a3c47d8f4273c5175b21b8fea40c0f78429f0"
REQUIRED_FILES = (
    "chat_template.jinja",
    "config.json",
    "conversion_manifest.json",
    "generation_config.json",
    "merges.txt",
    "model.safetensors",
    "model.safetensors.index.json",
    "special_tokens_map.json",
    "tokenizer.json",
    "tokenizer_config.json",
    "vocab.json",
)
MARKER = "verified.json"
MODELS = [{"repo": HF_REPO, "revision": HF_REVISION, "bytes": 1_846_292_588}]


def model_dir(data: Path) -> Path:
    return data / "model"


def _rel_files() -> list[str]:
    return [f"model/{name}" for name in REQUIRED_FILES]


def status(data: Path) -> dict:
    missing = verify_marker(data, _rel_files(), MARKER)
    ready = not missing
    return {
        "ready": ready,
        "missing": missing,
        "data": str(data),
        "model": MODEL_NAME,
        "message": f"{MODEL_NAME} is ready" if ready else f"{MODEL_NAME} weights are not set up",
    }


def require_ready(data: Path) -> None:
    if not status(data)["ready"]:
        raise PluginError(NOT_SET_UP, f"{MODEL_NAME} weights are not set up")


def _valid_converted_dir(candidate: Path, job: Job | None) -> bool:
    if not candidate.is_dir():
        return False
    if not all((candidate / name).is_file() for name in REQUIRED_FILES):
        return False
    return sha256_file(candidate / "model.safetensors", job) == MODEL_SAFETENSORS_SHA


def _candidate_dirs(data: Path, import_from: Path | None) -> list[Path]:
    out: list[Path] = []
    if import_from is not None:
        out.extend([import_from, import_from / "model", import_from / "models" / "interpreter-spark-1.7b"])
    env_model = os.environ.get("MPR_INTERPRETER_MODEL", "").strip()
    if env_model:
        out.append(Path(env_model))
    app_support_parent = Path.home() / "Library" / "Application Support"
    app_support = app_support_parent / "mpR"
    out.extend([
        app_support / "plugins" / "aidj" / "data" / "model",
        app_support / "plugins" / "planr" / "data" / "model",
        app_support / "models" / "interpreter-spark-1.7b",
        Path("/Applications/mpR.app/Contents/Resources/runtime/models/interpreter-spark-1.7b"),
    ])
    if app_support_parent.is_dir():
        for backup in sorted(app_support_parent.glob("mpR.backup-*"), reverse=True):
            if backup.is_dir():
                out.extend([
                    backup / "plugins" / "aidj" / "data" / "model",
                    backup / "plugins" / "planr" / "data" / "model",
                    backup / "models" / "interpreter-spark-1.7b",
                ])
    # Also check sibling repo worker/runtime when running from source checkout.
    repo_candidate = Path(__file__).resolve().parents[4] / "worker" / "runtime" / "models" / "interpreter-spark-1.7b"
    out.append(repo_candidate)
    return out


def _copy_converted(src: Path, dst: Path, data: Path) -> None:
    dst.mkdir(parents=True, exist_ok=True)
    blobs = blob_store_dir(data)
    blobs.mkdir(parents=True, exist_ok=True)
    blob_weights = blobs / MODEL_SAFETENSORS_SHA
    for name in REQUIRED_FILES:
        src_file = src / name
        dst_file = dst / name
        if name == "model.safetensors":
            if not blob_weights.is_file():
                place_file(src_file, blob_weights)
            place_file(blob_weights, dst_file)
        else:
            place_file(src_file, dst_file)


def setup(data: Path, job: Job, import_from: Path | None = None) -> dict:
    """Provision the verified Spark-X2.6-1.7B MLX weights into data/model."""
    target = model_dir(data)
    job.progress("verify", 0.05, f"Checking {MODEL_NAME}")
    if _valid_converted_dir(target, job):
        write_marker(data, _rel_files(), MARKER)
        job.progress("done", 1.0, "Ready")
        return status(data)

    for candidate in _candidate_dirs(data, import_from):
        job.check()
        if _valid_converted_dir(candidate, job):
            job.progress("import", 0.6, f"Reusing local {MODEL_NAME}")
            _copy_converted(candidate, target, data)
            write_marker(data, _rel_files(), MARKER)
            job.progress("done", 1.0, "Ready")
            return status(data)

    job.progress("download", 0.1, f"Downloading {HF_REPO}")
    tmp_root = Path(tempfile.mkdtemp(prefix="planr-"))
    tmp_src = tmp_root / "hf"
    # convert_to_mlx refuses to write into an already-existing output directory, so keep tmp_out uncreated.
    tmp_out = tmp_root / "mlx"
    try:
        from huggingface_hub import snapshot_download
        from spark_mlx_llm import convert_to_mlx

        snapshot_download(HF_REPO, revision=HF_REVISION, local_dir=str(tmp_src))
        job.check()
        job.progress("convert", 0.75, "Converting weights for Apple MLX")
        convert_to_mlx(source=str(tmp_src), output=str(tmp_out), quantization="mixed", w8_backend="w8a8")
        job.check()
        got = sha256_file(tmp_out / "model.safetensors", job)
        if got != MODEL_SAFETENSORS_SHA:
            raise PluginError(JOB_FAILED, f"Converted model checksum mismatch ({got[:12]}...)")
        _copy_converted(tmp_out, target, data)
    except PluginError:
        raise
    except Exception as exc:  # noqa: BLE001
        raise PluginError(JOB_FAILED, f"Setup failed for {MODEL_NAME}: {exc}") from exc
    finally:
        shutil.rmtree(tmp_root, ignore_errors=True)

    write_marker(data, _rel_files(), MARKER)
    job.progress("done", 1.0, "Ready")
    return status(data)
