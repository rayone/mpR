"""Module-level ONNX Runtime session registry and Apple Silicon execution policy.

One InferenceSession per model per process, created on first use and reused across
every track in the worker's lifetime. Threading is budgeted against physical
performance cores so ``workers * intra_op_num_threads <= perf_cores``, with thread
spinning disabled and dynamic block chunking enabled to avoid contention with DSP.

Fixed-shape CNNs can opt into CoreMLExecutionProvider (``CPUAndNeuralEngine``, never
``ALL`` so PyTorch MPS on the GPU is untouched) with pinned static dimensions,
versioned per-bucket ``ModelCacheDirectory`` (lock-protected across workers), and a
single startup warm-up pass. Tiny MLP heads and dynamic-shape models stay on CPU.
"""
from __future__ import annotations

from dataclasses import dataclass
import fcntl
import json
import os
from pathlib import Path
import subprocess
from typing import Any

import numpy as np

_SESSIONS: dict[tuple[str, str], SessionHandle] = {}
_META: dict[str, dict[str, Any]] = {}
_ALL_HANDLES: list[SessionHandle] = []
LOADED: list[str] = []
_PERF_CORES: int | None = None
_LOG_CONFIGURED = False


@dataclass(frozen=True)
class CoreMLSpec:
    """Static-shape CoreML compilation contract for one CNN model."""

    model_format: str  # "NeuralNetwork" (FP16 ANE) or "MLProgram" (BNNS/AMX FP32)
    cache_key: str
    free_dims: tuple[tuple[str, int], ...]
    warmup_shape: tuple[int, ...]


@dataclass
class SessionHandle:
    """InferenceSession paired with tensor metadata cached once at startup."""

    sess: Any
    name: str
    input_names: tuple[str, ...]
    output_names: tuple[str, ...]
    output_shapes: tuple[tuple[Any, ...], ...]
    provider: str
    profiling: bool = False
    _profile_flushed: bool = False

    def run_single(
        self,
        array: np.ndarray,
        output_names: list[str] | None = None,
    ) -> list[np.ndarray]:
        feed = np.ascontiguousarray(array, dtype=np.float32)
        return self.sess.run(output_names, {self.input_names[0]: feed})

    def run_feed(
        self,
        feed: dict[str, np.ndarray],
        output_names: list[str] | None = None,
    ) -> list[np.ndarray]:
        return self.sess.run(output_names, feed)

    def end_profiling(self) -> str | None:
        if not self.profiling or self._profile_flushed:
            return None
        self._profile_flushed = True
        return str(self.sess.end_profiling())


def perf_core_count() -> int:
    """Physical performance cores on Apple Silicon (fallback: logical CPU count)."""
    global _PERF_CORES
    if _PERF_CORES is None:
        try:
            raw = subprocess.check_output(
                ["sysctl", "-n", "hw.perflevel0.physicalcpu"],
                stderr=subprocess.DEVNULL,
                text=True,
            ).strip()
            count = int(raw)
            _PERF_CORES = count if count > 0 else (os.cpu_count() or 4)
        except (OSError, ValueError, subprocess.SubprocessError):
            _PERF_CORES = os.cpu_count() or 4
    return _PERF_CORES


def thread_budget(workers: int = 1) -> int:
    """Intra-op thread cap so ``workers * intra_threads <= physical perf cores``."""
    raw = os.environ.get("MPR_ORT_THREADS")
    if raw:
        try:
            return max(1, int(raw))
        except ValueError:
            pass
    return max(1, perf_core_count() // max(1, int(workers)))


def cache_root() -> Path:
    """Persistent cache root outside the replaceable plugin version directory."""
    raw = os.environ.get("MPR_ORT_CACHE_DIR") or os.environ.get("PLUGIN_CACHE_DIR")
    if raw:
        return Path(raw).expanduser().resolve()
    return (Path.home() / "Library/Caches/mpR/analyzer").resolve()


def coreml_cache_dir(cache_key: str, ort_version: str) -> Path:
    """Version- and shape-isolated CoreML compile cache directory."""
    return cache_root() / "coreml" / f"ort-{ort_version}" / cache_key


def _configure_ort_logging(ort: Any) -> int:
    global _LOG_CONFIGURED
    profile_plan = os.environ.get("MPR_ORT_PROFILE_COMPUTE_PLAN") == "1"
    severity = 1 if profile_plan else 3
    if not _LOG_CONFIGURED or profile_plan:
        ort.set_default_logger_severity(severity)
        _LOG_CONFIGURED = True
    return severity


def _build_session_options(
    ort: Any,
    model_path: str,
    intra_threads: int,
    free_dims: tuple[tuple[str, int], ...] = (),
) -> tuple[Any, bool]:
    opts = ort.SessionOptions()
    opts.graph_optimization_level = ort.GraphOptimizationLevel.ORT_ENABLE_ALL
    opts.execution_mode = ort.ExecutionMode.ORT_SEQUENTIAL
    opts.intra_op_num_threads = max(1, int(intra_threads))
    opts.inter_op_num_threads = 1
    opts.enable_mem_pattern = True
    opts.enable_cpu_mem_arena = True
    opts.log_severity_level = _configure_ort_logging(ort)
    opts.add_session_config_entry("session.intra_op.allow_spinning", "0")
    opts.add_session_config_entry("session.inter_op.allow_spinning", "0")
    opts.add_session_config_entry("session.dynamic_block_base", "4")
    for dim_name, dim_value in free_dims:
        opts.add_free_dimension_override_by_name(dim_name, int(dim_value))

    profiling = False
    profile_dir = os.environ.get("MPR_ORT_PROFILE_DIR")
    if profile_dir:
        out_dir = Path(profile_dir).expanduser().resolve()
        out_dir.mkdir(parents=True, exist_ok=True)
        stem = Path(model_path).stem
        opts.enable_profiling = True
        opts.profile_file_prefix = str(out_dir / f"{stem}_{os.getpid()}")
        profiling = True
    return opts, profiling


def _coreml_allowed(ort: Any, spec: CoreMLSpec | None) -> bool:
    if spec is None:
        return False
    if os.environ.get("MPR_ORT_PROVIDER", "auto").strip().lower() == "cpu":
        return False
    return "CoreMLExecutionProvider" in ort.get_available_providers()


def _init_coreml_session(
    ort: Any,
    model_path: str,
    intra_threads: int,
    spec: CoreMLSpec,
) -> tuple[Any, bool]:
    cdir = coreml_cache_dir(spec.cache_key, ort.__version__)
    cdir.mkdir(parents=True, exist_ok=True)
    provider_cfg: dict[str, str] = {
        "ModelFormat": spec.model_format,
        "MLComputeUnits": "CPUAndNeuralEngine",
        "RequireStaticInputShapes": "1",
        "ModelCacheDirectory": str(cdir),
    }
    if os.environ.get("MPR_ORT_PROFILE_COMPUTE_PLAN") == "1":
        provider_cfg["ProfileComputePlan"] = "1"

    opts, profiling = _build_session_options(ort, model_path, intra_threads, spec.free_dims)
    # Serialize first-run CoreML compilation across pool workers sharing the same cache dir.
    lock_path = cdir / ".compile.lock"
    with open(lock_path, "a+", encoding="utf-8") as lock_file:
        fcntl.flock(lock_file.fileno(), fcntl.LOCK_EX)
        try:
            sess = ort.InferenceSession(
                model_path,
                sess_options=opts,
                providers=[("CoreMLExecutionProvider", provider_cfg), "CPUExecutionProvider"],
            )
            in_name = sess.get_inputs()[0].name
            sess.run(None, {in_name: np.zeros(spec.warmup_shape, dtype=np.float32)})
        finally:
            fcntl.flock(lock_file.fileno(), fcntl.LOCK_UN)
    return sess, profiling


def create_ort_session(
    model_path: str,
    intra_threads: int | None = None,
    coreml: CoreMLSpec | None = None,
) -> SessionHandle:
    """Create a tuned InferenceSession wrapped in a metadata-cached SessionHandle."""
    import onnxruntime as ort

    threads = thread_budget() if intra_threads is None else max(1, int(intra_threads))
    sess = None
    profiling = False
    if _coreml_allowed(ort, coreml) and coreml is not None:
        try:
            sess, profiling = _init_coreml_session(ort, model_path, threads, coreml)
        except Exception as exc:  # noqa: BLE001 - fall back to CPU if CoreML compilation fails
            import sys
            print(f"analyzeR: CoreML init failed for {Path(model_path).stem} ({exc}); falling back to CPU", file=sys.stderr, flush=True)
            sess = None
    if sess is None:
        opts, profiling = _build_session_options(ort, model_path, threads)
        sess = ort.InferenceSession(
            model_path,
            sess_options=opts,
            providers=["CPUExecutionProvider"],
        )

    active = sess.get_providers()
    provider = active[0] if active else "CPUExecutionProvider"
    handle = SessionHandle(
        sess=sess,
        name=Path(model_path).stem,
        input_names=tuple(inp.name for inp in sess.get_inputs()),
        output_names=tuple(out.name for out in sess.get_outputs()),
        output_shapes=tuple(tuple(out.shape) for out in sess.get_outputs()),
        provider=provider,
        profiling=profiling,
    )
    _ALL_HANDLES.append(handle)
    return handle


def session(
    models: Path,
    name: str,
    intra_threads: int | None = None,
    coreml: CoreMLSpec | None = None,
) -> SessionHandle:
    """Return the process-wide SessionHandle for ``name``, loaded on first call."""
    key = (str(models), name)
    found = _SESSIONS.get(key)
    if found is None:
        path = models / f"{name}.onnx"
        if not path.is_file():
            raise FileNotFoundError(f"missing model {name}")
        found = create_ort_session(str(path), intra_threads=intra_threads, coreml=coreml)
        _SESSIONS[key] = found
        LOADED.append(name)
        meta_path = models / f"{name}.json"
        if meta_path.is_file():
            _META[name] = json.loads(meta_path.read_text(encoding="utf-8"))
    return found


def classes(name: str) -> list[str]:
    meta = _META.get(name) or {}
    return list(meta.get("classes") or [])


def run(
    handle: Any,
    array: np.ndarray,
    output_names: list[str] | None = None,
) -> list[np.ndarray]:
    """One contiguous float32 forward pass using cached input/output names."""
    if isinstance(handle, SessionHandle):
        return handle.run_single(array, output_names=output_names)
    feed = np.ascontiguousarray(array, dtype=np.float32)
    name = handle.get_inputs()[0].name
    return handle.run(output_names, {name: feed})


def flush_profiles() -> list[str]:
    """Finalize any enabled ORT profiling traces and return written file paths."""
    written: list[str] = []
    for handle in _ALL_HANDLES:
        path = handle.end_profiling()
        if path:
            written.append(path)
    return written


def provider_summary() -> dict[str, str]:
    """Map of loaded model stem -> active execution provider in this process."""
    return {handle.name: handle.provider for handle in _ALL_HANDLES}


def reset_for_tests() -> None:
    _SESSIONS.clear()
    _META.clear()
    _ALL_HANDLES.clear()
    LOADED.clear()


def loaded_count() -> int:
    return len(_SESSIONS)
