# Running Papaya

Use **`Papaya.app`** for normal play, or **`tools/run-game`** from Terminal for replays, benchmarking, and diagnostics.

## 1. Running the App (`Papaya.app`)

1. **Prepare your game copy** (one-time):
   ```sh
   tools/verify-game "/path/to/your/game"
   ```
   Keep your extracted game folder anywhere and select it in the launcher. See [GAME-FILES.md](GAME-FILES.md) for the exact folder layout.
2. **Build & package** (if running from source):
   ```sh
   cmake --preset mac-arm64-release
   cmake --build out/build/mac-arm64-release --target papaya cosmic_destruct -j8
   tools/package-papaya   # outputs out/build/mac-arm64-release/Papaya.app (Release: verified titles only)
   ```
   *(For Dev builds including beta titles such as Vilgax Attacks, see [VILGAX-ATTACKS-BETA.md](VILGAX-ATTACKS-BETA.md). For the standalone single-game bundle `cosmicR.app`, run `tools/package-app` instead.)*
3. **Launch:** Double-click `Papaya.app` (or run `./tools/run-papaya`).
   - Select your game folder if not already detected, choose your resolution, frame-rate target, and anti-aliasing in **Video**, and click **Launch Game**.
   - Launcher profiles are stored under `~/Library/Application Support/Papaya/`; Xbox 360 saves live under `~/.local/share/cosmic_destruct/`.

### Optional: Metal Performance HUD
To display Apple's native FPS / GPU frame-time overlay during play:
```sh
MTL_HUD_ENABLED=1 open /Applications/Papaya.app
```

## 2. Running from Terminal

```sh
# Open the pre-launch settings UI
tools/run-game run launcher

# Launch directly into gameplay (fullscreen, unlimited duration)
tools/run-game run play

# Point at a custom game folder
tools/run-game run play --game-data "/Volumes/Xbox/game"

# Inspect resolved flags/cvars for any profile without launching
tools/run-game list
tools/run-game plan play
```

Direct binary invocation (always include `--gpu_plugin=xenos`):
```sh
./out/build/mac-arm64-release/cosmic_destruct \
  --game_data_root="./game" \
  --gpu_plugin=xenos
```

## 3. Native Metal Benchmarking & Diagnostics

All managed runs write self-contained artifacts under `out/runs/<timestamp>-<profile>-<id>/`.

| Profile | Purpose |
| :--- | :--- |
| `metal-native-1440p-bandwidth` | Accepted Native Metal 1440p @ 180 Hz baseline (compact resolves, deferred clears, private guest textures, compressed resolves) |
| `metal-native-1440p-direct-resolve` | Post-Step 3 control profile |
| `metal-native-1440p-production` | Production-like 1440p profile (`native_metal_gpu_census = false`) |
| `metal-native-1440p-encoder-trace` | 1-second Instruments Metal System Trace + CPU sample (diagnostic only) |
| `metal-native-1440p-gpu-frame-device` | Captures one gameplay `.gputrace` for Xcode GPU Debugger |

### Fast iteration workflow
```sh
# Run a one-off cvar override without editing tools/run-profiles.toml
tools/run-cvar metal-native-1440p-bandwidth --cvar native_metal_mid_frame_kickoff=true

# Compare latest run against the previous run (heavy gameplay + GPU union + visual check)
tools/metal-ab latest prev

# Capture matched A/B gameplay frames and inspect gross sanity / 4x ROI crops
tools/compare-ab-frames --help
tools/crop-inspect latest

# Inspect per-encoder GPU timings, frame tail, and latest crash report/logs
tools/encoder-census latest --top 15
tools/frame-last latest
tools/crash-last

# Build and run focused Native Metal unit tests
tools/metal-test

# Reclaim disk space from old out/runs/
tools/storage-gc          # dry-run
tools/storage-gc --apply
```

See [BENCHMARKING.md](BENCHMARKING.md) for clocks, variance caveats, and acceptance rules. See [ENHANCEMENTS.md](ENHANCEMENTS.md) for Native Metal visual settings (anisotropy, shadow/bloom scaling, CAS), >60 Hz timing fixes, HD BC7 texture packs, and save time-travel.

## 4. Troubleshooting

- **Game fails to start / unsupported hash:** Run `tools/verify-game "/path/to/game"` and check [GAME-FILES.md](GAME-FILES.md).
- **Game freezes around frame 600:** Make sure `SDL_AUDIODRIVER=dummy` is **not** set — the guest waits on real audio completion events.
- **No graphics / black window on direct CLI launch:** Ensure `--gpu_plugin=xenos` is passed (`tools/run-game` adds it automatically).
- **Legacy Vulkan / KosmicKrisp / FSR profiles:** Historical experiments and older 720p/120 Hz Vulkan profiles are preserved in git history.
