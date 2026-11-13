# Xbox 360 recompilation performance research — 2026-11-08

Primary-source review, not a new benchmark. These mechanisms show that the search is broader than
small caches; none establishes a gain for cosmicR. CPU/GPU critical-path attribution remains open.

## Current evidence supplied by the implementing agent

cosmicR runs statically recompiled PPC game logic on macOS arm64, with ReXGlue services and XDK D3D
hooks feeding NativeXRenderer → Diligent Vulkan → KosmicKrisp → Metal. The command processor remains
for guest synchronization. The current heavy replay section has about 795–804 draws, 1280×720
internal rendering, SMAA, and 2560×1378 window output. Capture-off A/B means were 9.221 ms with the
new shader/sampler memo candidates off and 9.510 ms with them on; this is no accepted improvement.
GPU duration queries are unsupported. A renderer scope's elapsed time is not thread CPU time.

## Five mechanisms worth distinguishing

| Mechanism | Primary evidence | Implication for cosmicR — inference, not measured here |
| --- | --- | --- |
| **Batch memory uploads before drawing** | NativeX's own report: D98 reduced draw interruptions from 223/193 to 9/6; GPU event totals 4.41/4.23 to 2.94/3.12 ms in GH Metallica. | Already implemented locally. Measure whether the new level still interrupts passes with uploads, texture loads or resolves outside its batching window. A missing case could matter more than another lookup cache. |
| **Treat presentation as synchronization, with explicit ownership** | NativeX D99 deferred acquisition and used sleeping waits; renderer utilization fell from 0.78 to 0.39 cores in its NVIDIA test. Unleashed fixed an actual command-list ownership race in PR #1486. | Split acquire, submit, present and retirement first. Moving a shared immediate context to another thread without an ownership protocol is unsafe; lower CPU utilization does not prove a faster frame. |
| **Track native resource identity and dirty state** | Unleashed `ProcStretchRect` associates a destination texture with its source surface; sampling single-sample results can bind that surface directly. Its state setters mark changed state, and its command queue batches publication/consumption. | Audit unnecessary copies and repeated full-state preparation. NativeX already has resolve references and register records; locate residual work before designing a larger prepared-draw cache. Preserve writes, alias invalidation and read ordering. |
| **Bindless resources and structured shader compilation** | XenosRecomp documents descriptor indices in shared constants, SPIR-V specialization and control-flow flattening for simple shaders. It also documents incomplete features and Unleashed-specific assumptions. | Could address descriptor rebinding and translated shader execution, but this is a shader/backend integration project. Existing binding sets and the failed sampler memo already reduce the likely marginal CPU payoff. Do not swap translators blindly. |
| **ABI-aware native guest-code generation** | XenonRecomp reports register localization removes redundant context stores/save-restore work, shrinking Unleashed by about 20 MB and reducing frame times by several milliseconds. Its stated condition is ABI compliance. | Relevant only if generated guest code lies on the critical path. ReXGlue already parses similar options; establish current effective settings and hook/register contracts before considering any change. It is not a renderer optimization. |

Sources for the table:

- [NativeX performance report at the locally available upstream revision](https://github.com/ElGuslml/NativeXRenderer/blob/6117e8282294df3e11c1bc4d112b4ac2eddbbf16/docs/performance.md),
  also inspected locally at `external/nativex/NativeXRenderer/docs/performance.md`. Numbers are the
  project's reported GH Metallica/Kameo Windows/NVIDIA results, not independently reproduced
  Apple Silicon measurements. It also reports D111 binding sets save 5–6% of renderer CPU and
  a generic `spirv-opt -O` experiment yielded no clear GPU gain on its NVIDIA workload.
- [Unleashed renderer source, pinned](https://github.com/hedge-dev/UnleashedRecomp/blob/cf829a9eca8fb680fba4b0409ddeb6ca92f22e3c/UnleashedRecomp/gpu/video.cpp):
  `ProcStretchRect` around lines 3013–3043; `ProcSetTexture` around 3505–3526;
  `LocalRenderCommandQueue` around 3947–3960; render consumer around 4833–4860.
  This proves implementation, not a separately quantified gain for each mechanism.
- [Unleashed ownership fix, PR #1486](https://github.com/hedge-dev/UnleashedRecomp/pull/1486),
  merged [commit](https://github.com/hedge-dev/UnleashedRecomp/commit/f5f92d0761443c1303ccc30443ad224f13eb8e39).
- [XenosRecomp implementation details](https://github.com/hedge-dev/XenosRecomp/blob/main/README.md):
  shader control flow, textures/samplers, specialization, and unsupported features. This is a
  moving branch reference; no immutable revision was resolved in this short review.
- [XenonRecomp optimization details](https://github.com/hedge-dev/XenonRecomp/blob/main/README.md#optimizations):
  reported codegen result and ABI assumptions, also a moving branch reference. ReXGlue's existing
  option parsing was inspected at `external/rexglue-sdk/src/codegen/config.cpp:103–116`.

## What should not be prioritized from these references

Unleashed's asset-load pipeline preparation is valuable for first-use compilation stalls, but our
saved steady-state A/B windows report no compiling draws. Its README also describes transfer-queue
streaming and modern frame pacing; those are implementation leads, not evidence of a universal
speedup on unified-memory Apple GPUs. [Pinned project description](https://github.com/hedge-dev/UnleashedRecomp/blob/cf829a9eca8fb680fba4b0409ddeb6ca92f22e3c/README.md#high-performance-renderer)

Do not infer that a new graphics API, an optimizer pass, bindless descriptors or ring removal will
recover 180 FPS. For each proposed change, first identify a currently paid cost, then its removable
portion and a falsifiable test. Guest waits can expose renderer backpressure instead of being
the cause. Replacing the synchronization ring would require reproducing its actual contracts,
not dropping waits or returning fabricated query results.

Suggested investigation order: presentation/submit attribution and a short CPU/GPU trace; remaining
pass interruptions and resource copies; state preparation/binding layout; shader execution; guest
codegen only if CPU stacks support it. This ordering is an inference from cosmicR's uncertainty,
not a conclusion that it is CPU bound.

No external code or game data was imported. License review is required before copying source;
Unleashed identifies its source under GPL-3.0. This note recommends studying mechanisms rather than
transplanting its runtime into cosmicR.
