# macXenos Techniques for cosmicR: Pass Census Analysis & Findings

Date: 2026-11-13\
Author: Gemini Agent\
Reference Spec: `docs/gemini-macxenos-analysis-and-fixes-spec.md`\
Upstream Reference: `out/research/macXenos` at revision `ba46014b86c4184d55a3d7da626ba855e4f4c80d`\
Investigation Journal: `out/macxenos-investigation/journal.md`

---

## 1. Selected Problem & Mechanism

### 1.1 Context and Problem Statement
In cosmicR's active NativeX/Diligent Vulkan path on Apple Silicon, dynamic rendering passes (`vkCmdBeginRenderingKHR` / `vkCmdEndRenderingKHR`) translate through the KosmicKrisp Vulkan driver (`c5fb1c3265` / `1bf320f5e9`) into Apple Metal render command encoders.

In heavy scenes (720p / 1440p), NativeX records dozens of dynamic render passes per frame (e.g. 20–63 passes per frame). In KosmicKrisp's translation layer, ending an active render pass invokes `kk_encoder_signal_fence_and_end`, which allocates an `MTLFence`, ends the active `MTLRenderCommandEncoder` (forcing tile store to device memory), and requires a new encoder (forcing tile reload).

Prior optimization attempts (such as `commit_before_clear` and `filter_viewport_scissor`) did not yield performance gains or even regressed performance because the exact root cause of render-scope closures was unmeasured.

### 1.2 Expected vs Actual Behavior
- **Expected Behavior**: Draws into the same render target and depth attachments should remain clustered inside an open dynamic rendering pass / Metal encoder whenever possible, avoiding intermediate tile store/reload and fence synchronization.
- **Actual Behavior**: Diligent's Vulkan command buffer unconditionally terminates active render passes (`EndRenderScope()`) on image layout transitions (`TransitionImageLayout`), explicit target unbinds (`ResetRenderTargets`), and transfers, even when the subsequent operation resumes rendering into the exact same attachments.

---

## 2. Upstream-to-Local Mechanism Map

| Upstream macXenos Concept (`src/xenia/gpu/metal/`) | cosmicR Active NativeX Seam | Missing Dimension Addressed |
| :--- | :--- | :--- |
| `metal_pass_census.h:27` (`MetalPassEndReason`: `kAttachmentKey`, `kTransfer`, `kResolve`, `kSubmission`) | `VulkanUtilities::RenderScopeEndReason` in `CommandBuffer.hpp` / `DeviceContextVkImpl.cpp` | Previous `DrawPath::PassBreak` only counted high-level NativeX call marks; it did not track whether an active Vulkan dynamic render scope was actually open or what operation ended it. |
| `metal_pass_census.h:120` (Consecutive resumes of identical `attachment_key`) | `m_LastPassKey` / `DynamicRenderingHash` resume tracking in `CommandBuffer::BeginRendering` | Quantifies the exact fraction of render-pass closures that immediately reopen the identical color and depth attachment set. |
| `metal_pass_attachment_use.h` (Draw tracking per pass, 0-draw / 1-draw identification) | `m_CurrentPassDraws`, `zero_draw_passes`, `one_draw_passes`, `multi_draw_passes` in `CommandBuffer` | Isolates the "1-draw pass disease" from genuine multi-draw batches. |

---

## 3. Diagnostic Instrumentation Added

Modeled on macXenos's `MetalPassCensus`, lightweight diagnostic instrumentation was integrated directly into DiligentCore Vulkan's recording boundary:

1. **`VulkanUtilities::RenderScopeEndReason`** in `external/nativex/DiligentCore/Graphics/GraphicsEngineVulkan/include/VulkanUtilities/CommandBuffer.hpp`:
   - `kTargetChange`: Framebuffer or `DynamicRenderingHash` changed in `CommitRenderPassAndFramebuffer`.
   - `kTransition`: `TransitionImageLayout`, `MemoryBarrier`, or `FlushBarriers` on sampled SRVs or textures.
   - `kCopy`: `CopyBuffer`, `CopyImage`, `CopyBufferToImage`, `CopyImageToBuffer`.
   - `kBlit`: `BlitImage`, `ResolveImage`.
   - `kClear`: `ClearRenderTarget`, `ClearDepthStencil`, `ClearColorImage`, `ClearDepthStencilImage`.
   - `kResetTargets`: `ResetRenderTargets` (e.g. `pass_targets::Unbind(context)`).
   - `kSubmit`: `Flush`, `FinishFrame`, `EndCommandBuffer`.
   - `kQuery`: `BeginQuery`, `EndQuery`.
   - `kOther`: Ray tracing / BLAS / compute dispatch.

2. **Attachment Key Resume Detection**:
   `CommandBuffer::BeginRendering` checks whether `m_LastPassHadKey && m_LastPassKey == Hash`. If true, `++m_Census.resumes` and `++m_Census.resumes_by_reason[last_reason]` are recorded.

3. **Pass Draw Count Distribution**:
   Each `Draw*` call invokes `NoteDraw()`. On `RecordPassEnd()`, passes are classified into `zero_draw_passes`, `one_draw_passes`, or `multi_draw_passes`.

4. **Periodic & Lifetime Reporting**:
   - `CommandBuffer::Reset()` outputs `[NXR_PASS_CENSUS]` every 600 frames.
   - `DeviceContextVkImpl::~DeviceContextVkImpl()` outputs the final lifetime census.

5. **Regression Unit Test**:
   - Extended `tools/native-dynamic-state-test.cpp` with stubs for `vkCmdBeginRenderingKHR`, `vkCmdEndRenderingKHR`, and `vkCmdDraw`.
   - Verified that pass starts, draws, ends by reason, resume detection, and no-ops when inactive pass correctly.
   - Verified clean execution: `out/build/mac-arm64-release/native_dynamic_state_test`.

---

## 4. Runtime Evidence & Findings

### 4.1 Diagnostic Run Identity
- **Managed Hidden Run**: `out/runs/20261113T033745Z-baseline-720p-6e431f`
- **Command**: `tools/run-game run baseline-720p`
- **Workload**: 600 captured heavy frames (frames 7366–7965), replay input trace, 120 Hz FIFO cadence, windowed 2560×1378, AC power.
- **Driver**: KosmicKrisp `1bf320f5e9` (Mesa 27.0.0-devel).

### 4.2 Census Measurements (Cumulative at frame 15,600)
```text
[NXR_PASS_CENSUS] frames=15600 passes=325045 (avg 20.8362/fr) draws=1662844 (avg 5.11573/pass)
resumes=82930 (25.5134% resumed same key)
| ends: target_change=7800, transition=222025(resumed 39226), clear=8, reset_targets=95212(resumed 43704)
| draws/pass: 0-draw=13285, 1-draw=241622, multi-draw=70138
```

### 4.3 Key Analysis & Root Causes

1. **The 1-Draw Pass Disease**:
   - Out of 325,045 total passes recorded across 15,600 frames, **241,622 passes (74.3%) contained exactly 1 draw call!**
   - On KosmicKrisp / Metal, each 1-draw pass ends the active `MTLRenderCommandEncoder`, flushes tiles to memory, allocates an `MTLFence`, and re-loads tiles in the next encoder.

2. **The Two Primary Pass Breakers**:
   - **`transition` (68.3% of all closures, 222,025 ends)**:
     Diligent's `CommandBuffer::TransitionImageLayout` unconditionally executes `EndRenderScope()`. In `DeviceContextVkImpl::TransitionTextureState`, Diligent places a barrier whenever `AfterWrite` is true (even when `OldLayout == NewLayout`). Furthermore, transitioning a sampled texture (SRV) unconditionally ends the render pass on the currently bound color/depth attachments, even though the attachments themselves were not transitioned.
     - **39,226 transition closures** immediately resumed the exact same attachment key in the very next pass.
   - **`reset_targets` (29.3% of all closures, 95,212 ends)**:
     `pass_targets::Unbind(context)` calls `SetRenderTargets(0, nullptr, nullptr)`, forcing `ResetRenderTargets` -> `EndRenderScope()`.
     - **43,704 reset_targets closures (45.9%)** immediately resumed the exact same attachment key in the next pass!
   - Together, `transition` and `reset_targets` account for **97.6%** of all render pass closures.
   - `target_change` accounts for only 2.4% (7,800 ends), and `clear` accounts for 0.002% (8 ends).

3. **High Redundant Resume Rate**:
   - Over **25.5%** of all render passes in cosmicR are immediately preceded by a pass that targeted the exact same color and depth views.
   - This empirically confirms upstream macXenos's thesis (lever D3): pass splits caused by intermediate transfers and state transitions frequently break passes that could logically continue.

---

## 5. Architectural Conclusions & Next Steps

1. **Why speculative reordering failed previously**:
   `commit_before_clear` failed (+0.95 ms regression) because `clear` is responsible for less than 0.01% of pass closures. Clears are not what is breaking passes. Passes are being broken by `TransitionImageLayout` during SRV state updates and `pass_targets::Unbind` calls before blits.
2. **Next Seam for Optimization**:
   - **Seam 1 (`reset_targets`)**: Audit why `pass_targets::Unbind(context)` is called when subsequent operations re-bind the exact same render targets. In blit and resolve operations, if the source/target of the copy is not the currently bound RT, unbinding to 0 is redundant.
   - **Seam 2 (`transition` inside dynamic rendering)**: In Vulkan 1.3 / `VK_KHR_dynamic_rendering`, image barriers on non-attachment images (such as sampled SRVs) are valid inside a dynamic render pass. Eliminating the unconditional `EndRenderScope()` in `CommandBuffer::TransitionImageLayout` when transitioning non-attachment images would eliminate up to 39,226 pass splits per 15,600 frames.

---

## 6. Deliverable Status & Verification Summary

- **Pass Census**: Fully integrated into `CommandBuffer.hpp`, `CommandBuffer.cpp`, `DeviceContextVkImpl.hpp`, and `DeviceContextVkImpl.cpp`.
- **Regression Test**: `out/build/mac-arm64-release/native_dynamic_state_test` passed (all assertions verified).
- **Python Runner Tests**: 39/39 tests passed (`python3 -m unittest discover -s tools/tests -p 'test_*.py'`).
- **Game Packaging & Verification**: Build and bundle verified (`tools/package-app`, `tools/verify-game game`).
- **Runtime Evidence**: Complete 600-frame managed run recorded at `out/runs/20261113T033745Z-baseline-720p-6e431f`.
