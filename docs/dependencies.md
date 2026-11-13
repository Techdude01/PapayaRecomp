# Runtime dependency pins and licenses

This records the current local macOS runtime inputs. It is not a completed distribution-license audit. User-owned game resources remain ignored and must never be redistributed with this source.

| Dependency | Pin / provenance | License / distribution posture |
|---|---|---|
| ReXGlue SDK | Git submodule `external/rexglue-sdk`; the parent commit pins the exact SDK commit | Preserve the SDK's BSD-3-Clause notices and all imported third-party notices; audit transitive licenses before distribution |
| Mesa KosmicKrisp Vulkan-to-Metal driver | **Mesa 27.0.0-devel (`git-1bf320f5e9`) / Metal 4**; exact revision and artifact SHA-256 in `tools/kosmickrisp-pin.json`; local artifact resolved and verified by `tools/driver_pin.py` | Mesa main license **MIT**; preserve individual file/dependency SPDX terms. Locally built artifact is ignored and not redistributed. |
| AMD FidelityFX SDK | Optional official CMake FetchContent from `https://github.com/rexglue/FidelityFX-SDK.git`, revision **`eee08db1688ac3d1275a70b728f4a8ba22914213`**; local source `external/rexglue-sdk/out/build/mac-arm64/_deps/fidelityfx-src` | **MIT**, AMD copyright 2024, source `LICENSE.txt`; preserve copyright/permission notice. Optional integration enabled only in this local build via `REXGLUE_ENABLE_FIDELITYFX=ON`; project option default remains OFF. |
| MoltenVK | Existing local Vulkan installation; retained as a compatibility fallback/manual override, not a performance baseline | Preserve installed/upstream license notices; no new binary import or redistribution in this change |

Mesa upstream: <https://gitlab.freedesktop.org/mesa/mesa>. License authority: <https://docs.mesa3d.org/license.html>. The current full source object is recorded in the pin and exists in the research checkout. The artifact is identified by its exact hash and observed runtime driver string; this is not a claim of a fully reproducible captured build environment. The older Mesa 26.2 artifact remains historical evidence. Original local provenance: `out/kosmickrisp-trial-20261028/driver-provenance.json` (ignored evidence).

## Optional spatial FSR presenter

Local checkpoint limitation: the exact accepted KosmicKrisp artifact is still
a separately supplied ignored build input. The current development helper
`tools/build-kosmickrisp` is held out of the verified checkpoint workflow: its
staging destination differs from the pin resolver's artifact path. Restore
the recorded artifact to the path in `tools/kosmickrisp-pin.json` and verify
its hash; do not treat the helper or the driver pin as proof of a complete
fresh-machine build recipe. No driver binary is committed here.

`external/rexglue-sdk/cmake/rexglue_fidelityfx.cmake` owns the FidelityFX pin and official integration. The Vulkan spatial `present_effect=fsr` path selects EASU upsampling and RCAS sharpening; it is not temporal FSR2/FSR3. `present_effect=metalfx` is **only an alias for FSR** in `src/ui/presenter.cpp:119`, not Apple's native MetalFX. No MetalFX implementation or performance claim is implied. Runtime effect/pass-count and physical swapchain-size verification are required; build enablement alone is not execution evidence.

The first official macOS build with the option ON failed because the pinned temporal backend attempted to execute bundled `sdk/tools/binary_store/FidelityFX_SC.exe` (a Windows x86-64 PE executable), despite shader-auto-compile being disabled. After explicit user approval, the ReXGlue CMake integration uses the fetched headers and existing spatial EASU/RCAS shaders on Apple platforms without creating the unsupported temporal backend targets. The third-party source/revision is unmodified. `REX_HAS_FIDELITYFX_SDK` remains enabled, while `REX_HAS_FIDELITYFX_RUNTIME` is not defined: **no temporal FSR2/FSR3 or frame-generation support is claimed on this build**. Other platforms retain their existing backend setup.

## Driver selection and recovery

- Default `vulkan_driver`: **`kosmickrisp`**. KosmicKrisp is the **only performance baseline** going forward; historical MoltenVK cross-checks are not comparative optimization evidence.
- Manual compatibility override: **`--vulkan_driver=moltenvk`**. This never attempts KosmicKrisp first.
- The default KosmicKrisp artifact is resolved by `tools/driver_pin.py` against `tools/kosmickrisp-pin.json`. Missing or changed pinned bytes stop packaging instead of silently selecting an older local/installed driver. An explicit `KOSMICKRISP_LIB` override remains available for manual work; managed runs replace it with the pin, record the pin and reject a different packaged hash/runtime revision. The ICD is regenerated from the selected artifact, so stale ICD environment settings cannot undo this selection. Runtime MoltenVK initialization fallback remains unchanged. `tools/build-kosmickrisp` requires source HEAD at the pinned revision; rebuilding different bytes requires explicit pin review rather than silently replacing the accepted artifact.
- If the KosmicKrisp manifest is missing, or instance/device/provider initialization fails, destroy the failed runtime and retry MoltenVK once. Emit one clear fallback line: `KosmicKrisp unavailable (<reason>); falling back to MoltenVK`. If MoltenVK also fails, initialization remains a failure; do not fake success.
- Both loader environment variables (`VK_DRIVER_FILES`, `VK_ICD_FILENAMES`) are replaced for a manual override/fallback, so stale KosmicKrisp selection cannot defeat recovery.
- The existing MoltenVK-only async-submit setting stays unchanged. It is not a KosmicKrisp performance knob.
- User visual acceptance was explicitly reported for the current KosmicKrisp rendering state on 2026-10-28. This is a human verdict, not a model image judgment.

## Startup verification — 2026-10-28

`driver_fallback_tests` passed 15 assertions across four cases; timestamp regression tests passed 9 assertions across two cases. Runtime/GPU-plugin builds and runtime signature verification passed. Four bounded startup checks reached shader-storage initialization with the expected actual `driverName`: default KosmicKrisp (no fallback line), missing manifest → MoltenVK (one fallback line), broken ICD/instance creation failure → MoltenVK (one fallback line), and explicit MoltenVK (no fallback line). These are compatibility/startup checks, **not** MoltenVK performance cross-checks. The logical-device failure path uses the same tested provider retry boundary; an actual device-creation fault was not injected.

Commands, exit statuses and logs: ignored `out/kosmickrisp-default-20261028/startup-results.json` and neighboring `*.app.log`. The 6-second startup checks ended at their intentional timeout (124). `--headless` did not hide the macOS window in these checks; no hidden-run claim is attached to them. Future hidden captures must use the runner's quiet adapter and fail instead of retrying a visible/background window.

## Performance evidence policy

Use hidden 1440p Candidate 3 runs on KosmicKrisp. One Metal System Trace is authorized to measure GPU encoder intervals; trace overhead must not be treated as clean benchmark performance. Report MSAA and shader depth/discard properties with source/trace evidence, or explicitly identify unknowns. Per-encoder spans and overlapping work are not automatically an additive frame partition.

For a proposed optimization, use **one matched A/B with cooldown at 90 Hz**, with the same route/input hash, resolution, frame window, driver pin, shader/data profile and candidate controls. Accept only a **gain of at least 1 ms** (user decision 2026-11-02; was 3 ms). A mismatched workload or smaller improvement is not accepted. Keep the 90 Hz benchmark pacing caveat: it is not a claim of correct user-facing gameplay speed.
