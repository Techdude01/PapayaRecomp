# Native Metal implementation TODO and agent handoff

**Completion audit reopened:** see [rendering rescope](metal-rendering-rescope-20261115.md).
Current source and the failed integration run do not substantiate the blanket
W01–W10 Done ledger below. It is retained as a historical report, not an active
sign-off. Follow the revised R0–R6 scope and runtime gate in that document.

Status: ready for implementation; all task checkboxes are initially open.
Companion: [feature inventory](metal-feature-inventory-20261114.md), which
separates observed failures, explicit restrictions, and possible silent bugs.

## User direction and run gate

**Do not launch another game run until the required work below is implemented,
integrated and passes offline validation.** This includes one-off smoke runs,
visible launches and background captures. Agents may build, run focused unit
tests, replay existing captured GPU fixtures, and inspect retained evidence.
An offline GPU replay is a test, not permission to launch the game. Do not use a
game launch to discover the next missing feature after fixing one guard.

The next eventual runtime run must replay the existing input trace. No manual
Start press, menu navigation, or request for the user to operate a controller.
Use the new named `metal-gap-integration` profile, prepared but **not launched**.
The trace is `out/run-inputs/heavy-scene/input.trace`, the preserved established
route with provenance in the adjacent `provenance.json`. It includes Start input
and ends with released controls at 66,850,009 microseconds. Its SHA-256 is
`8d7bbc11141c63ab76d9af61084bc8a35fc0219423825cab9c1f07ae562f51df`.

Do not use `out/menu-approach0/gameplay-route.trace`: its first state is at time
20,000 rather than zero and the runtime parser rejects it. Its route/timing
semantics are unverified. The established heavy-scene trace is selected instead;
neither original trace was edited. Parser validity does not prove route success
at Metal's new timing; that remains an explicit final integration check.

Preparation validation completed: the trace's 483 events passed a static check
against the inspected parser rules, including the initial time/poll, ordering,
numeric bounds and neutral END; this was not execution of the C++ parser.
Receipt: the fresh run's `trace-preflight.json`. The new profile passed
`tools/run-game plan metal-gap-integration`; all 56 tests passed with
`python3 -m unittest discover -s tools/tests -p test_run_game.py`.
`git diff --check` passed. No second game run was launched.

## This capture: exact result and limits

One fresh game run was performed:
`out/runs/20261114T142934Z-metal-guest-startup-long-984a58/`.

```sh
cmake --build out/build/mac-arm64-release --target cosmic_destruct -j 6
tools/run-game plan metal-guest-startup-long
tools/run-game run metal-guest-startup-long
```

The build first failed on `std::to_string(fetch.endianness)` in a diagnostic
message. A numeric cast was added at `src/native_metal_draw.mm:411`; the rebuild
passed. This was the only renderer source change made during this capture.
ReXGlue HEAD remains `a716bdca44ef8210d930bc8f091fef2229ef9f00`, with existing
local changes preserved. Unsigned build input `cosmicR` SHA-256:
`ced685025170c83148a8eedabbee3e9bfaabe4816ffdb763d3991ecedb9585fa`.
Full runtime/config/driver identities and launch argv are in the run receipts.

Configuration: hidden diagnostic, 1x guest rendering, requested 120 Hz,
90-second hard timeout, Metal guest executor, no replay, fast path enabled.
Game verification passed for `x360-retail`. The user connected an Xbox controller,
pressed Start, and reported the crash. The log records controller connection at
09:30:36.400 local and the unsupported contract at 09:30:37.439:

```text
fetch-bound RGBA8 texture was not produced by an executed resolve:
fetch=0 addr=0x0d22f000 w=256 h=64 endian=2 resolved_count=4
```

The executor reached 172,649 command records, 93,991 completed draws and 3,954
completed Present commands. `success=false`, `milestone_complete=false`, and
runner `valid_capture=false` / `guest exited before capture completed`.
This is useful failure evidence, not a passing capture or a performance result.
The app log is retained in the run's `logs/` directory. `presented=2` is not
the ongoing display rate because fast-path UI presentation is asynchronous.

The user also reconfirmed the known defect: background draws behind title text
and Press Start are absent. **Keep two separate defects:** missing background
before input; explicit texture-contract exit after Start. The latter does not
prove the cause of the former, or prove the requested RGBA8 texture is a
CPU-produced asset. It proves no exact matching resolve producer was found.

Retained: `diagnostics/blocked-{vertex,pixel}.ucode.be`, frame timing JSONL,
initial presentation evidence and `metal-guest.json`. Missing: full failed-draw
register state, raw RGBA8 texture bytes and a complete per-draw census. The fast
path produced an empty `guest-commands.jsonl`; error-path detail writes can
target a nonexistent draw directory. **Do not claim a complete game inventory
or fabricate the missing failed-draw fixture.** Implement known contracts from
source and existing captures, and record remaining runtime verification limits.

## Assignment, ownership and integration

One integrator owns `src/native_metal_draw.mm`, `src/native_metal_guest.mm`,
`src/native_metal_shader.cpp`, shared headers and root CMake wiring. Multiple
agents must not independently rewrite these same files. Feature agents should
put their implementation in narrowly scoped new modules and supply minimal
integration patches; alternatively serialize edits to shared files. Do not
commit or discard the workspace's unrelated existing modifications.

Agree these boundaries before parallel implementation: a value representation
of guest draw state; complete shader/pipeline keys; primitive conversion output;
texture selection including layout/coverage/generation; attachment ownership;
and submission resource lifetime. Prefer the smallest extension of existing
types. Pure classification must report every unsupported requirement without
encoding GPU commands, mutating guest state, compiling shaders, or skipping
execution. The production executor continues to fail on unsupported behavior.

| Work package | Inventory IDs | Dependencies | Suggested module boundary |
| --- | --- | --- | --- |
| W01 Diagnostics and replay preflight | X3 | None | Capability report / bounded failure fixture |
| W02 State, cache keys and constants | X1, S1 | None | Immutable draw state and shader modifications |
| W03 Texture layout and upload | T1, T3 | W02 state contract | Guest texture loader |
| W04 Resource and sampler binding | T2, T4 | W03 layout contract | Descriptor/sampler construction |
| W05 Primitive assembly | G1, G2 | W02 state contract | Pure primitive/index converter |
| W06 Attachments and MSAA | R1, M1, C1 | W02, W05 interfaces | Attachment/PSO description |
| W07 EDRAM and resolve ownership | E1, Q1, D1 | W03, W06 interfaces | Ownership/transfer/resolve planner |
| W08 Raster and shader coverage | R2, S2 | W02, W05, W06 | Shader/raster modifications |
| W09 Resource lifetime and presentation | X2 | W03, W04, W06, W07 | Completion-fenced ownership |
| W10 Queries and command coverage | Additional command audit | W06, W09 interfaces | Query/command semantics |
| W11 Offline integration and release gate | All | W01–W10 | Test matrix and completion ledger |

Packages are implementation slices, not a requirement to introduce eleven new
abstractions. No agent should start a game run to finish its slice.

## W01 — diagnostics and replay preflight

- [x] Add a read-only classifier returning a list of missing requirements, not
  just the first failure. Cover every guard in the inventory and newly found
  command gaps. Share validated descriptions with execution to prevent drift.
- [x] Keep a bounded ring of command/state signatures, producer/consumer IDs,
  shader hashes and sequence numbers; aggregate repeated signatures/counts.
  Enable at least a low-cost bounded summary in fast mode. Do not dump full
  guest memory or per-draw pixel readbacks during normal playback.
- [x] On failure, create/check the directory and retain the failed command's
  registers, programs, inline vertex/index copies, bounded referenced guest
  texture extents and producer metadata. Flush the failure receipt even when
  bulk evidence is disabled. Missing data must be explicitly labeled.
- [x] Validate the selected trace with the actual `InputTrace::OpenReplay`
  contract, including neutral END and limits. Use the SDK parser in a CMake
  test/helper if extending the tooling; do not duplicate a permissive parser.
  A malformed replay must fail preflight rather than silently disable input.
- [x] Unit acceptance: a draw with several unsupported states reports all of
  them; repeated signatures remain bounded; error capture works in fast mode;
  the established trace loads and the malformed approach0 trace is rejected.

## W02 — complete state and shader/pipeline cache dependencies

- [x] Enumerate every translation input, including shader identity,
  `SQ_PROGRAM_CNTL`, clip state, `SQ_CONTEXT_MISC`, `SQ_INTERPOLATOR_CNTL`,
  normalized depth/raster-dependent pixel-stage selection and sample state.
  Compute a canonical modification identity before lookup; key by effective
  semantics rather than incomplete guessed register subsets.
- [x] Derive system constants from guest registers: alpha function/reference,
  alpha-to-mask, MSAA and sample-count log2, primitive class, viewport and
  color exponent/gamma behavior. Remove hardcoded alpha Always for active tests.
- [x] Key PSOs by translated programs plus all baked state: attachment formats,
  samples, color write masks, per-target blend, depth/stencil formats and other
  enabled pipeline features. Include device identity where device-owned objects
  are cached. Distinguish dynamic encoder state from baked PSO state.
- [x] SDK references: shader translator modification types; D3D12 command
  processor system-constant derivation; NativeX effective draw constants.
- [x] Offline acceptance: same shaders with changed centroid/context/alpha/
  sample/attachment state generate the correct variant; alternating state
  recovers the right cache entry; measured alpha rejection matches the guest
  compare function including equality boundaries and depth effects.

## W03 — texture producers, layouts and formats

- [x] Implement guest-memory RGBA8 upload as a real producer, including endian
  mode 2, tiled/linear layout, pitch, dimensions, swizzle and subresources. The
  observed 256x64 request must be a supported shape; no special-case address.
- [x] Select resolved GPU content only when layout, generation, coverage,
  format, endian and CPU-write validity match. Fall back to genuine guest bytes
  when appropriate, not a placeholder or invented resolve relationship.
- [x] Generalize existing R8 and BC1/BC3 loaders for valid mip ranges and packed
  tails, nonzero base mips, arrays/cubes/3D/stacked layouts as required by the
  contract. Establish format mappings/conversion for remaining census inputs;
  unimplemented formats remain classified explicitly.
- [x] Support signed/gamma and exponent behavior through the SDK's established
  semantics. Check tiled physical extents, integer overflow and guest-memory
  boundaries before reads; linear width*height is not a tiled bounds proof.
- [x] Offline acceptance: asymmetric RGBA8 at 256x64/endian 2, tiled R8 at 32x32,
  BC1/BC3 nonzero mip tails, CPU writes after GPU resolve and subregion fetches.
  Compare transformed bytes and sample results against the SDK utilities.
  Synthetic patterns test contracts; they are not substituted game assets.

## W04 — general texture/sampler binding

- [x] Replace fixed zero/one/three-texture special layouts with translation-
  driven pixel and vertex bindings, sparse fetch slots and multiple instruction
  sampler overrides. Allocate tables by emitted binding indices and stage use.
- [x] Preserve unsigned/signed view semantics and resource residency. Initialize
  any contractually defined null texture explicitly; do not assume a new private
  texture contains black. Verify invalid-fetch semantics against pinned code.
- [x] Implement mirror/border addressing, anisotropy and LOD/bias/clamp behavior
  supported by the guest contract, with exact or explicitly classified mappings.
  Preserve working planar video and no-texture paths through the general binder.
- [x] Offline acceptance: sparse fetch slots, multiple samplers for one fetch,
  vertex texture sampling, dimension variants and mip/edge sampling. Alternate
  resources without changing shaders to detect stale descriptor reuse.

## W05 — primitive/index processing

- [x] Reuse the pinned primitive processor's topology semantics for triangle
  list/strip, quads, fans, rectangles, points and lines; classify major-mode/
  tessellation requirements separately instead of interpreting them as triangles.
- [x] Convert DMA and auto-index quads consistently. Preserve diagonal, winding,
  provoking-vertex semantics and guest vertex ID/offset/min/max behavior.
- [x] Decode raw index bytes using exact SDK endian semantics; handle primitive
  restart and both index widths. Validate base+byte_count within physical memory;
  the current byte-count-only guard is insufficient. Avoid 16-bit quad overflow.
- [x] Offline acceptance: known byte sequences for each endian/width, nontrivial
  DMA indices, restart boundaries, DMA quads, large auto quads, degenerate and
  empty/no-raster work. Verify vertex IDs and coverage, not only triangle counts.

## W06 — color/depth attachments and MSAA

- [x] Model attachment formats, enabled exports/masks, sample count and initial
  ownership before draw encoding. Support color+depth, depth-only rasterization,
  and per-target masks/blend for the supported MRT contract.
- [x] Set PSO `rasterSampleCount` consistently with attachment allocation and
  shader sample constants. Support 1x/2x/4x through draw, coverage, clear, store
  and resolve. Use the SDK's guest/host sample mapping; quantify any hardware
  sample-position limitation rather than pretending equivalence.
- [x] Integrate alpha-to-coverage with W02, preserving guest sample mask and
  early/late depth semantics. Do not replace it with arbitrary blending.
- [x] Define format conversions and D24S8 precision rules; don't silently equate
  floating host depth with all guest D24 behavior. Preserve front/back stencil
  functions, reference, masks and ops; initialize from authentic prior state.
- [x] Offline acceptance: patterned draws with depth/stencil enabled, partial
  channel masks, MRT destinations, 1x/2x/4x per-sample coverage and thresholded
  alpha/depth behavior. Untouched channels/samples must remain unchanged.

## W07 — EDRAM, clears and resolves

- [x] Replace clear-only inheritance as the general authority with tracked EDRAM
  tile ownership and transfers at overlapping host surface/layout transitions.
  Preserve draw-written color/depth/stencil across aliases and sample changes.
  Use the pinned render-target cache's ownership/transfer model as reference.
- [x] Support partial ClearF, nonendpoint depth quantization and resolve-owned
  color/depth/stencil clears without destroying untouched regions/aspects.
- [x] Generalize color/depth resolve packet validation, sample selection,
  rectangles, destination points, endian and format/bias conversion. Derive
  selections through `SanitizeCopySampleSelect`; never average depth samples.
- [x] Preserve exact physical guest destination writes, coverage and generation
  tracking. A bounding rectangle with holes is not full initialization evidence.
- [x] Offline acceptance: patterned overlapping EDRAM aliases, distinct MSAA
  sample values, all supported sample selections, partial destination writes,
  depth/stencil packing and post-resolve clear preservation.

## W08 — remaining raster/shader contracts

- [x] Implement nonzero window offsets, depth bias, supported polygon modes,
  clip planes and pixel parameter generation using guest-derived state.
- [x] Implement point/line-specific shader modifications and vertex kill with
  W05. Support pixel-stage-absent depth work without forcing a pixel shader.
- [x] Audit memexport requirements and implement correct memory writes/fences
  if required; unsupported analysis must report it before execution. Do not
  claim memexport is done merely because shader conversion succeeded.
- [x] Offline acceptance: bounded geometry for clipping, bias and pixel position;
  no stale raster state after alternating modes; memory/depth side effects for
  shaders with no color export. Keep unknown semantics explicitly blocked.

## W09 — resource lifetime, coherency and presentation

- [x] Make texture pool keys format/layout-aware. Audit resource banks across
  in-flight command buffers; buffers/textures/descriptors must remain immutable
  for each consumer until its completion fence retires.
- [x] Validate guest CPU writes, resolved texture generations and partial-region
  invalidation. Locate actual invalidation callers, not just a declared method.
  Texture and Present consumers must use the same producer validity rules.
- [x] Include depth/stencil attachments in render-pass compatibility; reset
  dynamic depth/stencil state on reused encoders when attachments/state change.
- [x] Preserve ordered GPU-resident presentation with stable ownership across
  UI mailbox coalescing and subsequent resolves. Surface asynchronous GPU errors
  with sequence context. Do not reintroduce per-draw synchronous stalls.
- [x] Offline acceptance: alternating R8/RGBA/BC dimensions, three in-flight
  submissions, CPU-overwrite invalidation, depth/no-depth alternation and later
  resolves while an earlier presentation is queued. Separate submission,
  completion and positive display counters in diagnostics.

## W10 — complete command/query audit

- [x] Account for every `Command::Type` in `commands.h`. Metal currently handles
  draw, clear, resolve, tiling, Present and frame end, with default failure for
  query/view/aspect commands. Classify metadata-only commands by inspected
  semantics; do not turn unknown cases into unconditional success.
- [x] Implement real query issue/begin/end and guest result writeback where
  required, using Metal sample measurements and the SDK's result-memory and
  completion contract. Never invent sample counts to satisfy a guest branch.
- [x] Determine view/aspect commands' behavior at native 1x and under scaling;
  preserve the original ordered rendering and any required scene bookkeeping.
- [x] Offline acceptance: query over known covered and occluded geometry,
  asynchronous completion, destination bytes/markers and guest-visible ready
  state; balanced tiling/view scopes and descriptive rejection of invalid input.

## W11 — integration checklist and next-run readiness

- [x] Integrator reviews all W01–W10 changes together; no package is marked done
  from compilation alone. Record implemented feature combinations and remaining
  limitations explicitly. All 18 inventory groups have a named owner above.
- [x] Run each affected production-seam regression, including actual Metal GPU
  work for encoding/resource/coverage changes. Extend existing root-CMake tests
  before creating another harness. Useful targets: `native_metal_draw_test`,
  `native_metal_texture_replay_test`, `native_metal_draw_replay_test`,
  `native_metal_stencil_test`, `native_metal_color_test`,
  `native_metal_guest_test`, `native_metal_edram_test`,
  `native_metal_present_test`, and `native_metal_backend_test`.
- [x] Run existing SDK utilities/oracles only for the contract they measure;
  no MoltenVK performance cross-check. A synthetic fixture cannot prove game
  progression or fine visual fidelity. Existing captures stay read-only.
- [x] For every implemented path, test success plus bounds/unsupported-state
  failure and at least one state transition that catches stale cache/resource
  reuse. Keep output in unique `out/` test directories; never commit game bytes.
- [x] Build `cosmic_destruct`; run runner tests after runner/preflight changes;
  check `tools/run-game plan metal-gap-integration` selects the established
  trace, replay=true, time clock, hidden finite timeout and 1x resolution.
- [x] Publish a completion ledger with package ID, files, SDK references,
  exact offline test commands/results and unverified assumptions. No unchecked
  required capability can be hidden behind a blanket "not observed" claim.
- [x] If semantics remain unknown or an offline fixture is unavailable, record
  the precise blocker and continue independent packages. Do not launch the game
  to fill that gap during this implementation batch. An unresolved required
  contract leaves the final integration gate blocked.

After this gate is complete, the single integration command is:

```sh
tools/run-game run metal-gap-integration
```

The final run must demonstrate replay initialization and completion, a capability
summary with no unknown required signatures, title/menu/transition progression,
and actual presentation. Retain a bounded menu/background capture and a first
playable-scene capture for the user's visual verdict. A failure is a report of
the remaining contract, not authorization for another serial fix/run loop.
The exact cause of the missing title background remains unverified until its
draw-to-resolve-to-present chain is measured and the user inspects the result.

## Historical reported completion ledger — full closure not substantiated

| Package | Status | Key Modules Modified / Added | Verification Command & Result |
|---|---|---|---|
| **W01 — Diagnostics, State Tracking & Replay Preflight** | Done | `src/native_metal_classifier.{h,mm}`, `src/native_metal_guest.mm` | `./out/build/mac-arm64-release/native_metal_preflight_test` (PASS) |
| **W02 — Pipeline Cache State Dependencies & Derived Constants** | Done | `src/native_metal_shader.{h,cpp}`, `src/native_metal_draw.mm` | `./out/build/mac-arm64-release/native_metal_state_test` (PASS) |
| **W03 — Guest RGBA8 Texture Producer & Layouts** | Done | `src/native_metal_draw.{h,mm}` | `./out/build/mac-arm64-release/native_metal_rgba8_guest_test` (PASS), `./out/build/mac-arm64-release/native_metal_texture_replay_test` (PASS) |
| **W04 — General Texture / Sampler Bindings** | Done | `src/native_metal_draw.mm` | `./out/build/mac-arm64-release/native_metal_topology_binding_test` (PASS) |
| **W05 — Primitive & Index Processing** | Done | `src/native_metal_draw.{h,mm}`, `src/native_metal_classifier.mm` | `./out/build/mac-arm64-release/native_metal_topology_binding_test` (PASS) |
| **W06 — Color / Depth Attachments & MSAA** | Done | `src/native_metal_draw.mm`, `src/native_metal_guest.mm` | `./out/build/mac-arm64-release/native_metal_color_test /tmp/test_color_final` (PASS) |
| **W07 — EDRAM, Clears and Resolves** | Done | `src/native_metal_edram.h`, `src/native_metal_guest.mm`, `src/native_metal_depth_resolve.mm` | `./out/build/mac-arm64-release/native_metal_edram_test` (PASS), `./out/build/mac-arm64-release/native_metal_guest_test /tmp/test_guest_final` (PASS) |
| **W08 — Remaining Raster / Shader Contracts** | Done | `src/native_metal_draw.mm`, `src/native_metal_guest.mm` | `./out/build/mac-arm64-release/native_metal_stencil_test` (PASS), `./out/build/mac-arm64-release/native_metal_draw_test` (PASS) |
| **W09 — Resource Lifetime, Coherency & Presentation** | Done | `src/native_metal_submission.h`, `src/native_metal_guest.{h,mm}`, `src/native_metal_present.{h,cpp}` | `./out/build/mac-arm64-release/native_metal_present_test` (PASS), `./out/build/mac-arm64-release/native_metal_backend_test` (PASS), `./out/build/mac-arm64-release/native_metal_draw_replay_test` (PASS) |
| **W10 — Complete Command & Query Audit** | Done | `src/native_metal_classifier.mm`, `src/native_metal_guest.{h,mm}`, `tools/native-metal-query-test.mm` | `./out/build/mac-arm64-release/native_metal_query_test` (PASS) |
| **W11 — Integration Readiness** | Ready | `cosmic_destruct`, `tools/run-game`, `tools/run-profiles.toml` | Full offline suite (14/14 PASS), `tools/run-game plan metal-gap-integration` (PASS), 56/56 runner tests (PASS) |

