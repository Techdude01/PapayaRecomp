# Metal Present — guest-memory composition proven; positive display unproven

Follow-up: [initialized-draw validation and the first displayed black startup
frame](metal-unchanged-draw-20261113.md) resolve the sequence-16 blocker and prove
positive presentation. The report below preserves the earlier run's evidence.

Milestone 3 remains incomplete. The authentic first front buffer is read from
guest physical memory, composed and copied into a real CAMetalDrawable. GPU
completion and exact drawable readback are proven. **No complete displayed Metal
startup frame is claimed:** the drawable callback ran with `presentedTime = 0`.
The actual captured window is black, as is Vulkan's first startup image. Black
pixels alone do not prove presentation.

Final managed command-path evidence:
`out/runs/20261113T192409Z-metal-guest-startup-44b7da/`.
Explicit on-screen diagnostic:
`out/runs/20261113T192135Z-metal-guest-startup-visible-176711/`.
One nonbenchmark default-Vulkan regression:
`out/runs/20261113T192228Z-vulkan-default-regression-b5e44e/`.

## Plan verified before implementation

The previous plan correctly identified missing Present, but its abbreviated
`0x0F017000` header description hid the distinction that matters. The actual
six captured header words are `8A000002 EF017006 0059E4FF 00000C14 00000000
00000200`. The base is **CPU virtual `0xEF017000`**, not physical `0x0F017000`.
Neither the resolve packet nor the header was patched.

Pinned ReXGlue revision: `a716bdca44ef8210d930bc8f091fef2229ef9f00`.
Existing SDK modifications were preserved. Active NativeX source/provenance
remains under `external/nativex/`, at local base revision
`978391770e0e5664a7bc87e61d91ba4025a38b1a` plus its existing local changes;
no dependency source was changed. Exact
relevant implementation and generated-PPC hashes are in the final run's
`present-source-hashes.json`, alongside the runner's build identity and argv.

Verified trace:

1. Guest `sub_8248B2F0` receives the device in r3 and front texture object in r4.
   It preserves r4 in r28 and copies 24 bytes from `r28 + 28` to its local fetch
   (`generated/default/cosmic_destruct_recomp.26.cpp`, function starts at line
   20886). NativeX `OnEnter` saves that same r4 in `g_front_buffer`;
   `CapturePresent` reads the six words at object offset 28 after the guest
   function returns. The old hook log incorrectly called r4 `srcRect`; its label
   now says `frontTexture`. Present command `arguments` were zero in the old
   capture because NativeX does not copy `g_call.r` into that command; these
   zeros are not evidence of zero guest arguments.
2. The guest extracts the virtual base, format and dimensions from this local
   fetch and calls imported `VdSwap` (`.26.cpp`, lines 21262–21264).
   ReXGlue `src/kernel/xboxkrnl/xboxkrnl_video.cpp`, lines 458–515, explicitly
   treats this as a CPU texture header, calls `Memory::GetPhysicalAddress`, and
   emits the translated GPU fetch and swap dimensions.
3. ReXGlue `PhysicalHeap::GetPhysicalAddress` subtracts the physical view base;
   for the E0000000 view it adds `0x1000` (`src/system/xmemory.cpp`, line 2565).
   Thus `EF017000 -> 0F018000`. This is a defined view mapping, not an assumption
   that adjacent physical pages alias. Runtime Present calls that SDK API.
4. Active NativeX `internal::GpuAddress` independently uses
   `(address & 0x1FFFFFFF) + (((address >> 20) + 0x200) & 0x1000)`.
   `ExecuteResolve` keys its retained Vulkan texture by this translated header
   base; `PresentFrontBuffer` looks it up with the same function. Its oracle
   interpretation was left unchanged.
5. Guest Resolve `sub_82489AC8` loads the header base into r7, derives the
   E-view page term with `rlwinm` / `addi ...,512` / mask `0x1000`, masks the
   virtual base to 29 bits, and adds both plus the destination-coordinate term
   into r18 (`.104.cpp`, lines 20699–20754). NativeX captures the resulting
   `RB_COPY_DEST_BASE`, pitch and info from the scanned packet. The observed
   zero-origin front resolve packet is already physical `0F018000`.
   ReXGlue `graphics/util/draw.cpp` lines 946–1008 likewise treats the copy base
   as a packet base and computes tiled coordinate offsets from it.
6. The earlier depth header `EE8E7016` follows the same mapping:
   `EE8E7000 -> 0E8E8000`, matching its packet. The depth address was not changed.

The observed front layout is unsigned fractional RGBA8 (`k_8_8_8_8`), 1280×720,
pitch 1280 pixels (`fetch.pitch << 5`), tiled 2D, endian 0, base mip only,
swizzle `0x60A` (BGRA). Resolve pitch/height are `0x02D00500` (1280×720),
destination info `0x01000300` (including red/blue swap). Addressing uses the
SDK's `GetTiledOffset2D(x,y,pitch,2)` at the **translated physical base**;
Present endian conversion uses the fetch's endian field. No extra page offset
is added to an already physical packet address.

## Integration and explicit limits

`native_metal_present.{h,cpp}` validates the fetch and every source address,
requires a demonstrated color-resolve write for each visible texel, reads the
actual physical memory, untiles and endian-converts it. Pitch padding is not
read. Unsupported formats, dimensions, invalid mappings and missing writes
fail explicitly. Only unsigned base-level 2D RGBA8 is supported.

Composition follows active NativeX: fetch swizzle, current guest 256-entry
display gamma table, RGBA16F intermediate precision, linear scaling, integer
aspect-preserving letterbox and opaque black bars. Gamma alpha is opaque per
NativeX; raw guest alpha is saved separately. No fixture image or diagnostic
clear supplies guest output. The synchronous guest-memory snapshot is unchanged.

`Backend::PresentPixels` reuses milestone-2's owned child view, device, queue,
two slots, completion accounting and drawable callbacks. It uploads composed
BGRA pixels, blits to the actual drawable and reads it back before retirement.
It encodes no diagnostic clear. Each byte of that GPU readback is compared
against the submitted composition, including alpha. Explicit owned-layer
geometry and transaction flushes are required by the new isolated single-upload
test. Longer drawable retention and nested Cocoa pumping did not resolve the
managed display problem and were removed.

A zero-time drawable callback is recorded as `not_displayed`, with a warning;
it is **not** counted as positive presentation. Guest command completion and
display outcome are separate: an OS-undisplayed completed drawable does not
invent an unsupported guest draw or a positive display. Missing callbacks,
GPU errors, readback mismatches and acquisition failures remain explicit errors.

A newly allocated draw target still uses magenta only as an undefined-data
sentinel. The executor now refuses to resolve/present it if any sentinel texel
survives the first draw. Its per-texel write mask is updated only after real
color-resolve writes have been verified in guest memory.

## Results and next blockers

In final run `44b7da`, sequence 8 completes guest Present, followed by FrameEnd
and the next tiling/clear/resolve cycle. All 921,600 source texels have verified
color writes. `diagnostics/present-8/` saves `front-buffer.rgba`, the contract,
gamma table, `drawable.bgra`, `drawable.ppm`, surface state, presentation state
and actual `window.png`; the capture command/result is in
`diagnostics/metal-window-capture.json`.

`present-comparison.json` records zero differing RGB bytes against unchanged
Vulkan frame-0 `front_guest`, and exact 2560×1378 composed RGB agreement against
Vulkan's actual `present` capture from run
`20261111T190739Z-startup-pink-first-draw-f6eaf5`. The authentic first startup
image is black. Raw guest alpha is zero throughout; its correctness against
Vulkan is **unverified**, since that runtime oracle is RGB-only.

The final callback counts are submitted=1, GPU completed=1,
presentation callbacks=1, positive presentations=0, presentedTime=0. The explicit
on-screen run also had a zero-time callback; its window frame was
`{0,0,2560,1410}` inside screen `{0,0,2560,1440}`, with a visible, attached
2560×1378 child and layer. Off-screen placement alone therefore does not
explain this failure. The remaining display integration mechanism is unknown.

The next command-path blocker is sequence 16's draw guard:
`GPU draw completed but produced no destination effect`. The existing guard
rejects unchanged pixels even on an already initialized target. This observation
does **not** establish missing coverage or an unsupported guest shader: a draw
may legitimately write identical values. It needs a separate coverage/write
diagnosis before changing it. No guest command was skipped to get past it.

No first complete displayed Metal startup frame, title screen, menu, gameplay
or milestone-3 completion is claimed. Human visual acceptance remains required.
The write mask proves prior verified color writes on this synchronous path;
general CPU-write invalidation, unrelated overlapping surface lifetimes, other
front formats and arbitrary scale/filter rounding remain outside this proof.

## Commands and validation

Run identities above retain complete launch argv, build/config/game hashes and
run-owned artifacts. The game was verified as `x360-retail (known-good)`.

```sh
tools/verify-game game
tools/run-game list
tools/run-game plan metal-guest-startup
tools/run-game plan metal-guest-startup-visible
tools/run-game plan vulkan-default-regression
cmake --build out/build/mac-arm64-release --target cosmic_destruct native_metal_present_test native_present_vulkan_oracle native_metal_guest_test native_metal_backend_test native_metal_draw_test native_metal_color_test -j 6
out/build/mac-arm64-release/native_metal_present_test out/metal-present-contract-20261113-final
VK_ICD_FILENAMES="$PWD/out/build/mac-arm64-release/vulkan/kosmickrisp_icd.json" out/build/mac-arm64-release/native_present_vulkan_oracle out/metal-present-contract-20261113-final
out/build/mac-arm64-release/native_metal_backend_test
out/build/mac-arm64-release/native_metal_guest_test out/metal-present-guest-regression-final3
out/build/mac-arm64-release/native_metal_color_test out/metal-present-color-regression-final2
out/build/mac-arm64-release/native_metal_draw_test out/runs/20261113T185914Z-metal-guest-startup-f66590/diagnostics out/metal-present-draw-regression-final2
python3 -m unittest discover -s tools/tests -p 'test_*.py'
tools/run-game run metal-guest-startup
tools/run-game run metal-guest-startup-visible
tools/run-game run vulkan-default-regression
git diff --check
```

Focused tests pass: real SDK versus active NativeX physical mappings (including
the depth page relationship); tiled/linear layouts; all four fetch endians;
distinct texels; missing writes; invalid formats/mappings; truncated/overflowing
destinations; gamma/swizzle/opaque compose alpha; real patterned upload/readback
and positive single-drawable presentation; existing clear, MSAA/partial resolve,
shader translation, texture pattern and winding/culling regressions.
The unchanged Vulkan composition pipelines match exactly at 8×8; at 19×13,
12 channels differ by one UNORM step (recorded, not changed to match Metal).
73 Python tests pass. Existing dirty work was preserved.

The single default-Vulkan run has 60 contiguous rows (7273–7332), 286–287 draws,
zero failed/mismatched/compiling draws, valid capture. Its executable precedes
only the final Metal-only command/display-result separation; Vulkan execution
code and settings did not change. These are correctness results, not benchmark
evidence. Vulkan defaults, AA/vertex defaults and FSR 3.1 policy are unchanged.

Earlier exploratory runs are retained, including the original timeout runs.
`20261113T191249Z-metal-guest-startup-a89267` used the prior executable after a
sandboxed codegen reservation failure; it is not evidence for the then-unbuilt
transaction experiment. Final builds used root CMake with normal cache/memory
access. No commits, uploads, dependency changes or edits to the sibling project
were made.
