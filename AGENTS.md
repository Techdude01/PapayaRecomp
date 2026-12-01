# cosmicR agent boundaries

- **Preserve guest logic:** No JIT, interpreter, gameplay rewrites, fake success, fake assets, fabricated rendering, or skipped unsupported draws.
- **Reuse ReXGlue first:** Inspect `external/rexglue-sdk/` before adding platform code; add only demonstrated game-specific behavior at the nearest seam.
- **Keep external archives read-only:** Never modify `../cosmic` or dump new files into deprecated `private/`.
- **Never commit user assets or private state:** Keep `default.xex`/assets in ignored `game/`; never commit `generated/`, `out/`, `evidence/`, `.agents/`, `.pi/`, `.qoder/`, `.cursor/`, or any personal absolute path (`/Users/...`).
- **Unknown Xbox behavior stays explicit:** Never fabricate signed-in identities or bypass guest branches.
- **Runtime proof required:** Builds/unit tests alone do not prove guest progression or rendering; exercise the actual runtime path.
