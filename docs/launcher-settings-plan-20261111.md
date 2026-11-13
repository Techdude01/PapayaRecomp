# Launcher and shared in-game settings plan

Status: source-reviewed plan, 2026-11-11. No runtime or settings changes made.
This corrects the earlier launcher spec and extends it to in-game video options.
Menu-color repair belongs to the other agent and is outside this work.

Step 1 update: the [shared settings foundation](shared-settings-implementation-20261111.md)
is implemented, built and tested offline. It is not yet wired into application
startup or either UI, so existing runtime settings/defaults remain unchanged.

## Product decision

One cosmicR application, one persistent settings module, two views of the same
preferences: the launcher and an in-game Video Options panel. Use the existing
SDL/ImGui presentation and NativeX overlay path. Native macOS folder selection
can use NSOpenPanel without introducing a second launcher process or UI toolkit.

The launcher initially offers Play, Video, Controls, and Game Files. Game Files
selects and verifies an already extracted folder; ISO importing is later work.
Do not expose driver switches, attribution, experiment flags or raw cvars in
ordinary settings. Keep manual compatibility overrides and developer runner
profiles available separately.

```mermaid
flowchart LR
    L[Launcher settings] --> S[Settings module]
    G[In-game Video Options] --> S
    S --> P[Saved user preferences]
    S --> R[Validated runtime changes]
    S --> N[Pending restart settings]
```

## What exists, and what is only a sketch

Source inspected in the current checkout; SDK HEAD is
`f7fb39e7482c2f38fbd5ea962356947e7e743d21`. Recheck the checkout before implementation
because another agent is active.

| Finding | Source and implication |
| --- | --- |
| SDK can defer guest startup while UI runs | `external/rexglue-sdk/src/ui/rex_app.cpp:91`, `include/rex/rex_app.h:128`: `OnFinalizePaths(defaults, resume)` runs after presentation setup and before constructing the runtime. Reuse it. |
| Config is loaded before presentation setup | `rex_app.cpp:110–179`: root/config resolution belongs in early path setup, not after Play. |
| NativeX already composites SDK dialogs | `external/nativex/NativeXRenderer/src/renderer.cpp`, `overlay.{h,cpp}`: reuse the overlay instead of another Metal/ImGui renderer. Verify its actual input routing. |
| Proposed settings dialog is not wired | `src/settings_dialog.h` exists, but current app/CMake integration does not instantiate it. Do not advertise F1 as implemented. |
| Proposed PC menu bridge is not wired | `src/pc_menu_bridge.h` and `src/game_menu_patch.h` exist but are not integrated into the current app. Headers are not evidence a menu row works. |
| Current resolution control is insufficient | The sketch writes `resolution`; NativeX chooses its internal scale during renderer initialization. Output size and render resolution need separate mappings. |
| Current FPS control is misleading | The sketches write `video_mode_refresh_rate`; that is guest video cadence, not an independent host FPS limiter. Their “Unlimited = 180” mapping is incorrect. |
| Some flags' metadata overstates live behavior | SDK cvars default to hot-reload metadata, but consumers may snapshot them once. Follow the actual consumer, not just the registry lifecycle tag. |

Existing SDK/native code is implementation evidence. The reference launchers are
design references only; do not copy their code. Preserve existing licenses and
record any necessary SDK/dependency delta as a patch with provenance.

## First-run and Play flow

1. Resolve writable roots and load preferences before GPU setup. Explicit managed
   runner overrides must retain priority. Resolve and verify the chosen game data.
2. Let SDK setup create the window/UI presentation. Add the launcher dialog via
   the existing dialog hook, with no guest execution yet.
3. Use `OnFinalizePaths` to hold startup while the launcher is visible. Missing
   data opens folder selection/validation; valid data shows Play directly.
4. Play commits valid preferences, freezes startup-dependent choices, dismisses
   the launcher, and invokes the resume callback once on the UI thread. Construct
   the runtime and start the original guest through ReXGlue.
5. Report validation/startup failures in the same window. Closing before Play
   cancels cleanly; late callbacks must not start a guest after shutdown.

Single process does not imply a single GPU device: SDK presentation and NativeX
have distinct setup paths. Reuse the existing handoff and overlay integration;
do not promise shared device ownership or make a second NativeX device for UI.

The built app must validate without requiring a developer Python script beside
it. Extract the supported-game manifest/rules from `tools/verify-game` into shared
data and test equivalent decisions; keep the CLI verifier for development.

## Writable paths and existing saves

Never put game imports, preferences, caches, logs or saves under
`cosmicR.app/Contents`. Keep the signed bundle immutable.

| Data | Proposed normal location |
| --- | --- |
| Preferences | `~/Library/Application Support/cosmicR/config.toml` |
| Game files | User-selected existing directory; store a reference, do not require a copy |
| Guest saves | Preserve the currently resolved, populated user-data root initially |
| Cache/logs | Writable cache/log directories outside the bundle |

For portable mode, put `portable.txt` beside the app and use a sibling
`cosmicR-data/` directory. This is distinct from writing inside the bundle.
Keep explicit root overrides for developers; define precedence rather than
assuming a reference project's environment/marker rules already apply here.

Before any path migration, detect existing SDK-default and bundle-userdata
locations and show the chosen existing save set. Do not silently select an empty
save root. An optional later migration copies with backup and verification;
it does not merge conflicting saves or remove originals automatically. Initial
launcher scope includes opening the save folder and making a backup, not wiping
or resetting save data.

## Settings module and persistence contract

Reuse ReXGlue's typed cvar machinery behind a small product settings module;
do not build a competing registry for every engine flag. A product definition
contains value type/range, label, runtime mapping, apply policy and persistence
policy. Compound controls such as render presets can map to several cvars.

Both views call the same interface:

```
Read() -> effective values, saved values, pending restart values, locked fields
Apply(edit) -> applied fields, restart-required fields, validation errors
Save() -> atomic user-preference write result
```

`Apply` validates the entire edit before mutating values. Execute live renderer
changes on its owning thread at a frame-safe seam; the UI does not call device
operations directly. Keep saved intent separate from effective state, and report
failure instead of displaying the requested value as already active.

Precedence: built-in defaults < saved preferences < explicit command-line/runner
overrides. Managed benchmark overrides are locked and never written back into
normal user preferences. Save only the product allowlist, not every registered
diagnostic cvar. An ordinary Play must not inherit an attribution/capture profile
from the previous diagnostic session. Use atomic replacement, a schema version,
and a last-known-good config; unknown/deprecated keys never become raw engine
arguments simply because they appeared in a file.

## Video controls and truthful apply behavior

| Control | Initial behavior | Apply policy / verification |
| --- | --- | --- |
| Internal resolution | Native 720p, 1080p, 1440p presets; NativeX scales 1, 1.5, 2 at the 1280×720 guest base | Restart game; NativeX reads scale at initialization. Verify actual host target dimensions. |
| Display mode/output size | Windowed/fullscreen and supported output dimensions | Initially restart game; enable live resize only after SDK window and NativeX swapchain behavior is verified. Output size does not imply render size. |
| Antialiasing | Off / SMAA | Restart game with the current initialization path. |
| Upscaling | Reserve the setting in the schema; enable FSR presets only after temporal correctness validation | Restart game. Desired 1920×1080 render → 2560×1440 output needs an actual supported mapping, not a preset name that produces another input size. Frame generation remains off. |
| Frame-rate mode | 30 / 60 / 120, with current effective mode shown | Restart game initially. Preserve current defaults during this work; no silent cadence changes. Higher modes need scripted-progression verification. |
| VSync | On → FIFO; Off → the existing non-FIFO preference with supported fallback | Candidate for live application: NativeX rereads its present-mode preference at Present. Verify swapchain recreation and failure/rollback before advertising live behavior. Do not blindly toggle a second SDK `vsync` flag too. |
| Performance display | Metal HUD on/off, guest Debug overlay remains hidden | Initially restart application; changing `MTL_HUD_ENABLED` after Metal initialization is not proven to toggle the active HUD. A future host counter overlay could apply live if separately implemented. |

Do not market the frame-rate mode as display refresh, an independent FPS cap, or
a guaranteed measured FPS. `VdQueryVideoMode` reads `video_mode_refresh_rate`, but
the SDK vblank worker snapshots it before its loop (`graphics_system.cpp:154–171`).
Changing just that cvar live can make advertised video mode and vblank cadence
disagree. Preserve the existing guest cadence hook and its stability fixes; any
future live cadence mechanism must update all relevant consumers coherently.
An actual host-only frame limiter would be separate work and must demonstrate
that it preserves guest timing. Do not implement “Unlimited” by setting 180 Hz.

The 30 Hz robot-terminal progression result is evidence of a cadence-sensitive
sequence, not proof that a particular new hook fixes all 60/120 Hz progression.
Validate the higher modes before recommending them broadly. Physical display Hz,
guest swaps and Metal presents are different measurements.

## In-game access and original menu behavior

The target is a **Video Options** entry beside the existing Gameplay settings,
opening the shared host panel. Preserve the original Sound, Gameplay, Credits,
controller options, selected/unselected colors and navigation. Do not recreate
the original Gameplay menu with host widgets or broaden its color shader patch.

Implement the shared overlay panel first and make it accessible through an
explicit host shortcut plus a controller-accessible route. Bind the shortcut at
the window/input listener seam, not inside a dialog that stops receiving draws
while hidden. No unverified controller chord should ship as a default that
collides with game actions.

The original-menu entry is a later adapter to the same panel. Prefer a verified
existing menu-extension/callback seam. If it requires changing script/menu data,
document and review that narrow integration separately; do not automatically
wire the existing script-rewriting headers or copy competitor script assets.
An optional in-memory integration must preserve original callbacks and leave
physical guest assets unchanged.

Opening settings captures keyboard/controller input without sending the same
presses to the guest. Require release before passing controls back, handle focus
loss/controller disconnect, and preserve the game's existing paused state.
Do not promise the game is paused merely because the host panel is visible.
Restart-required edits show “Saved for next start”; closing the panel must not
unexpectedly restart a level. No hot-reload/reinitialization of the guest.

## Return to launcher

Use a fresh invocation of the same packaged executable in launcher mode, after
the current guest exits cleanly. Do not reconstruct the guest runtime in place.
Do not use `--no-wizard` as a synonym for returning to launcher: missing data
must still be handled. Prefer an explicit launcher entry mode.

Preserve selected data/user roots and saved preferences; do not carry stale replay,
capture, benchmark, timer or diagnostic arguments into a normal Play. Ensure only
one guest is running. Do not force an unsaved mid-level exit: initially offer
Return to Launcher only through a verified existing quit/menu path, or save the
request for after the user exits the game. SDK termination currently ends the
application, so this restart path still needs implementation and validation.

## Implementation order and acceptance

1. **Settings/paths first.** Reconcile existing roots, implement the product
   settings module, atomic persistence and apply/restart policies. Tests cover
   validation, rollback, pending/effective state, managed override locking and
   preserving existing saves. No launcher visuals required yet.
2. **Launcher and startup gate.** Prepared-folder picker, verification, Play and
   cancellation using `OnFinalizePaths`. Test resume once, cancel, late callback,
   invalid files and startup failure. No ISO importer or save reset.
3. **Shared in-game panel.** Wire an actual dialog into `OnCreateDialogs` and
   verify NativeX overlay visibility, input capture and release. Test settings
   round-trip between launcher, panel and next application start.
4. **Native-menu entry and clean return.** Add only the verified original-menu
   integration; implement same-app restart and prevent stale run arguments.
5. **Temporal/advanced features later.** Enable FSR and more live changes only
   with actual dimensions, performance evidence and human visual acceptance.

Runtime acceptance, when the user requests it: first run → choose valid files →
Play → pause → Video Options → save a restart-required change → close normally →
reopen → confirm preference and effective setting. Also test invalid/missing data,
keyboard/controller focus, Return to Launcher → Play again, and original menu
appearance. Visible play remains unlimited; managed hidden diagnostics retain
their timers. None of these runtime milestones is claimed by this document.

Developer benchmarks stay in `tools/run-game`, with pinned identities, cooldown,
120 Hz matched A/B and existing thresholds. This launcher adds no benchmark
authority. Controls remapping waits for a separate audit of the pinned SDL input
driver; a Controls page must not invent bindings that have not been implemented.
