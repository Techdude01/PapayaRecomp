# NativeXRenderer macOS platform probe

This standalone diagnostic uses DiligentCore's Vulkan backend with an SDL3-created hidden `NSView`/Metal layer. It clears a synthetic test image, presents, resizes, destroys and recreates the Diligent swapchain, then presents again. It does not use game data, execute guest code, implement NativeXRenderer, test SDK presenter handoff, or measure performance. Never describe its synthetic clear as a game frame.

## Inputs and provenance

- DiligentCore `074060cfd1db73064d7a18cf40df86af6531520c`; its own upstream Apache-2.0 notices remain in the isolated checkout. This diagnostic does **not** apply NativeXRenderer's Diligent patches.
- DiligentCore submodules: SPIRV-Cross `f11ba9f0b21ba8fc15153d50a2a1ae31ab1cf8f7`; SPIRV-Headers `496543121ce6419f23d6fa5d7194ba66c36212d2`; Vulkan-Headers `6802bb4733b63ed5efd3adb308a6c885ef180ea1`; volk `54fc0d7a72887cbfc5b030d26897b2b40ac53fb8`; xxHash `680bf463fa1ca0461b9a7c2dab7556e1f54cf4cf`. CMake fetched Abseil `07d2ef8bd61ab88f0b81b0d8c7fb2c7e19b1d01e`. These components retain their own licenses; this is not a distribution-license audit.
- SDL3 comes from the existing cosmicR SDK build and Vulkan loader from `out/cosmic-compat-probe/build/vulkan/lib`. The selected KosmicKrisp manifest is `out/kosmickrisp-trial-20261028/trial-icd.json`; its installed driver SHA-256 is `98f3259c7c53ea3c263bb62574bbe9f8148aa991ff19c2eb5753b06f03ce0ac0`.
- `diligent-present-audit.patch` applies **only to the isolated Diligent copy**. It preserves the original return value while recording and counting `vkQueuePresentKHR` and per-swapchain results. The probe exits nonzero unless all three results are `VK_SUCCESS`.

## Build and run in this workspace

The isolated checkout used for this run is `out/native-x-platform/diligent`, with the five named submodules checked out at the pinned revisions above. Apply `diligent-present-audit.patch` to a clean isolated checkout before building; the research clone and installed driver are not modified. For an already-patched checkout, do not apply it twice.

```sh
cmake -S tools/native-x-platform -B out/native-x-platform/build -G Ninja \
  -DCMAKE_BUILD_TYPE=Release \
  -DDILIGENT_ROOT="$PWD/out/native-x-platform/diligent" \
  -DSDL3_DIR="$PWD/out/cosmic-compat-probe/build/rexglue-sdk/thirdparty/sdl3" \
  -DCMAKE_OSX_ARCHITECTURES=arm64
cmake --build out/native-x-platform/build --target native_x_platform_probe --parallel 8
```

The exact final run command, from the repository root, was:

```sh
python3 -c 'import os,subprocess,pathlib; root=pathlib.Path.cwd(); e=os.environ.copy(); p=str(root/"out/kosmickrisp-trial-20261028/trial-icd.json"); e.update(VK_DRIVER_FILES=p,VK_ICD_FILENAMES=p,DYLD_LIBRARY_PATH=str(root/"out/cosmic-compat-probe/build/vulkan/lib"),SDL_MAC_BACKGROUND_APP="1",SDL_WINDOW_ACTIVATE_WHEN_SHOWN="0"); log=root/"out/native-x-platform/probe-final-verified.log"; f=log.open("w"); r=subprocess.run([str(root/"out/native-x-platform/build/native_x_platform_probe")],env=e,stdout=f,stderr=subprocess.STDOUT,timeout=30); f.close(); print("probe_exit=",r.returncode,"log=",log); raise SystemExit(r.returncode)'
```

The sandboxed launch could not enumerate a display; the hidden run with access to the macOS display service succeeded. The environment changes above are process-local. The probe checks driver identity, pixel dimensions, enabled required blend feature via device creation, swapchain recreation, and present result counters.

## Observed result — 2026-11-01 local

`out/native-x-platform/probe-final-verified.log` (SHA-256 `e708b7557ea0fddba06571a4872544e9b6895194ce20573cb41480fc82403518`) records exit 0 on Apple M3 Pro, `driverName=KosmicKrisp`, `driverInfo=Mesa 26.2.0-devel (git-c5fb1c3265)`, a hidden 2560×1440 window/swapchain, resize to 1920×1080, and recreation at 2560×1440. All three `vkQueuePresentKHR` results and their per-swapchain results were `VK_SUCCESS` (0). The executable SHA-256 was `308a49845d7000481e8958b0d4f726dcc8e3ed7838b3615f268b0c0857c66de1`.

Diligent reported independent blending, depth clamp, depth-bias clamp, BC compression, occlusion queries and async shader compilation enabled; wireframe and GPU-duration queries were disabled. The surface selected BGRA8 in place of requested RGBA8. A warning says thread naming is not implemented on this platform. These results cover only the tested device/configuration and do not validate the original renderer's shaders, game resources, render-target formats, guest synchronization, or fallback to the SDK presenter. Hidden presentation success is not visual acceptance.
