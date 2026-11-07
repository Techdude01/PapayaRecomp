# cosmicR folder dependencies

All paths below are under `/Users/<user>/Projects`. This map records the resource relocation authorized on 2026-10-23. Arrows mean “uses”; the runner launches cosmicR's existing build.

```mermaid
flowchart TD
    app["cosmicR<br/>out/cosmic-compat-probe"]
    sdk["cosmicR/external/rexglue-sdk<br/>runtime and graphics source"]
    game["cosmicR/game<br/>default.xex and original resources"]
    build["cosmicR/out/cosmic-compat-probe/build<br/>current executable and GPU plugin"]
    runner["cosmicR-gpu-runner<br/>launch and capture tools"]
    jobs["cosmicR-gpu-runner/.gpu-bridge/jobs<br/>run logs and captures"]
    reference["cosmicR/evidence/legacy-ppc/ppc<br/>read-only corroboration"]
    nativex["cosmicR/external/nativex<br/>NativeXRenderer + Diligent"]
    app -->|builds with| sdk
    app -->|codegen input| game
    app -->|links| nativex
    app -->|produces| build
    build -->|runtime data| game
    runner -->|launches through build symlink| build
    runner -->|passes game data path| game
    runner -->|stores evidence| jobs
    app -.->|ppc-inspect only| reference
```

## Runtime dependencies and licensing

See [dependency pins and licenses](dependencies.md) for the pinned Mesa KosmicKrisp revision (`git-c5fb1c3265`), installed-library hash, MIT licensing qualification, and driver fallback/benchmark policy. KosmicKrisp is the default and the only performance baseline; MoltenVK is retained only for compatibility fallback or explicit override.

## Required paths

| Folder | Role | Path binding |
|---|---|---|
| [game](./game) | Local original resources; ignored by Git | Bridge `game_data`, smoke-run defaults, eight probe manifests |
| [SDK](./external/rexglue-sdk) | Current source, local changes and reproducible revision | Probe CMake uses `../../external/rexglue-sdk` |
| [Application project](./out/cosmic-compat-probe) | App source, generation manifests, helper tools and generated PPC | Important custom source remains inside ignored `out/`; preserve it during future cosmicR cleanup |
| [Active build](./out/cosmic-compat-probe/build) | Executable, Vulkan stack and GPU plugin | Runner `.gpu-bridge/native-probe/build` symlink |
| [Runner](../cosmicR-gpu-runner) | Separate tool repository and running bridge service | `.gpu-bridge/config.json`; service was restarted to reload the resource path |
| [Archived PPC reference](./evidence/legacy-ppc/ppc) | Original independent-toolchain evidence | `ppc-inspect`; hashes in `evidence/legacy-ppc/provenance.json` |
| [NativeX + Diligent](./external/nativex) | Active native renderer clones | `external/nativex/provenance.json`; linked from probe CMake |
| Cleanup recovery archive | `../Archives/cosmicR/cleanup-20261023/` | Moved out of tree 2026-11-03; pointer under `evidence/cleanup-20261023-pointer/` |

`rexglue-120fps` and `cosmicR-diagnostic-tools` are SDK worktrees, rather than runtime resource dependencies. The optimization spec references `rexglue-120fps`. `.diagnostic-no-witness-20261023` is a retained diagnostic build. They are outside the old-cosmic retirement scope and remain in place.

## Game resource verification

- All **1,352 ISO filesystem files** matched the extracted resource folder by SHA-256, including `default.xex`.
- Extracted payload: **5,435,433,670 bytes**. No level packs or other original game resources were selectively removed.
- Original ISO: **7,838,695,424 bytes**, SHA-256 `54e7b3f68a7058162e9cf8780193ee84ba44a9c89dc0cbb7a76f6f56cb4b5fff`.
- The old `private/default.xex` and extracted `game/default.xex` were identical: SHA-256 `4e8c3b121081ce26fd3ec61f28e935951a755d7015ae42e23a2c7899b730dd89`.
- After relocation, every extracted file was rehashed at its new path. Eight generation manifests resolve to `cosmicR/game/default.xex`; the bridge config and three smoke-run defaults use the same resource root.
- Per-file verification is retained locally in [game-resource-verification.json](./private/cleanup-20261023/game-resource-verification.json). Assets remain ignored and were not uploaded to GitHub.

## Source and evidence preservation

Six local WIP commits preserved modified/untracked source, tests, tools, documentation and dependency patches across old cosmic and its dirty checkouts. These commits preserve work; no runtime correctness claim is attached to them.

Eight reviewed **source-only snapshots** were then uploaded to the existing private [CosmicRecomp repository](https://github.com/Techdude01/CosmicRecomp), each under `codex/source-preservation-20261023/<original-folder-name>`. Each export has one parentless commit, so original branch history, game assets, binary evidence and private task records were not published. GitHub branch tips were checked against the exact export commit hashes. These branches do not replace GitHub's existing `main`.

| Original checkout | GitHub source snapshot |
|---|---|
| `cosmic` | [c373d37](https://github.com/Techdude01/CosmicRecomp/commit/c373d37b0cac06dc033c9afd17427b6a854426e8) |
| `cosmic-renderer-implementation` | [a72f180](https://github.com/Techdude01/CosmicRecomp/commit/a72f180d04d40c862ff0dd412665485e0755038b) |
| `cosmic-agent-luna-diagnostic` | [addd12b](https://github.com/Techdude01/CosmicRecomp/commit/addd12b08c6957cfad8e0c02cf6218e71b8b2a91) |
| `cosmic-agent-luna-provenance` | [70733c1](https://github.com/Techdude01/CosmicRecomp/commit/70733c17619afa514410916439e4e72ba884ece4) |
| `cosmic-worktree-session-suspicious-quail-g8vm` | [ff2d3a7](https://github.com/Techdude01/CosmicRecomp/commit/ff2d3a75555690c0bd444646ae0e1259e6f4991f) |
| `cosmic-preseed-frontier` | [199f9cf](https://github.com/Techdude01/CosmicRecomp/commit/199f9cf73f993fb3914deda571aa88c5994c5989) |
| `cosmic-review-optionb` | [39fc5e7](https://github.com/Techdude01/CosmicRecomp/commit/39fc5e7ee276e8e5f403257928cc9862330cacf2) |
| `cosmic-agent-luna-research` | [066d112](https://github.com/Techdude01/CosmicRecomp/commit/066d11227bf527e90ea1b90086b3f33e28107cc5) |

The [preservation manifest](./docs/old-cosmic-preservation-20261023.json) records local commits, remote snapshot commits and reviewed file hashes. Full original histories, including local branches/stashes, remain in the verified recovery bundle at `private/cleanup-20261023/old-cosmic-all-refs.bundle`. Dependency recovery bundles and source patches preserve the modified XenonRecomp/XenosRecomp checkouts separately.

Non-build local files were deduplicated into a private archive, including original evidence, unrelated device assets and task records. **25,626 unique blobs**, totaling **11,904,083,260 bytes**, were compressed into **1,965,089,995 bytes**. Every archived blob was read back and SHA-256 verified. The accompanying manifest maps original paths, permissions and hashes. Regenerable build trees, installed packages and compiled app bundles were excluded; the verified extracted game resources replace the disc image for cosmicR's runtime inputs.

Recovery artifacts are local, ignored, and retained under [private/cleanup-20261023](./private/cleanup-20261023). They are outside the next cosmicR cleanup's deletion scope unless explicitly reviewed.

## Runtime and retirement result

Data profile: **data-retail**, using the original extracted resources and XEX under `cosmicR/game`. No runtime, guest logic, shaders or renderer implementation changed.

Before retirement, ran:

```sh
../cosmicR-gpu-runner/tools/gpu-bridge run --duration 30 --capture-frame 120 --resolution-scale 1 --quiet --capture-ppm
```

Job `3bc249e31b434f8cb15a741940300e40` used the new root, recorded actual draws/resolves, and produced a genuine 1280×720 guest frame-120 PPM. The 30-second timeout was expected. The outer bridge verified cleanup; the inner supervisor could not independently probe its process group. No visible-window or gameplay claim is made.

After the verified source publication, private archive checks and process/working-directory checks, removed old `cosmic` and its seven linked checkouts listed above. Also removed the empty `cosmic-preseed-perf` folder. The original 7,838,695,424-byte ISO was removed with old cosmic; every extracted resource remains. The runner, SDK worktrees, diagnostic build and all current cosmicR build/experiment folders remain in place.

After deletion, repeated the same command with `--duration 10`. Job `f96c231411bb4d6a8bfaa759d704a8a7` again produced a genuine frame-120 capture from the new resource root, with draws/resolves and outer cleanup verified. Old cosmic was absent during this run. This verifies startup resource loading and guest output after retirement; full presentation and later game progression were not tested. The runner's conservative `gpu_path_verified` remains false because a recognized host-present diagnostic was absent; `guest_capture_verified` is true. This is not a new rendering milestone.

The [post-removal result](./private/cleanup-20261023/post-removal-runtime-check.json) and [retirement checks](./private/cleanup-20261023/retirement-check.json) retain exact paths and outcomes. The helper `out/cosmic-compat-probe/tools/ppc-inspect 0x82472178` was also exercised with the relocated read-only reference directory.

Rounded `dust` inventory changed from **63 GB to 35 GB** for Projects, a reduction of approximately **28 GB** in reported folder usage. This is a folder measurement, not an APFS physical-space guarantee. cosmicR now occupies about **25 GB**, including **5.1 GB** of extracted game resources and **2.1 GB** of private recovery/reference material. The resource folder includes all ISO filesystem files; no speculative pruning of game data was performed.

Next cleanup scope is cosmicR's own build/log/experiment directories, after preserving its custom app source currently under ignored `out/`. Recovery archives and original game resources are not disposable build output. The pre-cleanup inventory remains in [projects-cleanup-audit-20261023.md](./docs/projects-cleanup-audit-20261023.md).
