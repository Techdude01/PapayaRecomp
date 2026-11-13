# NativeX → Diligent Render-Scope Closures and Replay Applicability Analysis

## Clear-order candidate result

Saved pair: `out/runs/20261108T214541Z-baseline-720p-5548fd` and
`out/runs/20261108T214703Z-commit-before-clear-720p-ba6d54`.
After fixing the comparator registry (no rerun or artifact edits), comparison
returns `REJECT`, no comparison issues: mean 9.8316 → 10.7826 ms
(0.9510 ms slower), median 8.8749 → 10.6627 ms (1.7878 ms slower).
Both contain 600 contiguous rows, approximately 799 draws/frame, no failed or
compiling draws, and matching verified package inputs. Physical refresh remains
unverified by the comparator; no visual acceptance is claimed. Keep the flag off.
The different mean and median shifts and improved tails do not establish an
encoder-restart cause or a uniform distribution shift. No repeat is needed to
reject enabling this candidate; mechanism remains unmeasured.

> Primary-agent audit: the clear/SRV ordering experiment already exists as
> `native_x_renderer_commit_before_clear` (default false). The named runner profile
> `commit-before-clear-720p` enables only this switch relative to `baseline-720p`.
> Both explicitly disable color/depth clear restarts. No new rendering code was added.
>
> The mechanism below is conditional: `ClearRenderTarget` and `ClearDepthStencil`
> can queue attachment clear values when dynamic rendering has not begun, without
> opening a scope. An already active scope can instead use clear attachments.
> Therefore pending clears do not automatically imply a newly opened CLEAR pass.
> Likewise, unchanged attachments do not prove an image barrier is redundant;
> sampled images can have required dependencies or alias attachments.
>
> Closing an active Metal encoder allocates a fence in the inspected path; calling
> an end helper with no active encoder does not. The upstream merge patch requires
> multiple compatible single-pass buffers; the inspected immediate-context path
> submits one buffer. Historical frame totals alone are not proof of per-buffer
> contents or an exhaustive count of every submission path.

**Date**: 2026-11-08\
**Scope**: Source trace of NativeXRenderer → DiligentCore Vulkan render-scope closures, target rebinding, resource transitions, buffer/image copies, uploads, and resolves. Analysis of upstream commit `e5718c88` applicability to cosmicR's submission model. Strictly research-only: no edits, no benchmarks, no candidate selection, and no inferred gains.

---

## 1. Executive Summary & Architectural Seam

In cosmicR, the rendering pipeline operates across three tiers:
1. **NativeXRenderer**: Emulates original Xbox 360 Xenos EDRAM tiling, target state, clears, resolves, and draw calls on a single immediate context (`external/nativex/NativeXRenderer/src/renderer.cpp`, `draw.cpp`).
2. **DiligentCore Vulkan**: Wraps Vulkan API calls, tracking render passes, dynamic rendering (`VK_KHR_dynamic_rendering`), descriptor sets, and pipeline barriers (`external/nativex/DiligentCore/Graphics/GraphicsEngineVulkan/`).
3. **KosmicKrisp (`c5fb1c3265`)**: Translates Vulkan commands into Apple Metal encoders. Commands recorded into `VkCommandBuffer` are deferred via `vk_cmd_queue` and executed during `vkQueueSubmit`.

Every time Diligent issues `vkCmdEndRenderingKHR` followed by `vkCmdBeginRenderingKHR`, KosmicKrisp's `c5fb1c3265` driver invokes `kk_encoder_signal_fence_and_end`, which allocates an `MTLFence`, ends the active `MTLRenderCommandEncoder` (forcing tile store), and begins a new encoder (forcing tile reload).

---

## 2. Render-Scope Closure Call Sites and Intervening Operations

Inspection of DiligentCore Vulkan and NativeXRenderer reveals five primary mechanisms that close an active render scope (`EndRenderScope() -> vkCmdEndRenderingKHR`):

```
       ┌─────────────────────────────────────────────────────────────┐
       │                Active Render Scope                          │
       │           (m_State.DynamicRenderingHash != 0)               │
       └──────────────────────────────┬──────────────────────────────┘
                                      │
          ┌───────────────────────────┼───────────────────────────┐
          │                           │                           │
          ▼                           ▼                           ▼
1. Target Rebinding / Clear   2. Layout Transitions       3. Transfer Operations
   • SetRenderTargetsExt       • TransitionImageLayout    • CopyBuffer / CopyImage
   • ResetRenderTargets        • FlushBarriers            • BlitImage / ResolveImage
   • ClearDepthStencil         • CommitShaderResources    • pass_targets::Unbind
   • ClearRenderTarget           (SRV state change)
          │                           │                           │
          └───────────────────────────┼───────────────────────────┘
                                      │
                                      ▼
                        vkCmdEndRenderingKHR()
                                      │
                                      ▼
                  KosmicKrisp: kk_encoder_signal_fence_and_end()
                                      │
                                      ▼
                      Allocate MTLFence + Tile Store
```

### Site 1: SRV Layout Transitions During Draw Setup (`CommitShaderResources`)
- **Source Call Sites**:
  - NativeX: [`external/nativex/NativeXRenderer/src/draw.cpp:1505, 1521`](../external/nativex/NativeXRenderer/src/draw.cpp#L1505) (`context->CommitShaderResources`)
  - Diligent: [`external/nativex/DiligentCore/Graphics/GraphicsEngineVulkan/src/VulkanUtilities/CommandBuffer.cpp:160`](../external/nativex/DiligentCore/Graphics/GraphicsEngineVulkan/src/VulkanUtilities/CommandBuffer.cpp#L160) (`CommandBuffer::TransitionImageLayout`)
- **Mechanism**:
  - When a draw has a pending clear on RT0 or depth, `apply_pending_clears()` ([`draw.cpp:1452-1457`](../external/nativex/NativeXRenderer/src/draw.cpp#L1452-L1457)) calls `target->ApplyPendingClear(context)`, which begins dynamic rendering with `loadOp = CLEAR`.
  - Next, `commit_shader_resources()` ([`draw.cpp:1458-1526`](../external/nativex/NativeXRenderer/src/draw.cpp#L1458-L1526)) runs. If any texture bound as an SRV needs an image layout transition (e.g. from `RENDER_TARGET` or `COPY_DEST` to `SHADER_RESOURCE`), Diligent calls `TransitionTextureState` -> `m_CommandBuffer.TransitionImageLayout`.
  - In `CommandBuffer.cpp:160`, `TransitionImageLayout` **unconditionally calls `EndRenderScope()`**.
  - Diligent then ends the render pass that `ApplyPendingClear` just opened.
  - When the actual draw executes ([`DeviceContextVkImpl.cpp:882`](../external/nativex/DiligentCore/Graphics/GraphicsEngineVulkan/src/DeviceContextVkImpl.cpp#L882)), `CommitRenderPassAndFramebuffer` restarts the render pass via `vkCmdBeginRenderingKHR` with `loadOp = LOAD`.
- **Intervening Operations**: Image layout transition on a sampled texture (SRV).
- **Synchronization Requirement**:
  - **Does NOT require breaking the render pass on the active color/depth attachments**. The active attachments did not change. However, Diligent's Vulkan backend enforces that all image barriers occur outside of render passes.

### Site 2: Explicit Post-Resolve Resource State Transitions
- **Source Call Sites**:
  - NativeX: [`external/nativex/NativeXRenderer/src/renderer.cpp:1632-1636`](../external/nativex/NativeXRenderer/src/renderer.cpp#L1632-L1636) (`context->TransitionResourceStates`)
  - NativeX: [`external/nativex/NativeXRenderer/src/renderer.cpp:569`](../external/nativex/NativeXRenderer/src/renderer.cpp#L569) (`g_draw->MarkTargetsChanged(DrawPath::PassBreak::kResolve)`)
- **Mechanism**:
  - Resolving an EDRAM target writes into `target->texture` via a blit quad. NativeX immediately transitions the resolved destination texture to `RESOURCE_STATE_SHADER_RESOURCE`.
  - Diligent's `TransitionResourceStates` calls `TransitionImageLayout`, which calls `EndRenderScope()`.
  - Furthermore, `MarkTargetsChanged(PassBreak::kResolve)` marks `targets_dirty_ = true`. On the subsequent draw, `FlushTargetsChanged()` ([`draw.cpp:609`](../external/nativex/NativeXRenderer/src/draw.cpp#L609)) invalidates `bound_valid_ = false`, forcing a rebind through `pass_targets::Set` and `SetRenderTargetsExt`.
- **Intervening Operations**: Resolve blit execution followed by an explicit state barrier.
- **Synchronization Requirement**:
  - Vulkan memory coherence requires a barrier before sampling a texture that was just written by a resolve blit. However, if the subsequent draw does not sample this resolved texture, transitioning it immediately causes an eager render-scope break.

### Site 3: Unbind Prior to Texture Copies & Blits
- **Source Call Sites**:
  - NativeX: [`external/nativex/NativeXRenderer/src/blit.cpp:410, 442`](../external/nativex/NativeXRenderer/src/blit.cpp#L410) (`pass_targets::Unbind`)
  - NativeX: [`external/nativex/NativeXRenderer/src/bgra_resolve.cpp:30, 39, 68`](../external/nativex/NativeXRenderer/src/bgra_resolve.cpp#L30) (`pass_targets::Unbind`)
  - Diligent: [`external/nativex/DiligentCore/Graphics/GraphicsEngineVulkan/include/VulkanUtilities/CommandBuffer.hpp:543, 557`](../external/nativex/DiligentCore/Graphics/GraphicsEngineVulkan/include/VulkanUtilities/CommandBuffer.hpp#L543) (`CopyBuffer`, `CopyImage`)
- **Mechanism**:
  - When performing 1:1 image copies or BGRA format conversions, NativeX explicitly calls `pass_targets::Unbind(context)`, which calls `context->SetRenderTargets(0, nullptr, nullptr, RESOURCE_STATE_TRANSITION_MODE_NONE)`.
  - Diligent's `ResetRenderTargets()` ([`DeviceContextVkImpl.cpp:2154`](../external/nativex/DiligentCore/Graphics/GraphicsEngineVulkan/src/DeviceContextVkImpl.cpp#L2154)) calls `EndRenderScope()`.
  - Next, `context->CopyTexture` emits `vkCmdCopyImage`.
  - In KosmicKrisp `c5fb1c3265`, `vkCmdCopyImage` switches the encoder to `MTLBlitCommandEncoder` ([`kk_encoder.c:459`](../evidence/recomp-research/mesa-kosmickrisp/src/kosmickrisp/vulkan/kk_encoder.c#L459)), calling `kk_encoder_signal_fence_and_end(cmd)`, allocating an `MTLFence`, and ending the previous encoder.
- **Intervening Operations**: 1:1 image copy or BGRA resolve transfer.
- **Synchronization Requirement**:
  - In Vulkan, `vkCmdCopyImage` cannot be recorded inside an active render pass (`VUID-vkCmdCopyImage-renderpass`). The render pass closure itself is required by Vulkan, but explicitly calling `pass_targets::Unbind` invalidates the render-target cache, causing subsequent draws to execute full rebinds.

### Site 4: Independent Color vs Depth Flushes (`FlushPendingClear`)
- **Source Call Sites**:
  - NativeX: [`external/nativex/NativeXRenderer/src/renderer.cpp:1117-1120`](../external/nativex/NativeXRenderer/src/renderer.cpp#L1117-L1120) (`FlushPendingClear`)
- **Mechanism**:
  - When a target clear cannot be deferred (e.g. before an unexpected resolve), NativeX binds only color (`pass_targets::Set(context, 1, &target->view, nullptr)`) or only depth (`pass_targets::Set(context, 0, nullptr, target->view)`).
  - Binding color with depth=nullptr or depth with color=nullptr alters the bound attachment tuple.
  - Diligent's `SetRenderTargetsExt` detects the change, ends any active scope, and begins a pass for that single attachment.
  - When the subsequent draw arrives, it binds both color and depth (`pass_targets::Set(context, 1, &color, depth)`), ending the clear pass and opening a new combined pass.
- **Intervening Operations**: Clearing an attachment in isolation.
- **Synchronization Requirement**:
  - If a frame clears both color and depth before drawing, issuing them separately causes two distinct render passes where one unified clear/draw pass would suffice.

---

## 3. Applicability of Upstream Commit `e5718c88`

Upstream commit [`e5718c88adc86ee5c510dd98f48c4f359d6d9dba`](https://github.com/Facepunch/mesa-kosmickrisp/commit/e5718c88adc86ee5c510dd98f48c4f359d6d9dba) (*"kk: merge consecutive single-pass command buffers into one encoder"*, Author: Pol) was inspected in `Facepunch/mesa-kosmickrisp.git`.

### Required Conditions in `e5718c88`:
In `kk_queue_submit`:
```c
uint32_t run = 1;
if (kk_cmd_buffer_is_mergeable_pass(cmd_buffer)) {
   while (i + run < submit->command_buffer_count) {
      struct kk_cmd_buffer *next = container_of(submit->command_buffers[i + run], struct kk_cmd_buffer, vk);
      struct kk_cmd_buffer *prev = container_of(submit->command_buffers[i + run - 1], struct kk_cmd_buffer, vk);
      if (!kk_cmd_buffer_is_mergeable_pass(next) || !kk_pass_can_continue(&prev->pass, &next->pass))
         break;
      run++;
   }
}
if (run > 1) {
   replay_and_commit_cmd_buffers(queue, &submit->command_buffers[i], run);
   ...
}
```
Where `kk_cmd_buffer_is_mergeable_pass(cmd)` requires:
1. `cmd->pass_count == 1`: The command buffer must contain **exactly one** `vkCmdBeginRendering` / `vkCmdEndRendering` pair.
2. `!cmd->impure`: The command buffer must not contain compute, blit, copy, or barrier splits.
3. `!cmd->drawable`: Must not present a surface.
4. `run > 1`: Multiple consecutive command buffers must be passed in `submit->command_buffers`.

### Comparison with cosmicR Evidence:

| Characteristic | `e5718c88` Expectation (s&box) | cosmicR Reality (NativeX / Diligent) | Evidence Source |
| :--- | :--- | :--- | :--- |
| **Command Buffers per Submit** | Array of ~10 separate `VkCommandBuffer`s (`commandBufferCount > 1`) | **Exactly 1** `VkCommandBuffer` per submit (`commandBufferCount == 1`) | [`DeviceContextVkImpl.cpp:1614, 1690`](../external/nativex/DiligentCore/Graphics/GraphicsEngineVulkan/src/DeviceContextVkImpl.cpp#L1614) |
| **Passes per Command Buffer** | `pass_count == 1` (single pass per buffer) | **Dozens of passes** per buffer (63 `BeginRendering`, 30 `EndRendering` sampled) | `out/runs/20261108T211902Z-submit-sample-720p-99ecc9/cpu-sample.txt`, `docs/kosmickrisp-submit-sample-audit-20261108.md` |
| **Buffer Purity (`!cmd->impure`)** | Pure render pass (no blits, compute, or barriers) | **Impure** (interspersed with 42 buffer/image copies, 15 resolves, 8+ pipeline barriers) | `out/nativex-shadow-scale-20261105/shadow4/cosmic_destruct_1585.log:11627-11628` |

### Finding:
**Upstream commit `e5718c88` cannot trigger or apply to cosmicR as written.**\
Because Diligent records an entire frame into a single `VkCommandBuffer` and submits `commandBufferCount = 1`, `run > 1` is never satisfied.

---

## 4. Unknowns & Unverified Assumptions

1. **Intra-Buffer Pass Continuation Feasibility**:
   While `e5718c88` only merges across multiple command buffers, the underlying mechanism (`cmd->pass_suspended` avoiding `mtl_end_encoding`) could theoretically apply *inside* a single command buffer across consecutive draws. Whether KosmicKrisp's Metal state machine can safely suspend and resume an encoder across Diligent dynamic state resets without violating Metal descriptor bounds remains unverified.
2. **Per-Site Attribution in 720p Heavy Scene**:
   The stack sample in `submit-sample-720p-99ecc9` shows 63 `BeginRendering` frames, but exact per-site attribution (what fraction was caused by deferred clear / SRV ordering vs resolve blits vs pass target changes) requires an active instrumented run.
