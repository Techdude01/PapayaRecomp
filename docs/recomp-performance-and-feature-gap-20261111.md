# cosmicR vs Cosmic Recomp (PC) — performance and feature gap, markdown-only review

2026-11-11. Scope: only the markdown documents in this repo (`docs/`) and in the read-only
competitor checkout `evidence/recomp-research/Cosmic-Recomp-work` at
`b7b0b30e9421b4c10b866ee6102270cc389f638b` (Nour9264 community build on ExtremestoneGG's
`a99e9ea`). No logs, traces or CSVs were re-read; every number below is what the documents
already claim. Nothing here is a benchmark, and nothing authorizes importing PC code.

Companions: [PC comparison](cosmic-recomp-pc-comparison.md),
[follow-up spec](cosmic-recompi-followup-spec.md),
[sibling-port research](x360-recomp-performance-research-20261108.md).

## 1. What each project's own numbers say

| | Cosmic Recomp (Windows, ReXGlue D3D12) | cosmicR (macOS arm64, NativeX→Diligent Vulkan→KosmicKrisp) |
| --- | --- | --- |
| Headline result | 59.97–60.03 game FPS at a 60 cap, RTX 4060 Laptop, 720p windowed, one affected area. Alpha 8 adds 120 FPS; scene-dependent drops in The Amazon | Native 1440p, 120 Hz requested: 12.03 ms mean / 16.16 ms p95 on the new-level route. 720p→1440p FSR: 12.52 ms mean interval, 10.93 ms mean GPU active per Metal frame group |
| Known steady-state cost | Graphics-worker CPU ~3–5.4 ms/frame after the Alpha 5 fix (was ~53 ms before, ~49–54 ms of it in the upload-reuse observer) | ~9.6–10.7 ms interval at ~800 draws, 1× into 1440p, SMAA; renderer-thread CPU ~9 ms, `gate_wait` ~2.2–2.8 ms |
| Smallest measured optimization win | +2.52% (39.919 vs 38.940 FPS), fixed 720p Paris scene, from bounded CPU PAUSE hints in a guest polling loop; p99 44.1 → 35.6 ms | Not yet a landed win: view-cache change measured `draw_resources` 1.26 → 0.78 ms but still needs a clean A/B; acquire-wait candidate 0.43 ms, below the review band |
| GPU measurement | "Guest GPU command time ~14–16 ms" visible on the slow laptop; after the fix, not the reported constraint | GPU-query timestamps unsupported on KosmicKrisp; Metal trace shows 88% GPU busy, 10.93 ms GPU active per group, 6.88 ms fragment + 3.50 ms compute |
| Cap honesty | Explicitly separates game `VdSwap` submissions from repeated host presents; 30 FPS default, above-30 flicker/judder open | Benchmarks at a real 120 Hz display, one matched A/B + cooldown, ≥1 ms accept |

**They cannot be ranked against each other.** Different scene, route, internal and output
resolution, effect stack, frame cap, timing definitions (game FPS vs captured swap interval), and
CPU/GPU hardware. The PC project's own docs say 60 FPS at a cap is not evidence of a correct 60 Hz
frame; cosmicR's docs say an attribution-enabled run costs ~3.5 ms/frame on its own. Both are
right, and neither headline transfers to the other platform.

## 2. Where the bottleneck already differs

- **PC**: after Alpha 5 the measured cost is a CPU-side shadow-upload comparison inside
  `D3D12SharedMemory::UploadRanges`, fixed by using the existing full-upload path. Residual
  reported limits are pacing/visual (flicker above 30 FPS, "apparent 15 FPS" cadence test still
  open) rather than draw cost.
- **cosmicR**: the measured cost is per-command work — ~3.3–5.2 µs per draw inside NativeX's
  `Enter`/`Publish`/`ExecuteDraw`, a fixed ~1.5–1.6 ms `queue_driver_submit` per present, and a
  1.68 ms fixed renderer overhead. Upload-page comparison on the FSR route measured only
  0.03–0.04 ms/frame (`cosmic-recomp-pc-comparison.md`), so the PC fix is *not* our fix.

Consequence: the PC project is a mature benchmark for **UX and diagnostic rigor**, not for a
renderer optimization we can port. Its renderer (ReXGlue D3D12) is the one cosmicR deliberately
bypasses.

## 3. RecompI performance ideas — assessed against cosmicR's measurements

| RecompI change (doc) | RecompI evidence | Does it fit cosmicR? |
| --- | --- | --- |
| Drop upload-reuse shadow comparison (Alpha 5) | 15 → ~60 FPS on the affected laptop | **No.** Our equivalent comparison is already 0.03–0.04 ms/frame. |
| Bounded CPU PAUSE hints after 64 unchanged progress observations (`0x824868B8` polling) | +2.52% FPS, p99 −8.5 ms, one fixed scene | **Maybe — measure first.** P2 in the follow-up spec already says: profile the arm64 call site, keep every guest read/check/deadline. The p99 effect is the interesting part, not the mean. |
| Depth source-pitch specialization + guarded unscaled single-sample RGBA8 direct resolve | No isolated number; shipped in Alpha 4 | **Maybe.** NativeX already resolves into host textures with an overwrite-skip path. The follow-up spec (P3) already ranks this: find remaining copies on the active route before designing anything. |
| 30 Hz internal pacer (not "unlimited") | They say 30 Hz cadence improved camera behavior | **No.** cosmicR runs at variable refresh (120/180 Hz) and the flicker the PC build fights above 30 is likely their cadence problem, not ours. |
| `VdSwap`-based game-FPS overlay + frame-time graph, RAM and DXGI memory readouts | UX feature only | **Partly.** We already log swap intervals. A game-submission count next to host presents is a cheap honesty feature if the debug HUD ever comes back. |

Nothing in recompI's performance stack attacks cosmicR's measured GPU cost (6.88 ms fragment +
3.50 ms compute per group) or its per-draw CPU cost. The useful performance *methods* from that
project are the diagnostic ones: opt-in profile files, phase-attributing log scopes, and an
explicit decision gate before patching.

## 4. Diagnostic patterns from recompI worth copying

These are cheap, framework-neutral, and match what cosmicR already half-built.

1. **Opt-in, file-selected diagnostic profiles** (`graphics-diagnostic-profile.txt` with
   `standard` / `measure-phases` / `measure-no-reuse`). cosmicR's cvars + named `run-game`
   profiles cover the same ground; the PC pattern is worth adopting only as a *release* convention
   so a shipped build cannot silently carry attribution (recompI's `STANDARD` default does exactly
   that). Our `attribution` ~3.5 ms/frame penalty makes this important.
2. **Per-phase CPU timers around request/upload paths** (`RequestRanges` → validation, allocation,
   lock, scan, uploads). Our equivalent is the present-flush breakdown; the PC doc's warning not to
   add nested subtotals is already reflected in `nativex-present-candidates-20261108.md`.
3. **Cadence attribution** (`limiter_wall_ms`, `registration_wall_ms`, `outside_hook_wall_ms`,
   guest vblank cadence, 60 Hz-multiple histogram as *correlation* only). cosmicR has swap
   intervals but no explicit limiter-vs-guest-vs-backpressure split; if any pacing investigation
   opens, this four-way split is the cheapest template.
4. **Failure-only crash context**: on an invalid indirect call, log target, LR, CTR, guest SP,
   `r3/r4/r11/r12` and bounded, checked stack scan for executable candidates — never a fake null
   handler. cosmicR's follow-up spec P0 already specifies exactly this; recompI's
   `invalid_dispatch_diagnostics` is the reference implementation of the idea, not code to take.
5. **In-game A/B within one binary** (override variables for the same build). cosmicR does this
   better already with matched runner profiles and cooldown; keep ours.

## 5. Non-performance features worth considering

These are UX/product features, not runtime work. Each needs a decision on whether cosmicR wants
them at all; several are guest-logic or asset changes that the project's boundaries restrict.

| Feature (recompI doc) | Value to cosmicR | Conflict / notes |
| --- | --- | --- |
| Full-screen launcher with ISO import, validation, "Prepare game", portable `game/ user/ cache/ logs/` layout | High for distribution. cosmicR currently expects a prepared `game/` and a `tools/package-app` bundle | **Cleanest to borrow.** Pure host-side tooling; no guest change. Adapt to macOS (no XDVDFS-in-C#; our `tools/verify-game` already validates the data root). |
| In-game Video menu: output resolution, 30/60 limit, borderless/exclusive, Show FPS | Medium. cosmicR controls these via cvars/profiles | Menu rows are guest-UI edits (they patch original menu templates). Larger guest-contract risk than a launcher. |
| Quit-to-launcher / process bridge that destroys the frontend before play | Medium | macOS equivalent is our `.app` + `tools/launch-app`. Already effectively covered. |
| Save-folder backup, Wipe Data with confirmation, "preserve user folder on update" | Medium. Prevents data loss | Host-side; easy to add to our packaging scripts. |
| Wipe Data / save archive semantics | Useful as a model for a "reset profile" note in `docs/RUNNING.md` | Must never delete saves; archive only, as recompI does. |
| KB/controller mapping table (WASD, sticks, Start, etc.) | **Low effort, high value on macOS** since many players have no Xbox pad | SDK input-driver config; verify against ReXGlue's keyboard driver before documenting. recompI admits not every contextual action was playtested. |
| Pause-menu QUIT TO LAUNCHER separate from QUIT; restored VIDEO row in OPTIONS | Medium | Guest menu edits. Do only if the original menu contract is fully understood. |
| Hero Time / All Aliens / Four Arms / Albedo / Ultimate voices / Discord Rich Presence | **Low priority for cosmicR** | All are authored gameplay/asset modifications. AGENTS.md forbids guest-logic rewrites and asset fabrication; Discord presence is host-side but out of scope for a compatibility port. |
| Enhanced cinematics (1080p60 MP4 pack), button-icon packs, translation import | Low | Content pack distribution; licensing and "no fabricated assets" boundary. |
| Crash hotfix `0x8210BB88` registration; boss-death null-call diagnostics | **Already on our plan** (P0/P1) | Their fix confirms the entry point matters; their null-call cause is still open on their side too. |
| Above-30-FPS flicker investigation (their top open issue) | **Not our problem, but instructive** | Their flicker is a pacer/cadence artifact. cosmicR runs far above 30 Hz, so if we ever see tearing/judder above a cap, look at pacing, not rendering. |

## 6. What NOT to take from recompI

- **Their renderer path.** ReXGlue D3D12 is bypassed by design in cosmicR. Borrowing it would
  delete NativeX, Diligent, KosmicKrisp, FSR and the measured work on them.
- **Their upload-reuse fix.** Measured irrelevant on our route.
- **Their guest-engine features** (All Aliens, Hero Time, Four Arms, voices, menu rewrites).
  These are guest-logic/asset modifications; our mission is faithful recompilation.
- **Unverified "performance" claims** such as the 15→60 story as a percentage benchmark; their
  own doc refuses to present it as a controlled benchmark and so should we.
- **Their release hygiene gaps they admit** (no clean-machine rebuild, packaging source-completeness
  open). Do not mirror those; keep our `docs/dependencies.md` and pinned revisions.

## 7. Suggested next actions (ordered, all cheap)

1. **Land the diagnostic-profile convention**: confirm a shipped/release build cannot enable
   attribution (assert in `tools/package-app` / runner that no attribution cvar is set). Closes the
   ~3.5 ms/frame measurement trap.
2. **Add a save-backup / preserve-user-folder step** to `tools/package-app` and document a
   reset-with-archive path. Host-side only.
3. **Document the keyboard/gamepad mapping** once verified against the pinned SDK driver — a
   documentation task, not a code change.
4. **Keep the existing P0/P1/P2/P3 plan** from `cosmic-recompi-followup-spec.md`; the PC project
   adds no new measured optimization beyond the PAUSE-hint experiment, which remains "profile
   arm64 first".
5. **Do not** add a launcher, in-game video menu, or guest feature set until the compatibility
   milestones (menus, gameplay, save/continue) are demonstrably reached without fabricated
   content.

## 8. Uncertainties

- The PC numbers are self-reported, from one laptop, and several are explicit local observations
  rather than controlled A/B (the +2.52%, the 15→60).
- cosmicR's GPU attribution is still incomplete for FSR: no Metal trace labels map to specific
  passes, so the 6.88 ms fragment / 3.50 ms compute split is a bucket, not a diagnosis.
- Whether the PC `0x824868B8` poll is hot on arm64 is unknown; the spec requires profiling before
  any hint change.
- All competitor material is read-only evidence; no code, asset or setting was imported.
