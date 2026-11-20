#!/usr/bin/env python3
"""Inspect a local Ben 10 fixture; never equate cross-format sizes with speed."""
import argparse
import collections
import hashlib
import json
from pathlib import Path
import re
import struct
import subprocess


def digest(path):
    data = path.read_bytes()
    return {"path": str(path), "bytes": len(data), "sha256": hashlib.sha256(data).hexdigest()}


def chunks(data):
    if len(data) < 32 or data[:4] != b"DXBC":
        raise ValueError("not a DXBC container")
    total, count = struct.unpack_from("<II", data, 24)
    if total != len(data) or 32 + count * 4 > total:
        raise ValueError("invalid DXBC container bounds")
    result = []
    for i in range(count):
        offset = struct.unpack_from("<I", data, 32 + i * 4)[0]
        if offset + 8 > total:
            raise ValueError("invalid chunk offset")
        tag, size = struct.unpack_from("<4sI", data, offset)
        if offset + 8 + size > total:
            raise ValueError("invalid chunk length")
        result.append((tag.decode("ascii"), data[offset + 8:offset + 8 + size]))
    return result


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("fixture", type=Path)
    parser.add_argument("--captured-spirv", required=True, type=Path)
    parser.add_argument("--guest-source", required=True, type=Path)
    parser.add_argument("--build", type=Path, default=Path("out/msc-spike/build"))
    args = parser.parse_args()
    out = args.fixture
    root = Path(__file__).resolve().parents[2]
    upstream = root / "out/research/macXenos"
    subprocess.run(["spirv-val", "--target-env", "vulkan1.2", "--scalar-block-layout", str(out / "shader.spv")], check=True)
    subprocess.run(["spirv-dis", str(out / "shader.spv"), "-o", str(out / "shader.spvasm")], check=True)
    subprocess.run(["spirv-dis", str(args.captured_spirv), "-o", str(out / "captured.spvasm")], check=True)
    dxil_parts = chunks((out / "shader.dxil").read_bytes())
    payloads = [data for tag, data in dxil_parts if tag == "DXIL"]
    if len(payloads) != 1 or len(payloads[0]) < 24:
        raise ValueError("expected one DXIL program chunk")
    payload = payloads[0]
    if payload[8:12] != b"DXIL":
        raise ValueError("invalid DXIL program header")
    offset, size = struct.unpack_from("<II", payload, 16)
    start = 8 + offset
    if start < 24 or start + size > len(payload):
        raise ValueError("invalid DXIL bitcode bounds")
    bitcode = payload[start:start + size]
    if not bitcode.startswith(b"BC\xc0\xde"):
        raise ValueError("invalid LLVM bitcode magic")
    (out / "shader.dxil.bc").write_bytes(bitcode)
    subprocess.run([str(args.build / "msc_dxil_dis"), str(out / "shader.dxil.bc"), str(out / "shader.dxil.ll")], check=True)
    ir = (out / "shader.dxil.ll").read_text()
    spv = (out / "shader.spvasm").read_text()
    tracked = ["src/xenia/gpu/metal/dxbc_to_dxil_converter.cc", "src/xenia/gpu/metal/metal_shader_converter.cc", "src/xenia/gpu/metal/metal_binding_layout.h", "src/xenia/gpu/metal/metal_converter_options.h"]
    libraries = [upstream / "third_party/metal-shader-converter/lib/libmetalirconverter.dylib", upstream / "third_party/DirectXShaderCompiler/build_dxilconv_macos/lib/libdxilconv.dylib", root / "external/rexglue-sdk/out/mac-arm64/librexruntime.dylib"]
    sdk_sources = list((root / "external/rexglue-sdk/src/graphics/pipeline/shader").glob("*.cpp"))
    versions = {}
    for path in [upstream, upstream / "third_party/DirectXShaderCompiler", upstream / "third_party/metal-shader-converter", root / "external/rexglue-sdk"]:
        versions[str(path.relative_to(root))] = subprocess.check_output(["git", "-C", str(path), "rev-parse", "HEAD"], text=True).strip()
    artifacts = [digest(p) for p in out.iterdir() if p.is_file() and p.name not in {"report.json", "provenance.json"}]
    report = {
        "status": "offline_conversion_only; assembly_quality_and_numerical_equivalence_unverified",
        "guest_source": digest(args.guest_source), "captured_spirv": digest(args.captured_spirv),
        "guest_copy_identical": args.guest_source.read_bytes() == (out / "guest.ucode.le").read_bytes(),
        "regenerated_matches_old_capture": args.captured_spirv.read_bytes() == (out / "shader.spv").read_bytes(),
        "spirv_validation": "passed Vulkan 1.2 with scalar block layout",
        "dxbc_chunks": [{"tag": tag, "bytes": len(data)} for tag, data in chunks((out / "shader.dxbc").read_bytes())],
        "dxil_chunks": [{"tag": tag, "bytes": len(data)} for tag, data in dxil_parts],
        "spirv_opcodes": dict(collections.Counter(re.findall(r"\bOp\w+", spv))),
        "dxil_intrinsic_calls": dict(collections.Counter(re.findall(r"\bcall\s+[^\n]*?@(dx\.op\.[\w.]+)", ir))),
        "numerical_intermediate_values": None,
        "native_gpu_assembly": None,
        "metal_library_check": (out / "metal-library.log").read_text() if (out / "metal-library.log").exists() else None,
        "limitations": ["No captured draw inputs/constants/textures replayed.", "DXIL and SPIR-V have different resource and modification ABIs.", "Metallib contains portable Metal IR, not proof of device ISA quality.", "Static instruction counts and cross-format byte sizes are not performance measurements."],
        "artifacts": artifacts,
    }
    support_sources = [root / "external/nativex/NativeXRenderer/src/spirv_patch.cpp", root / "external/nativex/NativeXRenderer/src/sdk_cvars.cpp", root / "cmake/msc-fixture.cmake"]
    support_sources += sorted(Path(__file__).resolve().parent.glob("*"))
    executables = [root / "out/build/mac-arm64-release/msc_fixture", args.build / "msc_convert", args.build / "msc_dxil_dis", args.build / "msc_library_check"]
    provenance = {"revisions": versions, "compiler_libraries": [digest(p) for p in libraries], "macxenos_sources": [digest(upstream / p) for p in tracked], "sdk_shader_sources": [digest(p) for p in sdk_sources], "sdk_shader_headers": [digest(p) for p in sorted((root / "external/rexglue-sdk/include/rex/graphics/pipeline/shader").glob("*.h"))], "tool_sources": [digest(p) for p in support_sources if p.is_file()], "tool_binaries": [digest(p) for p in executables], "fixture_command": [str(root / "out/build/mac-arm64-release/msc_fixture"), str(args.guest_source), str(out)], "converter_command": [str(args.build / "msc_convert"), str(out)]}
    (out / "report.json").write_text(json.dumps(report, indent=2) + "\n")
    (out / "provenance.json").write_text(json.dumps(provenance, indent=2) + "\n")
    print(json.dumps({key: report[key] for key in ["status", "guest_copy_identical", "regenerated_matches_old_capture", "spirv_validation", "dxil_intrinsic_calls"]}, indent=2))


if __name__ == "__main__":
    main()
