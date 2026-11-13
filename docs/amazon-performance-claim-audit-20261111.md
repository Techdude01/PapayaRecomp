# Amazon performance claim audit — 2026-11-11

Source inspection and review of saved captures only. No game run, code change,
new benchmark, or visual acceptance. Companion source review:
[reference optimizations](reference-optimization-source-audit-20261111.md).

## Resolution established by runtime evidence

The Amazon runs behind the quoted table used **1280×720 internal rendering**,
not native 1440p. All three startup logs say:

> render scale 1.0000 x 1.0000 (native_x_renderer_resolution_scale): the game's 1280x720 rendered at 1280x720, for a 2560x1378 output

Evidence:

- `out/runs/20261111T204850Z-amazon-baseline-674d37/logs/cosmic_destruct_076.2.log:189`
- `out/runs/20261111T205827Z-amazon-candidate-native-opt-d812ee/logs/cosmic_destruct_079.2.log:189`
- `out/runs/20261111T210047Z-amazon-candidate-no-aa-08af5b/logs/cosmic_destruct_080.2.log:189`

NativeX computes the scale from the output only when the explicit override is
absent/nonpositive (`external/nativex/NativeXRenderer/src/renderer.cpp:2721–2738`).
`tools/launch-app:38,153` defaults the override to 1. A requested 1440p window
does not establish 1440p internal rendering, or an actual 1440p client area.
Temporal modes separately introduce reduced scene targets before an upscale
(`renderer.cpp:2793–2856`); these Amazon runs use SMAA/off and no FSR history.

1080p has 2.25 times as many pixels as 720p. Raising the internal scene to 1080p
cannot be offered as a pixel-work reduction from this baseline. Total frame
cost also depends on fixed-resolution surfaces, shadows, presentation and CPU
work; a fourfold reduction of every pass cannot be inferred from scale alone.

## The fragment trace is a different workload

The 80.92% value belongs to
`out/runs/20261109T001121Z-level-metal-1440p-50f21a`, documented in
[the trace report](metal4-level-trace-20261109.md). It used native 2560×1440
internal rendering and approximately 349 draws/frame. The Amazon runs have
1512 draws/frame at 720p. These are different scenes/settings.

80.92% means fragment-channel active union divided by the inspected **wall
interval**. It is not measured ALU utilization, shader-instruction count, or
proof that 80.92% of execution is arithmetic. The same report explicitly lacks
per-pass timings, sample counts, depth-write/discard attribution and transfer
byte costs. It supports substantial GPU pressure on that recorded workload,
not an immutable hardware ceiling for the Amazon captures.

The formula `pixels × overdraw × draws` is also invalid when overdraw already
represents the aggregate scene coverage. Draw calls do not each cover the full
framebuffer. Neither 4–5× overdraw nor 20 billion shader operations is established
by these artifacts. Even a verified GPU limit on the present implementation
would leave room to reduce redundant work or improve shader translation.

## What the Amazon timings establish

Read directly from each saved `summary.json`:

| Configuration | Mean interval | Median | p95 | Mean improvement vs baseline |
| --- | ---: | ---: | ---: | ---: |
| Baseline, SMAA | 13.0842 ms | 12.5808 ms | 18.7447 ms | — |
| Commit before clear + resolve to SRV, SMAA | 12.6470 ms | 12.2879 ms | 17.7492 ms | 0.4373 ms |
| Same bundle, AA off | 12.4427 ms | 11.6026 ms | 18.2527 ms | 0.6415 ms |

All three contain 1800 contiguous rows and 1512 draws/frame, with no failed or
undrawn draws. Build input identities, driver hashes and recorded AC power
match. Their summaries explicitly leave physical refresh unverified and visual
verdict pending. This audit does not independently certify every comparison gate.

The pass bundle's p95 difference is 0.9955 ms; this is a percentile difference,
not a 1 ms mean gain or proof that every stutter improved. Its mean difference
is below the project's 0.5 ms review band and 1 ms acceptance threshold. The
AA-off combination reaches the review band against baseline but changes image
quality; its incremental mean difference from the pass bundle is 0.2043 ms.
Neither establishes an accepted performance change under project policy.
Reciprocal median interval is about 86.2 FPS for AA off; this is not its mean
throughput and is not an architectural upper bound.

## Depth-only and fastpath caveats

`external/nativex/NativeXRenderer/src/draw.cpp:645–658` conditionally omits the
pixel shader when SDK analysis says rasterization does not need it. This is
an existing useful optimization. The source branch alone does not establish
that a particular hash takes it in every captured draw, or that all later
foliage/color passes have optimal early depth rejection. The claimed 1652
depth-only draws cannot describe a subset of one 1512-draw frame without a
different counting window/definition; no such mapping was established here.

The PC ROV alpha fastpaths eliminate work in software blending. NativeX uses
attachment blending (`draw.cpp:1001–1007`), so those exact ROV branches have no
equivalent hot path to remove. This does not rule out shader, discard,
attachment, resolve, or synchronization improvements elsewhere.

## Next decision

Use the saved Amazon replay at its demonstrated 720p internal resolution for
any next diagnostic. The unresolved question is where **this workload** spends
its critical path: renderer CPU, worker driver replay, GPU raster/fragment,
transfers, or presentation backpressure. Map active shaders/attachments and
their actual dimensions to GPU work before choosing a mechanism. Preserve guest
draws, coverage, memory lifetime and ordering. Any selected change still needs
one matched 120 Hz A/B with cooldown and the normal acceptance thresholds.

No evidence here promises 120 FPS; equally, no evidence proves further useful
optimization impossible.
