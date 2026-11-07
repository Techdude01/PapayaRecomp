import contextlib
import csv
import importlib.util
import io
from pathlib import Path
import tempfile
import unittest

spec = importlib.util.spec_from_file_location(
    "audit", Path(__file__).resolve().parents[1] / "parse_frame_time_audit.py")
audit = importlib.util.module_from_spec(spec)
spec.loader.exec_module(audit)


def record(frame, swap=None):
    fields = {key: 0 for key in audit.FrameRecord.__slots__
              if key not in ("swap_interval_ms", "main_passes", "transfer_passes", "main_render_area_pixels")}
    fields.update(frame=frame, wall_ms=20.0)
    result = audit.FrameRecord(**fields)
    result.swap_interval_ms = swap
    return result


class AuditValidationTests(unittest.TestCase):
    def test_frame_audit_preparation_fields_and_draw_residual(self):
        line = (
            "[FRAME_AUDIT] frame=12 draws=3 wall_ms=10.000 total_draw_ms=8.000 "
            "prim_ms=1.000 shader_translate_ms=0.500 sampler_prep_ms=0.250 "
            "texture_request_ms=0.750 rts_ms=0.500 pipe_ms=0.250 dyn_ms=0.250 "
            "bind_ms=0.500 shmem_ms=0.500 bar_rp_ms=0.250 vk_draw_ms=0.250 "
            "fence_wait_ms=2.000 fence_waits=3 pre_wall_fence_ms=1.250 "
            "pre_wall_fence_count=1 other_ms=3.000 resolves=1/1/0 res_bytes=64 "
            "color_clears=0 depth_clears=0 passes=2 merged_passes=0 elided_transfers=0\n"
        )
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "app.log"
            path.write_text(line)
            row = audit.parse_log_file(str(path))[0]
        self.assertEqual(row.shader_translate_ms, 0.5)
        self.assertEqual(row.sampler_prep_ms, 0.25)
        self.assertEqual(row.texture_request_ms, 0.75)
        self.assertEqual(row.dyn_ms, 0.25)
        self.assertEqual(row.pre_wall_fence_ms, 1.25)
        self.assertEqual(row.pre_wall_fence_count, 1.0)
        draw_components = (
            row.prim_ms + row.shader_translate_ms + row.sampler_prep_ms +
            row.texture_request_ms + row.rts_ms + row.pipe_ms + row.dyn_ms +
            row.bind_ms + row.shmem_ms + row.bar_rp_ms + row.vk_draw_ms + row.other_ms
        )
        self.assertAlmostEqual(draw_components, row.total_draw_ms)

    def test_legacy_frame_audit_log_still_parses(self):
        line = (
            "[FRAME_AUDIT] frame=4 draws=1 wall_ms=5.0 total_draw_ms=3.0 "
            "prim_ms=0.5 sh_samp_ms=0.8 rts_ms=0.2 pipe_ms=0.1 dyn_ms=0.1 "
            "bind_ms=0.2 shmem_ms=0.3 bar_rp_ms=0.1 vk_draw_ms=0.1 "
            "fence_wait_ms=1.0 fence_waits=1 other_ms=0.6 resolves=0/0/0 "
            "res_bytes=0 color_clears=0 depth_clears=0 passes=0\n"
        )
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "legacy.log"
            path.write_text(line)
            rows = audit.parse_log_file(str(path))
        self.assertEqual(len(rows), 1)
        self.assertIsNone(rows[0].shader_translate_ms)
        self.assertEqual(rows[0].dyn_ms, 0.1)

    def test_attachment_break_attribution_survives_csv_loading(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "audit.csv"
            row = dict.fromkeys(audit.FrameRecord.__slots__, 0)
            row["resolve_success"] = row.pop("resolve_successes")
            row.update(frame=4000, draws=548, wall_ms=11.2,
                       break_growth_only=2, break_growth_framebuffer=9,
                       break_framebuffer_only=20, retained_depth_only_draws=11,
                       transfer_guest_scope_reuses=5)
            with path.open("w", newline="") as stream:
                writer = csv.DictWriter(stream, fieldnames=list(row))
                writer.writeheader()
                writer.writerow(row)
            rows = audit.parse_csv_file(str(path))
        self.assertEqual(len(rows), 1)
        self.assertEqual(rows[0].break_growth_only, 2)
        self.assertEqual(rows[0].break_growth_framebuffer, 9)
        self.assertEqual(rows[0].break_framebuffer_only, 20)
        self.assertEqual(rows[0].retained_depth_only_draws, 11)
        self.assertEqual(rows[0].transfer_guest_scope_reuses, 5)

    def test_new_fields_are_reported_without_summing_overlaps(self):
        sample = record(1, 25.0)
        sample.exec_submit_ms = 3.5
        sample.copy_resolve_ms = 2.0
        output = io.StringIO()
        with contextlib.redirect_stdout(output):
            audit.print_single_report([sample])
        self.assertIn("exec_submit_ms", output.getvalue())
        self.assertIn("can overlap", output.getvalue())

    def test_receipt_scale_mismatch_is_rejected(self):
        receipt = dict(staged_plugin_sha256="same", resolution_scale=1,
                       capture_frame=11001, fps_audit_start=10000,
                       fps_audit_end=10999, gates={})
        with self.assertRaisesRegex(ValueError, "resolution_scale"):
            audit.validate_receipts(receipt, dict(receipt, resolution_scale=2))

    def test_appended_runs_are_rejected(self):
        with self.assertRaisesRegex(ValueError, "Duplicate"):
            audit.validate_window([record(1), record(1)])

    def test_missing_requested_end_frame_is_rejected(self):
        with self.assertRaisesRegex(ValueError, "Missing"):
            audit.validate_window([record(1)], 1, 2)

    def test_equal_length_but_different_frame_windows_are_rejected(self):
        with self.assertRaisesRegex(ValueError, "do not match"):
            audit.print_comparison_report([record(1), record(2)], [record(2), record(3)])

    def test_legacy_wall_reciprocal_is_not_labeled_swap_rate(self):
        output = io.StringIO()
        with contextlib.redirect_stdout(output):
            audit.print_comparison_report([record(1)], [record(1)])
        self.assertIn("not measured swaps", output.getvalue())
        self.assertNotIn("Guest Swap Rate", output.getvalue())

    def test_actual_swap_intervals_are_used_instead_of_partial_wall_time(self):
        output = io.StringIO()
        with contextlib.redirect_stdout(output):
            audit.print_comparison_report([record(1, 25.0)], [record(1, 40.0)])
        self.assertIn("Guest Swap Rate: 40.00 -> 25.00", output.getvalue())

    def test_same_frame_ids_do_not_hide_workload_changes(self):
        control, candidate = record(1), record(1)
        candidate.draws = 1256
        output = io.StringIO()
        with contextlib.redirect_stdout(output):
            audit.print_comparison_report([control], [candidate])
        self.assertIn("workload counters differ in 1/1", output.getvalue())

    def test_queue_columns_stay_out_of_the_exclusive_sum_and_legacy_csvs_parse(self):
        sample = record(1, 25.0)
        sample.wall_ms = 20.0
        sample.timeline_other_ms = 10.0
        sample.reset_fence_ms = 4.0
        sample.queue_acquire_ms = 6.0
        sample.queue_acquire_count = 9.0
        output = io.StringIO()
        with contextlib.redirect_stdout(output):
            audit.print_single_report([sample])
        self.assertIn("Exclusive timeline max wall error: 0.000000 ms", output.getvalue())
        self.assertIn("queue_acquire_ms", output.getvalue())

        required = [
            "frame", "draws", "wall_ms", "total_draw_ms", "prim_ms", "rts_ms", "pipe_ms",
            "bind_ms", "shmem_ms", "bar_rp_ms", "vk_draw_ms", "fence_wait_ms", "fence_waits",
            "other_ms", "resolve_attempts", "resolve_success", "resolve_empty", "resolve_bytes",
            "color_clears", "depth_clears", "passes", "timeline_other_ms", "exec_ms",
            "queue_submit_ms", "end_command_buffer_ms",
        ]
        legacy_row = {name: "0" for name in required}
        legacy_row.update(frame="7", wall_ms="20", timeline_other_ms="20")
        new_row = dict(legacy_row, reset_fence_ms="1.5", queue_acquire_ms="12.25",
                       queue_acquire_count="3")
        with tempfile.TemporaryDirectory() as directory:
            legacy_path = Path(directory) / "legacy.csv"
            new_path = Path(directory) / "queue.csv"
            for path, row in ((legacy_path, legacy_row), (new_path, new_row)):
                with path.open("w", newline="") as handle:
                    writer = csv.DictWriter(handle, fieldnames=list(row))
                    writer.writeheader()
                    writer.writerow(row)
            legacy = audit.parse_csv_file(str(legacy_path))[0]
            parsed = audit.parse_csv_file(str(new_path))[0]
        self.assertIsNone(legacy.reset_fence_ms)
        self.assertIsNone(legacy.queue_acquire_ms)
        self.assertIsNone(legacy.queue_acquire_count)
        self.assertEqual(legacy.frame, 7)
        self.assertAlmostEqual(parsed.reset_fence_ms, 1.5)
        self.assertAlmostEqual(parsed.queue_acquire_ms, 12.25)
        self.assertAlmostEqual(parsed.queue_acquire_count, 3.0)


if __name__ == "__main__":
    unittest.main()
