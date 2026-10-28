# GPU Profiling Continuation Specification: 1440p Bottleneck Attribution

**Date**: 2026-10-28  
**Target**: macOS arm64, Apple Silicon  
**Drivers**: KosmicKrisp (`libvulkan_kosmickrisp.dylib` / Mesa Honeykrisp) & MoltenVK  
**Scope**: Attribution of remaining ~26.0 ms GPU time at 1440p (Candidate 3 settings)

---

## 1. Executive Summary & Context

Across the 1440p ($2560\times 1440$, $2\times$ resolution scale) optimization sequence on KosmicKrisp:
- **Base (C5 Scissor + Hoist)**: 29.712 ms (33.66 FPS, 58.98 main passes)
- **Candidate 1 (Attachment Retention)**: 26.266 ms (38.07 FPS, 29.11 main passes) &mdash; **ACCEPTED** ($-3.45\text{ ms}$ win)
- **Candidate 2 (Transfer-Scope Reuse alone)**: 29.380 ms (34.04 FPS) &mdash; **REJECTED** ($-0.33\text{ ms}$, within noise, stays gated)
- **Candidate 3 (Retention + Transfer-Scope Reuse)**: 25.979 ms (38.49 FPS, 16.12 main passes) &mdash; **ACCEPTED** (compound $-3.73\text{ ms}$ win)
- **Candidate 4 (DONT_CARE Pruning)**: 26.912 ms (37.16 FPS) &mdash; **REJECTED** ($+0.93\text{ ms}$ overhead on Honeykrisp; stays gated)

The current objective is **NOT** to implement new optimizations, but to run a single diagnostic profiling run on KosmicKrisp at 1440p under Candidate 3 settings to attribute where the remaining $\sim 26.0\text{ ms}$ of GPU time goes.

---

## 2. Technical Findings: Mesa Honeykrisp Driver Limits

Disassembly and binary inspection of KosmicKrisp (`/Applications/Astris.app/Contents/Frameworks/libvulkan_kosmickrisp.dylib`):
1. `vkGetPhysicalDeviceQueueFamilyProperties` reports `timestampValidBits = 0`.
2. Symbol disassembly of `_kk_CmdWriteTimestamp2` reveals it is a single `ret` instruction (stub). Mesa Honeykrisp has not implemented in-stream command buffer timestamp queries.
3. Attempting to read query pool timestamps with `vkGetQueryPoolResults` on KosmicKrisp returns `VK_NOT_READY` or times out because the query status is never updated by hardware.
4. **Fallback mechanism**:
   - `GpuCompletionTracker` in `command_processor.cpp` already tracks exact submission completion using `VkFence` signaled on `vkQueueSubmit`. In Candidate 3, `gpu_complete_interval_ms` reported **$25.827\text{ ms}$**, perfectly correlating with the swap interval ($25.979\text{ ms}$).
   - **Cross-check capability**: On MoltenVK running on the exact same Apple Silicon machine, `timestampValidBits = 64` and Vulkan timestamp queries work natively via Metal counter sample buffers. Running the profiler on MoltenVK provides nanosecond hardware counter execution times for every scope.

---

## 3. Work Completed in this Session

1. **Repository Checkpoints**:
   - `cosmicR` repository clean on `main` ([`3fda198`](file://./)).
   - `external/rexglue-sdk` committed on `investigate/ben-head-defect` ([`90a6fa9`](file://./external/rexglue-sdk/)):
     - Added cvar `gpu_profile_scope_timestamps` in [`flags.h`](file://./external/rexglue-sdk/include/rex/graphics/flags.h) and [`command_processor.cpp`](file://./external/rexglue-sdk/src/graphics/vulkan/command_processor.cpp).
     - Defined `ScopeCategory` (`kMainPass`, `kTransferPass`, `kResolve`, `kCompute`).
     - Defined `ScopeProfileRecord` and `ScopeArchetype`.
     - Implemented `BeginScopeProfile`, `EndScopeProfile`, and `NoteScopeDraw`.
     - Instrumented main render pass scopes (dynamic rendering and classic render passes) with format strings (`xenos::GetColorRenderTargetFormatName`, `xenos::GetDepthRenderTargetFormatName`), load/store ops, and dimensions.
     - Instrumented transfer passes and compute dispatches (`swap_gamma`, `swap_fxaa`, `resolve_downscale`).
     - Added query pool allocation (`scope_profile_pool_`) and command buffer query resets.
     - Verified build: `make -C out/cosmic-compat-probe/build rexgpu-xenos -j8` builds and links cleanly with exit code 0.

---

## 4. Immediate Step-by-Step Instructions for the Next Agent

### Step 1: Complete Scope Instrumentation
1. **Wrap Resolve**:
   - Location: [`external/rexglue-sdk/src/graphics/vulkan/render_target_cache.cpp:1183`](file://./external/rexglue-sdk/src/graphics/vulkan/render_target_cache.cpp#L1183) (`VulkanRenderTargetCache::Resolve`).
   - Call `command_processor_.BeginScopeProfile(VulkanCommandProcessor::ScopeCategory::kResolve, resolve_info.width, resolve_info.height, format_str, ...)` at entry.
   - Call `command_processor_.EndScopeProfile(...)` on return (e.g. via an RAII scope guard).
2. **Complete Scope Processing in `FlushCompletedAuditRows`**:
   - Location: [`external/rexglue-sdk/src/graphics/vulkan/command_processor.cpp:4905-4965`](file://./external/rexglue-sdk/src/graphics/vulkan/command_processor.cpp#L4905-L4965).
   - In `FlushCompletedAuditRows()`, for each audited frame:
     - Check `vkGetQueryPoolResults` on `scope_profile_pool_`.
     - If `VK_SUCCESS`, assign `gpu_time_ms` to each scope in `frame_scopes_[slot]`.
     - If `VK_NOT_READY` (Honeykrisp), fall back gracefully: record scope counts, draw counts, render target dimensions ($W\times H$), formats, and load/store ops.
     - Calculate category totals: Main passes, Transfer passes, Resolves, Compute.
     - Sort scopes to extract the **Top 15 scopes** by GPU time (or occurrence count / draw count if timestamps are unavailable).
     - Log per-frame summaries and accumulate into window aggregates.
   - Implement `LogScopeProfileAggregateSummary()` to print a clear summary table over the entire 500-frame audit window (frames 4000–4499).

### Step 2: Wire CLI Argument in `replay-ben`
- Location: [`../cosmicR-gpu-runner/tools/replay-ben`](file://../cosmicR-gpu-runner/tools/replay-ben).
- Add `--profile-scopes` argument.
- In `args.fps_audit` TOML generation, write:
  ```python
  f'gpu_profile_scope_timestamps = {str(args.profile_scopes).lower()}\n'
  ```

### Step 3: Build & Code-Sign the Plugin
```bash
make -C out/cosmic-compat-probe/build rexgpu-xenos -j8
codesign -f -s - out/cosmic-compat-probe/build/librexgpu-xenos.dylib
codesign --verify --strict out/cosmic-compat-probe/build/librexgpu-xenos.dylib
```

### Step 4: Run the Diagnostic Run on KosmicKrisp (Candidate 3 Settings)
Run a single hidden 1440p audit run:
```bash
python3 ../cosmicR-gpu-runner/tools/replay-ben \
  --route ben-v3 --resolution-scale 2 --refresh-rate 90.0 \
  --scissor-render-area --hoist-shmem --retain-color-on-depth-only --reuse-transfer-scope \
  --kosmickrisp --fps-audit --fps-audit-start 4000 --fps-audit-end 4499 \
  --capture-frame 4500 --profile-scopes
```

### Step 5: (Recommended) Run on MoltenVK for Hardware Timestamp Truth
To get exact hardware GPU counter nanoseconds across every scope on the same Apple Silicon GPU:
```bash
python3 ../cosmicR-gpu-runner/tools/replay-ben \
  --route ben-v3 --resolution-scale 2 --refresh-rate 90.0 \
  --scissor-render-area --hoist-shmem --retain-color-on-depth-only --reuse-transfer-scope \
  --fps-audit --fps-audit-start 4000 --fps-audit-end 4499 \
  --capture-frame 4500 --profile-scopes
```

### Step 6: Report Findings and STOP
Do NOT implement any optimization code yet. Extract and report:
1. `gpu_frame_ms` vs `gpu_complete_interval_ms` vs `swap_interval_ms`.
2. The Top 15 scopes by GPU time (with RT size, format, draw count, load/store ops, category).
3. Category totals: Main passes, Transfer passes (report the exact count at 1440p), Resolves (count and ms), Compute.

---

## 5. Non-Negotiable Operational Guardrails

- **Visual Acceptance**: The human user alone accepts visual fixes. Never use model image inspection or automated comparisons as visual pass/fail verdicts.
- **Build System**: All C++ compilation must go through CMake / `make -C out/cosmic-compat-probe/build rexgpu-xenos`. No manual `clang++` invocations.
- **Timing Pacing**: `--refresh-rate 90` is strictly for GPU benchmarking comparisons; gameplay simulation runs $1.39\times$ fast at 90 Hz and must not be used for user-facing gameplay speed claims.
- **Gated Optimizations**: Hoisting, C5, attachment retention, and transfer-scope reuse remain gated cvars until the user explicitly directs default changes.
