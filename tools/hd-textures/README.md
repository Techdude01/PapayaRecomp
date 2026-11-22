# cosmicR HD Texture Pack Toolchain

Offline ESRGAN / Spandrel (PyTorch MPS on Apple Silicon) upscaler + mipmapped DX10 BC7 `.dds` packer for `cosmicR`'s Native Metal runtime texture hook.

## Recommended Upscaler Models

Download one of these open-weights 4x models into `tools/hd-textures/models/`:

- **4x-UltraSharp** (sharp, crisp game textures & stylized cel-shaded art):
  ```bash
  mkdir -p tools/hd-textures/models
  curl -L -o tools/hd-textures/models/4x-UltraSharp.pth \
    "https://huggingface.co/Kim2091/UltraSharp/resolve/main/4x-UltraSharp.pth"
  ```
- **RealESRGAN_x4plus** (general-purpose photo/environment textures):
  ```bash
  mkdir -p tools/hd-textures/models
  curl -L -o tools/hd-textures/models/RealESRGAN_x4plus.pth \
    "https://github.com/xinntao/Real-ESRGAN/releases/download/v0.1.0/RealESRGAN_x4plus.pth"
  ```

## End-to-End Workflow

1. **Dump textures during a short gameplay run:**
   ```bash
   ./out/build/mac-arm64-release/cosmic_destruct \
     --native_metal.texture_dump_dir=out/textures/dump
   ```

2. **Upscale on Apple Silicon MPS and pack mipmapped DX10 BC7 `.dds`:**
   ```bash
   cd tools/hd-textures
   uv run python upscale_pack.py \
     --input ../../out/textures/dump \
     --output ../../out/textures/hd-pack \
     --model models/4x-UltraSharp.pth \
     --scale 4 \
     --alpha-preserve
   ```

3. **Launch `cosmic_destruct` with the HD texture pack active:**
   ```bash
   ./out/build/mac-arm64-release/cosmic_destruct \
     --native_metal.texture_pack_dir=out/textures/hd-pack
   ```
