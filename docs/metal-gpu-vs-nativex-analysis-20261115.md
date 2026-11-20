# Native Metal GPU work versus NativeX: source and saved-run analysis

## Conclusion

There are concrete differences beyond the CPU bookkeeping being optimized:
native Metal retains guest MSAA, immediately encodes resolves with tiled RAM
writeback, and uses conservative render-pass load/store behavior. NativeX uses
single-sample host attachments, deferred full clears, and several resolve
elimination/ownership optimizations. These differences justify GPU investigation;
the existing artifacts do not attribute milliseconds to individual passes.

This analysis made no renderer edits and launched no game. It is independent of
the ongoing Carbon/Gemini CPU patch work.

## What is actually measured

Metal run: out/runs/20261115T190224Z-metal-resolve-verification-5361d8.
Final 100 completed frames 7580–7679:

- 12.4469 ms mean interval, ~285.51 draws/frame.
- 9.5509 ms guest command-buffer GPU timestamp duration, one timestamped buffer
  per frame on average. This is elapsed command-buffer time, not measured sum
  of shader busy time or per-pass GPU costs.
- Approximately 96,534 primitives and 281,528 indices/frame (instrumented counts).
- 16 resolves/frame, 8 clear commands/frame. These are command counts, not a
  measured census of render/compute encoders or pass breaks.
- Zero recurring guest CPU decode/upload and no synchronous flushes in this
  window. Eliminating CPU upload did not eliminate GPU texture/RAM transfers.

Important accounting gap: src/native_metal_backend.mm:513 submits presentation
in a separate command buffer on the same borrowed queue used by GuestExecutor
(src/cosmic_destruct_app.h:269). The executor timestamps in
src/native_metal_submission.h:49,69 account for its own submissions, not this
separate presentation buffer. Presentation scales and gamma-corrects into the
drawable; src/native_metal_backend.mm:484–496 performs four corrected texture
reads with LUT accesses per output fragment. Thus 9.55 ms is not an exhaustive
measurement of GPU work for a displayed frame, and 1000/9.55 is not a reliable
hard presentation FPS ceiling. It also need not be pure GPU active time.

Saved NativeX reference inspected:
out/runs/20261113T032200Z-amazon-next-aa-vertex-combo-180-f4a90a.
Its summary mean is 9.4337 ms (~106 FPS), with a configured 180 Hz guest mode;
the filename/cap does not establish 180 FPS achieved in that saved window.
This does not rule out the user's faster observations in other scenes/runs.
Its runtime TOML says scale 1, but actual resolve logs at frame 8700 show
2560x1440 host scene targets for 1280x720 guest textures, and a 2048-square
shadow map. Metal's depth trace shows 1280x720, 2 samples. Recorded configuration
alone is insufficient to match the actual GPU workload. The saved pair is not
a controlled backend benchmark. Current NativeX source may also postdate that
saved binary; historical logs are labeled separately from current capabilities.

## Ranked mechanisms to investigate

### 1. MSAA and attachment bandwidth: demonstrated workload difference

NativeX RenderTargets::Get explicitly sets desc.SampleCount = 1 regardless of
guest samples (external/nativex/NativeXRenderer/src/targets.cpp:242–244). It uses
its own antialiasing path. Saved NativeX resolve logs confirm samples=1.
Metal Target sets sampleCount=s.samples() (src/native_metal_guest.mm:741), and
the actual 0x0e8e8000 source trace confirms 2 samples at 1280x720.

This changes raster coverage, depth/stencil sample storage and resolve reads;
it does not prove fragment shader invocations or total cost double. NativeX's
larger historical render extent can offset/reverse a simple pixel-count argument.
Measure actual target dimensions/sample counts per pass, sample tests and
fragment work. Do not disable required guest MSAA as an equivalent optimization.
Any approximate single-sample quality mode would be a separate user decision.

### 2. Pass boundaries and full attachment loads/stores: strong candidate

Metal keeps consecutive draws in the same encoder when attachment pointers
match (src/native_metal_draw.mm:1356); it does NOT create one encoder per draw.
However BatchCommand without keep_render ends the encoder
(src/native_metal_submission.h:92–94). Color and depth resolve compute passes,
FillRect and logical crop blits use this boundary. Reopened draw encoders use
Load/Store on color, depth and stencil (src/native_metal_draw.mm:1362–1368).
FillRect also uses Load/Store and closes its own pass.

NativeX defers full clears until target use, permitting the clear and subsequent
draws to share a pass (renderer.cpp:1264–1314 and targets.cpp:29–56). Metal
full clears use a separate clear encoder; rectangular clears use FillRect.

Prediction: encoder census will show boundaries around resolves/clears with
large attachments repeatedly preserved. First safe optimization candidate is
recognizing a truly whole-attachment clear and carrying it to the next draw's
loadAction=Clear, while materializing before any read/resolve and preserving
depth/stencil masks and alias order. The run's eight RectClear calls do not
establish that all eight qualify as whole clears. No unconditional DontCare,
memoryless conversion, or pass merging across real read dependencies.

### 3. Resolve processing and dual output traffic: demonstrated extra work

Metal ResolveColorGpu reads source, quantizes, writes private sampling texture
AND tiled/endian guest RAM, reading an offset table per pixel
(src/native_metal_color_ops.mm:80–99). ResolveDepthGpu similarly reads
depth/stencil and writes guest words plus R32Float (depth_resolve.mm:90–106).
All 16 resolve commands reach encoding without a source-generation duplicate
or unused-destination-overwrite elimination layer.

NativeX's main resolve path is a host texture blit. Current source supports:

- Same-frame identical-source-generation resolve reuse (renderer.cpp:1488).
- Deferral and dropping an unread destination subsequently overwritten
  (renderer.cpp:1738–1782; eligibility is constrained).
- Ownership transfer for eligible clear-after-copy resolves (renderer.cpp:1688
  onward; this is gated, not universally enabled).
- Per-band coalescing under specific tiling/scaling conditions (1563 onward).

These are capabilities, not proof they eliminate many copies in this exact
Metal workload. Source changes between repeated resolves are meaningful: saved
NativeX frame-8700 logs show successive writes to the small 320x180 target with
different source-written generations. Same destination does not mean duplicate.

First measurement: resource/extent/sample/bytes census and source/destination
generation plus next-consumer census. Safest initial change is kernel efficiency
or proving identical-result reuse across no relevant writes. Lazy guest-RAM
writeback is a larger coherence design: CPU reads and aliases must see exact
guest bytes before consumption. Current write callbacks alone do not establish
safe interception of CPU reads. Do not remove the scatter simply because
NativeX uses resident textures.

### 4. Presentation has separate GPU work and weak timing coverage

The gamma/swizzle/scale presentation shader reads four neighbors and performs
LUT conversion before interpolation, preserving the current correction order.
It runs over the host drawable, larger than the guest image. Measure this
buffer separately and record displayed/coalesced/dropped presents. Do not count
guest cadence and displayed FPS interchangeably. Hardware bilinear filtering
with gamma applied afterward is not automatically equivalent.

This is a concrete measurement target; there is no evidence yet that it is the
dominant cost. The current CPU outside-executor scope cannot establish GPU
presentation duration.

### 5. Shader fragment/depth efficiency: unresolved, lower evidence

Metal shader translation already selects an early-depth hint when allowed
(src/native_metal_shader.cpp:109–110). Therefore 'enable early Z' is not a
source-supported blanket fix. Both paths translate guest shaders through
different host toolchains. Need pass/PSO attribution and actual shader metadata:
depth exports, discard, alpha coverage, fragment invocation counts and texture
pressure. No current saved artifact proves that Metal's shader codegen is the
dominant regression; avoid speculative rewrites of translated guest shaders.

## Minimum next GPU measurement

After the current CPU offline gate, collect one bounded diagnostic replay using
the existing trace and runner rather than mixing source changes into a trace.
No additional control run is needed for this source analysis.

Capture a short stable gameplay segment with:

1. Labeled render/compute/blit encoders: world/shadow/UI, color/depth resolves,
   clears, logical crops and presentation. Use Metal System Trace or supported
   per-pass GPU counters; CPU timers around encoding cannot substitute.
2. Number of pass starts and break reasons, attachment format/dimensions/samples,
   load/store actions and whether clear covers the full bound attachment.
3. Resolve source generation, rectangle/sample selection, destination generation,
   output pixel/byte count, and first consumer/overwrite.
4. Separate guest-buffer and presentation-buffer GPU durations, inter-buffer gaps,
   queue overlap and display submission rate. Do not add overlapping spans.
5. For the largest raster pass: primitives, fragments, depth rejection, shader
   depth writes/discard and memory traffic where counters are available.

Select one measured GPU target afterward. The first architectural candidates
are deferred full clears and avoided proven-redundant resolve work; retain
guest MSAA and full memory coherence unless an alternative is explicitly chosen.
