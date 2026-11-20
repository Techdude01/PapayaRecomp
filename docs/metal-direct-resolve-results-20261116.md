# Direct single-sample color resolve: implementation and verification

## Verdict

The candidate is implemented, passes the native Metal offline gate and completed a clean saved-trace native-1440p/180 Hz replay. The verification initially left it off. After reviewing the native-1440p gameplay capture, the user explicitly accepted the result and requested default enablement: `native_metal_direct_single_color_resolve=true`. The tail improves substantially against the latest saved control, but the transition-relative window regresses slightly and unrelated CPU scopes shift materially. A stable overall performance gain attributable to this kernel is not established. Default enablement is the user’s explicit decision; historical performance controls remain unchanged.

The earlier ff3039 candidate overlapped the user's other game and is explicitly excluded from performance acceptance. It is preserved with performance-contamination.json. No extra trace or control rerun was performed after the user resumed.

## Change and scope

`ResolveColorGpu` now has an optional direct single-sample RGBA8 kernel. A single-sample source is already quantized to RGBA8. The candidate writes its normalized color directly into the retained RGBA8 sampling texture, preserving red/blue swap. It performs integer packing/endian conversion only for the representative host texels scattered into original guest-resolution RAM. At scale 2, this avoids redundant packing for three quarters of host pixels and removes the explicit quantize/divide round trip for the retained texture. All required guest writebacks remain. Multisample resolves retain the original selected-sample/average path.

Pipeline identity includes device, multisampling and direct-path selection. The switch is init-only in the app and independently selectable in offline tests. A frame counter, direct_single_color_resolves, proves activation. No guest logic, MSAA count, alpha test, discard, depth behavior, attachment format or memory write-watch policy changed.

Changed runtime files: native_metal_color_ops.{h,mm}, native_metal_guest.{h,mm}, native_metal_timing.h, cosmic_destruct_app.h. Test changes: native-metal-color-test.mm and native-metal-resolve-sampling-test.mm. Profile: metal-native-1440p-direct-resolve.

The shader translator was inspected: it already selects the pinned SDK's conditional early-depth hint when shader and coverage behavior allow it. Forcing early depth globally would not be a supported optimization. The remaining dominant full-resolution fragment groups require timed shader/state identification before a rendering change.

## Offline evidence

- Exhaustive single-sample parity covers all 256 UNORM8 channel values in distinct patterns, 1x/2x rendering, red/blue swaps, endian 0/2, nonzero source/destination offsets, untouched host pixels, and complete guest-buffer guards. Candidate equals legacy and an independent expected byte pattern.
- Existing multisample selected-sample/average cases are exercised with the switch both ways, confirming conservative fallback.
- Native gate: 14/14 suites passed, including native-2x alternating-pixel detail and authentic executor replay. Exact commands/arguments/results: out/metal-next-gpu-targets-20261116/gate/results.json.
- App build passed. Runner tests: 58 passed. git diff --check clean.
- Isolated GPU diagnostic: eight alternating legacy/candidate batch pairs, each containing 24 resolves at 2560x1440 with authentic tiled guest offsets. Excluding warmup pair, mean per-resolve envelope 0.571960 -> 0.521497 ms (~8.8% reduction); medians 0.556514 -> 0.514326 ms. Samples vary, and this diagnostic does not establish gameplay throughput or whole-frame savings. CSV: resolve-benchmark/resolve-gpu-pairs.csv. No default change is justified by this diagnostic alone.

## Clean saved-baseline comparison

Control: out/runs/20261116T131501Z-metal-native-1440p-180-verification-3dbcf9.
Candidate: out/runs/20261117T005437Z-metal-native-1440p-direct-resolve-8a6dc2.

Both valid_capture=true; same trace SHA-256 acf46fa627ee231dd0f76bc6f9bc1f32d1145a1fc114019dbd97d0921d18f325, scale 2, requested refresh 180, same guest MSAA and no tracing. This is a saved-baseline comparison with a new source/build and explicit candidate switch, not a same-build paired experiment. System workload/thermal/clock conditions across saved runs are not proved identical.

| Final 100 complete intervals | Control | Candidate |
| --- | ---: | ---: |
| Guest frame range | 9860–9959 | 9860–9959 |
| Mean interval | 13.1997 ms | 10.3530 ms |
| Reciprocal mean guest interval | 75.76 FPS | 96.59 FPS |
| Draw CPU inclusive | 3.4453 ms | 3.7024 ms |
| Resolve CPU inclusive | 0.5540 ms | 0.6807 ms |
| CPU GPU wait | 5.6457 ms | 1.4710 ms |
| Outside executor | 3.3545 ms | 4.2820 ms |
| Draws/frame | 286.55 | 286.69 |
| Primitives/frame | 96571.04 | 96576.08 |
| Direct resolve calls/frame | 0 | 11 |
| Recurring decode/upload bytes | 0 / 0 | 0 / 0 |
| Pending GPU fallback syncs | 0 | 0 |

Tail improvement is 2.8467 ms, exceeding the numerical >=1 ms threshold, but it does not establish the feature's stable causal gain: draw/resolve CPU costs and outside-executor time move unfavorably, while most of the interval change is GPU wait. Shader/workload/clock differences remain possible. Do not advertise a 27.5% kernel-caused FPS gain from this table.

Alignment cross-check: first 30 consecutive frames with >=230 draws defines heavy-scene entry. At +41..+140, control is 9.2421 ms / 108.20 FPS and candidate 9.5507 ms / 104.70 FPS, with ~288.5 draws/frame in both. This ~0.309 ms regression contradicts a blanket speedup claim.

Original-submission GPU summary over the candidate tail finds 99 matching completed executor buffers: 19.546 ms mean envelope, 10.578 ms completion spacing and 91/98 adjacent overlaps. This remains overlapping-buffer timing, not exclusive GPU work or display FPS. Full corrected results: clean-candidate-summary.json; comparison calculations: clean-comparison.json.

## Presentation and limits

Title/menu, gameplay-first and gameplay-later phase captures all exist with exit 0. Gross inspection of gameplay-later finds actual scene content, not solid black/pink output. Fine rendering acceptance is the user's decision. Capture: candidate diagnostics/gameplay-later.png. Native internal targets remain 2560x1440; the drawable shown by the HUD is the actual client size and may differ.

The user visually accepted candidate 8a6dc2 and explicitly requested default enablement ("lgtm quickw rite doc an denable"). The application default is now enabled, with `--native_metal_direct_single_color_resolve=false` retained as the compatibility/measurement override. Performance attribution remains inconclusive; no additional run is claimed for this default-only change. Next rendering investigation should attach exact shader hashes/canonical variants and alpha/discard/depth state to the expensive full-resolution draw groups before selecting a shader or early-depth change. Partial clears also cannot be replaced by whole-attachment clears without proving coverage and preservation semantics.

## Default enablement verification

Only the application cvar default changed after visual acceptance. Existing 14-suite correctness evidence and candidate 8a6dc2 already exercise the enabled implementation. The app rebuild and `tools/package-app` both passed; the application bundle contains the new default. `git diff --check` is clean. No additional game launch is claimed. Future optimization comparisons must preserve the enabled configuration; 8a6dc2 is the saved enabled-run reference, with the mixed-window limitations above retained.
