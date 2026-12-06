#!/usr/bin/env python3
"""Lightweight standalone HD texture generator + DX10 mipmapped BC7 .dds packer.

Uses ONLY Python 3 stdlib + bundled `realesrgan-ncnn-vulkan` + `bc7enc` + macOS `sips`
(or Pillow if installed) — zero PyTorch/uv required for end users.
Falls back to `upscale_pack.py` if `realesrgan-ncnn-vulkan` is not present.

Emits `PROGRESS <done> <total> <message>` lines to stdout for the cosmicR launcher UI.
"""

from __future__ import annotations

import argparse
import math
import os
import re
import shutil
import struct
import subprocess
import sys
import tempfile
import time
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

try:
    from PIL import Image  # type: ignore
    HAS_PIL = True
except Exception:
    HAS_PIL = False

# DDS / DX10 constants
DDS_MAGIC = b"DDS "
DDS_HEADER_SIZE = 124
DDS_DX10_SIZE = 20
DDS_TOTAL_HEADER_SIZE = 4 + DDS_HEADER_SIZE + DDS_DX10_SIZE  # 148 bytes

DDSD_CAPS = 0x1
DDSD_HEIGHT = 0x2
DDSD_WIDTH = 0x4
DDSD_PIXELFORMAT = 0x1000
DDSD_MIPMAPCOUNT = 0x20000
DDSD_LINEARSIZE = 0x80000

DDPF_FOURCC = 0x4
DDSCAPS_COMPLEX = 0x8
DDSCAPS_TEXTURE = 0x1000
DDSCAPS_MIPMAP = 0x400000

DXGI_FORMAT_BC7_UNORM = 98
DXGI_FORMAT_BC7_UNORM_SRGB = 99
D3D10_RESOURCE_DIMENSION_TEXTURE2D = 3


def emit_progress(done: int, total: int, message: str) -> None:
    print(f"PROGRESS {done} {total} {message}", flush=True)


def read_png_size(path: Path) -> tuple[int, int]:
    """Read (width, height) from a PNG IHDR chunk using stdlib only."""
    with open(path, "rb") as f:
        header = f.read(24)
    if len(header) < 24 or header[:8] != b"\x89PNG\r\n\x1a\n":
        raise RuntimeError(f"Not a valid PNG: {path}")
    w, h = struct.unpack(">II", header[16:24])
    return int(w), int(h)


def build_dx10_bc7_header(width: int, height: int, mip_count: int, srgb: bool = False) -> bytes:
    """Build a 148-byte DDS + DX10 header for a 2D mipmapped BC7 texture."""
    flags = DDSD_CAPS | DDSD_HEIGHT | DDSD_WIDTH | DDSD_PIXELFORMAT | DDSD_LINEARSIZE
    caps = DDSCAPS_TEXTURE
    if mip_count > 1:
        flags |= DDSD_MIPMAPCOUNT
        caps |= DDSCAPS_COMPLEX | DDSCAPS_MIPMAP

    pitch_or_linear = ((max(1, width) + 3) // 4) * ((max(1, height) + 3) // 4) * 16
    ddspf = struct.pack("<II4sIIIII", 32, DDPF_FOURCC, b"DX10", 0, 0, 0, 0, 0)
    header = struct.pack(
        "<7I44s32s5I",
        DDS_HEADER_SIZE,
        flags,
        height,
        width,
        pitch_or_linear,
        1,  # dwDepth
        mip_count,
        b"\x00" * 44,
        ddspf,
        caps,
        0,
        0,
        0,
        0,
    )
    dxgi_format = DXGI_FORMAT_BC7_UNORM_SRGB if srgb else DXGI_FORMAT_BC7_UNORM
    dx10 = struct.pack("<5I", dxgi_format, D3D10_RESOURCE_DIMENSION_TEXTURE2D, 0, 1, 0)
    out = DDS_MAGIC + header + dx10
    assert len(out) == DDS_TOTAL_HEADER_SIZE
    return out


def _resize_pil_premultiplied(rgba: "Image.Image", width: int, height: int) -> "Image.Image":
    """Resize RGBA PIL image using premultiplied-alpha Lanczos when alpha is non-opaque."""
    if rgba.mode != "RGBA":
        rgba = rgba.convert("RGBA")
    if rgba.getextrema()[3][0] < 255:
        return rgba.convert("RGBa").resize((width, height), Image.Resampling.LANCZOS).convert("RGBA")
    return rgba.resize((width, height), Image.Resampling.LANCZOS)


def resize_png(src: Path, dst: Path, width: int, height: int) -> None:
    """Resize PNG to (width, height) using PIL if available, else macOS sips."""
    if HAS_PIL:
        with Image.open(src) as im:
            _resize_pil_premultiplied(im.convert("RGBA"), width, height).save(
                dst, format="PNG", compress_level=1
            )
        return
    res = subprocess.run(
        ["/usr/bin/sips", "-z", str(height), str(width), str(src), "--out", str(dst)],
        capture_output=True,
        text=True,
    )
    if res.returncode != 0 or not dst.is_file():
        raise RuntimeError(f"sips resize failed ({width}x{height}): {res.stderr or res.stdout}")


def encode_mip_bc7(bc7enc_bin: Path, png_path: Path, width: int, height: int, quality: int, dds_path: Path) -> bytes:
    """Encode a single PNG mip level to raw BC7 block payload via bc7enc."""
    res = subprocess.run(
        [str(bc7enc_bin), "-q", "-g", f"-u{quality}", str(png_path), str(dds_path)],
        capture_output=True,
        text=True,
    )
    if res.returncode != 0 or not dds_path.is_file():
        raise RuntimeError(f"bc7enc failed ({width}x{height}): {res.stderr or res.stdout}")
    raw = dds_path.read_bytes()
    if len(raw) <= DDS_TOTAL_HEADER_SIZE or raw[:4] != DDS_MAGIC or raw[84:88] != b"DX10":
        raise RuntimeError(f"bc7enc produced unexpected DDS header for {png_path.name}")
    expected = ((max(1, width) + 3) // 4) * ((max(1, height) + 3) // 4) * 16
    payload = raw[DDS_TOTAL_HEADER_SIZE : DDS_TOTAL_HEADER_SIZE + expected]
    if len(payload) != expected:
        raise RuntimeError(f"bc7enc payload size mismatch: got {len(payload)}, expected {expected}")
    return payload


def pack_mipmapped_bc7_from_png(
    base_png: Path,
    out_dds: Path,
    bc7enc_bin: Path,
    quality: int,
    srgb: bool,
    workers: int,
    tmp_dir: Path,
) -> tuple[int, int, int]:
    """Generate full mipmap chain from base_png and pack into a single DX10 BC7 .dds."""
    w, h = read_png_size(base_png)
    mip_count = int(math.floor(math.log2(max(w, h)))) + 1

    mip_specs: list[tuple[int, Path, int, int]] = [(0, base_png, w, h)]
    if HAS_PIL:
        with Image.open(base_png) as im:
            rgba = im.convert("RGBA")
            has_alpha = rgba.getextrema()[3][0] < 255
            premult = rgba.convert("RGBa") if has_alpha else rgba
            for level in range(1, mip_count):
                lw = max(1, w >> level)
                lh = max(1, h >> level)
                mp = tmp_dir / f"mip_{level}.png"
                down = premult.resize((lw, lh), Image.Resampling.LANCZOS)
                if has_alpha:
                    down = down.convert("RGBA")
                down.save(mp, format="PNG", compress_level=1)
                mip_specs.append((level, mp, lw, lh))
    else:
        for level in range(1, mip_count):
            lw = max(1, w >> level)
            lh = max(1, h >> level)
            mp = tmp_dir / f"mip_{level}.png"
            resize_png(base_png, mp, lw, lh)
            mip_specs.append((level, mp, lw, lh))

    def encode_one(spec: tuple[int, Path, int, int]) -> bytes:
        lvl, mp, lw, lh = spec
        return encode_mip_bc7(bc7enc_bin, mp, lw, lh, quality, tmp_dir / f"mip_{lvl}.dds")

    if workers > 1 and len(mip_specs) > 1:
        with ThreadPoolExecutor(max_workers=min(workers, len(mip_specs))) as pool:
            payloads = list(pool.map(encode_one, mip_specs))
    else:
        payloads = [encode_one(s) for s in mip_specs]

    header = build_dx10_bc7_header(w, h, mip_count, srgb=srgb)
    out_dds.parent.mkdir(parents=True, exist_ok=True)
    tmp_out = out_dds.with_suffix(".dds.tmp")
    with open(tmp_out, "wb") as f:
        f.write(header)
        for payload in payloads:
            f.write(payload)
    tmp_out.replace(out_dds)
    return w, h, mip_count


def find_tool(script_dir: Path, name: str) -> Path | None:
    for candidate in (script_dir / name, script_dir / "bin" / name):
        if candidate.is_file():
            return candidate
    found = shutil.which(name)
    return Path(found) if found else None


def find_models_dir(script_dir: Path) -> Path | None:
    for candidate in (script_dir / "models", script_dir / "bin" / "models"):
        if candidate.is_dir() and any(candidate.glob("*.param")):
            return candidate
    return None


def run_fallback_upscale_pack(script_dir: Path, args: argparse.Namespace) -> int:
    """Fallback to upscale_pack.py if realesrgan-ncnn-vulkan is unavailable."""
    upscale_py = script_dir / "upscale_pack.py"
    if not upscale_py.is_file():
        print("error: neither realesrgan-ncnn-vulkan nor upscale_pack.py found", file=sys.stderr)
        return 1
    models_dir = script_dir / "models"
    model_file = None
    if models_dir.is_dir():
        for ext in ("*.pth", "*.safetensors"):
            matches = sorted(models_dir.glob(ext))
            if matches:
                model_file = matches[0]
                break
    if not model_file:
        print("error: no fallback PyTorch upscaler model found in models/", file=sys.stderr)
        return 1
    venv_py = script_dir / ".venv" / "bin" / "python3"
    py = str(venv_py) if venv_py.is_file() else sys.executable
    cmd = [
        py,
        "-u",
        str(upscale_py),
        "--input",
        str(args.input),
        "--output",
        str(args.output),
        "--model",
        str(model_file),
        "--scale",
        str(args.scale),
        "--quality",
        str(args.quality),
        "--max-size",
        str(args.max_size),
    ]
    if args.force:
        cmd.append("--force")
    emit_progress(0, 1, "Running fallback PyTorch upscaler...")
    proc = subprocess.Popen(cmd, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
    assert proc.stdout is not None
    pat = re.compile(r"^\[(\d+)/(\d+)\]\s+(.*)$")
    for line in proc.stdout:
        line = line.rstrip("\r\n")
        m = pat.match(line)
        if m:
            emit_progress(int(m.group(1)), int(m.group(2)), m.group(3))
        elif line:
            print(line, flush=True)
    return proc.wait()


def main() -> int:
    parser = argparse.ArgumentParser(
        description="Generate 4x mipmapped DX10 BC7 HD textures from dumped PNGs."
    )
    parser.add_argument("--input", "-i", type=Path, required=True, help="Directory of dumped <hash16>.png files")
    parser.add_argument("--output", "-o", type=Path, required=True, help="Output directory for <hash16>.dds files")
    parser.add_argument("--game-root", "-g", type=Path, default=None, help="Game data root to auto-extract all textures from .xbx archives")
    parser.add_argument("--scale", type=int, default=4, choices=[2, 3, 4], help="Upscale factor (default: 4)")
    parser.add_argument("--model", "-n", default="realesr-animevideov3", help="realesrgan-ncnn-vulkan model name")
    parser.add_argument("--quality", type=int, default=1, choices=[0, 1, 2, 3, 4], help="bc7enc quality 0..4 (default: 1)")
    parser.add_argument("--max-size", type=int, default=4096, help="Max output width/height cap (default: 4096)")
    parser.add_argument("--srgb", action="store_true", help="Tag DDS as DXGI_FORMAT_BC7_UNORM_SRGB")
    parser.add_argument("--workers", type=int, default=min(10, os.cpu_count() or 8), help="Parallel CPU threads for mipmap/BC7 packing")
    parser.add_argument("--batch-size", type=int, default=32, help="Textures per realesrgan-ncnn-vulkan GPU batch (default: 32)")
    parser.add_argument("--existing-pack-dir", type=Path, action="append", default=[], help="Skip hashes already packed in these directories (repeatable)")
    parser.add_argument("--min-dim", type=int, default=8, help="Minimum extracted texture dimension (default: 8)")
    parser.add_argument("--force", action="store_true", help="Overwrite existing .dds files")
    args = parser.parse_args()

    script_dir = Path(__file__).resolve().parent
    args.input.mkdir(parents=True, exist_ok=True)
    args.output.mkdir(parents=True, exist_ok=True)

    if args.game_root and args.game_root.is_dir():
        extractor = find_tool(script_dir, "extract_game_textures")
        if extractor:
            emit_progress(0, 0, "Extracting all textures from game archives...")
            ext_cmd = [
                str(extractor),
                "--game-root",
                str(args.game_root),
                "--output",
                str(args.input),
                "--pack-dir",
                str(args.output),
                "--min-dim",
                str(args.min_dim),
            ]
            for existing_dir in args.existing_pack_dir:
                ext_cmd.extend(["--pack-dir", str(existing_dir)])
            ext_proc = subprocess.Popen(
                ext_cmd,
                stdout=subprocess.PIPE,
                stderr=subprocess.STDOUT,
                text=True,
                bufsize=1,
            )
            assert ext_proc.stdout is not None
            for line in ext_proc.stdout:
                line = line.rstrip()
                if line:
                    print(line, flush=True)
            ext_rc = ext_proc.wait()
            if ext_rc != 0:
                emit_progress(0, 0, f"Texture extraction failed (exit {ext_rc})")
                return ext_rc

    if not args.input.is_dir():
        emit_progress(0, 0, f"Input directory not found: {args.input}")
        return 1

    realesrgan_bin = find_tool(script_dir, "realesrgan-ncnn-vulkan")
    bc7enc_bin = find_tool(script_dir, "bc7enc")
    models_dir = find_models_dir(script_dir)

    if not realesrgan_bin or not models_dir:
        return run_fallback_upscale_pack(script_dir, args)
    if not bc7enc_bin:
        print("error: bc7enc binary not found alongside generate-hd-pack.py", file=sys.stderr)
        return 1

    args.output.mkdir(parents=True, exist_ok=True)
    existing_stems: set[str] = set()
    for extra_dir in args.existing_pack_dir:
        if extra_dir.is_dir():
            existing_stems.update(p.stem for p in extra_dir.glob("*.dds"))
    all_pngs = sorted(args.input.glob("*.png"))
    todo = [
        p
        for p in all_pngs
        if (args.force or (not (args.output / f"{p.stem}.dds").is_file() and p.stem not in existing_stems))
    ]
    total = len(todo)
    if total == 0:
        emit_progress(0, 0, "All dumped textures are already upscaled.")
        return 0

    emit_progress(0, total, f"Upscaling {total} textures (batched GPU + {args.workers}-core BC7)...")
    packed = 0
    failed = 0
    done_count = 0
    t0 = time.monotonic()

    batch_size = max(1, args.batch_size)
    batches = [todo[i : i + batch_size] for i in range(0, total, batch_size)]

    def start_gpu_batch(batch: list[Path]) -> tuple[tempfile.TemporaryDirectory[str], Path, subprocess.Popen[str] | None, list[Path]]:
        td = tempfile.TemporaryDirectory(prefix="cosmic_hd_batch_")
        root = Path(td.name)
        in_dir = root / "in"
        out_dir = root / "out"
        in_dir.mkdir()
        out_dir.mkdir()
        small_files: list[Path] = []
        gpu_count = 0
        for p in batch:
            try:
                sw, sh = read_png_size(p)
            except Exception:
                sw, sh = 32, 32
            if sw < 32 or sh < 32:
                small_files.append(p)
            else:
                dst_in = in_dir / p.name
                try:
                    os.link(p.resolve(), dst_in)
                except OSError:
                    shutil.copy2(p, dst_in)
                gpu_count += 1
        proc: subprocess.Popen[str] | None = None
        if gpu_count > 0:
            cmd = [
                str(realesrgan_bin),
                "-i",
                str(in_dir),
                "-o",
                str(out_dir),
                "-s",
                str(args.scale),
                "-m",
                str(models_dir),
                "-n",
                args.model,
                "-f",
                "png",
                "-j",
                "2:4:4",
            ]
            proc = subprocess.Popen(cmd, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
        return td, out_dir, proc, small_files

    def pack_one_texture(png_path: Path, up_png: Path, is_small: bool) -> tuple[str, int, int, int, str | None]:
        out_dds = args.output / f"{png_path.stem}.dds"
        try:
            with tempfile.TemporaryDirectory(prefix="cosmic_hd_mip_") as mtd:
                tmp_dir = Path(mtd)
                src_png = up_png
                if is_small:
                    sw, sh = read_png_size(png_path)
                    src_png = tmp_dir / "upscaled.png"
                    resize_png(png_path, src_png, min(sw * args.scale, args.max_size), min(sh * args.scale, args.max_size))
                elif not src_png.is_file():
                    raise RuntimeError("realesrgan did not produce output PNG")

                w, h = read_png_size(src_png)
                if w > args.max_size or h > args.max_size:
                    ratio = min(args.max_size / float(w), args.max_size / float(h))
                    nw = max(4, int(round(w * ratio)))
                    nh = max(4, int(round(h * ratio)))
                    clamped = tmp_dir / "clamped.png"
                    resize_png(src_png, clamped, nw, nh)
                    src_png = clamped

                fw, fh, mips = pack_mipmapped_bc7_from_png(
                    base_png=src_png,
                    out_dds=out_dds,
                    bc7enc_bin=bc7enc_bin,
                    quality=args.quality,
                    srgb=args.srgb,
                    workers=1,
                    tmp_dir=tmp_dir,
                )
            return png_path.stem, fw, fh, mips, None
        except Exception as exc:
            return png_path.stem, 0, 0, 0, str(exc)

    # Double-buffered pipeline: overlap GPU upscaling of batch N+1 with CPU BC7 packing of batch N.
    current_gpu = start_gpu_batch(batches[0])
    with ThreadPoolExecutor(max_workers=max(1, args.workers)) as pool:
        for b_idx, batch in enumerate(batches):
            td, out_dir, proc, small_files = current_gpu
            small_set = set(small_files)
            gpu_err = ""
            if proc is not None:
                _, stderr_text = proc.communicate()
                if proc.returncode != 0:
                    gpu_err = stderr_text.strip() or f"realesrgan exited {proc.returncode}"

            # Launch next GPU batch immediately before CPU packing begins!
            next_gpu = start_gpu_batch(batches[b_idx + 1]) if b_idx + 1 < len(batches) else None

            if gpu_err:
                for p in batch:
                    if p not in small_set:
                        done_count += 1
                        failed += 1
                        emit_progress(done_count, total, f"Failed {p.name}: {gpu_err}")
                pack_items = [(p, out_dir / p.name, True) for p in batch if p in small_set]
            else:
                pack_items = [(p, out_dir / p.name, p in small_set) for p in batch]

            futures = [pool.submit(pack_one_texture, p, up, sm) for p, up, sm in pack_items]
            for fut in futures:
                stem, fw, fh, mips, err_msg = fut.result()
                done_count += 1
                if err_msg is None:
                    packed += 1
                    emit_progress(done_count, total, f"Packed {stem}.dds ({fw}x{fh}, {mips} mips)")
                else:
                    failed += 1
                    emit_progress(done_count, total, f"Failed {stem}.png: {err_msg}")
                    print(f"[hd-pack] FAILED {stem}.png: {err_msg}", file=sys.stderr, flush=True)

            td.cleanup()
            if next_gpu is not None:
                current_gpu = next_gpu

    elapsed = time.monotonic() - t0
    rate = packed / elapsed if elapsed > 0 else 0.0
    emit_progress(total, total, f"Done in {elapsed:.1f}s ({rate:.1f}/s): {packed} packed, {failed} failed")
    return 0 if failed == 0 else 1


if __name__ == "__main__":
    raise SystemExit(main())
