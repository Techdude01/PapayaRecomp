# Gemini request: remaining depth fallback recommendations

## Required response format

Return exactly one downloadable UTF-8 text file named
**`gemini-depth-fallback-recommendations.txt`**. Put all recommendations and
supporting file/line references in that file, not only in chat. No ZIP, PDF,
notebook, or multiple fragments. If this interface cannot attach files, output
one plain-text code block explicitly labeled with that filename so it can be
saved directly. Do not claim an attachment exists if it does not.

This request is for **recommendations and an offline validation plan**, not
implementation patches or another game launch. Codex will review the advice
before implementing anything.

## Current accepted state

The user visually reviewed and accepted the current rendering. Preserve the
menu background, full-height environment, Ben/HUD, lighting/depth behavior and
dynamic resources. Do not reopen prior visual bugs or sacrifice correctness.

Current run: `out/runs/20261115T163645Z-metal-resolve-verification-741071`.
The saved automatic trace completed, followed by a stable gameplay tail:
6,000 completed presents, `valid_capture=true`, no runtime error.

Final 100 frames (5900–5999), ~287.28 draws/frame:

| Cost | Mean milliseconds |
|---|---:|
| Guest Present interval | 27.196 (~36.77 FPS) |
| Draw, inclusive | 19.466 |
| Clear | 2.192 |
| Resolve | 2.755 |
| Outside executor | 2.655 |
| GPU execution | 10.322 (separate clock, overlaps CPU) |
| CPU GPU-completion waits | 10.188 |
| Texture fetch parent | 5.363 (includes hash/decode/upload children) |
| Depth conversion | 3.831 |
| Full-content hashing | 0.819 |
| Actual texture upload | 0.510 |
| Attachment tracking | 0.592 |
| Residency/binding | 0.371 |
| Shader parent | 0.322 |
| Vertex copy | 0.205 |
| Index conversion | 0.061 |

Per frame: one CPU-fallback synchronization, 3,686,400 decoded/uploaded bytes,
~13.76 MB hashed, zero instrumented new Metal allocations or scratch growth.

The last successful optimization removed redundant EDRAM known-word invalidation:
attachment tracking fell from ~23.5 to ~0.59 ms and frame time from ~47.5 to
~27.2 ms. Do not undo it or return another generic allocation/map plan.

Timing scopes are inclusive. GPU waits must not be added again to Draw; texture
children must not be added again to their parent; GPU execution is not extra
CPU time. The 10.188 ms wait is an observed blocking interval, not a guaranteed
10.188 ms of recoverable frame time if overlap changes. Avoid promising 60 FPS.

## Concrete remaining producer/fetch mismatch

Remaining sampled texture:

- Physical base **0x0e8e8000**, format **22 / k_24_8**, tiled, endian 2.
- Logical fetch **1280×720**, pitch **1280**.
- Producer rejection is **Coverage**; CPU conversion reads/uploads all 720 rows.

An actual steady-frame producer trace establishes:

- Captured source surface: **1280×384**, **2× MSAA**.
- Source surface info **335611136**, source info **768**.
- Expanded Metal source texture: **1280×720**.
- Tiling active, logical tiling dimensions **1280×720**.
- **No explicit source rectangle**, **no explicit destination point**.
- Current effective source XYWH **[0,0,1280,384]**.
- Selected sample **1**; destination origin **[0,0]**.
- Destination pitch **1280**, destination height **720**.
- Coverage before and after: LTRB **[0,0,1280,384]**.

Other GPU-resident depth producers already work: **0x0d820000** (1024² shadow)
and **0x0e1b8000** (1280×720 scene depth). Color producer reuse also works.

The runtime captures guest API calls while its tracker skips bin-predicated
tile packets. Native host attachments represent the whole image. The Draw path
already removes stale per-tile window restrictions during tiling. Determine
whether ResolveDepth's implicit rectangle is making the analogous mistake;
do not infer the answer solely from the desired 720-row fetch.

## Questions to answer

1. What are the correct **implicit source rectangle semantics** for this tiled
   guest Resolve call at the existing capture/runtime seam? Cite exact supplied
   NativeX/SDK implementations or authentic evidence. Distinguish known behavior
   from inference. Does whole-image resolution belong in command capture or the
   native Metal executor? Explain the nearest compatible change.
2. Rank concrete explanations: per-tile descriptor dimensions used as full-image
   dimensions, missing/collapsed tile producer history, intentionally partial
   guest resolve with preserved destination contents, or another demonstrated
   mechanism. State evidence and a falsifiable offline test for each plausible
   explanation; do not invent a missing command.
3. Recommend the smallest correct way to eliminate unnecessary CPU depth decode
   and the blocking dependency. If logical full-image resolve is justified,
   define its exact predicates and behavior for explicit rectangles, destination
   offsets, non-tiled calls, sample selection, padded allocations and partial
   coverage. Otherwise recommend a GPU-resident path preserving the actual guest
   byte semantics, or the minimum missing evidence required before changing it.
4. Preserve quantization, stencil/guest writeback, tiling/endian, clear-after-copy,
   CPU alias mutation notification, submitted GPU writer ordering, resource
   lifetime and conservative fallback. Explain hazards and how tests catch them.
5. Specify focused offline regression cases and one later combined replay plan.
   Explain what counters/captures establish improvement without weakening checks.
6. After this target, rank only evidence-backed remaining opportunities (e.g.,
   ~2.2 ms clears / ~2.8 ms resolves) separately. Do not distract from the primary
   720-row fallback with tiny shader/index/map costs.

## Prohibited shortcuts

- Do not simply replace 384 with 720, mark extra rows covered, relax the coverage
  predicate, skip synchronization, or freeze a dynamic texture to obtain a hit.
- Do not equate backing extent, API surface extent, logical tiled image size and
  destination fetch size without establishing the contract between them.
- Do not remove required guest-RAM scatter because GPU sampling is available.
- Do not read unquantized host depth instead of the decoded guest D24 value.
- No guest-logic patching, skipped unsupported draws, fake pixels, or FPS-cap
  masking. No new dependencies or platform code before checking pinned SDK reuse.

## Response structure inside the single TXT

1. Verdict on likely root cause and confidence.
2. Recommended change with exact functions/predicates and source references.
3. Alternatives/unknowns and minimum evidence to resolve them.
4. Offline tests and correctness invariants.
5. One later verification run's matched-workload/counter/visual criteria.

Keep recommendations actionable. Do not claim tests were run unless they were.
The bundled files are verbatim current source; implementation report and selected
JSONL records are evidence. Analyze before proposing another broad rewrite.
