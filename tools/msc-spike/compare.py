#!/usr/bin/env python3
"""Run matched offscreen pixel-stage replays of an authentic captured draw."""
import argparse
from array import array
import hashlib
import json
import math
import os
from pathlib import Path
import shutil
import struct
import subprocess
import sys
import uuid

ROOT = Path(__file__).resolve().parents[2]


def byte_metrics(a, b):
    if len(a) != len(b) or not a or len(a) % 4:
        raise ValueError("incompatible RGBA images")
    count = total = maximum = pixels = 0
    for i in range(0, len(a), 4):
        changed = False
        for j in range(i, i + 4):
            error = abs(a[j] - b[j])
            count += error != 0
            total += error
            maximum = max(maximum, error)
            changed |= error != 0
        pixels += changed
    return {"different_pixels": pixels, "different_channels": count,
            "max_channel_error_u8": maximum, "mean_absolute_channel_error_u8": total / len(a)}


def float_metrics(a, b):
    if len(a) != len(b) or not a or len(a) % 16:
        raise ValueError("incompatible float RGBA images")
    left, right = array("f"), array("f")
    left.frombytes(a)
    right.frombytes(b)
    if sys.byteorder != "little":
        left.byteswap()
        right.byteswap()
    count = nonfinite = 0
    maximum = total = 0.0
    for x, y in zip(left, right):
        if not math.isfinite(x) or not math.isfinite(y):
            nonfinite += 1
            continue
        error = abs(x - y)
        count += error != 0
        maximum = max(maximum, error)
        total += error
    return {"different_channels": count, "nonfinite_channels": nonfinite,
            "max_absolute_error": maximum, "mean_absolute_error": total / len(left)}


def digest(path):
    data = path.read_bytes()
    return {"path": str(path.relative_to(ROOT)) if path.is_relative_to(ROOT) else str(path),
            "bytes": len(data), "sha256": hashlib.sha256(data).hexdigest()}


def run(command, log, environment=None):
    with log.open("w") as output:
        subprocess.run(list(map(str, command)), env=environment, stdout=output,
                       stderr=subprocess.STDOUT, check=True, timeout=60)


def textured_resources(directory):
    data = (directory / "resources.bin").read_bytes()
    if len(data) != 228 or struct.unpack_from("<4I", data) != (0x5253434D, 1, 2, 1):
        raise ValueError("invalid textured resource ABI")
    textures = []
    for binding in range(2):
        values = struct.unpack_from("<16I", data, 16 + binding * 64)
        fetch, dimension, signed, fmt, width, height, slices, mips, first_mip, mip_count, first_slice, slice_count = values[:12]
        if (fetch, dimension, signed, fmt) != (0, 1, binding, 71) or not (0 < width <= 16384 and 0 < height <= 16384 and
                0 < slices <= 16 and 0 < mips <= 15) or (first_mip, mip_count, first_slice, slice_count) != (0, mips, 0, slices):
            raise ValueError("unsupported captured texture view")
        if any(value > 6 for value in values[12:]):
            raise ValueError("invalid texture swizzle")
        subresources = []
        for slice_index in range(slices):
            for mip in range(mips):
                row_bytes = ((max(1, width >> mip) + 3) // 4) * 8
                rows = (max(1, height >> mip) + 3) // 4
                path = directory / f"texture-{binding}-{slice_index}-{mip}.bin"
                if len(path.read_bytes()) != row_bytes * rows:
                    raise ValueError("texture subresource size mismatch")
                subresources.append({"slice": slice_index, "mip": mip, "row_bytes": row_bytes,
                                     "block_rows": rows, **digest(path)})
        textures.append({"binding": binding, "fetch": fetch, "signed": bool(signed), "format": "BC1_UNORM",
                         "width": width, "height": height, "slices": slices, "mips": mips,
                         "view_swizzle": list(values[12:]), "subresources": subresources})
    if len((directory / "fetch.bin").read_bytes()) != 768 or len((directory / "bool-loop.bin").read_bytes()) != 160:
        raise ValueError("captured constant ABI mismatch")
    sampler = struct.unpack_from("<14I7f", data, 144)
    if not all(math.isfinite(value) for value in sampler[14:]):
        raise ValueError("nonfinite captured sampler")
    return {"textures": textures, "sampler": {"fetch": sampler[0], "overrides": list(sampler[1:5]),
            "filters": list(sampler[5:8]), "addresses": list(sampler[8:11]), "flags": sampler[11],
            "max_anisotropy": sampler[12], "comparison": sampler[13], "bias": sampler[14],
            "min_lod": sampler[15], "max_lod": sampler[16], "border": list(sampler[17:])}}


def vertex_inputs(directory):
    data = (directory / "vertex-inputs.bin").read_bytes()
    if len(data) != 120:
        raise ValueError("invalid vertex input ABI")
    magic, version, modification, *values = struct.unpack("<IIQ4Q10IQ6I", data)
    bitmap = values[:4]
    count, ranges, indexed, index32, source, endian, base, minimum, maximum, reserved = values[4:14]
    source_offset = values[14]
    if (magic, version, ranges) != (0x3356534D, 1, 2) or indexed not in (0, 1) or index32 not in (0, 1) or source > 4 or bool(source) != bool(indexed) or endian > 3 or reserved or not (0 <= minimum <= maximum <= 0xFFFFFF):
        raise ValueError("unsupported vertex metadata")
    if not (0 < count <= 256) or sum(bits.bit_count() for bits in bitmap) != count or len((directory / "vertex-floats.bin").read_bytes()) != count * 16:
        raise ValueError("vertex constant bitmap mismatch")
    fetch = (directory / "fetch.bin").read_bytes()
    if len(fetch) != 768:
        raise ValueError("vertex fetch ABI mismatch")
    if indexed:
        payload = (directory / "indices.bin").read_bytes()
        if len(payload) != 504 * (4 if index32 else 2):
            raise ValueError("processed vertex indices incomplete")
        submitted = [index[0] for index in struct.iter_unpack("<I" if index32 else "<H", payload)]
    else:
        if index32 or source_offset:
            raise ValueError("invalid nonindexed vertex metadata")
        submitted = list(range(504))
    descriptions = []
    intervals = []
    for i in range(2):
        slot, address, size = values[15 + i * 3:18 + i * 3]
        if slot != 95 - i or address % 4 or not (0 < size <= 32 * 1024 * 1024) or size % 4 or address + size > 512 * 1024 * 1024:
            raise ValueError("unsupported vertex range")
        first, second = struct.unpack_from("<2I", fetch, slot * 8)
        if first & 3 != 3 or first & ~3 != address or ((second >> 2) & 0xFFFFFF) * 4 != size:
            raise ValueError("vertex range and fetch descriptor mismatch")
        path = directory / f"vertex-range-{i}.bin"
        if path.stat().st_size != size:
            raise ValueError("vertex range payload incomplete")
        for index in submitted:
            if endian in (1, 2):
                index = ((index & 0x00FF00FF) << 8) | ((index >> 8) & 0x00FF00FF)
            if endian in (2, 3):
                index = ((index << 16) | (index >> 16)) & 0xFFFFFFFF
            index = min(max((index + base) & 0xFFFFFF, minimum), maximum)
            if (index + 1) * (20 if i == 0 else 4) > size:
                raise ValueError("vertex fetch reads uncaptured bytes")
        intervals.append((address, address + size))
        descriptions.append({"fetch_slot": slot, "address": address, "stride_bytes": 20 if i == 0 else 4, **digest(path)})
    if max(intervals[0][0], intervals[1][0]) < min(intervals[0][1], intervals[1][1]):
        raise ValueError("overlapping vertex ranges")
    return {"modification": f"{modification:016X}", "float_registers": count, "float_bitmap": bitmap,
            "indexed": bool(indexed), "index32": bool(index32), "index_source": source,
            "index_source_offset": source_offset, "ranges": descriptions, "submitted_ids": submitted}


def vertex_records(data, metal=False):
    header_size, stride = (16, 96) if metal else (56, 496)
    if len(data) < header_size:
        raise ValueError("vertex diagnostic header missing")
    count, overflow, capacity, valid = struct.unpack_from("<4I", data)
    if overflow or not count or count > capacity or capacity > (4096 if metal else 32768) or len(data) < header_size + count * stride:
        raise ValueError("vertex diagnostic overflow or incomplete records")
    if not metal and (not valid or struct.unpack_from("<I", data, 20)[0] != 9):
        raise ValueError("invalid Vulkan vertex transport")
    rows = {}
    for i in range(count):
        offset = header_size + i * stride
        if metal:
            index, validity = struct.unpack_from("<2I", data, offset)
            bits = data[offset + 16:offset + 96]
        else:
            index = struct.unpack_from("<I", data, offset + 16)[0]
            validity = struct.unpack_from("<I", data, offset + 56)[0]
            if struct.unpack_from("<Q", data, offset)[0] != 0x8A449D0796A656D7:
                raise ValueError("vertex diagnostic shader identity mismatch")
            bits = data[offset + 60:offset + 76] + data[offset + 80:offset + 144]
        if validity != 1 or len(bits) != 80:
            raise ValueError("invalid vertex diagnostic record")
        if index in rows and rows[index] != bits:
            raise ValueError("conflicting duplicate vertex outputs")
        rows[index] = bits
    return rows


def vertex_metrics(reference, candidate, expected):
    expected = set(expected)
    if set(reference) != expected or set(candidate) != expected:
        raise ValueError("missing or unexpected submitted vertex IDs")
    maximum = 0.0
    failures = bit_changes = nonfinite = 0
    for index in sorted(expected):
        for x, y in zip(struct.unpack("<20f", reference[index]), struct.unpack("<20f", candidate[index])):
            if not math.isfinite(x) or not math.isfinite(y):
                nonfinite += 1
                continue
            error = abs(x - y)
            maximum = max(maximum, error)
            failures += error > 1e-5 + 1e-6 * abs(x)
        bit_changes += sum(x != y for x, y in zip(struct.iter_unpack("<I", reference[index]), struct.iter_unpack("<I", candidate[index])))
    return {"passed": not failures and not nonfinite, "vertices": len(expected), "nonfinite_components": nonfinite,
            "outside_tolerance_components": failures, "max_absolute_error": maximum,
            "different_bit_components": bit_changes, "bit_identical": bit_changes == 0,
            "tolerance": "abs <= 1e-5 + 1e-6 * abs(reference)"}


def compare(directory):
    read = lambda name: (directory / name).read_bytes()
    state = read("state.bin")
    if len(state) != 160:
        raise ValueError("invalid state ABI")
    magic, version, width, height, vertices = struct.unpack_from("<5I", state)
    if magic != 0x3243534D or version not in (1, 2, 3):
        raise ValueError("invalid capture version")
    resources = textured_resources(directory) if version >= 2 else None
    vertex_report = None
    if version == 3:
        if vertices != 504 or struct.unpack_from("<Q", state, 136)[0] != 0x8A449D0796A656D7:
            raise ValueError("unsupported authentic vertex fixture")
        inputs = vertex_inputs(directory)
        expected = inputs.pop("submitted_ids")
        game = vertex_records(read("post-vs.bin"))
        vulkan = vertex_records(read("vertex-vulkan.bin"))
        metal = vertex_records(read("vertex-metal.bin"), metal=True)
        vertex_report = {"inputs": inputs, "game_vs_vulkan": vertex_metrics(game, vulkan, expected),
                         "vulkan_vs_msc": vertex_metrics(vulkan, metal, expected),
                         "game_vs_msc": vertex_metrics(game, metal, expected),
                         "instrumentation_destination": byte_metrics(read("metal.rgba"), read("metal-vertex.rgba")),
                         "instrumentation_coverage": byte_metrics(read("coverage-metal.rgba"), read("coverage-metal-vertex.rgba")),
                         "instrumentation_preblend": float_metrics(read("metal.f32"), read("metal-vertex.f32"))}
    if any(len(read(name)) != width * height * 4 for name in
           ("initial.rgba", "reference.rgba", "vulkan.rgba", "metal.rgba",
            "coverage-vulkan.rgba", "coverage-metal.rgba")):
        raise ValueError("capture dimensions mismatch")
    if any(len(read(name)) != width * height * 16 for name in ("vulkan.f32", "metal.f32")):
        raise ValueError("float capture dimensions mismatch")
    reference = byte_metrics(read("reference.rgba"), read("vulkan.rgba"))
    result = byte_metrics(read("vulkan.rgba"), read("metal.rgba"))
    writes = byte_metrics(read("initial.rgba"), read("reference.rgba"))
    coverage = byte_metrics(read("coverage-vulkan.rgba"), read("coverage-metal.rgba"))
    mask = read("coverage-vulkan.rgba")
    covered = sum(mask[i] != 0 for i in range(0, len(mask), 4))
    floating = float_metrics(read("vulkan.f32"), read("metal.f32"))
    floating["different_bit_channels"] = sum(a != b for a, b in zip(
        struct.iter_unpack("<I", read("vulkan.f32")), struct.iter_unpack("<I", read("metal.f32"))))
    floating["bit_identical"] = read("vulkan.f32") == read("metal.f32")
    passed = (reference["different_pixels"] == result["different_pixels"] ==
              coverage["different_pixels"] == 0 and writes["different_pixels"] > 0 and covered > 0 and
              floating["nonfinite_channels"] == 0 and floating["max_absolute_error"] <= 1e-6)
    if vertex_report:
        passed &= all(vertex_report[name]["passed"] for name in ("game_vs_vulkan", "vulkan_vs_msc", "game_vs_msc"))
        passed &= vertex_report["instrumentation_destination"]["different_pixels"] == 0
        passed &= vertex_report["instrumentation_coverage"]["different_pixels"] == 0
        passed &= vertex_report["instrumentation_preblend"]["nonfinite_channels"] == 0
        passed &= read("metal.f32") == read("metal-vertex.f32")
    report = {"passed": passed, "scope": "one authentic guest vertex/pixel textured draw" if version == 3 else f"captured {'textured 3D' if version == 2 else 'untextured'} pixel stage with common GPU post-VS inputs",
              "vertex_translation": vertex_report,
              "bit_identical": passed and floating["bit_identical"] and (not vertex_report or all(
                  vertex_report[name]["bit_identical"] for name in ("game_vs_vulkan", "vulkan_vs_msc", "game_vs_msc"))), "fixture_version": version,
              "resources": resources,
              "size": [width, height], "vertices": vertices,
              "game_vs_vulkan": reference, "vulkan_vs_msc": result,
              "actual_destination_changes": writes,
              "coverage_control": coverage | {"covered_pixels": covered},
              "preblend_rgba32float": floating,
              "first_pixel_preblend_rgba": list(struct.unpack_from("<4f", read("metal.f32"))),
              "limitations": ["One real BC1-textured 3D draw, not all game materials, sampler modes, or texture formats." if version >= 2
                              else "One real untextured fullscreen draw, not Ben's face material.",
                              *(["Retained mips do not establish higher-mip, nonzero-bias, anisotropic, or multi-slice sampling coverage."] if version >= 2 else []),
                              "Only VS 8A449D0796A656D7 is exercised; no live Metal backend." if version == 3 else "Original vertex translation is bypassed using captured post-VS outputs.",
                              "Coverage uses separate constant-white diagnostic fragment shaders.",
                              "Float outputs are shader results before blending and target quantization; internal registers are not exposed.",
                              "No timing or native assembly comparison; no performance claim."]}
    (directory / "comparison.json").write_text(json.dumps(report, indent=2) + "\n")
    return report


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("fixture", type=Path)
    p.add_argument("--build", type=Path, default=ROOT / "out/build/mac-arm64-release")
    p.add_argument("--metal-build", type=Path, default=ROOT / "out/msc-spike/build")
    p.add_argument("--analyze-only", action="store_true")
    args = p.parse_args()
    d = args.fixture.resolve()
    commands = []
    if not args.analyze_only:
        pin = json.loads((ROOT / "tools/kosmickrisp-pin.json").read_text())
        driver = ROOT / pin["artifact"]
        if digest(driver)["sha256"] != pin["sha256"]:
            raise ValueError("driver hash differs from current pin")
        capture_manifest = json.loads((d.parent / "manifest.json").read_text())
        if capture_manifest["driver_pin"]["sha256"] != pin["sha256"]:
            raise ValueError("capture driver differs from replay driver")
        compiled = d / "compiled"
        if compiled.exists():
            compiled = d / f"compiled-{uuid.uuid4().hex[:8]}"
        command = [args.build / "msc_fixture", d / "pixel.ucode.le", compiled]
        run(command, d / "frontend.log")
        commands.append(list(map(str, command)))
        if (compiled / "guest.ucode.le").read_bytes() != (d / "pixel.ucode.le").read_bytes():
            raise ValueError("compiled microcode differs from captured shader")
        if (compiled / "shader.spv").read_bytes() != (d / "pixel.spv").read_bytes():
            raise ValueError("regenerated SPIR-V differs from actual captured variant")
        version = struct.unpack_from("<I", (d / "state.bin").read_bytes(), 4)[0]
        if version == 3:
            if (compiled / "vertex.ucode.le").read_bytes() != (d / "vertex.ucode.le").read_bytes() or (compiled / "vertex.spv").read_bytes() != (d / "vertex.spv").read_bytes():
                raise ValueError("regenerated vertex shader differs from authentic capture")
        command = [args.metal_build / "msc_convert", compiled]
        run(command, d / "conversion.log")
        commands.append(list(map(str, command)))
        names = ["shader.metallib", "system.dxbc.bin"]
        if version >= 2:
            names += ["descriptor-indices.bin", "metal-swizzle.bin"]
        if version == 3:
            names += ["vertex.metallib", "vertex-diagnostic.metallib"]
        for name in names:
            shutil.copy2(compiled / name, d / name)
        icd = d / "kosmickrisp_icd.json"
        icd.write_text(json.dumps({"file_format_version": "1.0.0", "ICD": {
            "library_path": str(driver), "api_version": "1.4.0", "is_portability_driver": True}}))
        environment = os.environ.copy()
        environment["VK_DRIVER_FILES"] = str(icd)
        environment["VK_ICD_FILENAMES"] = str(icd)
        for backend, executable in (("vulkan", args.build / "msc_replay_vulkan"),
                                    ("metal", args.metal_build / "msc_replay_metal")):
            for mode in ("", "--float", "--coverage", *(["--vertex-output"] if version == 3 else [])):
                command = [executable, d] + ([mode] if mode else [])
                run(command, d / f"{backend}{mode.replace('--', '-')}.log", environment)
                commands.append(list(map(str, command)))
        if version == 3:
            for mode in ("--float", "--coverage"):
                command = [args.metal_build / "msc_replay_metal", d, mode, "--vertex-output"]
                run(command, d / f"metal-vertex-{mode[2:]}.log", environment)
                commands.append(list(map(str, command)))
        paths = [driver, ROOT / "tools/kosmickrisp-pin.json", d.parent / "manifest.json"]
        paths += [args.build / name for name in ("msc_fixture", "msc_replay_vulkan")]
        paths += [args.metal_build / name for name in ("msc_convert", "msc_replay_metal")]
        paths += [path for path in Path(__file__).parent.iterdir() if path.is_file()]
        paths += [path for path in d.iterdir() if path.is_file() and path.suffix in (".bin", ".le", ".spv", ".metallib", ".rgba", ".f32")]
        paths += [path for path in compiled.iterdir() if path.is_file()]
        paths += [path for path in (ROOT / "external/nativex/NativeXRenderer/src").glob("offline_draw*")]
        paths += [ROOT / "external/rexglue-sdk/src/graphics/pipeline/shader/spirv_translator.cpp",
                  ROOT / "external/rexglue-sdk/src/graphics/pipeline/shader/dxbc_translator.cpp",
                  ROOT / "external/rexglue-sdk/src/graphics/pipeline/shader/dxbc_translator_om.cpp",
                  ROOT / "external/nativex/NativeXRenderer/src/draw.cpp",
                  ROOT / "external/nativex/NativeXRenderer/src/shaders.cpp",
                  ROOT / "external/nativex/NativeXRenderer/src/textures.cpp",
                  ROOT / "external/nativex/NativeXRenderer/src/textures.h",
                  ROOT / "external/nativex/NativeXRenderer/src/draw.h",
                  ROOT / "external/nativex/NativeXRenderer/src/renderer.cpp",
                  ROOT / "tools/run-game", ROOT / "tools/run-profiles.toml",
                  ROOT / "cmake/msc-fixture.cmake"]
        macxenos = ROOT / "out/research/macXenos"
        paths += list((ROOT / "external/rexglue-sdk/src/graphics/pipeline/shader").glob("*.cpp"))
        paths += list((ROOT / "external/rexglue-sdk/include/rex/graphics/pipeline/shader").glob("*.h"))
        paths += [macxenos / "src/xenia/gpu/metal" / name for name in
                  ("dxbc_to_dxil_converter.cc", "metal_shader_converter.cc", "metal_binding_layout.h", "metal_converter_options.h")]
        paths += [ROOT / "external/nativex/provenance.json",
                  macxenos / "third_party/metal-shader-converter/lib/libmetalirconverter.dylib",
                  macxenos / "third_party/DirectXShaderCompiler/build_dxilconv_macos/lib/libdxilconv.dylib",
                  ROOT / "external/rexglue-sdk/out/mac-arm64/librexruntime.dylib"]
        revisions = {str(path.relative_to(ROOT)): subprocess.check_output(
            ["git", "-C", str(path), "rev-parse", "HEAD"], text=True).strip() for path in
            (ROOT, ROOT / "external/rexglue-sdk", macxenos, macxenos / "third_party/DirectXShaderCompiler",
             macxenos / "third_party/metal-shader-converter")}
        provenance = {"driver_pin": pin, "commands": commands, "revisions": revisions,
                      "regenerated_spirv_matches_actual_capture": True,
                      "artifacts": [digest(path.resolve()) for path in dict.fromkeys(paths)]}
        (d / "comparison-provenance.json").write_text(json.dumps(provenance, indent=2) + "\n")
    report = compare(d)
    print(json.dumps(report, indent=2))
    return 0 if report["passed"] else 1


if __name__ == "__main__":
    raise SystemExit(main())
