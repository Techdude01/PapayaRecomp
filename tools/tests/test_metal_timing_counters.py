import json
from pathlib import Path
import tempfile
import unittest
import importlib.machinery
import importlib.util

summary_path = Path(__file__).resolve().parents[1] / "metal-timing-summary"
loader = importlib.machinery.SourceFileLoader("metal_timing_summary", str(summary_path))
spec = importlib.util.spec_from_loader(loader.name, loader)
summary_module = importlib.util.module_from_spec(spec)
loader.exec_module(summary_module)


class MetalTimingCountersTests(unittest.TestCase):
    def test_schema_and_counters_backward_compatibility(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            diag = root / "diagnostics"
            diag.mkdir()
            rows = []
            for i in range(5):
                row = {
                    "frame": i,
                    "last_sequence": i,
                    "complete_present": True,
                    "error": "",
                    "interval_ms": 16.6,
                    "guest_present_fps": 60.0,
                    "first_interval": (i == 0),
                    "cpu_wall_ms_inclusive": {
                        "draw": 10.0,
                        "clear": 1.0,
                        "resolve": 1.0,
                        "present": 0.5,
                        "other_command": 0.1,
                        "command_evidence": 0.1,
                        "prune": 0.1,
                        "shader_translate_compile": 0.1,
                        "pipeline_create": 0.1,
                        "guest_snapshot": 0.1,
                        "texture_upload": 1.5,
                        "color_readback": 0.0,
                        "depth_readback": 0.0,
                        "rect_clear": 0.0,
                        "gpu_wait": 0.5,
                        "draw_evidence": 0.0,
                        "resolve_guest_writeback_and_evidence": 0.0,
                        "post_resolve_readback_and_evidence": 0.0,
                        "resolve_cpu_validation_encoding": 0.0,
                        "resolve_offset_handling": 0.0,
                        "resolve_completion_wait": 0.0,
                        "resolve_bookkeeping": 0.0,
                        "clear_bookkeeping": 0.0,
                        "write_watch_arming": 0.0,
                        "ownership_registration": 0.0,
                        "edram_updates": 0.0,
                        "clear_target_validation": 0.0,
                        "resolve_guest_write": 0.0,
                        "signature_tracking": 0.2,
                        "index_decode_conversion": 0.3,
                        "texture_lookup_verification": 0.8,
                        "texture_decode": 0.4,
                        "descriptor_sampler_prep": 0.3,
                        "vertex_copy": 0.2,
                        "constants_root_packing": 0.2,
                        "metal_state_draw_encoding": 1.0,
                        "shader_cache_lookup": 0.05,
                    },
                    "calls": {"draw": 50},
                    "snapshot_bytes": 0,
                    "outside_executor_ms": 2.0,
                    "gpu_execution_ms": 5.0,
                    "gpu_completed_buffers": 1,
                    "gpu_timestamped_buffers": 1,
                    "flushes_sync": 1,
                    "flushes_async": 0,
                    "flushes_ring_wrap": 0,
                    "draws_deferred": 45,
                    "draws_synchronous": 5,
                    "counters": {
                        "guest_texture_hits": 45,
                        "guest_texture_verification_hits": 40,
                        "guest_texture_hash_calls": 5,
                        "guest_texture_hashed_bytes": 1048576,
                        "guest_texture_decode_bytes": 524288,
                        "guest_texture_upload_bytes": 524288,
                        "r8_decode_upload_calls": 2,
                        "r8_decode_bytes": 65536,
                        "r8_upload_bytes": 65536,
                        "index_decoded_bytes": 32768,
                        "index_converted_bytes": 49152,
                        "new_metal_allocations": 1,
                        "scratch_capacity_growth": 0,
                        "ownership_intervals": 12,
                        "ownership_intervals_highwater": 15,
                        "shader_cache_hits": 48,
                        "shader_cache_misses": 2,
                        "total_draws": 50,
                        "total_primitives": 2500,
                        "total_indices": 7500,
                        "unique_textures": 10,
                        "unique_shaders": 6,
                        "depth_offset_builds": 1,
                        "depth_offset_hits": 2,
                        "stencil_view_creations": 1,
                        "stencil_view_hits": 2,
                        "clear_state_creations": 1,
                        "clear_state_hits": 2,
                    },
                    "note": "Diagnostic, not benchmark.",
                }
                rows.append(row)
                p = diag / f"present-{i}"
                p.mkdir()
                (p / "present-timing.json").write_text(json.dumps({"window_capture_wait_ms": 0}))

            (diag / "frame-timing.jsonl").write_text("\n".join(json.dumps(r) for r in rows))
            result = summary_module.summarize(root, 1)
            self.assertEqual(result["selected_intervals"], 4)
            self.assertIn("signature_tracking", result["cpu_wall_ms_inclusive"])
            self.assertIn("index_decode_conversion", result["cpu_wall_ms_inclusive"])
            self.assertIn("texture_lookup_verification", result["cpu_wall_ms_inclusive"])
            self.assertIn("metal_state_draw_encoding", result["cpu_wall_ms_inclusive"])
            self.assertEqual(result["cpu_wall_ms_inclusive"]["signature_tracking"]["mean"], 0.2)


if __name__ == "__main__":
    unittest.main()
