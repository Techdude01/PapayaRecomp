# Ben Face Rendering Defect: SDK Attribution Diagnostic

## Purpose

Determine the exact ReXGlue SDK commit and behavior responsible for the visible Ben face artifact (yellow-green nose shading and abnormal eye/eyelid appearance), or establish with evidence that the defect is not in the SDK. This is a diagnostic plan, not authorization to change guest behavior or land a speculative renderer fix.

## Current conclusion

The artifact is present in authentic gameplay output from ReXGlue's earliest runnable SDK build tested here, `5f5d7f6`, before cosmicR's local graphics changes. This makes the imported SDK/runtime path the current source boundary, but **does not prove that a particular SDK commit caused the face artifact**. A broken rendering result can be exposed by a later commit, inherited from the initial SDK commit, or caused by an interaction between the SDK and guest data. Do not state “the SDK is the cause” as a confirmed root-cause finding until a changed behavior is tied to the visible pixels.

## Scope and safety

- Work in `.`; the nested SDK is `external/rexglue-sdk`.
- Keep `../cosmic` strictly read-only.
- Preserve the existing dirty tree. At spec creation, SDK HEAD is `a43fac63d6946792a40eb7460d19ecd5561d3fc8`; `src/graphics/vulkan/command_processor.cpp` has a pre-existing `[RegTrace]` diagnostic modification. Do not discard it.
- Use disposable worktrees/build directories for historical SDK revisions. Do not move the active checkout or overwrite the known-good signed plugin.
- Use the hidden, muted GPU bridge and the documented frame-8680 input sequence. Do not use visible windows, synthetic guest data, scene skipping, or fabricated images.
- Keep diagnostics narrow and temporary unless they become a separately justified, reviewed tool.

## Verified evidence to preserve

1. The authentic frame-8680 capture from `5f5d7f6` shows the same class of nose and eye/eyelid appearance as later builds. The symptom also appears in the pre-pillar build, so Pillars 1–10 are not its origin.
2. The actual skinned head draw is VS `4197798218650D43` + PS `79A3448304FA0D22`; its main vertex stream is 4,970 records at 52-byte stride and its index stream contains 22,914 indices. The captured head vertex/index/palette inputs are structurally valid. The main head VB remained byte-identical across the sampled blink frames; the bone palette changes during animation.
3. The current exact-shader-pair trace captured texture-fetch words at frame 8670. For the head color draw, the relevant records include slot 0 `84020002, 0C0AD052, 003FE1FF, 00280D10, 00000103, 0C0CDA00`, slot 2 `84020002, 0C109052, 003FE1FF, 00280D10, 00000103, 0C129A00`, and slot 14 `8A004802, 0DE20086, 0059E4FF, 01000C14, 00000000, 00000200`. In these observed records, the exponent-adjust fields implicated by ReXGlue issue #456 are zero. The known dword-4-versus-dword-3 exponent extraction bug in root commit `96bf707` is therefore **not supported as the cause of this head draw**.
4. Removing the `38cbd30` vertex-residency early return (#510) did not remove the broad symptom in existing authentic A/B captures. Those captures had somewhat different poses, so this is not proof that the change has no contribution.
5. Reverting the `5f5d7f6` `IfBuilder` guard and using the pre-`8b2672d` sequential texture-upload path both retained the symptom. The tested `5f5d7f6` format-fallback and rectangle-list changes do not match the head draw's DXT1/RGBA8 formats and triangle-list primitive.
6. Existing capture artifacts, run commands, and detailed caveats are in `bugs/003-ben-face-rendering/issue.md` and `SESSION_CHECKPOINT.md` (sections “Face-defect origin boundary verdict,” “Face-defect commit narrowing,” and “Texture-cache ordering A/B”). Reuse them; do not repeat already falsified candidates without new evidence.
7. Sol's read-only review found the exact head VS/PS microcode dumps already exist under `/private/tmp/cosmicR-face-shaders/` (`shader_4197798218650D43.ucode.vert` and `shader_79A3448304FA0D22.ucode.frag`), and the repo issue notes already document VB/IB, palette, weights/indices, and PS-input investigations. Check these artifacts before adding another dump hook. They may be temporary, so preserve/copy only the minimum needed into a durable diagnostic bundle.
8. The review corrected several claims in the proposed diagnosis: texture signedness is in fetch dword 0 bits 2–9; component swizzle is in dword 3 bits 1–12; format `0x12` is DXT1 and `0x06` is RGBA8. The captured fetches have zero sign fields. The current head PS uses `tf2.r` as a scalar, and tf14 is a screen-space lookup; neither should be called a normal map without new evidence. Captured blend weights can sum to 254 due to quantization, not only 255. The matrix palette is sourced through a guest vertex fetch, so dumping only VS float constants would miss it.
9. The CPU/codegen angle is a valid additional branch because renderer-only A/Bs do not test regenerated PPC code. It remains a hypothesis: first identify the guest PPC producer(s) of the relevant VF1 palette and lighting values, then compare generated PPC behavior/output against an independent reference or a known-good SDK revision. Do not infer a `vector.cpp` bug merely because a captured matrix or constant looks unusual.

These results establish an SDK-era bad-output boundary and reject several candidates as sufficient explanations. They do not identify the exact introducing commit.

## Diagnostic objective

Trace the visible nose and eye-region pixels back through the exact guest draw state, then test the smallest SDK-history change that alters that state or its rendered result. The final report must name one of:

- **Confirmed introducing commit**: its parent renders the face correctly and the commit renders it incorrectly under a matched capture, with a code-level mechanism consistent with the changed pixels.
- **Confirmed interaction/regression range**: a minimal commit range is proven, but one commit cannot yet be separated.
- **SDK baseline defect, exact origin unresolved**: bad output is verified, but no causal commit has passed the matched A/B standard.
- **SDK not established as cause**: a controlled comparison points to guest assets/data or another component.

## Required workflow

### 1. Freeze a reproducible baseline

- Check bridge availability and current process state before launching anything.
- Run the canonical hidden/muted frame-8680 capture from `bugs/003-ben-face-rendering/issue.md`, keeping resolution, build, input pulse/release frames, and capture timing fixed.
- Save the PPM, same-run log, SDK/plugin SHA-256, app SHA-256, commit ID, and bridge cleanup result.
- Confirm the candidate capture has Ben's head draw pair and the intended settled camera pose. If pose differs materially, rerun; do not use a different angle as a before/after claim.

### 2. Capture the minimum missing draw evidence

For the exact head prepass and color draws, reuse the existing shader/input captures first. Only capture missing artifacts needed for a specific mismatch:

- Raw guest VS and PS microcode, hashes, and disassembly already exist in `/private/tmp/cosmicR-face-shaders/`; verify their hashes against the frame-8680 shader IDs. Capture generated SPIR-V only if it is missing or cannot be regenerated from the exact source/build.
- Vertex declaration, endian settings, primitive/index format, exact bound VB/IB bytes, and the complete VS constant/palette range.
- Complete texture fetch constants and sampler state for every used slot, plus the source texture bytes and the decoded host image for tf0/tf2/tf4/tf14 as applicable.
- The output of an independent reference translation/evaluation for the same captured shader and inputs. Prefer Xenia's established Xenos implementation; document any platform or format differences.
- Screen-space projection of nose and eye-region vertices, including post-skinning coordinates if they can be computed from captured inputs. Do not label unrelated draws as eyelids without projection overlap.

Tie every artifact to shader hashes and draw state, not unstable draw indices or texture addresses. Avoid a broad dump of every guest draw.

### 3. Form a code-level candidate from the pixel evidence

Classify the mismatch before selecting a commit:

- **Geometry/eye placement**: compare CPU inputs and independently computed skinned VS outputs. Inspect matrix layout, bone indexing/weights, instruction translation, viewport/depth conventions, and temporal palette changes.
- **Nose color**: compare UV interpolation and sampled tf0/tf2/tf14 values at nose pixels, then compare shader arithmetic, texture swizzle/format conversion, gamma, filtering, fog, and blend/depth behavior.
- **Occlusion/eyelid appearance**: identify which exact draw writes the pixels and compare depth, alpha-test, blend, and rasterization behavior.

- **Guest-produced palette/constants**: if the captured guest fetch/constant values already diverge from the expected animation or lighting result, trace their PPC writer and inspect the generated AOT code for only the instructions on that path. A renderer-only plugin A/B cannot test changes to generated PPC code; regenerate the affected guest code when testing a codegen candidate. Treat this as an additional branch, not as evidence that VMX/codegen is at fault.

The captured head declaration is FLOAT3 position, FLOAT3 normal, FLOAT3 tangent, FLOAT2 UV, normalized byte weights, and byte blend indices (52 bytes). Do not spend time on FLOAT16 UV or one-sided UBYTE4-index-swap theories for this draw unless new captured state contradicts that declaration.

### 4. Narrow history with paired commit tests

- Use full SDK history and file/function blame to identify commits touching only the proven code path. Record the commit and parent hashes.
- Start from the earliest runnable bad revision `5f5d7f6` and trace the relevant path backward through `8b2672d`, `38cbd30`, and their parents. The initial SDK commit `96bf707` is not a causal attribution merely because it contains unrelated known defects.
- For each candidate, make a minimal reversible source patch in a disposable worktree, build the host and plugin together where ABI compatibility requires it, and run the identical hidden capture sequence.
- Use at least one same-pose current/candidate pair. Compare the same face ROI and relevant per-draw artifacts. A candidate is causally implicated only if its parent/commit pair changes the reported feature repeatably and the code diff explains that change.
- If historical revisions cannot build or launch, record the exact compatibility/build boundary and test a minimal backport/revert of only the candidate hunk on the current SDK. Do not call unrelated full-revision differences a commit-level result.
- Stop testing a hypothesis after two targeted experiments fail to distinguish it; move to the next evidence-backed candidate.

### 5. Validate any proposed fix separately

If a candidate is confirmed, prepare the smallest fix and validate it against the original parent/current baselines. Require a successful build, authentic same-pose guest capture, correct nose and eye appearance across at least one open/closed-eye sample, and no demonstrated regression to startup/gameplay rendering. Do not retain a speculative visual workaround.

## Acceptance criteria

The investigation is complete only when the final evidence packet includes:

1. Exact introducing commit and parent (or an explicit conclusion that exact attribution remains unresolved).
2. A source-level mechanism tied to Ben's captured draw and visible pixels.
3. Reproducible, matched authentic captures and their hashes/paths.
4. A/B results for the candidate and its parent, including unsuccessful candidates and their limitations.
5. Confirmation that SDK/main worktrees were restored and existing user changes preserved.

“The symptom occurs in ReXGlue,” “a suspicious SDK bug exists,” “the build passes,” or “the face looks different from another angle” does not satisfy the causal acceptance criteria.

## Current best next experiment

**Update, 2026-10-26:** the earlier full-vector experiment measured 0% marked
surviving samples without fragment diagnostics and 77.0% with gradient-only
diagnostics in its 1× ROI. A later component-wise mode-20 capture found
174/544 marked jacket samples with storage diagnostics disabled and 371/544
with diagnostics enabled. A separate synthetic 2× carrier using the captured
translated shader produced 165/2,709 component markers with no failed lanes
and 1,401/2,031 with quad-fail; tested 1× cases were zero. These results
supersede a broad claim that storage diagnostics are required for the
signature, but they do not establish gameplay behavior or connect the marker
to the visible hatching. Instrumented LOD statistics remain unsuitable to
justify a normal-rendering derivative/mip fix. The hatching remains open;
locate the first discontinuous sampling/output/write stage in the affected
game draw before selecting a renderer fix. See
[`ben-quad-partner-followup-20261026.md`](ben-quad-partner-followup-20261026.md)
for the sample counts and evidence limits.

The latest reduction reproduces the same per-sample marker pattern with one
coarse derivative pair and no texture samples. Zeroing only the offset
numerator on that positive module left all six RGBA/coverage maps unchanged;
restoring it also matched baseline exactly. The nonzero offset is therefore
not required in this fixture, while arithmetic topology and compiler
interactions remain open.

Removing either Float32 execution mode or both on the positive baseline also
left all six per-sample RGBA/coverage maps unchanged in the 24-case matrix.
Capabilities were retained, so this does not establish an opposite hardware
precision mode or remove every possible compilation difference.

The same-host direct-UV shader comparison is now complete: both direct
variants have zero markers while retaining exact baseline coverage. The next
expression matrix narrows this further: substituting raw interpolator
components for the positive zero-offset module's shared computed UV removes
all markers; bypassing unit scaling alone retains baseline bytes exactly.
Only two UV-vector operand words change in the raw-UV variant.

The 30-case routing matrix is complete. Computed derivative inputs retain
the exact baseline marker maps even with raw comparison coordinates; raw
derivative inputs eliminate all markers even with computed comparison
coordinates. All coverage/alpha maps match, and the shared-construction
insertion control matches baseline bytes. Sensitivity is localized to the
derivative input expression in this fixture, but numerical gradient
divergence and a renderer defect remain unproven.

Next preserve marker attachment 0 while exporting exact float bits for raw
and computed UV and X/Y derivatives through integer diagnostic attachments.
The diagnostic marker/coverage map must first match its uninstrumented
counterpart before interpreting values. Retain the same-sample invocation
mapping and instrumentation caveats. See the follow-up for independent Terra
verification and the precise binary edits.

Keep skinning, UV interpolation, tf4, deferred arithmetic and resolves closed
unless new evidence contradicts their existing measurements. A renderer fix
still requires a specific reproduced host condition, confirmed Xenos
semantics, restored valid partner values, regression coverage, and the user's
visual acceptance.
