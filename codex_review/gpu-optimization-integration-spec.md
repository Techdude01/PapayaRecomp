# Later integration amendments

Optional companion to
[gpu-optimization-integration-spec.md](../docs/gpu-optimization-integration-spec.md).
See [scope](README.md). Its October 17 revisions, worktree state, paths, and
measurements are historical; verify current equivalents before reusing them.

Before eventually retaining or distributing the current optimization set:

1. Preserve the original reports and append corrections with experiment IDs.
   Separate implementation state, diagnostic evidence, comparative performance,
   correctness coverage, user visual acceptance, and default-promotion status.
2. Record pinned SDK revision plus dirty-patch hashes, build configuration,
   licenses, executable/runtime/plugin hashes, loaded paths, signatures and
   effective settings. A staged library and a loaded library are different
   evidence requirements.
3. Keep async, hoist, C5 and presenter changes independently configurable.
   Preserve current unrelated edits and archived evidence. This review requests
   no commits, merges, resets, bridge restarts, or default changes.
4. Resolve Option A's production fallback coverage and matched 1440p gap before
   describing its requested promotion conditions as satisfied. Revalidate cold
   and warm startup and relevant gameplay transitions; sampled stable frames
   do not establish all lifetime or ordering invariants.
5. For presenter work, distinguish hidden guest capture correctness from actual
   host presentation/recovery. Document remaining user checks instead of claiming
   hidden PPM output proves the visible path.
6. Retain a complete signed known-good build/config/cache set. If later rollback
   is needed, restore that coherent set at an idle, authorized boundary rather
   than resetting source or replacing files used by another active worker.

Use [GPU_PASSES_SPEC.md](GPU_PASSES_SPEC.md) for the suggested order:
Option A hardening, C5 stacked on A, presenter repaint, then measured C/D or
transfer work. Option B remains last if there is a demonstrated reason to do it.
