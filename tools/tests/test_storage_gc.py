import contextlib
import fcntl
import importlib.machinery
import importlib.util
import io
import json
import os
from pathlib import Path
import tempfile
import time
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
            bundle = root / "out/legacy-diagnostic/metal.trace"
            bundle.mkdir(parents=True)
            (bundle / "recording.bin").write_bytes(b"regenerable trace")
            with patch.object(gc, "ROOT", root), patch.object(gc.sys, "argv", ["storage-gc", "--apply", "--repo-only"]), contextlib.redirect_stdout(io.StringIO()):
                self.assertEqual(gc.main(), 0)
            self.assertEqual(inputs.read_bytes(), b"authentic replay")
            self.assertFalse(bundle.exists())

    def test_managed_artifact_retention(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp).resolve() / "repo"
            now = time.time()

            def timestamp(path, days):
                os.utime(path, (now - days * gc.DAY,) * 2)

            def make_run(name, days, completed=True):
                run = root / "out/runs" / name
                run.mkdir(parents=True)
                for filename in ("frame.ppm", "snapshot.packed", "capture.writes",
                                 "frame-timing.jsonl", "input.trace", "raw.bin"):
                    path = run / filename
                    path.write_bytes(b"capture")
                    timestamp(path, days)
                (run / "manifest.json").write_text(json.dumps({
                    "status": "captured" if completed else "preparing",
                    "ended_at": now - days * gc.DAY,
                }))
                if completed:
                    (run / "summary.json").write_text("{}")
                    timestamp(run / "summary.json", days)
                bundle = run / "gameplay.gputrace"
                bundle.mkdir()
                (bundle / "resource.png").touch()
                timestamp(bundle, days)
                return run

            expired = make_run("expired", 8)
            two_days = make_run("two-days", 2)
            recent = make_run("recent", 0)
            preparing = make_run("preparing", 8, completed=False)
            pinned = make_run(sorted(gc.PINNED_RUNS)[0], 8)
            (expired / "alias.png").symlink_to(pinned / "frame.ppm")
            with patch.object(gc, "ROOT", root), contextlib.redirect_stdout(io.StringIO()):
                self.assertEqual(gc.run_artifact_gc(apply=False), 0)
                self.assertTrue((expired / "frame.ppm").exists())
                self.assertEqual(gc.daily_artifact_gc(), 0)
                with patch.object(gc, "run_artifact_gc") as cleanup:
                    self.assertEqual(gc.daily_artifact_gc(), 0)
                    cleanup.assert_not_called()

            for filename in ("frame.ppm", "snapshot.packed", "capture.writes",
                             "frame-timing.jsonl", "gameplay.gputrace"):
                self.assertFalse((expired / filename).exists())
            for filename in ("manifest.json", "summary.json", "input.trace", "raw.bin", "alias.png"):
                self.assertTrue((expired / filename).exists())
            self.assertFalse((two_days / "frame.ppm").exists())
            for filename in ("snapshot.packed", "frame-timing.jsonl", "gameplay.gputrace/resource.png"):
                self.assertTrue((two_days / filename).exists())
            for run in (recent, preparing, pinned):
                self.assertTrue((run / "frame.ppm").exists())
            with patch.object(gc, "ROOT", root), contextlib.redirect_stdout(io.StringIO()):
                self.assertEqual(gc.run_artifact_gc(apply=True, backfill=True,
                                                    keep_runs={recent.name}), 0)
            for filename in ("snapshot.packed", "frame-timing.jsonl", "gameplay.gputrace"):
                self.assertFalse((two_days / filename).exists())
            for run in (recent, preparing, pinned):
                self.assertTrue((run / "frame.ppm").exists())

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

    def test_reap_abandoned_run_protects_active_and_pinned_runs(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp).resolve()
            runs = root / "out/runs"
            now = time.time()

            def make_run(name, hours, pid=None):
                run = runs / name
                run.mkdir(parents=True)
                paths = [run / "manifest.json", run / "launch.json"]
                paths[0].write_text(json.dumps({"id": name, "status": "preparing"}))
                paths[1].write_text(json.dumps({"pid": pid}))
                for path in (*paths, run):
                    os.utime(path, (now - hours * 3600,) * 2)
                return run

            old = make_run("old", 3)
            recent = make_run("recent", 1)
            live = make_run("live", 3, os.getpid())
            pinned = make_run(sorted(gc.PINNED_RUNS)[0], 3)
            latest = runs / "latest.json"
            latest.write_text(json.dumps({"directory": str(old)}))
            with patch.object(gc, "ROOT", root), contextlib.redirect_stdout(io.StringIO()):
                self.assertEqual(gc.reap_abandoned_runs(apply=False), 0)
                self.assertTrue(old.is_dir())
                with (runs / ".runner.lock").open("a") as lock:
                    fcntl.flock(lock, fcntl.LOCK_EX)
                    self.assertEqual(gc.reap_abandoned_runs(apply=True), 0)
                    self.assertTrue(old.is_dir())
                self.assertEqual(gc.reap_abandoned_runs(apply=True), 0)
            self.assertFalse(old.exists())
            self.assertEqual(json.loads(latest.read_text())["directory"], str(recent))
            for run in (recent, live, pinned):
                self.assertTrue(run.is_dir())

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
