"""Pin validation uses synthetic artifacts, no driver loading or GPU required."""
import hashlib
import importlib.util
import json
from pathlib import Path
import tempfile
import unittest

spec = importlib.util.spec_from_file_location("driver_pin", Path(__file__).resolve().parents[1] / "driver_pin.py")
module = importlib.util.module_from_spec(spec)
spec.loader.exec_module(module)


class DriverPinTests(unittest.TestCase):
    def test_old_staged_build_cannot_replace_pin_and_corruption_fails(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            (root / "tools").mkdir()
            driver = root / "out/pinned.dylib"
            driver.parent.mkdir()
            driver.write_bytes(b"new-driver")
            (root / "out/old.dylib").write_bytes(b"old-driver")
            pin = {"artifact": "out/pinned.dylib", "sha256": hashlib.sha256(driver.read_bytes()).hexdigest()}
            (root / "tools/kosmickrisp-pin.json").write_text(json.dumps(pin))
            self.assertEqual(module.resolve_pin(root), driver.resolve())
            driver.write_bytes(b"old-driver")
            with self.assertRaisesRegex(ValueError, "hash mismatch"):
                module.resolve_pin(root)
            driver.unlink()
            with self.assertRaisesRegex(ValueError, "missing"):
                module.resolve_pin(root)
