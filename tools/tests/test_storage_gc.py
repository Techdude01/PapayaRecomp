import contextlib
import importlib.machinery
import importlib.util
import io
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch


loader = importlib.machinery.SourceFileLoader("cosmic_storage_gc", str(Path(__file__).resolve().parents[1] / "storage-gc"))
spec = importlib.util.spec_from_loader(loader.name, loader)
gc = importlib.util.module_from_spec(spec)
loader.exec_module(gc)


class StorageGcTests(unittest.TestCase):
    def test_apply_preserves_replay_files_and_removes_instruments_bundle(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp) / "repo"
            inputs = root / "out/run-inputs/route/input.trace"
            inputs.parent.mkdir(parents=True)
            inputs.write_bytes(b"authentic replay")
            bundle = root / "out/runs/diagnostic/metal.trace"
            bundle.mkdir(parents=True)
            (bundle / "recording.bin").write_bytes(b"regenerable trace")
            with patch.object(gc, "ROOT", root), patch.object(gc.sys, "argv", ["storage-gc", "--apply", "--repo-only"]), contextlib.redirect_stdout(io.StringIO()):
                self.assertEqual(gc.main(), 0)
            self.assertEqual(inputs.read_bytes(), b"authentic replay")
            self.assertFalse(bundle.exists())

    def test_repo_only_keeps_sibling_jobs(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp) / "repo"
            root.mkdir()
            bridge = Path(tmp) / "bridge"
            job = bridge / "jobs/old"
            job.mkdir(parents=True)
            with patch.object(gc, "ROOT", root), patch.object(gc, "RUNNER_BRIDGE", bridge):
                self.assertNotIn(job, gc.plan_deletes(0, 0, 0, include_bridge=False))
                self.assertIn(job, gc.plan_deletes(0, 0, 0))

    def test_trace_symlink_is_not_a_bundle_to_delete(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp) / "repo"
            (root / "out").mkdir(parents=True)
            target = Path(tmp) / "protected"
            target.mkdir()
            link = root / "out/external.trace"
            link.symlink_to(target, target_is_directory=True)
            with patch.object(gc, "ROOT", root):
                self.assertNotIn(link, gc.plan_deletes(0, 0, 0, include_bridge=False))


if __name__ == "__main__":
    unittest.main()
