"""Unit and parity tests for analyzeR ONNX Runtime session policy and Apple Silicon ANE."""
from __future__ import annotations

import os
from pathlib import Path
import sys
import tempfile
import unittest

import numpy as np

_ANALYZER_SRC = Path(__file__).resolve().parents[1] / "src"
_SDK_SRC = Path(__file__).resolve().parents[2] / "sdk"
sys.path.insert(0, str(_ANALYZER_SRC))
sys.path.insert(0, str(_SDK_SRC))

import dclap  # noqa: E402
import effnet  # noqa: E402
import sessions  # noqa: E402

_DATA_ROOT = Path.home() / "Library/Application Support/mpR"
_ESSENTIA = (
    _DATA_ROOT / "plugins/analyzer/data/models"
    if (_DATA_ROOT / "plugins/analyzer/data/models/discogs-effnet-bsdynamic-1.onnx").is_file()
    else _DATA_ROOT / "models/essentia"
)
_DCLAP = (
    _DATA_ROOT / "plugins/analyzer/data/dclap"
    if (_DATA_ROOT / "plugins/analyzer/data/dclap/model_epoch_36.onnx").is_file()
    else _DATA_ROOT / "models/dclap"
)


def _cosine(a: np.ndarray, b: np.ndarray) -> np.ndarray:
    a2 = a.reshape(-1, a.shape[-1]).astype(np.float64)
    b2 = b.reshape(-1, b.shape[-1]).astype(np.float64)
    return np.sum(a2 * b2, axis=-1) / (np.linalg.norm(a2, axis=-1) * np.linalg.norm(b2, axis=-1) + 1e-12)


class TestOrtSessionPolicy(unittest.TestCase):
    def setUp(self) -> None:
        self._env_backup = dict(os.environ)
        sessions.reset_for_tests()
        dclap.reset_for_tests()

    def tearDown(self) -> None:
        os.environ.clear()
        os.environ.update(self._env_backup)
        sessions.reset_for_tests()
        dclap.reset_for_tests()

    def test_thread_budget_never_oversubscribes_perf_cores(self) -> None:
        os.environ.pop("MPR_ORT_THREADS", None)
        pcores = sessions.perf_core_count()
        self.assertGreaterEqual(pcores, 1)
        for workers in (1, 2, 4, 6):
            intra = sessions.thread_budget(workers)
            self.assertGreaterEqual(intra, 1)
            if workers <= pcores:
                self.assertLessEqual(workers * intra, pcores)

    def test_thread_budget_respects_env_override(self) -> None:
        os.environ["MPR_ORT_THREADS"] = "3"
        self.assertEqual(sessions.thread_budget(4), 3)

    def test_coreml_cache_dir_isolates_ort_version_and_bucket(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            os.environ["MPR_ORT_CACHE_DIR"] = td
            p1 = sessions.coreml_cache_dir("effnet-nn-b16", "1.32.0")
            p2 = sessions.coreml_cache_dir("effnet-nn-b64", "1.32.0")
            p3 = sessions.coreml_cache_dir("effnet-nn-b16", "1.33.0")
            self.assertNotEqual(p1, p2)
            self.assertNotEqual(p1, p3)
            self.assertIn("ort-1.32.0", str(p1))
            self.assertEqual(p1.name, "effnet-nn-b16")

    def test_session_options_enforce_no_spin_and_dynamic_block(self) -> None:
        import onnxruntime as ort

        opts, profiling = sessions._build_session_options(ort, "/tmp/demo.onnx", intra_threads=2)
        self.assertFalse(profiling)
        self.assertEqual(opts.intra_op_num_threads, 2)
        self.assertEqual(opts.inter_op_num_threads, 1)
        self.assertEqual(opts.execution_mode, ort.ExecutionMode.ORT_SEQUENTIAL)
        self.assertEqual(opts.get_session_config_entry("session.intra_op.allow_spinning"), "0")
        self.assertEqual(opts.get_session_config_entry("session.inter_op.allow_spinning"), "0")
        self.assertEqual(opts.get_session_config_entry("session.dynamic_block_base"), "4")

    @unittest.skipUnless((_ESSENTIA / "discogs-effnet-bsdynamic-1.onnx").is_file(), "local EffNet model absent")
    def test_effnet_coreml_vs_cpu_parity_and_head_cpu_pinning(self) -> None:
        rng = np.random.default_rng(7)
        # Synthetic 16 kHz harmonic + percussive signal (6 seconds -> 5 patches, tests tail padding < 16)
        t = np.arange(16000 * 6, dtype=np.float32) / 16000.0
        y16 = (0.3 * np.sin(2 * np.pi * 220 * t) + 0.15 * np.sin(2 * np.pi * 440 * t)
               + 0.05 * rng.normal(size=len(t))).astype(np.float32)

        with tempfile.TemporaryDirectory() as td:
            os.environ["MPR_ORT_CACHE_DIR"] = td
            os.environ["MPR_ORT_PROVIDER"] = "cpu"
            cpu_res = effnet.analyse(_ESSENTIA, y16, threads=2)
            cpu_providers = sessions.provider_summary()
            self.assertEqual(cpu_providers["discogs-effnet-bsdynamic-1"], "CPUExecutionProvider")

            sessions.reset_for_tests()
            os.environ["MPR_ORT_PROVIDER"] = "auto"
            ane_res = effnet.analyse(_ESSENTIA, y16, threads=1)
            ane_providers = sessions.provider_summary()

            # Backbone runs on CoreML ANE; all 16 tiny MLP heads stay strictly on CPU.
            self.assertEqual(ane_providers["discogs-effnet-bsdynamic-1"], "CoreMLExecutionProvider")
            for name, provider in ane_providers.items():
                if name != "discogs-effnet-bsdynamic-1":
                    self.assertEqual(provider, "CPUExecutionProvider", f"head {name} must stay on CPU")

            emb_cos = float(_cosine(cpu_res["embeddings"], ane_res["embeddings"]).min())
            sty_cos = float(_cosine(cpu_res["styles_mean"][None], ane_res["styles_mean"][None])[0])
            self.assertGreaterEqual(emb_cos, 0.998, f"EffNet FP16 embedding cosine drifted: {emb_cos}")
            self.assertGreaterEqual(sty_cos, 0.998, f"EffNet FP16 styles cosine drifted: {sty_cos}")
            self.assertFalse(np.isnan(ane_res["embeddings"]).any())
            facets = {t["facet"] for t in ane_res["tags"]}
            self.assertTrue({"style", "genre", "mood", "mtt", "instrument"}.issubset(facets))

    @unittest.skipUnless((_ESSENTIA / "skey.onnx").is_file(), "local S-KEY model absent")
    def test_skey_key_detection_and_calibrated_confidence(self) -> None:
        import harmony

        # Pure A-minor harmonic triad (A3=220, C4=261.63, E4=329.63, A4=440) at 22.05 kHz
        t = np.arange(22050 * 8, dtype=np.float32) / 22050.0
        y22 = (0.4 * np.sin(2 * np.pi * 220.0 * t)
               + 0.3 * np.sin(2 * np.pi * 261.63 * t)
               + 0.3 * np.sin(2 * np.pi * 329.63 * t)
               + 0.2 * np.sin(2 * np.pi * 440.0 * t)).astype(np.float32)
        res = harmony.harmony(y22, models_dir=_ESSENTIA, threads=1, first_audible=0.0)
        self.assertIn(res["camelot"], ("8A", "8B"))
        self.assertGreaterEqual(res["correlation"], 0.4)
        self.assertGreaterEqual(res["margin_far"], 0.05)

    @unittest.skipUnless((_DCLAP / "model_epoch_36.onnx").is_file(), "local DCLAP model absent")
    def test_dclap_audio_coreml_parity_and_text_cpu_pinning(self) -> None:
        t = np.arange(48000 * 12, dtype=np.float32) / 48000.0
        y48 = (0.3 * np.sin(2 * np.pi * 330 * t) + 0.1 * np.sin(2 * np.pi * 660 * t)).astype(np.float32)

        with tempfile.TemporaryDirectory() as td:
            os.environ["MPR_ORT_CACHE_DIR"] = td
            os.environ["MPR_ORT_PROVIDER"] = "cpu"
            cpu_out = dclap.embed(y48, str(_DCLAP), threads=2)
            self.assertIsNotNone(cpu_out)

            sessions.reset_for_tests()
            dclap.reset_for_tests()
            os.environ["MPR_ORT_PROVIDER"] = "auto"
            auto_out = dclap.embed(y48, str(_DCLAP), threads=1)
            self.assertIsNotNone(auto_out)
            cos = float(_cosine(cpu_out["windows"], auto_out["windows"]).min())
            self.assertGreaterEqual(cos, 0.9999, f"DCLAP cosine drifted: {cos}")

            # Text tower always stays on CPUExecutionProvider (dynamic batch size).
            import importlib.util

            if importlib.util.find_spec("tokenizers") is not None:
                text_out = dclap.embed_texts(["warm melodic house", "dark techno"], str(_DCLAP), threads=1)
                self.assertEqual(text_out["dimensions"], 512)
                self.assertTrue(len(text_out["vectors"]) > 0)
            else:
                text_handle = sessions.create_ort_session(
                    str(_DCLAP / "clap_text_model.onnx"),
                    intra_threads=1,
                    coreml=None,
                )
                self.assertEqual(text_handle.provider, "CPUExecutionProvider")

            providers = sessions.provider_summary()
            self.assertEqual(providers["clap_text_model"], "CPUExecutionProvider")

    @unittest.skipUnless((_ESSENTIA / "discogs-effnet-bsdynamic-1.onnx").is_file(), "local EffNet model absent")
    def test_profiling_toggle_writes_perfetto_trace(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            os.environ["MPR_ORT_PROVIDER"] = "cpu"
            os.environ["MPR_ORT_PROFILE_DIR"] = td
            handle = sessions.create_ort_session(
                str(_ESSENTIA / "danceability-discogs-effnet-1.onnx"),
                intra_threads=1,
            )
            handle.run_single(np.zeros((4, 1280), dtype=np.float32))
            traces = sessions.flush_profiles()
            self.assertEqual(len(traces), 1)
            self.assertTrue(Path(traces[0]).is_file())


if __name__ == "__main__":
    unittest.main()
