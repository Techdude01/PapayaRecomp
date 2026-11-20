# Native 1440p at 180 Hz: preflight and remaining costs

## Current limitation

True native 2560x1440 scene rendering is not implemented in the current native
Metal executor. No new game was launched: setting the runner's scale=2 would
not perform the requested native-resolution experiment.

Source evidence:

- src/native_metal_guest.mm, Target: attachment width/height are taken directly
  from TiledSurface's guest logical extent. TiledSurface expands to the tile
  union, not an output/render scale.
- src/native_metal_draw.mm calls GetHostViewportInfo with scale arguments 1,1
  in both regular and stencil-only paths, and derives unscaled scissor state.
- NativeX's resolution-scale implementation lives in its own device/target path
  in external/nativex/NativeXRenderer/src/renderer.cpp. The native Metal external
  executor bypasses that host rendering implementation.
- Existing 2560-wide window captures represent output composition, not proof
  the scene was rasterized at 2560x1440. Saved Metal depth traces show 1280x720.

The most recent completed 180 Hz experiment therefore remains a 1x guest scene
render with scaled presentation: out/runs/20261116T040341Z-metal-edram-180-verification-91a0df.

## Implementation required before a truthful native-1440p run

1. Add an explicit Metal render-scale seam, reusing pinned SDK/NativeX scale
   helpers where compatible. Keep logical guest dimensions/pitches separate from
   host attachment dimensions. Wire the existing runner setting rather than a
   silently ineffective second setting.
2. Scale viewport/scissor, clears, tiled draw-window adjustments, shader system
   constants and position-dependent behavior consistently in regular and
   stencil-only paths. Preserve guest EDRAM authority in guest coordinates;
   do not feed scaled host dimensions into physical-word tracking.
3. Keep GPU-resident color/depth resolve textures at defined host resolution
   while preserving exact guest-resolution RAM writeback and selected sample/
   quantization semantics. Define the downsample/mapping rule and independently
   test it; scaling is not just allocating larger textures. Handle logical crops,
   normalized UVs, depth sampling and CPU invalidation across both representations.
4. Presentation must consume the scaled GPU source without unintended second
   scaling or replacing it with a 720p source. Log scene and drawable extents
   separately, retaining guest MSAA and same-queue ordering.
5. Offline tests must cover 1x parity and actual 2x raster coverage, nonzero
   viewports/scissors, partial clears/resolves, explicit tiled rectangles, depth/
   stencil, guest-memory writeback and CPU alias changes. The later single
   replay must prove 2560x1440 raster attachments in trace/census, not just PNG
   dimensions or a requested cvar.

Do not substitute NativeX single-sample behavior, remove RAM scatter, stretch
guest coordinates, or report an enlarged drawable as native rasterization.

## Remaining cost cuts using the completed 180 Hz run

Final 100 frames 11780–11879: ~286.63 draws/frame, 6.790 ms interval,
147.27 guest FPS, valid_capture=true. Same saved trace/binaries as the preceding
120 Hz run. Approximately 1.235 ms interval reduction remains to reach 180 FPS
at this workload, before increasing render resolution.

| Cost | Mean ms | Interpretation |
|---|---:|---|
| Draw CPU | 3.129 | Inclusive parent |
| Outside executor | 2.951 | Elapsed residual; may include guest/pacing/scheduling |
| Resolve CPU | 0.458 | Inclusive parent |
| Clear CPU | 0.114 | Inclusive parent |
| Texture hash | 0.664 | Draw child; ~9.97 MB over ~120.63 hash calls/frame |
| Texture lookup parent | 0.798 | Includes hashing; do not add again |
| Resource residency/binding | 0.429 | Draw child |
| Shader translation/cache parent | 0.352 | Includes cache-lookup child ~0.237 ms |
| Vertex copy | 0.282 | Draw child |
| EDRAM authority updates | 0.222 | Cross-parent child, already reduced |

Priority order for CPU investigation: identify outside-executor stacks/pacing;
measure avoidable texture verification only where write observation is complete;
reduce redundant residency/state work within the same encoder; reduce shader
cache pre-work and vertex copies if profiling justifies them. Keep conservative
hashing for unobserved guest stores and retain resource lifetime/residency.
Index conversion (~0.075 ms) and further EDRAM work are smaller targets now.

GPU follow-up from the previous combined trace: scene fragment work, especially
1280x720 2x MSAA passes, followed by full-resolution color resolves. Presentation
also has a separate measurable GPU cost. Existing GPU buffer elapsed durations
overlap CPU and exclude separate presentation; they are not a hardware FPS
ceiling. Four times the raster pixel count at 1440p can change the bottleneck,
so no current cost table establishes native-1440p FPS or per-target savings.


## Implementation follow-up

Fixed 2x support and offline tests are now implemented; see [implementation report](metal-native-1440p-implementation-20261116.md). The readiness assessment above is historical. Live 2x verification remains pending.
