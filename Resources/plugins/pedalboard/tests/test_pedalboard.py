"""Security and validation regression tests for Pedalboard plugin."""
from __future__ import annotations

from pathlib import Path
import sys
import tempfile
import unittest
from unittest import mock

_SRC = Path(__file__).resolve().parents[1] / "src"
_SDK = Path(__file__).resolve().parents[2] / "sdk"
sys.path.insert(0, str(_SRC))
sys.path.insert(0, str(_SDK))

import plugin  # noqa: E402
from plugin_rpc import Job, PluginError  # noqa: E402


class PedalboardValidationTests(unittest.TestCase):
    def test_rejects_non_plugin_suffix(self) -> None:
        with tempfile.NamedTemporaryFile(suffix=".dylib") as f:
            with self.assertRaises(PluginError):
                plugin._validate_plugin_path(f.name)

    def test_rejects_unknown_plugin_attribute_overwrite(self) -> None:
        fake_plugin = mock.Mock()
        fake_plugin.parameters = {"gain": object()}
        with tempfile.TemporaryDirectory() as tmp:
            bundle = Path(tmp) / "Test.vst3"
            bundle.mkdir()
            fake_pb = mock.MagicMock()
            fake_pb.load_plugin.return_value = fake_plugin
            with mock.patch.dict(sys.modules, {"pedalboard": fake_pb}):
                with self.assertRaises(PluginError):
                    plugin._build_board({"plugin_path": str(bundle), "parameters": {"__class__": "bad"}})

    def test_rejects_in_place_output_path(self) -> None:
        with tempfile.NamedTemporaryFile(suffix=".wav") as f:
            fake_pb = mock.MagicMock()
            fake_io = mock.MagicMock()
            with mock.patch.dict(sys.modules, {"pedalboard": fake_pb, "pedalboard.io": fake_io}):
                with self.assertRaises(PluginError):
                    plugin._effects_process(
                        {"input_path": f.name, "output_path": f.name, "chain": [{"type": "Gain", "params": {}}]},
                        Job(lambda _m: None, 1),
                    )


if __name__ == "__main__":
    unittest.main()
