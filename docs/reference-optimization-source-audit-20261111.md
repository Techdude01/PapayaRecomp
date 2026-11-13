# Reference optimization source audit

2026-11-11. Read-only inspection of the local primary sources; no code imported,
runtime launched, or performance gain established. This records mechanisms and
candidate priorities, not a hardware ceiling. Companion: [Amazon claim and
resolution audit](amazon-performance-claim-audit-20261111.md).

## Source identity

`git rev-parse HEAD` verified these local snapshots:

| Project | Checkout | Revision | Recorded license |
| --- | --- | --- | --- |
| UnleashedRecomp | `evidence/recomp-research/unleashed-recomp` | `cf829a9eca8fb680fba4b0409ddeb6ca92f22e3c` | GPL-3.0 |
| Nour9264 Cosmic community fork | `evidence/recomp-research/Cosmic-Recomp-work` | `b7b0b30e9421b4c10b866ee6102270cc389f638b` | BSD-3-Clause |
| ExtremestoneGG Cosmic upstream | `out/Cosmic-Recompi` | `a99e9eaf3549a97985d27db799a4a2b6ce1c5382` | Repository LICENSE; read-only source evidence |

The second Cosmic checkout is under `out/`, not `evidence/recomp-research/`.
The community fork builds on the upstream project, so these are substantially
related implementations rather than two independent demonstrations of a limit.
Existing provenance is in `evidence/recomp-research/provenance.json` and
[the upstream follow-up spec](cosmic-recompi-followup-spec.md).

## What Unleashed contributes

### Bulk command publication and dirty state

In `UnleashedRecomp/gpu/video.cpp`, `LocalRenderCommandQueue` collects up to 20
commands and publishes through `enqueue_bulk` (4280–4294). A draw combines dirty
state and its draw command before submitting (4611–4622, 4653–4665). The worker
dequeues up to 32 commands together (5249–5262). Dirty constants, streams and
indices are bound only when dirty, then flags reset (4517–4550). Sampler objects
are cached by descriptor hash and referenced by indices (4386–4411).

This is a concrete idea to examine locally. NativeX already has a worker;
`renderer.cpp:2894–2922` starts it and installs its synchronization gate. Its
`commands.cpp:89–102` publishes each command with a sequentially consistent
counter store and possible notification; `183–190` publishes consumption for
each command. `renderer.cpp:2469` publishes at the end of each captured call.
A measured batch-publication or bounded consumer-batch experiment could reduce
CPU communication overhead while preserving every original draw and its order.
It must flush before a signal-gate wait, frame end, present and any resource
lifetime boundary. Deferring publication without those rules can deadlock or
allow guest memory reuse too early. Static code inspection does not quantify
how much time this can save.

The bindless sampler approach is a larger interface change, not an immediate
patch. NativeX already avoids redundant render-target binding and resource
commits (`draw.cpp:1449–1457`, `1506–1536`). Measure remaining resource lookup,
descriptor allocation and commit costs before replacing those caches.

### Scheduling is useful, but the worker already exists here

Unleashed has two frame slots (`video.cpp:302`), a GPU fence before resetting the
slot's uploads (`2832–2846`), and a frame-start gate (`746`, `1632–1633`). Its
`Present` explicitly waits for the worker's submission call to return
(`2811–2812`) before calling present (`2823–2824`). The worker signals after
`executeCommandLists` (`2986–3000`). This does not prove that submission is free,
that it overlaps on our driver, or that more threads improve frame time.

NativeX's existing synchronization protects guest memory through a command
processor signal gate (`commands.h:9–13`, `renderer.cpp:2920–2922`). Removing that
gate to imitate a two-frame ring is unsafe unless memory and resource lifetime
ownership is replaced. A scheduling experiment needs local wait/submit
attribution and a precise ownership design, not just an extra thread.

### Specialization and cache hygiene

Unleashed loads precompiled SPIR-V from its shader cache
(`video.cpp:3854–3874`), masks specialization state to values actually used by
the shaders (`4047–4054`), and normalizes irrelevant pipeline fields before
hashing (`4011–4054`). These techniques reduce variants and compilation work;
they are not evidence of a reduction in steady-state foliage shading.

NativeX already has persistent pipeline caching (`draw.cpp:385–400`), redundant
blend-state normalization (`997–1007`), and bounded exact-uniform SPIR-V
specialization with unused-value normalization and fallback
(`shaders.cpp:288–344`). Inspect cache misses and actual generated shader
instructions before proposing another specialization mechanism.

Unleashed also substitutes its own Gaussian blur and enhanced motion-blur shaders
by game-specific shader hash (`video.cpp:5176–5242`). Those shaders and quality
settings target Sonic's renderer. They cannot be applied to Ben 10 by hash or
treated as faithful optimizations without proving semantic equivalence.

## What the Cosmic ports contribute

### The large Alpha 5 improvement was a CPU upload-observer fix

The community fork removes `BEN10_REUSE_UPLOADS` and `BEN10_UPLOAD_AUDIT` for
its no-reuse profile (`launcher/InstalledGame.cs:14–29`). The SDK patch enables
these by environment-variable presence (`sdk-patches/rex-sdk-local.diff:1549–1550`)
and calls the observer from upload (`1621`). This is an actual source mechanism,
not a foliage GPU optimization.

Its report describes 49–54 ms in the observer and later about 3–5.4 ms graphics
worker time at a 60 FPS cap (`docs/PERFORMANCE_ALPHA5.md:13–23`, `42–54`). The
report itself cautions that cap changes and no controlled replay prevent a
controlled percentage benchmark. Our local upload timing must establish a
comparable cost before considering a policy change. Disabling a cheap cache
can increase traffic instead.

### Bounded guest polling is already present in the current working tree

The PC `native-rex/src/adaptive_guest_spin.h` emits x86 PAUSE hints after 64
unchanged observations. cosmicR's `src/adaptive_guest_spin.h:18–26` has the same
bounded threshold, and `38–43` uses ARM64 `isb`. It defaults enabled unless
`BEN10_ADAPTIVE_GUEST_SPIN=0` (`30–35`). The current generated function actually
calls it at `generated/default/cosmic_destruct_recomp.65.cpp:21425`;
`tools/apply_pc_fixes.py:123–138` injects that hook.

Thus it is inaccurate to call this an entirely missing idea. Its efficacy on
ARM64 remains unmeasured here: ISB is not x86 PAUSE, and the active binary was
not rebuilt or identified by this audit. A matched enabled/disabled trial is
reasonable only after identifying meaningful polling cost. Preserve every
guest read, condition and deadline.

### Direct resolves and depth-pitch specialization are narrowly guarded

Upstream's SDK patch guards direct RGBA8 resolve by unscaled, single-sample,
format, coordinates, endian, ownership, pitch and source dimensions
(`out/Cosmic-Recompi/sdk-patches/rex-sdk-local.diff:1155–1198`). It separately
specializes source pitch only for depth-to-depth transfers with bounded pitch
(`1406–1417`). These specialize ReXGlue D3D12's EDRAM transfer path.

NativeX has different host render-target bookkeeping and already has deferred
overwrite elimination (`renderer.cpp:1727–1759`) and coalesced-band handling
(`1547–1579`). The transferable method is to prove a transfer's invariants and
remove or specialize a measured copy while retaining fallback. It is not to
copy D3D12's EDRAM shader. The FSR intermediate-to-output `CopyTexture`
(`upscaler.cpp:891–893`) is a specific local operation worth attributing on an
FSR workload; its cost and compatibility with direct UAV output are unproven.

### Alpha fastpaths belong to software ROV output

The community patch's alpha-zero/one work is inside
`DxbcShaderTranslator::CompletePixelShader_WriteToROV`
(`sdk-patches/rex-sdk-local.diff:2341–2425`). It avoids software color blend/load
work when exact blend state and opacity permit it. NativeX describes blend
state through Diligent (`draw.cpp:997–1007`); it has no equivalent ROV output
routine in this path. That specific saving does not transfer directly.

This does **not** prove all alpha/depth optimization is exhausted. NativeX's
early-depth shader mode explicitly depends on alpha coverage and guest shader
behavior (`draw.cpp:775–786`). Null pixel shader selection is conditional
(`645–658`); citing that line alone proves neither that a particular shader
hash is absent in a particular capture nor that every foliage draw gets early
depth rejection. Forcing early writes across discard can change visibility.

## Ranked follow-ups

1. **Measure active Amazon work at the actual scale.** Attribute CPU draw/capture,
   queue and signal waits separately from GPU passes. Identify per-pass target
   size, samples, alpha/depth behavior and transfers. Existing data from another
   route or resolution cannot establish the current bottleneck.
2. **If per-command CPU cost is substantial, try bounded batching and state
   reuse.** Unleashed supplies the strongest concrete architectural comparison.
   NativeX already supplies the worker, memory protection and several caches.
3. **If GPU pass/transfer cost dominates, target the measured pass or copy.**
   The PC direct-resolve guards and Unleashed state/barrier handling are useful
   design examples; inspect NativeX's own copies and render-scope breaks.
4. **Treat shader specialization as a measured, semantics-preserving candidate.**
   Identify instructions and variant usage; existing NativeX specialization
   means the technique itself is already implemented.
5. **Low priority without local evidence:** repeating the PC upload-observer
   fix, adding another generic render worker, porting ROV alpha fastpaths or
   increasing internal resolution as a performance remedy.

All candidates still require one matched A/B with cooldown at 120 Hz under
the project's existing policy. No source here establishes that 120 FPS is
reachable on M3 Pro, or that it is impossible.
