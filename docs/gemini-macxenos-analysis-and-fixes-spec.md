# Gemini handoff: macXenos techniques for cosmicR analysis and targeted fixes

## Objective and authorization

Continue the source analysis of macXenos and use its demonstrated techniques to
identify and fix a concrete rendering contract failure or measured GPU-path
bottleneck in cosmicR. Start with the current NativeX/Diligent/KosmicKrisp path.
Prioritize useful diagnostic gaps and the smallest compatible runtime change.

You are authorized to inspect source and existing artifacts, add narrowly scoped
diagnostics, implement evidence-backed fixes, add focused regression coverage,
build, and validate through managed bounded hidden runs. Complete this work
without requesting routine implementation approval. Findings that do not justify
a fix are a valid result: do not manufacture a defect or force a performance win.

This is not authorization for a full renderer rewrite, switching the default
driver, adopting the macXenos CPU JIT, changing guest logic/assets, or migrating
the application to a different runtime. Do not publish, push, commit, or modify
unrelated work. Do not launch visible game windows for this investigation.

## Read first

1. `AGENTS.md` and `docs/RUNNING.md`; their runtime, fidelity, provenance and
   performance policies govern execution.
2. `out/research/macxenos-cosmicr-analysis-20261112.md` — local integration map,
   candidate techniques, known obstacles and investigation sequence.
3. `out/research/macxenos-metal-20261112-upstream.md` — upstream implementation
   findings with pinned source citations.
4. `out/research/provenance.json`, `external/nativex/provenance.json`,
   `docs/rexglue-pin.md`, `docs/dependencies.md`.
5. Existing evidence relevant to the selected mechanism, particularly
   `docs/nativex-render-scope-closures-20261108.md`,
   `docs/nativex-optimization-review-20261108.md`,
   `docs/viewport-scissor-and-heap-20261112.md`, and the FSR/motion diagnostic notes
   indexed by `rg --files docs`.

Do not assume the notes describe current defaults. Check source, effective run
settings, recent receipts and source/build identity before using any conclusion.
Preserve pre-existing dirty files and dependency worktrees; never reset them.

## Source checkout and provenance

Upstream is already shallow-cloned at `out/research/macXenos`:

- Repository: `https://github.com/bourbonicfisky/macXenos.git`
- Inspected revision: `ba46014b86c4184d55a3d7da626ba855e4f4c80d`
- Submodules were not initialized; no upstream binaries were built or validated.
- Initial source checkout was clean. Keep it read-only as reference evidence.

Verify HEAD and status before investigation. Do not fetch a newer revision or
initialize every submodule just to read source. If a compiler experiment later
requires dependencies, inspect only the required pinned inputs and record their
licenses/revisions. Build through CMake in an ignored isolated build directory.

Reference dependency gitlinks, not verified binary identities:

- DirectXShaderCompiler fork: `664855f893862e9b01ec25891ce1eed3eca1cde5`
- Metal Shader Converter repository: `2bbd3665b0143c1f18043ddd9a20de77ba65e834`
- metal-cpp: `9a8bc57c0318b84863bec2faf6605594877c5f5d`

macXenos project code is BSD-3-Clause. Apple MSC and other dependencies have
separate terms. Preserve notices and record any actual imported source as an
incremental patch with exact provenance; do not copy entire upstream directories.

## Established architecture: verify, then use

```text
cosmicR active NativeX:
  static PPC recompilation -> D3D hooks/capture -> NativeX
  -> SDK microcode-to-SPIR-V -> NativeX shader modifications
  -> Diligent Vulkan -> KosmicKrisp -> Metal

macXenos native Metal:
  Xenia GPU commands -> microcode-to-DXBC -> dxilconv/DXIL
  -> Apple Metal Shader Converter/metallib -> native Metal encoding
```

Changing shader compiler is not equivalent to changing the graphics backend.
Differences between the complete paths can arise from shader semantics, resource
bindings, formats, raster state, resolve handling, scheduling or driver behavior.

Important local seams:

- `src/native_x_renderer_ben10.cpp`: guest D3D hooks and profile.
- `external/nativex/NativeXRenderer/src/shaders.cpp`: translator features,
  compilation workers, `PrepareForDiligent`, specialization and motion shaders.
- NativeX `src/device.cpp`, `draw.cpp`, `pipelines.cpp`: Vulkan creation,
  draw/pipeline state, constants and resource bindings.
- NativeX `src/renderer.cpp`, `guest_textures.cpp`, `textures.cpp`: surface,
  resolve and guest texture handling.
- NativeX `src/attribution.{h,cpp}` and `DrawPath::PassBreak` in `src/draw.h`:
  existing instrumentation; extend only demonstrated gaps.
- SDK `src/graphics/pipeline/shader/spirv_translator*.cpp` and
  `include/rex/graphics/vulkan/*diagnostic*`: existing fragment/vertex probes.
- SDK `src/graphics/CMakeLists.txt`: DXBC translator sources exist but are built
  under the D3D12 condition. Do not enable the entire D3D12 backend on macOS to
  access a platform-independent shader translator.
- NativeX `src/fsr.cpp`: actual Vulkan FSR resources and command submission;
  `src/metalfx.mm` is an interop path with explicit synchronization.
- Diligent `Graphics/GraphicsEngineMetal/readme.md`: interfaces are present,
  but this checkout does not include the commercial Metal implementation.

## Phase 1: choose one evidenced problem

Inventory existing captures, run receipts and notes. Identify the first unresolved
consumer-visible contract failure or the largest sufficiently attributed cost.
Distinguish an active bug from a historical bug already fixed. Record:

- exact failing operation or cost, supporting artifact and current source seam;
- expected behavior and actual behavior;
- whether current evidence reproduces it on the current build;
- confounders, missing measurements and the next experiment's discriminating
  result;
- which upstream technique provides information our existing tools lack.

Write this checkpoint before code changes. Continue with the best supported
mechanism; do not build a broad diagnostic framework or a matrix of flags.
If no defect or useful cost is evidenced, deliver the gap analysis and next
specific experiment rather than changing rendering speculatively.

## Phase 2A: pass, transfer and synchronization analysis

Relevant upstream files under `src/xenia/gpu/metal/`:

- `metal_pass_census.h`, `metal_pass_attachment_use.h`
- `metal_seam_timing.h`, `metal_memory_authority.h`
- `metal_command_processor.mm`, `metal_render_target_cache.{h,mm}`

Map existing local counters to these useful missing dimensions:

1. Reason a rendering scope ended: attachment change, newly needed attachment,
   texture upload, ownership transfer, color/depth resolve, readback or submission.
2. Whether the next scope resumes the same attachments, with identities and
   load/store/clear actions rather than just dimensions.
3. Which bound attachments any draw actually reads/writes. Include blending,
   color masks, depth/stencil tests and writes, and sample count.
4. Actual blocked waits versus requested/pre-satisfied waits; separate producer,
   submit worker, driver commit, GPU execution and retirement costs.
5. Whether a consumer needs GPU ordering or CPU-visible guest bytes. Never remove
   a wait merely because memory is unified.

Our target-change counter is not automatically an actual Metal encoder count.
Correlate with the existing driver trace before attributing encoder savings.
Keep modeled attachment bytes distinct from measured memory bandwidth and GPU
time. Inclusive timing must not be added to its nested stages.

Potential fixes require a concrete proof: preserve a compatible rendering scope,
avoid an unused attachment, materialize a known full clear through a load action,
or avoid an unnecessary transfer. Establish all content-lifetime, coverage,
aliasing, sample, clear and downstream-consumer conditions before implementation.
Do not transplant canonical EDRAM ownership into our different resolve model.

## Phase 2B: shader, interpolation and sampling analysis

Detailed upstream LOD diagnostics are in
`src/xenia/gpu/spirv_shader_translator_fetch.cc`, not solely native Metal:

- around 1803: chosen shader/fetch LOD, raw bits and gradient probe exports;
- around 2119: analytic-versus-query LOD comparison;
- around 2207: primitive-ID/index-buffer/vertex-record gradient experiment;
- around 2470: inverse-W, derivative and reconstructed-value probes.

Compare these against our existing fragment storage schema before adding probes.
Confirm NativeX actually binds/enables every diagnostic resource: SDK Vulkan
command-processor support alone does not establish NativeX execution coverage.

Use 1x (1280x720) for face diagnostics. Keep shader hash/modification, draw,
constants, textures/mips, sampler, target/sample count and ROI fixed. Calculate
derivatives before any divergent ROI branch; store already computed values.
Record helper/covered lanes, surviving samples and final destination writes.

When evidence points to LOD, distinguish:

- raw interpolant values and `q = 1/w`;
- perspective reconstruction `uv = A/q`, `A = uv/w`;
- numerator and denominator contributions to the quotient-rule gradient;
- coarse/fine derivatives and helper-lane behavior;
- texture dimensions, bias, explicit/query LOD, mip pair and filter state;
- sampled RGB/alpha, shader kill/alpha test, and destination coverage.

A forced mip is an isolation experiment, not a fix. The geometry-derived route
requires post-vertex-shader data, valid primitive IDs, topology/index/endian/base
vertex mapping, clipping treatment and synchronization. Its 16-bit triangle
example is not a generic implementation for every guest draw.

Do not automatically import explicit-LOD substitution, alpha-tested mip snapping,
trilinear remapping, helper-lane substitution or bias adjustments. They alter
output; explicit LOD also changes anisotropic behavior on the documented path.
The explainer's broad Apple/AMD interpolation claims remain upstream hypotheses
until reproduced with our shader/device/driver. Human review owns fine fidelity.

## Phase 2C: conditional Metal shader comparison

Only enter this phase if evidence indicates a translator/compiler issue or an API
limitation that the existing path cannot adequately isolate. Do not start here
because direct Metal is presumed faster.

Read upstream:

- `metal_pipeline_cache.mm:794` onward: DXBC -> DXIL -> metallib and artifact dumps.
- `dxbc_to_dxil_converter.cc`: fresh converter per shader; no instance pooling.
- `metal_shader_converter.cc`, `metal_binding_layout.h`: matching root signature,
  argument tables, compatibility flags and resource ABI.
- `metal_pipeline_storage.{h,mm}`, `metal_converter_options.h`: artifact identity.
- `testing/metal_shader_translate_spike.cc` and relevant conformance tests.

The smallest experiment first compiles one captured shader fixture, then, if
needed, replays one fully specified captured draw into an off-screen texture.
Preserve guest microcode, transformed inputs, constants, textures, sampler,
formats, sample positions/count, depth/stencil/blend state and shader modifications.
Compare intermediate outputs, coverage and destination writes to isolate the
first difference. Compilation success alone is not correctness evidence.

Use a CMake target isolated from the shipping game and avoid touching global
compiler flags or lockfiles. Record actual compiler-library hashes and options.
Do not assume SPIR-V motion shaders or Vulkan FSR resources work on this path.
Full Metal backend implementation remains outside this task.

## Phase 3: minimal fix and focused regression

Before editing, state the mechanism, invariant and smallest owning seam. Inspect
the pinned SDK implementation first. Preserve original guest behavior and all
required draws. Implement one independent candidate at a time.

Add one meaningful regression test at the relevant consumer boundary, for example:

- required content survives a clear/resolve/pass restart;
- ordering waits only on the necessary producer while CPU reads remain coherent;
- cache identity changes when a code-affecting compiler option changes;
- captured shader arithmetic/coverage matches a known fixture.

Do not test only the implementation's own counters. Use CMake targets, run
appropriate existing checks, and validate the real runtime path. Required guest
progression/rendering cannot be claimed from unit tests or compilation alone.

Do not copy upstream modes that skip compilation-pending draws, substitute
unverified pipelines, discard contents, skip small targets, sanitize textures or
mask corrupted pixels. Such diagnostic interventions must remain explicitly
labeled and disabled in ordinary rendering.

## Run discipline and performance evaluation

- Use `tools/run-game list`, `tools/run-game plan <profile>`, then
  `tools/run-game run <profile>` and `docs/RUNNING.md`. Add a narrow named profile
  only if existing profiles cannot express the experiment.
- Use bounded hidden runs with runner-owned timers, markers, PIDs and artifacts.
  Preserve active unrelated sessions and user settings. Do not focus/show a
  game window or launch ad-hoc background recipes.
- Verify game data, actual packaged build/dependencies, pinned KosmicKrisp,
  effective settings, replay hash, dimensions, sample count and workload.
- Keep normal audio completion; never `SDL_AUDIODRIVER=dummy`.
- No MoltenVK performance cross-checks. Diagnostic traces/readbacks can alter
  scheduling; label their timings diagnostic and validate without them.
- Use one initial bounded diagnostic run and, if needed, up to two targeted
  follow-ups for the chosen hypothesis. No automatic flag sweep or repeated
  profiling. A final clean candidate measurement is separate from diagnostics.
- For optimization, use 120 Hz, cooldown and saved-control candidate-only policy.
  AGENTS names `out/runs/20261111T234445Z-amazon-spin-control-15ae14`.
  Later notes mention a different saved control following baseline changes.
  Establish the actual baseline-change chain and current authoritative control
  before comparing; do not silently choose the most favorable run or rerun A.
  If identity cannot be established, report the performance verdict unavailable.
- Allow only the intended candidate source/build delta. Unexpected runtime,
  driver, replay, workload or configuration differences invalidate attribution.
  Never weaken the comparator just to obtain a pass.
- Accept an optimization only at >=1.0 ms improvement; flag >=0.5 ms for later
  user review. Otherwise leave the candidate off/unpromoted and retain evidence.
  A correctness fix does not need a speed win, but record material cost changes.
- Preserve temporal-upscaling support and measure performance at the intended
  1440p output when evaluating that workload. Do not conflate native-resolution
  evidence with the primary FSR workload or substitute spatial MetalFX for FSR3.1.
- Gross black/pink/uninitialized/channel-corruption checks are agent-owned.
  Present fine-fidelity captures for the user's verdict; do not claim acceptance.

## Deliverables and completion criteria

Maintain an append-only investigation journal under
`out/macxenos-investigation/` with timestamps, commands, hypotheses, source/build
identities, run links, results and next actions. Keep raw runtime artifacts in
their runner-owned `out/runs/<id>/` directories. Do not delete unrelated evidence.

Write `docs/macxenos-techniques-findings.md` containing:

1. The selected problem and why it is still current; expected/actual behavior.
2. Upstream-to-local mechanism map with pinned source references.
3. Existing diagnostic overlap and the specific missing measurements added.
4. Reproduction evidence, competing hypotheses, confounders and root cause, or
   an explicit inconclusive/not-reproduced result.
5. Exact minimal fix and regression/runtime verification, if justified.
6. Candidate source/build delta, effective settings, saved-control identity,
   workload checks and valid performance result, when applicable.
7. Capture links, gross-check results and pending human visual verdicts.
8. Dependency/provenance updates and remaining unknowns.

Keep public-facing documentation free of personal absolute paths. Reference
ignored research inputs by relative path and pin externally cited source links.
Do not add generated game code, XEX files or assets to tracked files.

Done means the chosen failure has a verified minimal fix, or the investigation
has a clear evidence-backed conclusion explaining why no change is justified.
It does not mean that macXenos was cloned, a shader compiled, instrumentation
was added, or a different renderer appeared to run faster.
