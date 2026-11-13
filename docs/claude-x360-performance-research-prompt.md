# Standalone prompt for Claude Chat

Paste everything below into a new Claude Chat research session. It requires web research, not
access to the local project.

---

Research performance techniques that real Xbox 360 static recompilation projects have implemented
successfully. I need source-backed leads for a project called cosmicR, an independent port of
Ben 10: Ultimate Alien — Cosmic Destruction to macOS Apple Silicon.

You have no access to our repository or previous conversations. Supplied context:

- Original PPC gameplay is statically translated to C++ and compiled for arm64 through ReXGlue.
- XDK Direct3D hooks capture draws for NativeXRenderer. The host path is NativeX → DiligentCore
  Vulkan → Mesa KosmicKrisp → Metal. The original command processor remains for guest
  synchronization, not full GPU drawing.
- Heavy level: roughly 800 draws/frame, 1280×720 internal render, SMAA, 2560×1378 window output,
  around 9.2–9.5 ms/frame in clean runs. Earlier lighter gameplay reached higher FPS. The precise
  CPU/GPU critical path is unresolved. GPU duration queries are unsupported on the current driver.
- An instrumented run was substantially slower; its per-scope times must not be subtracted from
  clean frame time. Game-thread waiting and renderer activity overlap.
- A bundle memoizing shader specialization keys and sampler lookups showed no meaningful FPS gain.
  This does not establish that all CPU-side optimizations are exhausted.
- NativeX already implements upload-ahead batching, native resolve references, persistent pipeline
  caching, binding sets, and deferred swapchain acquire. Look for incomplete coverage or a different
  paid cost before recommending those as entirely new features.

Investigate UnleashedRecomp, XenonRecomp/XenosRecomp, ReXGlue/NativeX, and other genuine Xbox 360
recompilation projects. Start with their official repositories. Inspect code/commits when possible.
Focus on submission/presentation, state preparation, descriptor binding, dynamic constants,
shared-memory uploads, resource aliasing/resolves, synchronization and code generation. Include
Apple tile-based GPU implications only when supported by primary documentation.

Return **five ranked mechanisms**, each with:

1. The exact project, commit/file permalink and relevant function.
2. What work it removes, moves or overlaps; whether it affects CPU, GPU, latency or hitches.
3. Published measurements with hardware/workload, or explicitly “implemented; no isolated gain found.”
4. How it might apply here, what prerequisites must hold, and which measurements would reject it.
5. Expected engineering effort and correctness hazards; clearly mark your inference.

Preserve PPC behavior, original draw order/content and guest synchronization semantics. Exclude
JIT/interpreters, gameplay rewrites, skipped draws, added depth prepasses, invented query success
and speculative driver-switch benchmarks. Do not assume a Metal rewrite or bindless automatically
helps. Distinguish missing work from techniques we already use. Do not promise a target FPS, treat
aggregate CPU utilization as proof of a bottleneck, or equate N64/PS2 recompilation results with
Xbox 360 evidence.

Keep the result concise. End with the single highest-value experiment and the most important
unknown that could make your ranking wrong.
