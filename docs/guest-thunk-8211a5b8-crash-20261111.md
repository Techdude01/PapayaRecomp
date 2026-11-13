# Missing indirect guest entry 0x8211A5B8

Checkpoint status (2026-11-12): the function seed and test source remain local
uncommitted work. The current root CMake file does not define
`guest_indirect_thunk_test`; the historical build command below is not currently
reproducible until that target is wired and validated. This report records the
earlier investigation and does not claim the crash-point retry is complete.

The 120 Hz VSync playthrough aborted at local time 2026-11-10 20:37:57,
near renderer frame 23100, with an invalid/unregistered call to `0x8211A5B8`.
The crash report's faulting stack reaches `InvalidFunctionTrap` from
`sub_82200BF0`, followed by `sub_822010E0` and `sub_822012D0`. Logs and the macOS
crash report are archived under run `20261111T013430Z-play-120-vsync-452f0e`.

The address was absent from the active generated registration table. Its
neighbors begin at `0x8211A5A8` and `0x8211A5C8`. Read-only archived decoder
output corroborated a complete three-instruction forwarding thunk in that gap.
The archived source is `evidence/legacy-ppc/ppc/ppc_recomp.5.cpp`, revision
`3e28baffe262507123e231b0d9f651829ff9ac45`, with provenance under
`evidence/legacy-ppc/provenance.json`.

Added an explicit function seed to `codegen/unregistered_entry_points.toml`.
ReXGlue regenerated the body directly from the verified supported XEX and
emitted the same instructions:

```asm
mr r3,r4
li r4,0
b 0x82132D30
```

The existing target `0x82132D30` stores r4 at object offset 1316 and returns.
The new entry is now in both generated registration and image mapping tables.
The tracked change seeds codegen. Generated source remains derived and ignored.

## Validation

- `tools/verify-game game` passed.
- `cmake --build out/build/mac-arm64-release --target cosmic_destruct_codegen -j 6` passed.
- `cmake --build out/build/mac-arm64-release --target guest_indirect_thunk_test cosmic_destruct -j 6` passed.
- `out/build/mac-arm64-release/guest_indirect_thunk_test` passed. The test links
  the actual generated game object code and invokes the thunk. It checks register
  forwarding, preserved LR, the original four-byte zero store, and unchanged
  surrounding memory. It uses a synthetic memory buffer and performs no game I/O.
- The rebuilt game reopened through `tools/run-game run play-120-vsync` as run
  `20261111T014201Z-play-120-vsync-24cd47`. Startup logs confirm FIFO and 120.1
  guest swaps/s after initialization. The window is unlimited and under user control.

The original crash point still requires the player's retry. This missing entry
and the earlier robot-terminal cadence failure have separate evidence. The
robot event's timing cause remains unresolved.
