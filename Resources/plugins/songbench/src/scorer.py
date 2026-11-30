"""SongBench scoring: the first six MuQ conformer layers plus the SongBench reward head,
in PyTorch on the CPU.

The same computation as the reference runtime MusicStudio ran before
(Resources/songbench/reference_runtime.py), split so the weights can stay loaded between
songs instead of being reloaded for every file."""
from __future__ import annotations

import gc
import math
from pathlib import Path
import time

from plugin_rpc import BAD_INPUT, JOB_FAILED, Job, PluginError
import score_tags

EVALUATOR_VERSION = "songbench-reference-cpu-v1"
SCORE_NAMES = ("Melody", "Arrangement", "Musicality", "Vocal", "Instrumental", "Mixing", "Structure")
SAMPLE_RATE = 24_000
MUQ_LAYERS = 6


def _reward_model():
    import torch
    from torch import nn

    class RewardModel(nn.Module):
        def __init__(self) -> None:
            super().__init__()
            self.attn = nn.ModuleList([
                nn.MultiheadAttention(1_024, 8, dropout=0.2, batch_first=True) for _ in range(4)
            ])
            self.ffd = nn.Sequential(nn.Linear(1_024, 4_096), nn.ReLU(), nn.Linear(4_096, 1_024))
            self.dropout = nn.Dropout(0.2)
            self.fc = nn.Linear(2_048, 7)

        def forward(self, features: torch.Tensor) -> torch.Tensor:
            features = self.ffd(features)
            attended = features
            for attention in self.attn:
                attended, _ = attention(attended, attended, attended)
            pooled = torch.cat([attended.mean(1), features.max(1).values], dim=1)
            return torch.tanh(self.fc(self.dropout(pooled))) * 4.5 + 5.5

    return RewardModel()


class Scorer:
    def __init__(self, data: Path) -> None:
        self.data = data
        self._muq = None
        self._reward = None

    def load(self) -> None:
        if self._muq is not None:
            return
        from muq import MuQ
        from safetensors.torch import load_file

        muq = MuQ.from_pretrained(str(self.data)).eval()
        muq.model.conformer.config._attn_implementation = "eager"
        reward = _reward_model().eval()
        reward.load_state_dict(load_file(str(self.data / "songbench.safetensors")), strict=True)
        self._muq, self._reward = muq, reward

    def unload(self) -> None:
        self._muq = self._reward = None
        gc.collect()

    def evaluate(self, audio_path: Path, job: Job) -> dict:
        import librosa
        import numpy as np
        import torch

        if not audio_path.is_file():
            raise PluginError(BAD_INPUT, "Audio file is missing")
        started = time.monotonic()
        job.progress("decode")
        try:
            waveform, _ = librosa.load(str(audio_path), sr=SAMPLE_RATE, mono=True)
        except Exception as error:
            raise PluginError(BAD_INPUT, "Audio could not be decoded") from error
        if waveform.size == 0:
            raise PluginError(BAD_INPUT, "Audio is empty")
        job.progress("load")
        self.load()
        job.progress("score")
        muq = self._muq
        audio = torch.tensor(waveform, dtype=torch.float32).unsqueeze(0)
        with torch.inference_mode():
            mel = muq.model.normalize(muq.model.preprocessing(audio, ["melspec_2048"]))["melspec_2048"]
            hidden = muq.model.conv(mel)
            rotary = muq.model.conformer.embed_positions(hidden)
            for index, layer in enumerate(muq.model.conformer.layers[:MUQ_LAYERS]):
                job.progress("score", index / MUQ_LAYERS)
                hidden = layer(hidden, attention_mask=None, relative_position_embeddings=rotary)
                if isinstance(hidden, tuple):
                    hidden = hidden[0]
            raw = self._reward(hidden)[0].cpu().tolist()
        values = [float(value) for value in raw]
        if any(not math.isfinite(value) or not 1.0 <= value <= 10.0 for value in values):
            raise PluginError(JOB_FAILED, "SongBench produced an invalid score")
        result = {
            "schema": "evaluate.song/2",
            "audio_path": str(audio_path),
            "scores": {name.lower(): value for name, value in zip(SCORE_NAMES, values, strict=True)},
            "overall": float(np.mean(values, dtype=np.float64)),
            "evaluator_version": EVALUATOR_VERSION,
            "device": "cpu",
        }
        job.progress("save")
        result["tags"] = score_tags.tag_values(result)
        try:
            score_tags.write(audio_path, result["tags"])
            result["tags_written"] = True
        except PluginError as error:
            # The scores are still valid; report that the file was not changed.
            result["tags_written"] = False
            result["tag_error"] = str(error)
        result["elapsed_sec"] = round(time.monotonic() - started, 3)
        return result
