# Game files

cosmicR contains no game data. You need the Xbox 360 release of *Ben 10:
Ultimate Alien — Cosmic Destruction*, copied from your own disc or a dump you
made.

## What a supported copy is

Recompilation is static: the PPC-to-C++ translation bakes guest addresses into
the binary. Therefore one build of cosmicR runs exactly one build of
`default.xex`. A different region, revision, or repack will boot into garbage,
render a black frame, or crash inside guest code — it will not "mostly work".

Supported builds are listed in [`supported-hashes.json`](supported-hashes.json):

| Profile | Size | sha1 | sha256 |
| --- | --- | --- | --- |
| `x360-retail` | 7,708,672 | `2d31e5bf00108ebe49b6a9210ad24a4672fc96ea` | `4e8c3b121081ce26fd3ec61f28e935951a755d7015ae42e23a2c7899b730dd89` |

Verify your copy yourself:

```sh
shasum -a 1 "/path/to/game/default.xex"
shasum -a 256 "/path/to/game/default.xex"
```

## Required layout

The folder you point cosmicR at must contain `default.xex` **directly**, with
the asset folders beside it:

```
<game root>/
├── default.xex
├── system.cnf
├── nxeart/
├── $SystemUpdate/
├── fmv/
├── global/
└── l_chin/ l_cred/ l_mili/ l_pari/ l_romd/ l_romn/ l_rush/ l_titl/ l_tokd/ l_tokn/
```

`tools/verify-game` checks all of this, plus that your saves location is
writable:

```sh
tools/verify-game "/path/to/game"
# optional: check a specific save location
tools/verify-game "/path/to/game" --user-data "$HOME/somewhere/writable"
```

Exit codes: `0` ok, `1` unsupported XEX, `2` missing asset folder, `3` saves
location not writable, `4` path is not a game folder.

## Where cosmicR looks

Launching with no arguments resolves, in order:

1. `game/` next to the executable (drop-in use)
2. `../../game/` and `../../../game/` relative to a bare binary in `out/`
3. `~/Library/Application Support/cosmicR/game/`

Saves default to `~/Library/Application Support/cosmicR/`, laid out as
`<xuid>/<title_id>/<content_type>/` by the guest's content manager.

Override either explicitly:

```sh
cosmicR --game_data_root="/Volumes/Xbox/game" \
        --user_data_root="$HOME/Library/Application Support/cosmicR" \
        --gpu_plugin=xenos
```

## Troubleshooting

| Symptom | Cause |
| --- | --- |
| Error dialog: `--game_data_root was not provided.` | No folder found in the locations above, and none passed on the command line. |
| `Entrypoint XEX not found` | The folder has no `default.xex` at its top level (often a nested `game/game/`). |
| Black window, then exit | Wrong XEX build, or a missing asset folder. Run `tools/verify-game`. |
| Runs but looks visually wrong | Known in-game rendering defects; check the issue tracker before reporting. |
| No audio and the guest stalls around frame 600 | Audio device unavailable. The guest blocks on audio completion events; it must be muted, not disconnected. |

Do not substitute a ripped asset pack from another release to fix a missing
folder — the assets must come from the same copy as the verified `default.xex`.
