# Architecture: Cosmic Recomp (PC) vs cosmicR — 2026-11-11

Sources: competitor `ARCHITECTURE.md`, `README.md`, `SOURCES.md`, `docs/ALPHA4.md`,
`docs/GPU_DIAGNOSTICS.md` in `evidence/recomp-research/Cosmic-Recomp-work` at
`b7b0b30e…`; cosmicR `rendering-stack.md`, `component-replacement-audit.md`,
`nativex-present-candidates-20261108.md`, `x360-submission-research-20261108.md`,
`AGENTS.md`. Rendered with `mmdflux`. No code or assets imported.

## 1. Cosmic Recomp (Windows) — from ARCHITECTURE.md

```mermaid
flowchart TB
    subgraph Host["Windows 10/11 x64 • user's PC"]
        subgraph Launcher["Launcher (C# + Dear ImGui/SDL3/OpenGL)"]
            ISO["ISO read via XDVDFS<br/>validate XEX hash<br/>import-&lt;id&gt; → game/"]
            UI["Play / Settings / Quit<br/>video prefs → user/pc-video.ini"]
            BridgeProc["C# bridge process<br/>waits for frontend exit,<br/>then starts the game"]
        end

        subgraph Game["Native game (recompiled C++)"]
            GuestPPC["PPC guest functions<br/>compiled as native x86-64 code"]
            SDK["ReXGlue SDK<br/>kernel + audio + input"]
            D3D12["ReXGlue D3D12 renderer<br/>Xenos command translation"]
            Bridge["bridge: menu patching,<br/>callback tables, DB File Heap,<br/>All Aliens / Hero Time data"]
        end

        HostWin["SDL window (SDK-owned)<br/>30/60/Unlimited pacer<br/>VdSwap = game frame counter"]
        Driver["NVIDIA / AMD driver"]
        GPU["PC GPU"]
    end

    ISO --> UI --> BridgeProc --> Game
    BridgeProc -.-> Bridge
    GuestPPC --> SDK --> D3D12 --> Driver --> GPU
    Bridge --> GuestPPC
    D3D12 --> HostWin
    UI --> HostWin
```

Key properties claimed by their docs:

- **No custom renderer or kernel.** ReXGlue provides both; the project only adds post-codegen
  integration recipes (callbacks, heap size, input guard) and a single SDK diff.
- **Launcher is a separate process** destroyed before gameplay; only one process holds the GPU
  during play.
- **Everything is one guest thread plus the SDK's own services.** Diagnostics are opt-in
  instrumentation inside that SDK (CPU phases, shared-memory audit, cadence/vblank).
- **Frame counting is guest `VdSwap`**, deliberately distinct from host presents.

## 2. cosmicR (macOS arm64) — from rendering-stack and audit docs

```mermaid
flowchart TB
    subgraph Host["macOS arm64 • M3 Pro"]
        subgraph Guest["Game thread"]
            PPC["PPC guest functions<br/>ReXGlue codegen → native arm64"]
            Kernel["ReXGlue kernel / audio /<br/>Xam services"]
            CmdProc["Guest command processor<br/>Xenos command packets<br/>signals the guest on consumption"]
        end

        subgraph Seam["NativeX renderer seam"]
            Hooks["D3D9/Xenos hooks →<br/>NativeX Enter/Leave/Publish<br/>4096-slot command queue"]
            NXR["NativeXRenderer<br/>draw cache, resolves, textures,<br/>FSR 3.1, SMAA, motion vectors"]
        end

        subgraph Submission["Submission (Diligent immediate context)"]
            Diligent["Diligent Vulkan<br/>command buffer finalize,<br/>sync arrays, release queues"]
            PresentPath["present: deferred acquire,<br/>frame fences, swapchain,<br/>FinishFrame, lazy retirement"]
            Async["optional async submit worker<br/>NativeXSubmit (FIFO submit+present,<br/>default off)"]
        end

        KK["KosmicKrisp (Mesa) Vulkan driver<br/>Vulkan → Metal translation<br/>deferred vk_cmd_queue_execute"]
        Metal["Metal"]
        GPU["Apple GPU"]
        Win["SDL window / .app bundle<br/>requested refresh via VdQueryVideoMode"]
        Runner["tools/run-game<br/>named profiles, per-run artifacts"]
    end

    PPC --> Kernel
    PPC --> CmdProc
    CmdProc --> Hooks
    Hooks --> NXR
    NXR --> Diligent
    Diligent --> PresentPath
    Diligent -.-> Async
    PresentPath --> KK
    Async --> KK
    KK --> Metal --> GPU
    PresentPath --> Win
    Runner -.-> PPC
```

Key properties documented in our repo:

- **Two-stage GPU translation:** Xenos → Vulkan (NativeX/Diligent) → Metal (KosmicKrisp).
  The SDK's own Xenos renderer is bypassed.
- **Game thread and renderer thread are separate**, joined by a signal gate (`gate_wait`).
  The renderer thread owns all draw work (~3.3–5.2 µs/draw measured).
- **Submission is synchronous today:** finalize → `vkQueueSubmit` → housekeeping → present, all
  on the immediate context; `queue_driver_submit` ≈ 1.5 ms/present. An async candidate exists,
  default off, pending matched A/B.
- **GPU timing is unavailable** from KosmicKrisp (no `timestampComputeAndGraphics`); GPU cost is
  obtained only from external Metal System Traces (88% GPU busy, 10.9 ms active per frame group).
- **Resolution path is ours:** internal 720p/1080p with FSR 3.1 temporal upscale to 1440p plus
  SMAA fallback; the PC port has no FSR and renders natively at 720p.

## 3. Side-by-side

| Concern | Cosmic Recomp (PC) | cosmicR (macOS) |
| --- | --- | --- |
| CPU target | x86-64 (Windows) | arm64 (Apple Silicon) |
| Recompiler | ReXGlue codegen | ReXGlue codegen (pinned) |
| Kernel / services | ReXGlue SDK | ReXGlue SDK (pinned) |
| GPU backend | ReXGlue **D3D12** renderer | **NativeX → Diligent Vulkan → KosmicKrisp → Metal** |
| GPU driver ownership | OS vendor driver | Mesa KosmicKrisp (source-pinned, patchable) |
| Threading | guest thread + SDK services | guest thread + renderer thread + optional submit worker |
| Submission | synchronous inside SDK | synchronous Diligent immediate context |
| Upscaling / AA | native 720p, no FSR | FSR 3.1 temporal + SMAA fallback |
| Frame limit | internal 30/60/Unlimited pacer | requested refresh via `VdQueryVideoMode` (120/180 Hz) |
| Distribution | installer + launcher + ISO importer | `.app` bundle + `game/` data root + `tools/run-game` |
| Measurement | opt-in in-SDK phase timers, cadence logs | cvars + runner profiles, Metal trace, attribution |
| Guest modifications | many (menus, callbacks, heap, extras) | none beyond registered entry points |

The one architectural idea worth considering later is their **launcher/frontend process that
dies before play**, because cosmicR's `.app` keeps one process. It is a packaging change, not a
renderer change.
