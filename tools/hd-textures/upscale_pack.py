#!/usr/bin/env python3
"""Offline HD texture upscaler + mipmapped DX10 BC7 .dds packer for cosmicR.

Uses spandrel + PyTorch MPS (Apple Silicon GPU) to upscale dumped <hash16>.png
guest textures and packs a full mipmap chain into DX10 BC7_UNORM .dds files
using the local ARM64 bc7enc binary.
"""

from __future__ import annotations

import argparse
import math
import struct
import subprocess
import sys
import tempfile
import time
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

import numpy as np
import torch
from PIL import Image
from spandrel import ImageModelDescriptor, ModelLoader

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


def build_dx10_bc7_header(width: int, height: int, mip_count: int, srgb: bool = False) -> bytes:
    """Build a 148-byte DDS + DX10 header for a 2D mipmapped BC7 texture."""
    flags = DDSD_CAPS | DDSD_HEIGHT | DDSD_WIDTH | DDSD_PIXELFORMAT | DDSD_LINEARSIZE
    caps = DDSCAPS_TEXTURE
    if mip_count > 1:
        flags |= DDSD_MIPMAPCOUNT
        caps |= DDSCAPS_COMPLEX | DDSCAPS_MIPMAP

    pitch_or_linear = ((max(1, width) + 3) // 4) * ((max(1, height) + 3) // 4) * 16

    # DDS_PIXELFORMAT (32 bytes): dwSize, dwFlags, dwFourCC, dwRGBBitCount, R/G/B/A masks
    ddspf = struct.pack("<II4sIIIII", 32, DDPF_FOURCC, b"DX10", 0, 0, 0, 0, 0)

    # DDS_HEADER (124 bytes)
    header = struct.pack(
        "<7I44s32s5I",
        DDS_HEADER_SIZE,
        flags,
        height,
        width,
        pitch_or_linear,
        1,  # dwDepth
        mip_count,
        b"\x00" * 44,  # dwReserved1[11]
        ddspf,
        caps,
        0,  # dwCaps2
        0,  # dwCaps3
        0,  # dwCaps4
        0,  # dwReserved2
    )

    # DDS_HEADER_DXT10 (20 bytes)
    dxgi_format = DXGI_FORMAT_BC7_UNORM_SRGB if srgb else DXGI_FORMAT_BC7_UNORM
    dx10 = struct.pack(
        "<5I",
        dxgi_format,
        D3D10_RESOURCE_DIMENSION_TEXTURE2D,
        0,  # miscFlag
        1,  # arraySize
        0,  # miscFlags2
    )

    out = DDS_MAGIC + header + dx10
    assert len(out) == DDS_TOTAL_HEADER_SIZE
    return out


def encode_mip_bc7(bc7enc_bin: Path, img: Image.Image, quality: int, tmp_dir: Path, idx: int) -> bytes:
    """Encode a single RGBA PIL image to raw BC7 block bytes via bc7enc."""
    png_path = tmp_dir / f"mip_{idx}.png"
    dds_path = tmp_dir / f"mip_{idx}.dds"
    img.convert("RGBA").save(png_path, format="PNG", compress_level=1)

    cmd = [
        str(bc7enc_bin),
        "-q",
        "-g",
        f"-u{quality}",
        str(png_path),
        str(dds_path),
    ]
    res = subprocess.run(cmd, capture_output=True, text=True)
    if res.returncode != 0 or not dds_path.exists():
        raise RuntimeError(f"bc7enc failed on mip {idx} ({img.size}): {res.stderr or res.stdout}")

    raw = dds_path.read_bytes()
    if len(raw) <= DDS_TOTAL_HEADER_SIZE or raw[:4] != DDS_MAGIC or raw[84:88] != b"DX10":
        raise RuntimeError(f"bc7enc produced unexpected DDS format for mip {idx}")

    w, h = img.size
    expected = ((max(1, w) + 3) // 4) * ((max(1, h) + 3) // 4) * 16
    payload = raw[DDS_TOTAL_HEADER_SIZE : DDS_TOTAL_HEADER_SIZE + expected]
    if len(payload) != expected:
        raise RuntimeError(f"bc7enc payload size mismatch for mip {idx}: got {len(payload)}, expected {expected}")
    return payload


def generate_mipmaps(img: Image.Image, has_alpha: bool) -> list[Image.Image]:
    """Generate full mipmap chain down to 1x1 using premultiplied-alpha Lanczos when alpha is present."""
    w, h = img.size
    mip_count = int(math.floor(math.log2(max(w, h)))) + 1
    rgba = img.convert("RGBA")
    mips = [rgba]

    if has_alpha:
        # Premultiply RGB by A before downsampling to avoid dark fringe halos on cutout textures
        arr = np.asarray(rgba, dtype=np.float32) / 255.0
        premult = arr.copy()
        premult[..., :3] *= premult[..., 3:4]
        base_pm = Image.fromarray(np.clip(premult * 255.0 + 0.5, 0, 255).astype(np.uint8), mode="RGBA")
        for level in range(1, mip_count):
            lw = max(1, w >> level)
            lh = max(1, h >> level)
            down = base_pm.resize((lw, lh), Image.Resampling.LANCZOS)
            darr = np.asarray(down, dtype=np.float32) / 255.0
            alpha = darr[..., 3:4]
            unpre = darr.copy()
            mask = alpha > (1.0 / 512.0)
            unpre[..., :3] = np.where(mask, darr[..., :3] / np.maximum(alpha, 1.0 / 512.0), 0.0)
            mips.append(Image.fromarray(np.clip(unpre * 255.0 + 0.5, 0, 255).astype(np.uint8), mode="RGBA"))
    else:
        for level in range(1, mip_count):
            lw = max(1, w >> level)
            lh = max(1, h >> level)
            mips.append(rgba.resize((lw, lh), Image.Resampling.LANCZOS))

    return mips


def pack_mipmapped_bc7_dds(
    img: Image.Image,
    out_dds: Path,
    bc7enc_bin: Path,
    quality: int,
    has_alpha: bool,
    srgb: bool,
    workers: int,
) -> int:
    """Generate mipmaps, encode all levels to BC7, and write a single DX10 .dds file."""
    mips = generate_mipmaps(img, has_alpha=has_alpha)
    w, h = mips[0].size
    header = build_dx10_bc7_header(w, h, len(mips), srgb=srgb)

    with tempfile.TemporaryDirectory(prefix="cosmic_bc7_") as td:
        tmp_dir = Path(td)
        if workers > 1 and len(mips) > 1:
            with ThreadPoolExecutor(max_workers=min(workers, len(mips))) as pool:
                futures = [
                    pool.submit(encode_mip_bc7, bc7enc_bin, mip, quality, tmp_dir, i)
                    for i, mip in enumerate(mips)
                ]
                mip_payloads = [f.result() for f in futures]
        else:
            mip_payloads = [encode_mip_bc7(bc7enc_bin, mip, quality, tmp_dir, i) for i, mip in enumerate(mips)]

    out_dds.parent.mkdir(parents=True, exist_ok=True)
    tmp_out = out_dds.with_suffix(".dds.tmp")
    with open(tmp_out, "wb") as f:
        f.write(header)
        for payload in mip_payloads:
            f.write(payload)
    tmp_out.replace(out_dds)
    return len(mips)


@torch.inference_mode()
def run_model_tiled(
    model_desc: ImageModelDescriptor,
    rgb_np: np.ndarray,
    device: torch.device,
    tile_size: int = 512,
    tile_pad: int = 16,
) -> np.ndarray:
    """Run a spandrel image model on an HxWx3 uint8 RGB numpy array, with optional tiling."""
    h, w, _ = rgb_np.shape
    scale = model_desc.scale
    tensor = torch.from_numpy(rgb_np).permute(2, 0, 1).unsqueeze(0).float().div_(255.0)

    if max(h, w) <= tile_size:
        out = model_desc(tensor.to(device)).clamp_(0.0, 1.0).cpu()
        return (out.squeeze(0).permute(1, 2, 0).numpy() * 255.0 + 0.5).astype(np.uint8)

    out_h, out_w = h * scale, w * scale
    output = torch.zeros((1, 3, out_h, out_w), dtype=torch.float32)

    tiles_x = math.ceil(w / tile_size)
    tiles_y = math.ceil(h / tile_size)
    for ty in range(tiles_y):
        for tx in range(tiles_x):
            x0 = tx * tile_size
            y0 = ty * tile_size
            x1 = min(x0 + tile_size, w)
            y1 = min(y0 + tile_size, h)

            px0 = max(x0 - tile_pad, 0)
            py0 = max(y0 - tile_pad, 0)
            px1 = min(x1 + tile_pad, w)
            py1 = min(y1 + tile_pad, h)

            tile_in = tensor[:, :, py0:py1, px0:px1].to(device)
            tile_out = model_desc(tile_in).clamp_(0.0, 1.0).cpu()

            ox0, oy0 = x0 * scale, y0 * scale
            ox1, oy1 = x1 * scale, y1 * scale
            cx0, cy0 = (x0 - px0) * scale, (y0 - py0) * scale
            cx1, cy1 = cx0 + (ox1 - ox0), cy0 + (oy1 - oy0)

            output[:, :, oy0:oy1, ox0:ox1] = tile_out[:, :, cy0:cy1, cx0:cx1]

    return (output.squeeze(0).permute(1, 2, 0).numpy() * 255.0 + 0.5).astype(np.uint8)


def upscale_image(
    img: Image.Image,
    model_desc: ImageModelDescriptor,
    device: torch.device,
    target_scale: int,
    alpha_preserve: bool,
    tile_size: int,
    max_size: int,
) -> tuple[Image.Image, bool]:
    """Upscale an RGBA image on MPS/CPU, preserving alpha cleanly if present."""
    rgba = img.convert("RGBA")
    arr = np.asarray(rgba, dtype=np.uint8)
    rgb = arr[..., :3]
    alpha = arr[..., 3]
    has_alpha = bool(np.any(alpha < 255))

    w, h = rgba.size
    desired_w = min(w * target_scale, max_size)
    desired_h = min(h * target_scale, max_size)
    # Keep aspect ratio if clamped by max_size
    if w * target_scale > max_size or h * target_scale > max_size:
        ratio = min(max_size / float(w * target_scale), max_size / float(h * target_scale))
        desired_w = max(4, int(round(w * target_scale * ratio)))
        desired_h = max(4, int(round(h * target_scale * ratio)))

    up_rgb = run_model_tiled(model_desc, rgb, device=device, tile_size=tile_size)
    up_rgb_img = Image.fromarray(up_rgb, mode="RGB")
    if up_rgb_img.size != (desired_w, desired_h):
        up_rgb_img = up_rgb_img.resize((desired_w, desired_h), Image.Resampling.LANCZOS)

    if has_alpha and alpha_preserve:
        alpha_img = Image.fromarray(alpha, mode="L").resize((desired_w, desired_h), Image.Resampling.LANCZOS)
        out_rgba = Image.merge("RGBA", (*up_rgb_img.split(), alpha_img))
    else:
        out_rgba = up_rgb_img.convert("RGBA")

    return out_rgba, has_alpha


def main() -> int:
    parser = argparse.ArgumentParser(
        description="Upscale dumped cosmicR PNG textures on Apple Silicon MPS and pack mipmapped DX10 BC7 .dds files."
    )
    parser.add_argument("--input", "-i", type=Path, required=True, help="Directory of dumped <hash16>.png textures")
    parser.add_argument("--output", "-o", type=Path, required=True, help="Output directory for <hash16>.dds pack")
    parser.add_argument("--model", "-m", type=Path, required=True, help="Path to .pth / .safetensors upscaler model")
    parser.add_argument("--scale", type=int, default=4, help="Target upscale factor (default: 4)")
    parser.add_argument(
        "--alpha-preserve",
        action=argparse.BooleanOptionalAction,
        default=True,
        help="Preserve and upscale alpha channel cleanly (default: enabled)",
    )
    parser.add_argument("--quality", type=int, default=3, choices=[0, 1, 2, 3, 4], help="bc7enc quality 0..4 (default: 3)")
    parser.add_argument("--tile", type=int, default=512, help="Tile size for large textures (default: 512)")
    parser.add_argument("--max-size", type=int, default=4096, help="Max output width/height cap (default: 4096)")
    parser.add_argument("--srgb", action="store_true", help="Tag DDS as DXGI_FORMAT_BC7_UNORM_SRGB (99)")
    parser.add_argument("--device", choices=["auto", "mps", "cpu"], default="auto", help="Compute device (default: auto)")
    parser.add_argument(
        "--bc7enc",
        type=Path,
        default=Path(__file__).resolve().parent / "bin" / "bc7enc",
        help="Path to bc7enc binary",
    )
    parser.add_argument("--workers", type=int, default=4, help="Parallel threads for BC7 mip encoding (default: 4)")
    parser.add_argument("--force", action="store_true", help="Overwrite existing .dds files")
    args = parser.parse_args()

    if not args.input.is_dir():
        print(f"error: input directory not found: {args.input}", file=sys.stderr)
        return 1
    if not args.model.is_file():
        print(f"error: model file not found: {args.model}", file=sys.stderr)
        return 1
    if not args.bc7enc.is_file():
        print(f"error: bc7enc binary not found: {args.bc7enc}", file=sys.stderr)
        return 1

    if args.device == "auto":
        device = torch.device("mps" if torch.backends.mps.is_available() else "cpu")
    else:
        device = torch.device(args.device)

    print(f"[hd-textures] loading model {args.model.name} on {device}...")
    model_desc = ModelLoader().load_from_file(args.model)
    if not isinstance(model_desc, ImageModelDescriptor):
        print(f"error: {args.model} is not an image-to-image model", file=sys.stderr)
        return 1
    model_desc.to(device).eval()
    print(f"[hd-textures] architecture={model_desc.architecture.name} native_scale={model_desc.scale}x target_scale={args.scale}x")

    pngs = sorted(args.input.glob("*.png"))
    if not pngs:
        print(f"[hd-textures] no .png files found in {args.input}")
        return 0

    args.output.mkdir(parents=True, exist_ok=True)
    total = len(pngs)
    packed = 0
    skipped = 0
    failed = 0
    t0 = time.monotonic()

    for idx, png_path in enumerate(pngs, 1):
        out_dds = args.output / f"{png_path.stem}.dds"
        if out_dds.exists() and not args.force:
            skipped += 1
            continue
        try:
            t_item = time.monotonic()
            with Image.open(png_path) as im:
                src_size = im.size
                up_img, has_alpha = upscale_image(
                    im,
                    model_desc=model_desc,
                    device=device,
                    target_scale=args.scale,
                    alpha_preserve=args.alpha_preserve,
                    tile_size=args.tile,
                    max_size=args.max_size,
                )
            mips = pack_mipmapped_bc7_dds(
                up_img,
                out_dds=out_dds,
                bc7enc_bin=args.bc7enc,
                quality=args.quality,
                has_alpha=has_alpha,
                srgb=args.srgb,
                workers=args.workers,
            )
            dt = time.monotonic() - t_item
            packed += 1
            print(
                f"[{idx}/{total}] {png_path.name} ({src_size[0]}x{src_size[1]}) -> "
                f"{out_dds.name} ({up_img.size[0]}x{up_img.size[1]}, {mips} mips, alpha={has_alpha}) [{dt:.2f}s]"
            )
        except Exception as exc:
            failed += 1
            print(f"[{idx}/{total}] FAILED {png_path.name}: {exc}", file=sys.stderr)

    elapsed = time.monotonic() - t0
    print(f"[hd-textures] done in {elapsed:.1f}s: packed={packed} skipped={skipped} failed={failed}")
    return 0 if failed == 0 else 1


if __name__ == "__main__":
    raise SystemExit(main())
