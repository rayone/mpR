"""Process pool for analyse.batch.

CPU/ANE workers are a spawn pool. Each one loads its own ONNX sessions on the first track
and keeps them, and NEVER imports torch. Beat This! runs once in the parent coordinator
process (MPS when available, CPU otherwise) and hands the lightweight beat/downbeat
arrays into each worker job, overlapping GPU beat tracking with parallel DSP/EffNet/DCLAP
without multiplying PyTorch memory across workers or contending on GPU compute units.

The pool stays up between RPC calls so subsequent batches skip model load and CoreML
warm-up. Intra-op threads are budgeted against physical performance cores so
``workers * intra_threads <= perf_cores``.
"""
from __future__ import annotations

import multiprocessing as mp
import os
from pathlib import Path
import sys
import time
import traceback
from typing import Any, Callable

import plugin_rpc as rpc
import sessions

_BEAT_MODEL: Any = None
_BEAT_DEVICE: str | None = None
_BEAT_CHECKPOINT: str | None = None


def physical_memory_bytes() -> int:
    try:
        return int(os.sysconf("SC_PAGE_SIZE") * os.sysconf("SC_PHYS_PAGES"))
    except (ValueError, OSError):
        return 16 << 30


def default_cpu_workers() -> int:
    """Scale default pool size by physical RAM so 8 GB M3 systems stay within memory budget."""
    gb = physical_memory_bytes() / (1 << 30)
    if gb <= 9.5:
        return 1
    if gb <= 14.0:
        return 2
    return min(4, max(1, os.cpu_count() or 2))


def _worker_init(threads: int, cache_dir: str | None) -> None:
    os.environ["MPR_ORT_THREADS"] = str(threads)
    if cache_dir:
        os.environ["MPR_ORT_CACHE_DIR"] = cache_dir
    # Keep BLAS, Accelerate, librosa FFT and numba single-threaded per worker.
    os.environ.setdefault("OMP_NUM_THREADS", "1")
    os.environ.setdefault("NUMBA_NUM_THREADS", "1")
    os.environ.setdefault("MKL_NUM_THREADS", "1")
    os.environ.setdefault("VECLIB_MAXIMUM_THREADS", "1")


def _worker_flush_profiles() -> list[str]:
    return sessions.flush_profiles()


def _beat_model(checkpoint: str) -> tuple[Any, str]:
    """Single process-wide Beat This! model held in the parent coordinator process."""
    global _BEAT_MODEL, _BEAT_DEVICE, _BEAT_CHECKPOINT
    if _BEAT_MODEL is None or _BEAT_CHECKPOINT != checkpoint:
        import beats

        os.environ.setdefault("PYTORCH_ENABLE_MPS_FALLBACK", "1")
        device = beats.device_name()
        from beat_this.inference import Audio2Beats

        try:
            _BEAT_MODEL = Audio2Beats(checkpoint_path=checkpoint, device=device, dbn=False)
            _BEAT_DEVICE = device
        except Exception as exc:  # noqa: BLE001
            if device == "mps":
                print(f"analyzeR: Beat This! MPS failed ({exc}); falling back to CPU", file=sys.stderr, flush=True)
                _BEAT_MODEL = Audio2Beats(checkpoint_path=checkpoint, device="cpu", dbn=False)
                _BEAT_DEVICE = "cpu"
            else:
                raise
        _BEAT_CHECKPOINT = checkpoint
    return _BEAT_MODEL, _BEAT_DEVICE or "cpu"


def _track_beats(audio_path: str, checkpoint: str) -> tuple[Any, Any, str]:
    """Run Beat This! once in the parent process from 22.05 kHz mono and return (beats, downbeats, device)."""
    import numpy as np
    import decode

    mono_22, beat_sr = decode.decode_mono(audio_path, target_sr=decode.SR_22)
    model, device = _beat_model(checkpoint)
    beats_s, downs_s = model(mono_22, int(beat_sr))
    return (np.asarray(beats_s, dtype=np.float64), np.asarray(downs_s, dtype=np.float64), device)


def analyse_cpu(job: dict[str, Any]) -> dict[str, Any]:
    """One track on a worker: decode, DSP, EffNet (ANE/CPU) and DCLAP (never imports torch)."""
    import decode
    import track as track_mod

    try:
        prepared = decode.prepare(job["audio_path"])
        beat_times = job.get("beat_times")
        device = beat_times[2] if beat_times is not None else "none"
        result = track_mod.analyse_decoded(
            prepared, Path(job["models"]), job["dclap_dir"], beat_times, job["threads"], job["versions"]
        )
        providers = sessions.provider_summary()
        result["full_scores"]["sessions_loaded"] = sessions.loaded_count()
        result["full_scores"]["ort_providers"] = providers
        result["audio_rev"] = job["audio_rev"]
        stats = result.pop("_stats")
        return {"ok": True, "result": result, "stats": stats, "device": device, "providers": providers}
    except Exception as error:  # noqa: BLE001 - one bad file must not kill the worker
        traceback.print_exc()
        return {"ok": False, "message": f"{type(error).__name__}: {error}"[:240]}


class Pool:
    def __init__(self, checkpoint: str, workers: int, cache_dir: str | None = None):
        self.checkpoint = checkpoint
        self.workers = max(1, min(int(workers), 6))
        self.threads = sessions.thread_budget(self.workers)
        self.cache_dir = cache_dir
        ctx = mp.get_context("spawn")
        self._pool = ctx.Pool(
            processes=self.workers,
            initializer=_worker_init,
            initargs=(self.threads, cache_dir),
        )
        self.device: Any = "pending"

    def close(self) -> None:
        if os.environ.get("MPR_ORT_PROFILE_DIR"):
            try:
                pending = [self._pool.apply_async(_worker_flush_profiles) for _ in range(self.workers)]
                for handle in pending:
                    handle.get(timeout=5.0)
            except Exception:  # noqa: BLE001 - best-effort trace flush on shutdown
                pass
        self._pool.terminate()
        self._pool.join()

    def map_tracks(
        self,
        jobs: list[dict[str, Any]],
        on_done: Callable[[int], None],
        cancel_check: Callable[[], None] | None = None,
    ) -> tuple[list[dict[str, Any]], list[dict[str, Any]], dict[str, Any]]:
        started = time.perf_counter()
        results: list[dict[str, Any]] = []
        failures: list[dict[str, Any]] = []
        sessions_seen: list[int] = []
        decode_runs, backbone_runs, completed = 0, 0, 0
        devices: set[str] = set()
        providers_seen: dict[str, str] = {}
        handles: dict[int, mp.pool.ApplyResult] = {}

        def _collect_ready() -> None:
            nonlocal completed, decode_runs, backbone_runs
            for idx in [i for i, h in handles.items() if h.ready()]:
                partial = handles.pop(idx).get()
                if not partial.get("ok"):
                    failures.append({
                        "audio_rev": jobs[idx]["audio_rev"],
                        "message": partial.get("message", "analysis failed"),
                    })
                else:
                    results.append(partial["result"])
                    decode_runs += partial["stats"]["decode"]
                    backbone_runs += partial["stats"]["backbone"]
                    sessions_seen.append(partial["result"]["full_scores"]["sessions_loaded"])
                    devices.add(partial["device"])
                    providers_seen.update(partial.get("providers") or {})
                completed += 1
                on_done(completed)

        try:
            for idx, job in enumerate(jobs):
                if cancel_check is not None:
                    cancel_check()
                try:
                    job["beat_times"] = _track_beats(job["audio_path"], self.checkpoint)
                except Exception:  # noqa: BLE001 - still run CPU analysis if beat model fails
                    traceback.print_exc()
                    job["beat_times"] = None
                handles[idx] = self._pool.apply_async(analyse_cpu, (job,))
                _collect_ready()

            while handles:
                if cancel_check is not None:
                    cancel_check()
                before = len(handles)
                _collect_ready()
                if len(handles) == before:
                    time.sleep(0.02)
        except rpc.PluginError as error:
            if error.code == rpc.CANCELLED:
                # Keep warm CoreML/ONNX worker pool alive across cancellations; just drain ready items when idle.
                raise
            shutdown()
            raise
        except Exception:
            shutdown()
            raise

        self.device = next(iter(devices)) if len(devices) == 1 else sorted(devices)
        elapsed = time.perf_counter() - started
        return results, failures, {
            "seconds": round(elapsed, 3), "tracks": len(jobs),
            "tracks_per_second": round(len(jobs) / elapsed, 3) if elapsed else None,
            "beat_device": self.device, "cpu_workers": self.workers,
            "ort_threads": self.threads, "perf_cores": sessions.perf_core_count(),
            "ort_providers": providers_seen,
            "decode_runs": decode_runs, "backbone_runs": backbone_runs,
            "sessions_per_worker": sessions_seen,
        }


_POOL: Pool | None = None


def get_pool(checkpoint: str, workers: int, cache_dir: str | None = None) -> Pool:
    global _POOL
    if (
        _POOL is None
        or _POOL.workers != workers
        or _POOL.checkpoint != checkpoint
        or _POOL.cache_dir != cache_dir
    ):
        if _POOL is not None:
            _POOL.close()
        _POOL = Pool(checkpoint, workers, cache_dir=cache_dir)
    return _POOL


def shutdown() -> None:
    global _POOL
    if _POOL is not None:
        _POOL.close()
        _POOL = None
