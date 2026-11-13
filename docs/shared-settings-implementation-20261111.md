# Shared product settings — step 1

Historical step-1 implementation record. The module is now integrated into the
launcher; see `launcher-ui-implementation-20261111.md`. The later
`ApplySavedLaunchFlag` adapter checks the existing SDK source priority before
applying a saved preference, preserving explicit environment/CLI/runtime values.
The read-only description below applies specifically to `ExplicitLaunchLocks`
and to the earlier implementation stage.

Implemented and tested offline. No launcher/menu integration, package, or game
launch performed. Existing runtime defaults, saved-game locations, render paths,
cadence hooks and menu-color work are unchanged by this module.

## Files and interface

- `src/product_settings.{h,cpp}`: typed product preferences, definition metadata,
  validation, state, TOML persistence and launch mapping.
- `src/settings_launch_overrides.{h,cpp}`: read-only adapter for ReXGlue's existing
  CLI/environment source priority; it never sets cvars or imports override values.
- `tools/product-settings-test.cpp`: offline contract tests, including the actual
  SDK cvar registry. The test-only NativeX cvars are not part of the application.
- CMake builds `cosmic_settings`, `cosmic_settings_runtime` and
  `product_settings_test`. The app links the module but does not instantiate it.

Eight product fields: internal resolution, output size, fullscreen, AA, frame-rate
mode, VSync, Metal HUD, and game-folder reference. Internal/output dimensions map
separately to NativeX scale and SDK window dimensions. The Metal HUD maps to a
launch environment value. No “unlimited = 180” option, temporal preset, diagnostics,
driver override or arbitrary-cvar field is exposed/persisted.

The module reuses existing runtime cvar names and SDK source priority rather
than registering a second engine cvar system. Product serialization is separate
from the SDK's all-flags serializer so experimental/debug state cannot leak into
ordinary preferences.

```cpp
// Baseline must be the unoverridden product preference baseline, not a copy of
// current CLI/benchmark cvar values. Runtime observations are supplied separately.
cosmic::settings::Session session;
session.locked = cosmic::settings::ExplicitLaunchLocks();
// session.effective is set only after the runtime has consumed known settings.
cosmic::settings::Store settings(config_file, baseline, session);
auto loaded = settings.Load();       // Missing is normal; malformed is an error.
auto view = settings.Read();
auto edited = view.desired;          // UI edits a copy.
auto applied = settings.Apply(edited);
if (applied.ok()) {
  auto saved = settings.Save();      // Check/report this result separately.
}
auto launch = settings.BuildLaunchPlan();
```

The caller supplies the config path; no home directory, portable-root or save-root
selection/migration is performed implicitly. Both future UI views must share the
same Store, with calls serialized on one control thread.

## State and apply behavior

`Read()` separates:

- `saved`: the last successfully loaded/saved user intent;
- `desired`: validated edits, including next-start settings;
- `effective`: optional, explicitly observed runtime values;
- locked fields, restart-pending fields and unsaved-change state.

Preferences are not labelled effective before a runtime has consumed them.
All edits are validated before any state change. A locked-field edit rejects the
entire edit. Saved preferences under overrides retain underlying user intent,
while launch plans omit locked fields so they cannot override managed arguments.

No live adapter is enabled by default: changes are next-start while a runtime
is active. A future verified VSync adapter may be supplied to the constructor.
It must execute at the owning-thread seam, return only after application succeeds,
and leave runtime state unchanged on failure. The Store then updates effective
VSync; other fields remain pending. It catches adapter errors without committing
other edits. This seam does not prove NativeX live VSync support or add a thread
queue; that validation/integration remains step 3.

`ExplicitLaunchLocks()` must run after relevant cvar registration and CLI/env
resolution. It uses `GetFlagSource` for the current product mappings and treats
an explicitly supplied `MTL_HUD_ENABLED` as a launch lock. Unsupported legacy/raw
overrides must remain explicitly represented by the integration instead of being
coerced into the 30/60/120 product enum. This module does not read or rewrite
the existing developer runtime TOML automatically.

## Persistence contract

Schema version 1 uses `[video]` and `[game]` tables. Loading validates a temporary
candidate before committing; malformed, wrong-type, invalid-range and future
schemas preserve in-memory preferences and the original file. Unknown keys are
reported and ignored, never converted into cvars; they are omitted on the next
explicit save. Missing supported keys use the supplied baseline.

Saving uses an exclusive same-directory temporary file (permissions 0600), file
fsync and atomic rename. A valid previous file is backed up to `.bak` before
replacement. A `.lock` sibling serializes writers using this module; another
writer returns an error rather than blocking UI indefinitely. A changed/deleted
disk revision requires an explicit reload before saving. Arbitrary external
editors do not participate in that advisory lock; this is not a transactional
filesystem against uncooperative external writers or a guarantee against every
power-loss scenario.

Config symlinks/non-regular files and files above 1 MiB are rejected. I/O errors
leave the saved-state marker unchanged; temporary files are cleaned up. A damaged
or newer primary file is never silently overwritten; a valid `.bak` is retained
for an explicit later recovery UI. The module writes only config siblings, not
the referenced game directory or guest-save contents.

## Validation and remaining integration

Commands completed:

```
tools/verify-game game
cmake --build out/build/mac-arm64-release --target product_settings_test cosmic_destruct -j8
out/build/mac-arm64-release/product_settings_test
python3 -m unittest discover -s tools/tests -q
```

Game verification, full build, settings contract test and all 27 existing tooling
tests passed. Tests cover typed/path round trips, whole-edit rejection, effective
versus pending values, live-adapter success/failure/exception, override locking
with real SDK source metadata, launch mappings, backup preservation, malformed and
future files, ignored diagnostic fields, stale/concurrent writers, symlink safety
and unrelated save-content preservation. No guest execution is needed for them.

Next: launcher path/preference integration and startup gate. It must load product
preferences before startup consumers snapshot values, apply the generated launch
mapping with explicit overrides winning, preserve existing saves, and report
actual effective state. Do not wire the old string-based settings dialog or menu
bridge around this module as a second settings owner.
