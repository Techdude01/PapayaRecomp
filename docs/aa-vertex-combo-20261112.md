# AA scratch reuse plus vertex batching: fresh paired run

The user explicitly requested combining the first two candidates and testing
them against a fresh control. Descriptor filtering remained off: its previous
zero skipped binds did not establish a benefit, and its apparent timing
reduction was unexplained variation rather than demonstrated eliminated work.

**Accepted by the user on November 12:** enable AA scratch reuse and vertex
batching together by default, with descriptor filtering off. This is an
explicit acceptance of the combination despite its 0.3676 ms mean reduction
falling below the general 1 ms rule. The measured p99 reduction was 1.9288 ms;
one pair does not establish repeatability of that tail improvement. The raw
benchmark verdict remains recorded unchanged.

Production source defaults, packaged app config and normal runner defaults
now enable both features. Historical `amazon-next-control-180` and individual
candidate profiles retain their explicit switches, and no-perf diagnostic
profiles explicitly disable both. The accepted combined B run below is the
saved 180 FPS reference for this baseline; older all-off controls are historical.

| Metric | Fresh control | Combined candidate | Reduction |
| --- | ---: | ---: | ---: |
| Mean | 9.8014 ms | 9.4337 ms | 0.3676 ms |
| Median | 8.5504 ms | 8.5100 ms | 0.0404 ms |
| p95 | 16.7347 ms | 16.3352 ms | 0.3995 ms |
| p99 | 19.1287 ms | 17.1999 ms | 1.9288 ms |

## Matched execution

```
tools/run-game run amazon-next-control-180
tools/run-game run amazon-next-aa-vertex-combo-180
```

- Control: `out/runs/20261113T032022Z-amazon-next-control-180-29b469`.
- Combined B: `out/runs/20261113T032200Z-amazon-next-aa-vertex-combo-180-f4a90a`.
- Each run contains 1800 contiguous captured frames, zero failed/compiling
  draws, zero drawn-count mismatches, and a valid capture.
- Mean draw counts: 286.680 and 286.812 per frame.
- Same verified build identity, packaged config, replay, game and pinned
  KosmicKrisp driver; normal managed cooldown between runs.
- User-requested 180 FPS guest cap, demonstrated in runtime swap logs;
  physical display remains 120 Hz with immediate Vulkan presentation.
- Native 2560x1440 internal rendering, actual 2560x1378 client output, FXAA,
  1536 MB reserve and the same other baseline switches.
- Full attribution, CPU sampling, Instruments and heap diagnostics off.
- Only `native_x_renderer_aa_scratch_cache` and
  `native_x_renderer_batch_vertex_requests` change from false to true.
  Descriptor filtering and tree early-Z stay false.

The dedicated `out/aa-vertex-combo-evaluate.py` retains the original strict
single-switch comparison audit unchanged inside `combo-verdict.json`. For
this explicitly authorized combination it supersedes only the requirement
that exactly one switch change, and requires exactly the two specified
false-to-true changes. Build/config/input/driver/workload/cooldown/capture
checks remain enforced. It reports no combination-validation issues and a
REJECT mean-time verdict. The general runner comparator was not weakened.

## Mechanisms and limits

At the last aggregate, the combined candidate reports 46023 AA input requests,
two texture creations, 46021 hits, no evictions and no failures. Vertex requests
are 340 ranges through 287 calls, with no fallback failures. Both optimizations
therefore trigger together; their individual timing reductions must not be
added to predict the combination's speedup.

Both images pass the established gross black/pink checks. The combined PNG
is the B run's `frame.png`; fine visual acceptance belongs to the user.
No new production code or default setting was changed for this comparison.
The combined named profile and its isolation test were added; all 38 Python
runner tests passed. Existing focused feature tests passed in the preceding
three-candidate task, and the executable was unchanged for this pair.

The acceptance does not establish a repeatable 1.929 ms p99 gain or a new FPS
ceiling from one pair. No additional control, timing repeat or profiler pass
was run when adopting the already-tested settings.

Acceptance validation: rebuilt `cosmic_destruct`, reran both focused AA/vertex
tests and all 39 Python runner tests, checked the packaging script syntax,
then packaged/signed the app. `/Applications/cosmicR.app` resolves to that
updated bundle; its parsed TOML enables both accepted switches, disables
descriptor filtering and tree early-Z, and retains the 1536 MB reserve.
`codesign --verify --deep --strict` passed. No new visible game was launched.
Imported-source default changes are preserved in
`patches/nativex-aa-vertex-accepted-defaults-20261112.patch`, applied after
the earlier three-candidate implementation patch.
