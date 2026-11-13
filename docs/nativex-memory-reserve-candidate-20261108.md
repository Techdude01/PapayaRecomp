# Metal 4 pin and memory reserve candidate — 2026-11-08

The newer driver is pinned by `tools/kosmickrisp-pin.json`: Mesa 27.0
`1bf320f5e9a72f5bd0ed4e311979feba1f5d8f5a`, artifact SHA-256
`12fd99ce3ed46c6d6a3233e274ae7d74ef5440358c34d0e446fa26a8b37e0f17`.
It is the artifact from `out/driver-build-upstream`, not the separately named
`driver-build-metal4` build. The corresponding source uses MTL4 command queues.
Default packaging and managed runs resolve its immutable local copy, check the
hash and generate the ICD from it. Managed captures also require its runtime
driver string. Older staged/Astris drivers cannot silently replace it.

## What the reruns actually showed

The 18:39 native-1440p run (`20261108T233904Z-native-1440p-3eb584`, bundled log
`cosmic_destruct_003*`) used the newer driver. At frames 3600–5400 its periodic
intervals were approximately 11.35–11.46 ms, about 87–88 FPS, at 349 draws/frame.
The later 18:44 present diagnostic (`20261108T234409Z-present-1440p-24dc0b`,
bundled log `cosmic_destruct_005*`) used Mesa 26.2/c5fb1c3265 and reached
16.05–17.26 ms at 349 draws/frame. This is not solely a seven-draw idle tail.
Both runs requested hidden windows, 120 Hz guest pacing and async submission off.
Focus/occlusion events were not recorded; no focus-related cause is established.

The new-driver 1440p log contains over 23,000 memory page creation/destruction
messages; its allocations repeatedly reach about 496–512 MB. These are Diligent
device-memory page events, distinct from guest page rewrite tracking. The 720p
log has only about a dozen such messages. Counts span different run durations;
they are not matched rates or measurements of how much time allocation consumes.

Current logs say GPU duration queries unsupported. Zero explicit frame-fence
wait does not establish zero GPU cost or rule out acquire/presentation backpressure.
No new Metal System Trace or HUD duration data was found in these run artifacts.
Do not reuse the old driver's deferred-replay attribution as measured MTL4 cost.

## Candidate

`native_x_renderer_device_local_reserve_mb`: default 256, candidate 512.
NativeX passes this to Diligent's existing `EngineVkCreateInfo` option.
`MemoryManager::ShrinkMemory` frees only empty pages while total allocation
exceeds the reserve. Raising the reserve may retain those pages for reuse and
avoid repeated allocation, release and logging. It leaves host-visible reserve,
page size, live allocations, guest behavior, draws, copies and barriers unchanged.
It is a retention threshold, not a hard memory cap or an eager allocation.
The tradeoff is higher retained device allocation (on unified system memory).

New profiles deliberately use a 330–380 draw contract for the current level.
Historical ~799-draw profiles keep their original contract. Maintain the same
starting save/level and input route for both arms; draw count alone does not
prove identical scene contents. Both new memory arms use async on, honoring the
user's accepted path. Interactive play/replay also explicitly use async on.

Run one pair with the newly rebuilt executable, AC power and physical 120 Hz:

```sh
tools/run-game run level-1440p
tools/run-game run level-memory-1440p
tools/run-game compare <control-directory> <candidate-directory>
```

Confirm the pinned hash/revision, `[NXR_ASYNC_SUBMISSION] enabled=true` and
`[NXR_MEMORY_RESERVE] device_local_mb=256|512`. Report validity, interval
distributions, draws/failures and whether page churn fell in the capture region.
No tracing/sampling or extra flags. Use the project gain thresholds; keep the
256 MB default pending evidence. No runtime gain or visual acceptance is claimed.

The second available experiment is `level-async-control-1440p` (async off) versus
`level-1440p` (on), both at reserve 256. Run it only if needed after the memory
pair, as a separate matched comparison: the old driver's async gain does not
quantify the gain on MTL4, which records Metal commands earlier.

The old fence-pooling candidate is incompatible with this pin and blocked by
the runner. Acquire, retirement and clear-order candidates have no new evidence
justifying another run.

Validation: supported game verified; game rebuild passed; 25 tooling tests
passed, covering pin corruption/missing bytes, incorrect loaded driver, memory
candidate identity/runtime confirmation, and blocking the old fence experiment.
