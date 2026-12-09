# Priority 7 Specification: High-Draw CPU Optimization (Amazon 1,500-Draw Path)

- **Status:** Ready for Implementation (Design Decisions Locked)
- **Base Commit:** `main` at `67db280` (Post-Priority 6 Direct MSL + Priority 3+5)
- **Primary Target:** `cosmic_destruct` (*Ben 10: Cosmic Destruction*) — Amazon (~1,512 draws/frame) and Level 1 heavy combat (~493 draws/frame) at 1440p Standalone Native Metal

---

## 1. Problem Statement & Baseline Evidence

With Direct MSL + Priority 3+5 landed on `main` (`67db280`), GPU frame time on the 493-draw 1440p heavy combat scene dropped from `17.86 ms` to **`5.19 ms`** (`-70.9%`), putting Level 1 inside the `5.56 ms` (`180 Hz`) GPU budget.

However, in Amazon's heaviest area (~1,512 draws/frame, ~3× Level 1's draw count), frame rate drops to **`114–126 FPS`** (`7.9–8.7 ms/frame`, `coalesced = 0`) because per-draw CPU encoding scales linearly with draw count (`~3.13 µs/draw` -> **`~4.75 ms/frame`** in `ExecuteDraw` alone at 1,512 draws):

| Hot Category in `ExecuteDraw` (`src/native_metal_draw.mm`) | Measured @ 493 draws | Scaled @ 1,512 draws | Root Cause |
|---|---:|---:|---|
| `resource_residency_bind` | `0.304 ms` | `~0.93 ms` | Unconditional `setVertexBytes(768)` + `setFragmentBytes(768)`, zero texture/sampler bind dedup, redundant `setVertexBytes(sys)`/`setFragmentBytes(sys)` |
| `vertex_copy` | `0.306 ms` | `~0.94 ms` | `XXH3_64bits` hashed eagerly even on single-use buffers + `std::unordered_map` per-slot lookup + full `XXH3` rehash on static world geometry |
| `metal_state_draw_encoding` | `0.145 ms` | `~0.45 ms` | Unconditional `[enc setBlendColorRed:...]` (dedup guard missing at `L3380`), per-draw `pack()` `memset` before overwrite |
| `texture_lookup_verification` | `0.152 ms` | `~0.47 ms` | Repeated `s_dxt_fast` / `load_texture_fetch` work when consecutive draws bind the exact same fetch constant |
| `draw_system_viewport_setup` + `draw_executor_setup` | `0.083 ms` | `~0.25 ms` | Re-evaluating `GetHostViewport` / `GetScissor` / `MSLSystemConstants` when viewport/scissor registers are unchanged |
| **Total `ExecuteDraw` (`cpu_draw`)** | **`1.545 ms`** | **`~4.75 ms`** | Target: **`<= 1.10 ms`** @ 493 draws (`<= 3.4 ms` @ 1,512 draws, `-25%` to `-30%` CPU draw) |

---

## 2. Locked Design Decisions (Do Not Deviate)

Execute these **5 self-contained workstreams** in order. Every design choice below is final — do not introduce alternative architectures, `mprotect` write-watches on dynamic vertex buffers, background threads, or new external dependencies.

### Workstream 1 — Compact Fetch Uploads & Eliminate Unused Fragment `[[buffer(3)]]` (`fetches`)

**Problem:** Today (`src/native_metal_draw.mm:3250-3310`), every draw copies 768 bytes into `fetches_local`, calls `[enc setVertexBytes:fetches_local length:768 atIndex:3]`, and on every textured draw ALSO calls `[enc setFragmentBytes:fetches_local length:768 atIndex:3]`. At 1,512 draws/frame that is `~2.3 MB/frame` of inline command-buffer copies.

**Exact Decision:**
1. **In `MSLShader` & `MSLShaderTranslator` (`src/native_metal_msl_translator.h/.cpp`):**
   - Track two static metadata fields during translation:
     - `bool uses_fetch_constants_ = false;` — set `true` ONLY when emitted MSL actually indexes `fetches[...]` (i.e., `vfetch`, or `tfetch` with `unnormalized_coordinates`, non-zero `offset_x/y/z`, `kGetTextureWeights`, `kGetTextureComputedLOD`).
     - `uint32_t max_vertex_fetch_slot_ = 0;` — highest vertex fetch constant index (`0..95`) referenced by `vfetch` (`UINT32_MAX` if none).
   - **Move `exp_adjust` out of `fetches[fc*6+3]` in PS:**
     - Add `int8_t texture_exp_adjust[32]` (packed as `uint32_t texture_exp_adjust[8]` — 1 signed byte per texture slot `0..31`, **32 bytes**, bringing `MSLSystemConstants` from `304 B` to **`336 B`**, still 16-byte aligned; update `static_assert(sizeof(MSLSystemConstants) == 336)` and bump `kMslTranslatorVersion = 4`).
     - In `ProcessTextureFetchInstruction`, read `exp_adjust` from `sys.texture_exp_adjust[fc >> 2]` instead of `fetches[fc * 6u + 3u]`.
     - Result: **>98% of fragment shaders never touch `fetches[...]` at all** (`ps_uses_fetch_constants == false`).
   - Only emit `constant uint* fetches [[buffer(3)]]` in the MSL function signature when `uses_fetch_constants_ == true` (or keep it in signature and simply skip `[enc setFragmentBytes:... atIndex:3]` when `!shaders.pixel_uses_fetches`, since Metal ignores unbound unused buffer arguments — **Decision: skip the `setFragmentBytes` call using `bool pixel_uses_fetches` / `uint32_t max_vertex_fetch_slot` in `TranslatedPair`** so MSL signatures stay uniform).
2. **In `TranslatedPair` (`src/native_metal_shader.h`, `src/native_metal_shader.cpp`):**
   - Add `bool pixel_uses_fetches = false;` and `uint32_t vertex_fetches_bytes = 0;` (computed as `align16((max_vfetch_slot + 1) * 8)` when vertex stage uses only `vfetch`, or `768` if vertex stage also uses `tfetch` with `fetches[...]`).
3. **In `ExecuteDraw` (`src/native_metal_draw.mm:3250-3315`):**
   - For VS: only `memcpy` and `setVertexBytes` **`shaders.vertex_fetches_bytes`** (typically `16–64 B` instead of `768 B`!). Only relocate `active_vertex_slots` within that range.
   - For PS: call `[enc setFragmentBytes:fetches_local length:768 atIndex:3]` **ONLY** when `shaders.pixel_uses_fetches` is `true` (and copy `regs[SHADER_CONSTANT_FETCH_00_0]` only then).

---

### Workstream 2 — Encoder State Deduplication (`EncoderState`) for Textures, Samplers, Blend Color & System Constants

**Problem:** In `src/native_metal_draw.mm:3270-3385`:
- `[enc setBlendColorRed:br green:bg blue:bb alpha:ba]` at `L3380` is missing its `if (!can_dedup || !es.has_blend_color || ...)` guard.
- `[enc setFragmentTexture:atIndex:]`, `[enc setFragmentSamplerState:atIndex:]`, `[enc setVertexTexture:atIndex:]`, and `[enc setVertexSamplerState:atIndex:]` have zero deduplication.
- `pack()` at `L3012` calls `std::memset(p, 0, 16 * std::max(1u, m.float_count))` before immediately overwriting every single float4 slot.

**Exact Decision:**
1. **In `SubmissionBatch::EncoderState` (`src/native_metal_submission.h:180-235`):**
   - Add raw non-owning pointer caches (cleared in `Reset()` — safe because textures/samplers stay alive for the command buffer via cache retention / `resolved_owners`):
     ```cpp
     std::array<const void*, 32> bound_ps_textures{};
     std::array<const void*, 16> bound_ps_samplers{};
     std::array<const void*, 32> bound_vs_textures{};
     std::array<const void*, 16> bound_vs_samplers{};
     uint64_t bound_vs_sys_hash = 0;
     uint64_t bound_ps_sys_hash = 0;
     bool has_vs_sys_hash = false;
     bool has_ps_sys_hash = false;
     ```
   - Reset all arrays (`fill(nullptr)`) and `has_*_sys_hash = false` inside `EncoderState::Reset()`.
2. **In `ExecuteDraw` (`src/native_metal_draw.mm`):**
   - **Fix `setBlendColorRed:` guard (`L3380`):** Only call `[enc setBlendColorRed:...]` when `!can_dedup || !es.has_blend_color || es.blend_color.{r,g,b,a} != {br,bg,bb,ba}`.
   - **Deduplicate texture & sampler binds (`L3275-3325`):** Compare `(__bridge const void*)tex != es.bound_ps_textures[idx]` before calling `[enc setFragmentTexture:tex atIndex:idx]` (and same for VS textures, PS samplers, VS samplers). Track skipped binds if useful, zero extra allocations.
   - **Deduplicate `setVertexBytes` / `setFragmentBytes` for `[[buffer(0)]]` (`MSLSystemConstants`):** Hash `msl_vs_sys` / `msl_ps_sys` with `XXH3_64bits(&sys, sizeof(sys))` (336 B takes ~15 ns in NEON); skip `setVertexBytes(..., atIndex:0)` / `setFragmentBytes(..., atIndex:0)` when `can_dedup && es.has_*_sys_hash && hash == es.bound_*_sys_hash`.
   - **Remove redundant `std::memset` in `pack()` (`L3012`):** Only `memset(p, 0, 16)` when `m.float_count == 0`; when `m.float_count > 0`, the `float_bitmap` loop writes all `m.float_count * 16` bytes directly.

---

### Workstream 3 — Zero-Overhead `vertex_copy` Deduplication (`src/native_metal_draw.mm:3047-3089`)

**Problem:** Every draw hashes every active vertex stream with `XXH3_64bits(source + address, bytes)` even on first upload, and performs a `std::unordered_map` hash lookup on every slot. At 1,512 draws/frame this costs `~0.94 ms`.

**Exact Decision (NO `mprotect` on dynamic vertex buffers!):**
1. **Do NOT arm OS `mprotect` write-watch on vertex buffers.** Xbox 360 games stream dynamic UI/particle/skinned vertices every frame into ring memory; arming page faults on them causes severe kernel trap storms.
2. **Two concrete, zero-trap optimizations on `vertex_upload_offsets`:**
   - **Flat open-addressed table per batch (`SubmissionBatch`):** Replace `std::unordered_map<uint64_t, VertexUploadEntry>` with a fixed-size open-addressed power-of-2 array (e.g., `1024` entries with a `uint32_t generation` stamp so `Flush()` clears it in **O(1)** via `++vertex_upload_gen` instead of `unordered_map::clear()` freeing/walking buckets!).
   - **Lazy `XXH3` hashing (hash only on reuse, never on first upload):**
     - On **first** encounter of `(address, bytes)` in the batch (when `!has_inline_overlay`): copy to the ring, store `{key, offset, hash = 0, hash_computed = false, gen}` — **skip `XXH3_64bits` completely**!
     - On **second** encounter of `(address, bytes)`: compute `vhash = XXH3_64bits(source + address, bytes)` and compare against `XXH3_64bits(destination + entry.offset, bytes)` (computed once and cached into `entry.hash, entry.hash_computed = true`!). On **3rd+ encounter**, compare `vhash == entry.hash` directly.
     - Result: single-use dynamic vertex buffers pay **zero** `XXH3` cost; reused static vertex buffers pay zero `XXH3` on draw #1 and hit the flat L1-resident open-addressed table in O(1) on draws #2..N.

---

### Workstream 4 — Viewport / Scissor / Register Fast-Path Cache (`src/native_metal_draw.mm:2935-3011`)

**Problem:** `GetHostViewport()` and `GetScissor()` decode ~14 Xenos registers and run floating-point viewport math on every draw even when `PA_CL_VPORT_*`, `PA_SC_WINDOW_SCISSOR_*`, `PA_CL_VTE_CNTL`, `RB_DEPTHCONTROL`, and `render_scale` are identical to the previous draw in the same render pass (true for >95% of consecutive world draws in Amazon).

**Exact Decision:**
1. Add a small `thread_local` last-draw viewport/scissor cache in `ExecuteDraw` keyed by the exact raw `uint32_t` register values read by `GetHostViewport` and `GetScissor`:
   - `PA_CL_VPORT_XSCALE`, `PA_CL_VPORT_XOFFSET`, `PA_CL_VPORT_YSCALE`, `PA_CL_VPORT_YOFFSET`, `PA_CL_VPORT_ZSCALE`, `PA_CL_VPORT_ZOFFSET`, `PA_CL_VTE_CNTL`, `PA_SC_WINDOW_OFFSET`, `PA_SC_WINDOW_SCISSOR_TL`, `PA_SC_WINDOW_SCISSOR_BR`, `PA_SC_SCREEN_SCISSOR_TL`, `PA_SC_SCREEN_SCISSOR_BR`, `RB_DEPTHCONTROL`, `render_scale`, `shaders.pixel_writes_depth`, `bound_w`, `bound_h`.
2. When all keys match the previous draw (and `!UpscaleAuditState::Enabled()`), reuse cached `vp` and `sc` directly, skipping `GetHostViewport`, `GetScissor`, and `rs.Rectangle`.
3. Never cache temporal jitter offsets into `vp` (keep the existing `temporal_enabled` jitter addition on `sys.ndc_offset` after lookup).

---

### Workstream 5 — Per-Draw Texture Fetch Fast-Path (`src/native_metal_draw.mm`)

**Problem:** When consecutive draws in Amazon sample the same texture fetch constant (e.g., lightmap, environment/shadow map, or shared foliage/rock atlas), `load_texture_fetch` still re-runs `GetTextureFetch`, `s_dxt_fast` hash, and `ResolvedTexture` scans on every draw.

**Exact Decision:**
1. Add a 32-slot batch-local direct-mapped cache in `SubmissionBatch` (indexed by `fetch_idx & 31`, cleared via `uint32_t tex_fast_gen` on `InvalidateTextureCacheRange` / `Flush()` / `ResolveColor` / `ResolveDepth`!):
   - Entry stores `{uint64_t raw_fetch[3] (6 dwords), uint32_t gen, bool hd_replaced, __unsafe_unretained id<MTLTexture> view}`.
   - On `load_texture_fetch(fetch_idx)` when `!debug_evidence && !planar && active_submission`: compare the 6 raw dwords + `gen` (plus `s_tex_cache_epoch`). On hit, immediately return `view` in ~5 ns without touching `s_dxt_fast`, `s_tex_cache_mutex`, or `resolved` vector scans!
   - **Critical Invariant:** Increment `s_tex_cache_epoch` (already incremented on `ClearTextureCache()` and `InvalidateTextureCacheRange()` — verify `InvalidateTextureCacheRange()` increments it!) AND bump `active_submission->tex_fast_gen` whenever a resolved texture is updated (`ResolveColor` / `ResolveDepth`), so resolved render targets are NEVER stale!

---

## 3. Explicit Non-Goals & Guardrails

- **No guest logic changes or draw skipping:** Every draw, vertex attribute, texture sample, and render state must remain bit-for-bit faithful (`AGENTS.md`).
- **No `mprotect` / page-fault write-watch on vertex buffers.**
- **No changes to `MTLBinaryArchive` format beyond bumping `kMslTranslatorVersion` to `4`** (triggered by adding `texture_exp_adjust[8]` to `MSLSystemConstants`).
- **No new settings or launcher UI changes** (keep everything always-on and zero-config).
- **No `tools/package-papaya` until all unit tests and A/B benchmarks pass.**

---

## 4. Verification & Acceptance Gate

Codex MUST verify every step on real Apple Silicon Metal hardware (`BypassSandbox: true` for Metal GPU binaries and packaging per `AGENTS.md`):

1. **Unit & Corpus Tests:**
   - Build & run `msl_shader_translator_test` (`64/64` pairs translated, `64/64` PSOs linked, `0` failures).
   - Build & run `product_settings_test` (all settings contracts pass).
2. **Matched Heavy Gameplay Benchmark (`heavy-scene-title-hold/input.trace` to frame `10800`):**
   - Measure median `cpu_draw` (`>= 200` draws/frame, `med_draws = 493`) against `main` (`67db280`) baseline (`1.545 ms`):
     - **Accept Gate:** `cpu_draw` drops by **`>= 20%`** (`<= 1.24 ms` @ 493 draws), `resource_residency_bind` drops by **`>= 25%`**, `vertex_copy` drops by **`>= 20%`**, and `gpu_env_ms` remains **`<= baseline`** (`~5.2 ms`).
3. **Amazon Trace Verification (`out/run-inputs/amazon/input.trace`):**
   - Run `cosmic_destruct` on `out/run-inputs/amazon/input.trace` with `--native_metal.timing_trace=true` (both before and after, or on `67db280` vs candidate) to confirm direct `cpu_draw` reduction and higher FPS on ~1,500-draw Amazon frames.
   - Verify visual output with `./tools/crop-inspect` (`PASS`, `0%` magenta, non-black) and inspect captured PNGs for any stale-texture or stale-vertex artifacts.
4. **Package:**
   - Rebuild `cosmic_destruct` and `papaya`, then run `./tools/package-papaya` to update `/Applications/Papaya.app`.
