"""Beat This! final0, in its own process, on MPS when that device exists.

Importing torch in a CPU worker would pin memory the ONNX sessions need, so this file is
the only place torch is imported. The process loads the checkpoint once, from the path
`setup` verified, and never asks beat_this to download it. A missing file is reported
back; it is not fetched.

Jobs are `(token, mono float32, sample_rate)` and replies are
`(token, beats_seconds, downbeats_seconds, device)`. `None` shuts the process down.
"""
from __future__ import annotations

import os

import numpy as np


def device_name() -> str:
    try:
        import torch
        if torch.backends.mps.is_available():
            return "mps"
    except Exception:
        return "cpu"
    return "cpu"


def serve(checkpoint: str, jobs, results) -> None:
    os.environ.setdefault("PYTORCH_ENABLE_MPS_FALLBACK", "1")
    device = device_name()
    if not os.path.isfile(checkpoint):
        results.put(("error", "Beat This! checkpoint is not in the model pack"))
        return
    try:
        from beat_this.inference import Audio2Beats
        model = Audio2Beats(checkpoint_path=checkpoint, device=device, dbn=False)
    except Exception as error:  # noqa: BLE001
        # MPS can fail to initialise on a machine that reports it. CPU still answers.
        if device == "mps":
            device = "cpu"
            try:
                from beat_this.inference import Audio2Beats
                model = Audio2Beats(checkpoint_path=checkpoint, device="cpu", dbn=False)
            except Exception as inner:  # noqa: BLE001
                results.put(("error", f"Beat This! failed to load: {inner}"[:200]))
                return
        else:
            results.put(("error", f"Beat This! failed to load: {error}"[:200]))
            return
    results.put(("ready", device))
    while True:
        job = jobs.get()
        if job is None:
            return
        token, mono, sr = job
        try:
            beats, downs = model(np.ascontiguousarray(mono, dtype=np.float32), int(sr))
            results.put((token, np.asarray(beats, dtype=np.float64),
                         np.asarray(downs, dtype=np.float64), device))
        except Exception as error:  # noqa: BLE001 - one file must not kill the lane
            results.put((token, RuntimeError(f"Beat This! failed: {error}"[:160])))
