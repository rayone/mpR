"""Regression tests for planR plugin setup and LLM-driven DJ naming."""
from __future__ import annotations

import hashlib
import json
from pathlib import Path
import sys
import tempfile
import types
import unittest
from unittest import mock

_PLANR_SRC = Path(__file__).resolve().parents[1] / "src"
_SDK = Path(__file__).resolve().parents[2] / "sdk"
sys.path.insert(0, str(_PLANR_SRC))
sys.path.insert(0, str(_SDK))

import artifact  # noqa: E402
import plugin  # noqa: E402
from plugin_rpc import Job  # noqa: E402


class PlanRSetupTests(unittest.TestCase):
    def test_convert_to_mlx_receives_nonexistent_output_dir(self) -> None:
        """Regression: spark_mlx_llm.convert_to_mlx fails with 'Output already exists' if output dir is pre-created."""
        fake_weights = b"fake-spark-weights"
        fake_sha = hashlib.sha256(fake_weights).hexdigest()

        def fake_snapshot_download(repo: str, revision: str, local_dir: str) -> str:
            Path(local_dir).mkdir(parents=True, exist_ok=True)
            (Path(local_dir) / "raw.bin").write_bytes(b"raw")
            return local_dir

        def fake_convert_to_mlx(source: str, output: str, quantization: str, w8_backend: str) -> dict:
            out_path = Path(output)
            if out_path.exists():
                raise FileExistsError(f"Output already exists: {output}")
            out_path.mkdir(parents=True, exist_ok=False)
            for name in artifact.REQUIRED_FILES:
                (out_path / name).write_bytes(fake_weights if name == "model.safetensors" else b"{}")
            return {"status": "ok"}

        fake_hf = types.ModuleType("huggingface_hub")
        fake_hf.snapshot_download = fake_snapshot_download  # type: ignore[attr-defined]
        fake_spark = types.ModuleType("spark_mlx_llm")
        fake_spark.convert_to_mlx = fake_convert_to_mlx  # type: ignore[attr-defined]

        with tempfile.TemporaryDirectory() as tmp:
            data = Path(tmp) / "data"
            job = Job(send=lambda _m: None, request_id=1)
            with (
                mock.patch.object(artifact, "_candidate_dirs", return_value=[]),
                mock.patch.object(artifact, "MODEL_SAFETENSORS_SHA", fake_sha),
                mock.patch.dict(sys.modules, {"huggingface_hub": fake_hf, "spark_mlx_llm": fake_spark}),
            ):
                res = artifact.setup(data, job)
            self.assertTrue(res["ready"])
            self.assertTrue((data / "model" / "model.safetensors").is_file())

    def test_resolve_display_name_supports_other_llms(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            data = Path(tmp) / "data"
            data.mkdir()
            self.assertEqual(plugin.resolve_display_name(data), "DJ Spark")

            (data / "config.json").write_text(json.dumps({"llm_name": "Gemini"}), encoding="utf-8")
            self.assertEqual(plugin.resolve_display_name(data), "DJ Gemini")

            (data / "config.json").write_text(json.dumps({"display_name": "DJ Qwen"}), encoding="utf-8")
            self.assertEqual(plugin.resolve_display_name(data), "DJ Qwen")

    def test_curate_reply_parser_sanitizes_and_recovers(self) -> None:
        sel, rej = plugin._parse_curate_reply('{"selected_ids":[3, 1, 3, 99, 2],"rejected_ids":[2, 4, -1]}', max_id=10)
        self.assertEqual(sel, [3, 1, 2])
        self.assertEqual(rej, [4])

        # Fallback regex recovery when a small model drops a comma inside an array
        sel2, rej2 = plugin._parse_curate_reply('{"selected_ids":[1, 5 7],"rejected_ids":[2, 8]}', max_id=10)
        self.assertEqual(sel2, [1, 5, 7])
        self.assertEqual(rej2, [2, 8])

        self.assertEqual(plugin._clean_single_line("Dreamy trance.\nGlobal Metadata\t120 BPM"), "Dreamy trance. Global Metadata 120 BPM")


if __name__ == "__main__":
    unittest.main()
