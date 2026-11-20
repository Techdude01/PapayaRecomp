import importlib.machinery
import importlib.util
import json
from pathlib import Path
import tempfile
import unittest

path = Path(__file__).resolve().parents[1] / "metal-timing-summary"
loader = importlib.machinery.SourceFileLoader("metal_timing_summary", str(path))
spec = importlib.util.spec_from_loader(loader.name, loader)
module = importlib.util.module_from_spec(spec)
loader.exec_module(module)


class MetalTimingSummaryTests(unittest.TestCase):
    def test_overlapping_envelopes_are_not_summed_wall_time(self):
        records = [{"gpu_start_ns": a * 1000000, "gpu_end_ns": b * 1000000}
                   for a, b in [(1, 26), (11, 36), (21, 46)]]
        result = module.envelope_stats(records)
        self.assertEqual(result["sum_envelopes_ms"], 75)
        self.assertEqual(result["envelope_union_ms"], 45)
        self.assertEqual(result["mean_completion_spacing_ms"], 10)
        self.assertEqual(result["overlapping_adjacent_pairs"], 2)

    def test_stream_selection_uses_guest_ids_and_presentation_timestamps(self):
        with tempfile.TemporaryDirectory() as tmp:
            diag = Path(tmp)
            records = [
                {"type": "submission", "presentation": False, "frame": 8,
                 "gpu_start_ns": 1000000, "gpu_end_ns": 26000000},
                {"type": "submission", "presentation": False, "frame": 9,
                 "gpu_start_ns": 11000000, "gpu_end_ns": 36000000},
                {"type": "submission", "presentation": True, "frame": 999,
                 "gpu_start_ns": 20000000, "gpu_end_ns": 21000000},
                {"type": "submission", "presentation": True, "frame": 8,
                 "gpu_start_ns": 50000000, "gpu_end_ns": 51000000},
                {"type": "submission", "presentation": False, "frame": 10,
                 "gpu_start_ns": 0, "gpu_end_ns": 0},
            ]
            (diag / "gpu-census.jsonl").write_text("\n".join(map(json.dumps, records)))
            result = module.gpu_streams(diag, [({"frame": 8}, {}), ({"frame": 9}, {})])
            self.assertEqual(result["executor"]["buffer_count"], 2)
            self.assertEqual(result["executor"]["mean_completion_spacing_ms"], 10)
            self.assertEqual(result["presentation"]["buffer_count"], 1)
            self.assertIsNone(result["presentation"]["mean_completion_spacing_ms"])
            self.assertEqual(result["invalid_timestamp_records"], 1)

    def test_excludes_partial_and_window_capture_intervals(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            diag = root / "diagnostics"
            diag.mkdir()
            rows = []
            for i in range(4):
                rows.append({"complete_present": i != 3, "last_sequence": i,
                             "interval_ms": 100 * (i + 1), "outside_executor_ms": 2,
                             "snapshot_bytes": 512 * 1024 * 1024,
                             "gpu_execution_ms": 20, "gpu_timestamped_buffers": 1,
                             "gpu_completed_buffers": 2,
                             "cpu_wall_ms_inclusive": {"draw": 80, "guest_snapshot": 40}})
                p = diag / f"present-{i}"
                p.mkdir()
                (p / "present-timing.json").write_text(json.dumps({"window_capture_wait_ms": 10 if i == 1 else 0}))
            (diag / "frame-timing.jsonl").write_text("\n".join(json.dumps(r) for r in rows))
            result = module.summarize(root, 1)
            self.assertEqual(result["selected_intervals"], 1)
            self.assertEqual(result["excluded_window_captures"], 1)
            self.assertEqual(result["incomplete_records"], 1)
            self.assertEqual(result["interval_ms"]["mean"], 300)
            self.assertAlmostEqual(result["aggregate_guest_present_fps"], 1000 / 300)
            self.assertEqual(result["snapshot_mib_per_frame"]["mean"], 512)
            self.assertEqual(result["gpu_completed_buffers"], 2)
            self.assertEqual(result["gpu_timestamped_buffers"], 1)
            with self.assertRaises(ValueError):
                module.summarize(root, 4)
