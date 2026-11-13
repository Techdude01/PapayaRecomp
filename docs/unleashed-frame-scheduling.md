# UnleashedRecomp Frame Scheduling and Synchronization Research

> Primary-agent check: the present/submit handshake, ring-slot GPU fence before reuse,
> and the next-frame recording gate are corroborated in the pinned source. This demonstrates
> explicit synchronization, not measured overlap or a submission-thread performance gain.
> `Video::Present` waits for `executeCommandLists` to return before calling present on its caller.
> The signal means the submission call returned; it does not establish GPU or display completion.
> Plume's present wait is conditional on extension support and present ID, uses a 100 ms timeout,
> and ignores its result in this function. It is not an unconditional display-completion guarantee.
> The installer also calls `WaitOnSwapChain`; the main update hook is not its only call site.


**Date**: 2026-11-08\
**Repository**: `evidence/recomp-research/unleashed-recomp`\
**Revision**: `cf829a9eca8fb680fba4b0409ddeb6ca92f22e3c` (License: GPL-3.0)\
**Pinned Plume Dependency**: `evidence/recomp-research/plume` at `11926860e878e68626ea99ec88562ce2b8badc4f` (License: MIT)\
**Scope**: Source inspection of frame scheduling, thread coordination, command submission, and synchronization primitives. Strictly research-only: no code modifications, no runtime benchmarks, no optimization rankings.

---

## 1. Thread Architecture Overview

UnleashedRecomp partitions rendering and guest game simulation across three primary execution contexts:

1. **Guest / Game Thread (Producer & Presenter)**:
   - Executes recompiled Xbox 360 PPC guest code.
   - Enqueues high-level rendering operations into a lock-free queue (`moodycamel::BlockingConcurrentQueue<RenderCommand> g_renderQueue`).
   - Initiates frame presentation in [`Video::Present`](https://github.com/hedge-dev/UnleashedRecomp/blob/cf829a9eca8fb680fba4b0409ddeb6ca92f22e3c/UnleashedRecomp/gpu/video.cpp#L2791-L2880).
   - Manages frame pacing, swapchain presentation, ring buffer index rotation, and frame latency fence waits.
2. **Render Worker Thread (Vulkan Command Recorder & Submitter)**:
   - Dedicated thread spawned at startup in [`video.cpp:5250-5300`](https://github.com/hedge-dev/UnleashedRecomp/blob/cf829a9eca8fb680fba4b0409ddeb6ca92f22e3c/UnleashedRecomp/gpu/video.cpp#L5250-L5300).
   - Dequeues `RenderCommand` packets in batches of up to 32 via `wait_dequeue_bulk`.
   - Records Vulkan commands directly into Plume's active command list (`g_commandLists[g_frame]`).
   - Finalizes the command buffer (`commandList->end()`) and submits it to the Vulkan queue (`vkQueueSubmit`).
3. **GPU / Presentation Engine**:
   - Asynchronously consumes command buffers, executes rasterization and compute workloads, and signals GPU timeline/binary fences.
   - Presents swapchain images to the display compositor via `VK_KHR_swapchain` / `VK_KHR_present_wait`.

---

## 2. End-to-End Sequence Diagram

```mermaid
sequenceDiagram
    autonumber
    participant GT as Guest/Game Thread
    participant RQ as g_renderQueue (BlockingQueue)
    participant RT as Render Worker Thread
    participant PL as Plume CommandQueue / Vulkan
    participant PE as GPU / Presentation Engine

    Note over GT: Frame Update (CApplication::Update)
    GT->>PL: Video::WaitOnSwapChain() -> vkWaitForPresentKHR (if presentWait enabled)
    Note over GT,RT: Guest records game logic & enqueues draw calls to RQ
    RT->>RQ: wait_dequeue_bulk() pulls RenderCommands
    RT->>PL: Records draws into g_commandLists[g_frame]

    Note over GT: End of Frame: Video::Present()
    GT->>GT: g_readyForCommands = false
    GT->>RQ: enqueue(ExecutePendingStretchRectCommands)
    GT->>GT: DrawImGui()
    GT->>RQ: enqueue(ExecuteCommandList)
    GT->>GT: g_executedCommandList.wait(false) [BLOCKS]

    Note over RT: Render Worker processes ExecuteCommandList
    RT->>PL: commandList->writeTimestamp(..., 1)
    RT->>PL: commandList->end()
    RT->>PL: g_queue->executeCommandLists(...) -> vkQueueSubmit()
    PL->>PE: vkQueueSubmit(g_commandFences[g_frame], wait: g_acquireSemaphores, sig: g_renderSemaphores)
    RT->>GT: g_executedCommandList = true; notify_one()

    Note over GT: Guest Thread resumes
    GT->>GT: g_executedCommandList = false
    GT->>PL: g_swapChain->present() -> vkQueuePresentKHR(wait: g_renderSemaphores)
    PL->>PE: vkQueuePresentKHR()
    GT->>GT: g_pendingWaitOnSwapChain = true
    GT->>GT: g_frame = (g_frame + 1) % NUM_FRAMES (NUM_FRAMES = 2)

    Note over GT: Frame-Latency Fence Wait (Ring Buffer N-2)
    alt g_commandListStates[g_frame] is true
        GT->>PL: g_queue->waitForCommandFence(g_commandFences[g_frame]) -> vkWaitForFences()
        PE-->>GT: Fence signaled (GPU completed frame N-2)
        GT->>GT: g_commandListStates[g_frame] = false
        GT->>PL: Read queryPool timestamps
    end

    Note over GT: Per-Frame Resource Reuse
    GT->>GT: g_uploadAllocators[g_frame].reset()
    GT->>GT: CheckSwapChain() -> g_swapChain->acquireTexture() -> vkAcquireNextImageKHR(sig: g_acquireSemaphores)
    GT->>RQ: enqueue(BeginCommandList)
    GT->>GT: Framerate Pacer (sleep/yield loop)
    GT-->>GT: Exit Video::Present()

    Note over RT: Render Worker processes BeginCommandList
    RT->>GT: DestructTempResources()
    RT->>PL: commandList->begin(), resetQueryPool, setDescriptorSets
    RT->>GT: g_readyForCommands = true; notify_one()

    Note over GT: Next Frame Start (sub_824ECA00)
    GT->>GT: g_readyForCommands.wait(false) [Unblocks if Begin finished]
```

---

## 3. Synchronization and Wait Primitives

| Wait Location | Condition / Primitive | Who Satisfies It | Work Permitted Before Wait | Work Permitted After Wait | Exact Source Permalink |
| :--- | :--- | :--- | :--- | :--- | :--- |
| **`Video::Present`** (Guest Thread) | `g_executedCommandList.wait(false)` (`std::atomic<bool>`) | Render Worker Thread in `ProcExecuteCommandList` after calling `g_queue->executeCommandLists` (`vkQueueSubmit`). | Enqueueing stretch rect commands, `DrawImGui()`, enqueueing `ExecuteCommandList`, shader pipeline precompile tasks. | Calling `g_swapChain->present()`, advancing `g_frame`, waiting on frame latency fence, resetting upload allocators. | [`video.cpp:2811`](https://github.com/hedge-dev/UnleashedRecomp/blob/cf829a9eca8fb680fba4b0409ddeb6ca92f22e3c/UnleashedRecomp/gpu/video.cpp#L2811) |
| **`Video::WaitOnSwapChain`** (Guest Thread) | `vkWaitForPresentKHR` via `g_swapChain->wait()` | Presentation Engine / Vulkan driver when frame `currentPresentId - (maxFrameLatency - 1)` has displayed. | App update loop start, delta time calculations. | Main game simulation loop, scene traversal, draw command generation. | [`video.cpp:2780`](https://github.com/hedge-dev/UnleashedRecomp/blob/cf829a9eca8fb680fba4b0409ddeb6ca92f22e3c/UnleashedRecomp/gpu/video.cpp#L2780) / [`plume_vulkan.cpp:2287`](https://github.com/renderbag/plume/blob/11926860e878e68626ea99ec88562ce2b8badc4f/plume_vulkan.cpp#L2287) |
| **`Video::Present`** (Guest Thread) | `g_queue->waitForCommandFence(g_commandFences[g_frame])` (`vkWaitForFences`) | GPU hardware/driver completing execution of command list submitted for this ring slot 2 frames prior (`NUM_FRAMES = 2`). | Command list submission, swapchain presentation, frame index advance. | Resetting upload allocators (`g_uploadAllocators[g_frame].reset()`), reading query timestamps, acquiring next swapchain texture, enqueueing `BeginCommandList`. | [`video.cpp:2835`](https://github.com/hedge-dev/UnleashedRecomp/blob/cf829a9eca8fb680fba4b0409ddeb6ca92f22e3c/UnleashedRecomp/gpu/video.cpp#L2835) / [`plume_vulkan.cpp:3601`](https://github.com/renderbag/plume/blob/11926860e878e68626ea99ec88562ce2b8badc4f/plume_vulkan.cpp#L3601) |
| **`CheckSwapChain`** (Guest Thread inside `Video::Present`) | `vkAcquireNextImageKHR` with `UINT64_MAX` timeout via `g_swapChain->acquireTexture` | Vulkan presentation engine acquiring next backbuffer image index and signalling `g_acquireSemaphores[g_frame]`. | Frame fence wait, allocator reset, swapchain resize checks. | Enqueueing `BeginCommandList`, frame rate pacing, exiting `Video::Present`. | [`video.cpp:1546`](https://github.com/hedge-dev/UnleashedRecomp/blob/cf829a9eca8fb680fba4b0409ddeb6ca92f22e3c/UnleashedRecomp/gpu/video.cpp#L1546) / [`plume_vulkan.cpp:2458`](https://github.com/renderbag/plume/blob/11926860e878e68626ea99ec88562ce2b8badc4f/plume_vulkan.cpp#L2458) |
| **`sub_824ECA00`** (Guest Thread) | `g_readyForCommands.wait(false)` (`std::atomic<bool>`) | Render Worker Thread in `BeginCommandList` after calling `commandList->begin()`, resetting query pool, and binding descriptor sets. | Game simulation logic prior to D3D device lock / command generation. | Emitting new frame draw calls, state bindings, constants. | [`video.cpp:746`](https://github.com/hedge-dev/UnleashedRecomp/blob/cf829a9eca8fb680fba4b0409ddeb6ca92f22e3c/UnleashedRecomp/gpu/video.cpp#L746) |
| **Render Worker Loop** (Render Thread) | `g_renderQueue.wait_dequeue_bulk` (`moodycamel::BlockingConcurrentQueue`) | Guest Thread enqueueing `RenderCommand` items. | Completing previous command batch. | Unpacking commands and dispatching to `Proc*` functions. | [`video.cpp:5260`](https://github.com/hedge-dev/UnleashedRecomp/blob/cf829a9eca8fb680fba4b0409ddeb6ca92f22e3c/UnleashedRecomp/gpu/video.cpp#L5260) |
| **`Video::WaitForGPU`** (Guest/Worker Thread) | Iterates all frames: `waitForCommandFence(g_commandFences[i])`, submits empty list, waits on fence | GPU finishing all queued command lists across the entire ring buffer. | None (device reset, resize, shutdown). | Framebuffer clearing, swapchain recreation (`resize()`). | [`video.cpp:2083`](https://github.com/hedge-dev/UnleashedRecomp/blob/cf829a9eca8fb680fba4b0409ddeb6ca92f22e3c/UnleashedRecomp/gpu/video.cpp#L2083) |

---

## 4. Explicit Command Submission Locations and Triggers

All command list submissions to the GPU queues are routed through Plume's `VulkanCommandQueue::executeCommandLists` ([`plume_vulkan.cpp:3588`](https://github.com/renderbag/plume/blob/11926860e878e68626ea99ec88562ce2b8badc4f/plume_vulkan.cpp#L3588)), which acquires `queueLock(*queue->mutex)` and calls `vkQueueSubmit`.

The codebase contains four explicit submission sites:

1. **Primary Frame Graphics Submission** ([`video.cpp:2986-2991`](https://github.com/hedge-dev/UnleashedRecomp/blob/cf829a9eca8fb680fba4b0409ddeb6ca92f22e3c/UnleashedRecomp/gpu/video.cpp#L2986-L2991)):
   - **Caller**: Render Worker Thread inside `ProcExecuteCommandList`.
   - **Trigger**: `RenderCommandType::ExecuteCommandList` command dequeued at the end of a rendered frame when `g_swapChainValid == true`.
   - **Arguments**: `commandLists = { g_commandLists[g_frame].get() }`, wait semaphores = `{ g_acquireSemaphores[g_frame].get() }`, signal semaphores = `{ g_renderSemaphores[g_frame].get() }`, fence = `g_commandFences[g_frame].get()`.
2. **Headless / Minimized Frame Submission** ([`video.cpp:2994`](https://github.com/hedge-dev/UnleashedRecomp/blob/cf829a9eca8fb680fba4b0409ddeb6ca92f22e3c/UnleashedRecomp/gpu/video.cpp#L2994)):
   - **Caller**: Render Worker Thread inside `ProcExecuteCommandList`.
   - **Trigger**: `RenderCommandType::ExecuteCommandList` dequeued when `g_swapChainValid == false` (e.g. minimized window or invalid swapchain).
   - **Arguments**: Submitted without acquire/render semaphores, signalling `g_commandFences[g_frame].get()`.
3. **Synchronous Copy Queue Submission** ([`video.cpp:1337`](https://github.com/hedge-dev/UnleashedRecomp/blob/cf829a9eca8fb680fba4b0409ddeb6ca92f22e3c/UnleashedRecomp/gpu/video.cpp#L1337)):
   - **Caller**: Guest Thread or Asset Loading Thread inside `ExecuteCopyCommandList<T>()`.
   - **Trigger**: Synchronous buffer or texture uploads:
     - ImGui font texture creation ([`video.cpp:1435`](https://github.com/hedge-dev/UnleashedRecomp/blob/cf829a9eca8fb680fba4b0409ddeb6ca92f22e3c/UnleashedRecomp/gpu/video.cpp#L1435))
     - Dynamic vertex/index buffer unlock when `useCopyQueue == true` ([`video.cpp:2253`](https://github.com/hedge-dev/UnleashedRecomp/blob/cf829a9eca8fb680fba4b0409ddeb6ca92f22e3c/UnleashedRecomp/gpu/video.cpp#L2253))
     - Dummy 1×1 texture fill in `D3DXFillTexture` ([`video.cpp:5312`](https://github.com/hedge-dev/UnleashedRecomp/blob/cf829a9eca8fb680fba4b0409ddeb6ca92f22e3c/UnleashedRecomp/gpu/video.cpp#L5312))
     - Volume texture mip upload in `D3DXFillVolumeTexture` ([`video.cpp:5406`](https://github.com/hedge-dev/UnleashedRecomp/blob/cf829a9eca8fb680fba4b0409ddeb6ca92f22e3c/UnleashedRecomp/gpu/video.cpp#L5406))
     - DDS / STB image loading ([`video.cpp:5731, 5799`](https://github.com/hedge-dev/UnleashedRecomp/blob/cf829a9eca8fb680fba4b0409ddeb6ca92f22e3c/UnleashedRecomp/gpu/video.cpp#L5731))
   - **Mechanism**: Immediately followed by `g_copyQueue->waitForCommandFence(g_copyCommandFence.get())` ([`video.cpp:1338`](https://github.com/hedge-dev/UnleashedRecomp/blob/cf829a9eca8fb680fba4b0409ddeb6ca92f22e3c/UnleashedRecomp/gpu/video.cpp#L1338)), fully stalling the calling thread until copy completion.
4. **GPU Drain / Flush Submission** ([`video.cpp:2091`](https://github.com/hedge-dev/UnleashedRecomp/blob/cf829a9eca8fb680fba4b0409ddeb6ca92f22e3c/UnleashedRecomp/gpu/video.cpp#L2091)):
   - **Caller**: Calling thread inside `Video::WaitForGPU()`.
   - **Trigger**: Swapchain recreation, window resize, or device reset.
   - **Mechanism**: Submits an empty command list to flush any queued pipeline work and immediately waits on fence `g_commandFences[0].get()`.

---

## 5. Distinction Between the Four Completion Stages

```
[Producer: Guest Thread]
       │ Enqueue RenderCommands
       ▼
1. CPU COMMAND CONSUMPTION
   • Worker thread dequeues via g_renderQueue.wait_dequeue_bulk()
   • Translates high-level commands into Vulkan recording (commandList->drawInstanced, etc.)
       │ ProcExecuteCommandList: commandList->end()
       ▼
2. DRIVER SUBMISSION
   • g_queue->executeCommandLists(...) acquires queue mutex and calls vkQueueSubmit()
   • Passes VkCommandBuffer to driver / KosmicKrisp / Metal
   • Signals CPU atomic g_executedCommandList = true -> unblocks Guest Thread
       │ GPU hardware processing
       ▼
3. GPU COMPLETION
   • Hardware finishes execution of command buffer
   • Driver signals VkFence (g_commandFences[g_frame]) and VkSemaphore (g_renderSemaphores[g_frame])
   • CPU synchronizes via g_queue->waitForCommandFence() 2 frames later (NUM_FRAMES = 2)
   • Permitting upload allocator reset (g_uploadAllocators[g_frame].reset())
       │ vkQueuePresentKHR waits on g_renderSemaphores
       ▼
4. PRESENTATION COMPLETION
   • Presentation Engine displays frame to screen compositor
   • Driver tracks presentation ID via VK_KHR_present_id
   • Synchronized via vkWaitForPresentKHR in VulkanSwapChain::wait()
```

---

## 6. Scheduling Constraints for an Analogous cosmicR Implementation

An equivalent scheduling architecture in cosmicR must respect the following core constraints:

1. **Guest Thread Submission Wait (`g_executedCommandList`)**:
   - In UnleashedRecomp, the guest thread does **not** proceed into presentation or next-frame allocation until `vkQueueSubmit` has completed on the render worker thread.
   - In cosmicR, NativeX currently executes present and flushes directly on the renderer thread (`ExecutePresent` calling `m_pSwapChain->Present(1)`). If cosmicR introduces worker-thread submission, the guest thread must not destroy or overwrite transient frame structures until the submission call has safely read them.
2. **Two-Frame Ring Buffer Latency (`NUM_FRAMES = 2`)**:
   - UnleashedRecomp allows 1 frame in flight while recording the next. The fence wait for frame `N-2` occurs in `Video::Present` **before** the upload allocators for that ring slot are reset (`g_uploadAllocators[g_frame].reset()`).
   - If cosmicR decouples submission from presentation, dynamic memory recycling must remain gated by GPU completion fences, not CPU submission.
3. **Decoupled Swapchain Wait vs Presentation**:
   - UnleashedRecomp separates the presentation throttler (`Video::WaitOnSwapChain` / `vkWaitForPresentKHR`) at the start of the application update loop (`sub_822C1130`) from the actual presentation submission (`vkQueuePresentKHR`) at the end of the frame.
   - This prevents frame pacing stalls from blocking the command list submission or present calls at the end of the pipeline.
4. **Vulkan Queue Lock Contention**:
   - Plume wraps every `vkQueueSubmit` and `vkQueuePresentKHR` with `std::scoped_lock queueLock(*queue->mutex)`.
   - In cosmicR, DiligentCore uses `CommandQueueVkImpl` with internal queue locking (`m_QueueMutex`). If submission and presentation run on distinct threads, queue mutex contention between `vkQueueSubmit` and `vkQueuePresentKHR` must be accounted for.
5. **Frame Start Gate (`g_readyForCommands`)**:
   - The guest thread is explicitly prevented from recording into the new command list until the worker thread has invoked `commandList->begin()`, reset query pools, and bound descriptor tables.
   - Any multi-threaded model in cosmicR must enforce a similar guard before guest code issues subsequent draws.

---

## 7. Factual Verification Summary

- **Inspected Commit**: `cf829a9eca8fb680fba4b0409ddeb6ca92f22e3c` in `evidence/recomp-research/unleashed-recomp`.
- **Pinned Plume Commit**: `11926860e878e68626ea99ec88562ce2b8badc4f` in `evidence/recomp-research/plume`.
- All line numbers, function names, and synchronization primitives are verified against primary local source files. No static counts were extrapolated to runtime performance metrics.
