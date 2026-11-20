"""Synthetic comparator regressions; no user-owned shader or game data."""
import importlib.util
from pathlib import Path
import struct
import tempfile
import unittest

spec = importlib.util.spec_from_file_location("msc_comparison", Path(__file__).parents[1] / "msc-spike/compare.py")
comparison = importlib.util.module_from_spec(spec)
spec.loader.exec_module(comparison)


class MscComparisonTests(unittest.TestCase):
    def fixture(self, path):
        state = bytearray(160)
        struct.pack_into("<5I", state, 0, 0x3243534D, 1, 1, 1, 3)
        (path / "state.bin").write_bytes(state)
        (path / "initial.rgba").write_bytes(bytes(4))
        for name in ("reference.rgba", "vulkan.rgba", "metal.rgba"):
            (path / name).write_bytes(bytes((40, 50, 60, 255)))
        for backend in ("vulkan", "metal"):
            (path / f"coverage-{backend}.rgba").write_bytes(bytes((255,) * 4))
            (path / f"{backend}.f32").write_bytes(struct.pack("<4f", .2, .3, .4, 1.0))

    def textured_fixture(self, path):
        self.fixture(path)
        state = bytearray((path / "state.bin").read_bytes())
        struct.pack_into("<I", state, 4, 2)
        (path / "state.bin").write_bytes(state)
        resources = bytearray(228)
        struct.pack_into("<4I", resources, 0, 0x5253434D, 1, 2, 1)
        for binding in range(2):
            struct.pack_into("<16I", resources, 16 + binding * 64,
                             0, 1, binding, 71, 8, 4, 2, 2, 0, 2, 0, 2, 0, 0, 0, 0)
            for slice_index in range(2):
                for mip in range(2):
                    (path / f"texture-{binding}-{slice_index}-{mip}.bin").write_bytes(bytes(16 if mip == 0 else 8))
        struct.pack_into("<7f", resources, 200, 0, 0, 1000, 0, 0, 0, 0)
        (path / "resources.bin").write_bytes(resources)
        (path / "fetch.bin").write_bytes(bytes(768))
        (path / "bool-loop.bin").write_bytes(bytes(160))

    def test_vertex_comparison_includes_clipped_vertices(self):
        row = struct.pack("<20f", *([0.0, 0.0, 0.0, -2.0] + [0.0] * 16))
        result = comparison.vertex_metrics({7: row}, {7: row}, [7, 7])
        self.assertTrue(result["passed"])
        self.assertEqual(result["vertices"], 1)
        with self.assertRaisesRegex(ValueError, "submitted vertex IDs"):
            comparison.vertex_metrics({7: row}, {}, [7])

    def test_vertex_float_tolerance_is_not_bit_identity(self):
        left = struct.pack("<20f", *([1.0] * 20))
        right = struct.pack("<20f", *([1.000001] * 20))
        result = comparison.vertex_metrics({3: left}, {3: right}, [3])
        self.assertTrue(result["passed"])
        self.assertFalse(result["bit_identical"])
        right = struct.pack("<20f", *([1.001] * 20))
        self.assertFalse(comparison.vertex_metrics({3: left}, {3: right}, [3])["passed"])
        right = struct.pack("<20f", *([float("nan")] * 20))
        self.assertFalse(comparison.vertex_metrics({3: left}, {3: right}, [3])["passed"])

    def test_vertex_records_reject_conflicting_duplicates_and_overflow(self):
        header = struct.pack("<4I", 2, 0, 4096, 0)
        row = struct.pack("<4I20f", 4, 1, 0, 0, *([0.0] * 20))
        self.assertEqual(len(comparison.vertex_records(header + row + row, metal=True)), 1)
        changed = struct.pack("<4I20f", 4, 1, 0, 0, *([1.0] * 20))
        with self.assertRaisesRegex(ValueError, "conflicting duplicate"):
            comparison.vertex_records(header + row + changed, metal=True)
        with self.assertRaisesRegex(ValueError, "overflow"):
            comparison.vertex_records(struct.pack("<4I", 1, 1, 4096, 0) + row, metal=True)

    def test_vertex_inputs_require_real_ranges_and_index_access_coverage(self):
        with tempfile.TemporaryDirectory() as temp:
            path = Path(temp)
            values = (1, 2, 1, 0, 1, 0, 0, 0, 503, 0)
            data = struct.pack("<IIQ4Q10IQ6I", 0x3356534D, 1, 7, 1, 0, 0, 0, *values, 100, 95, 4096, 504 * 20, 94, 16384, 504 * 4)
            (path / "vertex-inputs.bin").write_bytes(data)
            (path / "vertex-floats.bin").write_bytes(bytes(16))
            (path / "indices.bin").write_bytes(struct.pack("<504H", *range(504)))
            fetch = bytearray(768)
            for slot, address, size in ((95, 4096, 504 * 20), (94, 16384, 504 * 4)):
                struct.pack_into("<2I", fetch, slot * 8, address | 3, (size // 4) << 2)
            (path / "fetch.bin").write_bytes(fetch)
            (path / "vertex-range-0.bin").write_bytes(bytes(504 * 20))
            (path / "vertex-range-1.bin").write_bytes(bytes(504 * 4))
            self.assertEqual(len(comparison.vertex_inputs(path)["submitted_ids"]), 504)
            (path / "vertex-range-1.bin").write_bytes(bytes(3))
            with self.assertRaisesRegex(ValueError, "payload incomplete"):
                comparison.vertex_inputs(path)
            (path / "vertex-range-1.bin").write_bytes(bytes(504 * 4))
            inputs = bytearray(data)
            struct.pack_into("<I", inputs, 72, 1000)
            struct.pack_into("<I", inputs, 76, 1000)
            struct.pack_into("<I", inputs, 80, 2000)
            (path / "vertex-inputs.bin").write_bytes(inputs)
            with self.assertRaisesRegex(ValueError, "uncaptured bytes"):
                comparison.vertex_inputs(path)

    def test_authentic_vertex_comparison_requires_instrumentation_neutrality(self):
        with tempfile.TemporaryDirectory() as temp:
            path = Path(temp)
            self.textured_fixture(path)
            state = bytearray((path / "state.bin").read_bytes())
            struct.pack_into("<I", state, 4, 3)
            struct.pack_into("<I", state, 16, 504)
            struct.pack_into("<Q", state, 136, 0x8A449D0796A656D7)
            (path / "state.bin").write_bytes(state)
            metadata = bytearray(120)
            struct.pack_into("<II", metadata, 0, 0x3356534D, 1)
            struct.pack_into("<Q", metadata, 16, 1)
            struct.pack_into("<10I", metadata, 48, 1, 2, 1, 0, 1, 0, 0, 0, 0, 0)
            fetch = bytearray(768)
            for i, (slot, address, size) in enumerate(((95, 4096, 20), (94, 8192, 4))):
                struct.pack_into("<3I", metadata, 96 + i * 12, slot, address, size)
                struct.pack_into("<2I", fetch, slot * 8, address | 3, (size // 4) << 2)
                (path / f"vertex-range-{i}.bin").write_bytes(bytes(size))
            (path / "vertex-inputs.bin").write_bytes(metadata)
            (path / "vertex-floats.bin").write_bytes(bytes(16))
            (path / "fetch.bin").write_bytes(fetch)
            (path / "indices.bin").write_bytes(bytes(1008))
            row = struct.pack("<20f", *([0.0] * 20))
            header = bytearray(56)
            struct.pack_into("<6I", header, 0, 1, 0, 32768, 1, 1, 9)
            record = bytearray(496)
            struct.pack_into("<Q", record, 0, 0x8A449D0796A656D7)
            struct.pack_into("<I", record, 56, 1)
            record[60:76] = row[:16]
            record[80:144] = row[16:]
            for name in ("post-vs.bin", "vertex-vulkan.bin"):
                (path / name).write_bytes(header + record)
            (path / "vertex-metal.bin").write_bytes(struct.pack("<8I", 1, 0, 4096, 0, 0, 1, 0, 0) + row)
            for original, diagnostic in (("metal.rgba", "metal-vertex.rgba"),
                                         ("metal.f32", "metal-vertex.f32"),
                                         ("coverage-metal.rgba", "coverage-metal-vertex.rgba")):
                (path / diagnostic).write_bytes((path / original).read_bytes())
            self.assertTrue(comparison.compare(path)["passed"])
            (path / "metal-vertex.f32").write_bytes(struct.pack("<4f", .21, .3, .4, 1.0))
            self.assertFalse(comparison.compare(path)["passed"])

    def test_textured_mips_and_slices_are_retained(self):
        with tempfile.TemporaryDirectory() as temp:
            path = Path(temp)
            self.textured_fixture(path)
            result = comparison.compare(path)
            self.assertTrue(result["passed"])
            self.assertTrue(result["bit_identical"])
            self.assertEqual(result["fixture_version"], 2)
            self.assertEqual(len(result["resources"]["textures"][0]["subresources"]), 4)

    def test_truncated_texture_mip_is_rejected(self):
        with tempfile.TemporaryDirectory() as temp:
            path = Path(temp)
            self.textured_fixture(path)
            (path / "texture-1-1-1.bin").write_bytes(bytes(7))
            with self.assertRaisesRegex(ValueError, "subresource size"):
                comparison.compare(path)

    def test_unsupported_view_identity_is_rejected(self):
        with tempfile.TemporaryDirectory() as temp:
            path = Path(temp)
            self.textured_fixture(path)
            resources = bytearray((path / "resources.bin").read_bytes())
            struct.pack_into("<I", resources, 88, 0)
            (path / "resources.bin").write_bytes(resources)
            with self.assertRaisesRegex(ValueError, "texture view"):
                comparison.compare(path)

    def test_equal_float_values_do_not_imply_bit_identity(self):
        with tempfile.TemporaryDirectory() as temp:
            path = Path(temp)
            self.fixture(path)
            (path / "vulkan.f32").write_bytes(struct.pack("<4f", 0.0, .3, .4, 1.0))
            (path / "metal.f32").write_bytes(struct.pack("<4f", -0.0, .3, .4, 1.0))
            result = comparison.compare(path)
            self.assertTrue(result["passed"])
            self.assertFalse(result["bit_identical"])
            self.assertEqual(result["preblend_rgba32float"]["different_bit_channels"], 1)

    def test_real_changes_and_equal_outputs_pass(self):
        with tempfile.TemporaryDirectory() as temp:
            path = Path(temp)
            self.fixture(path)
            self.assertTrue(comparison.compare(path)["passed"])

    def test_blank_draw_cannot_prove_equivalence(self):
        with tempfile.TemporaryDirectory() as temp:
            path = Path(temp)
            self.fixture(path)
            (path / "initial.rgba").write_bytes((path / "reference.rgba").read_bytes())
            self.assertFalse(comparison.compare(path)["passed"])

    def test_coverage_mismatch_fails_even_when_final_pixels_match(self):
        with tempfile.TemporaryDirectory() as temp:
            path = Path(temp)
            self.fixture(path)
            (path / "coverage-metal.rgba").write_bytes(bytes(4))
            self.assertFalse(comparison.compare(path)["passed"])

    def test_nonfinite_float_output_fails(self):
        with tempfile.TemporaryDirectory() as temp:
            path = Path(temp)
            self.fixture(path)
            (path / "metal.f32").write_bytes(struct.pack("<4f", float("nan"), .3, .4, 1.0))
            self.assertFalse(comparison.compare(path)["passed"])

    def test_incomplete_float_output_is_rejected(self):
        with self.assertRaises(ValueError):
            comparison.float_metrics(bytes(16), bytes(12))

    def test_one_channel_error_is_reported(self):
        result = comparison.byte_metrics(bytes((1, 2, 3, 4)), bytes((1, 2, 4, 4)))
        self.assertEqual(result["different_pixels"], 1)
        self.assertEqual(result["different_channels"], 1)
        self.assertEqual(result["max_channel_error_u8"], 1)


if __name__ == "__main__":
    unittest.main()
