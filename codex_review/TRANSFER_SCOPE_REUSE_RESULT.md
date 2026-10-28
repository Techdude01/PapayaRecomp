# Transfer-to-guest rendering scope reuse — 2026-10-28

Implemented an opt-in continuation of a transfer rendering scope into the next guest draw. It requires exactly the same concrete image view, matching framebuffer extent, one matching color or depth attachment, a containing render area, and no pending clear. Existing barrier submission runs first and still closes scopes when required. Transfer commands and attachment load/store operations remain intact. Classic render passes are unaffected.

`vulkan_reuse_transfer_scope_for_guest` defaults to false. The v3 runner exposes `--reuse-transfer-scope`. The earlier attachment-retention candidate was OFF for this test.

Generic DONT_CARE changes remain deferred: attachment lifetime has not been established. Vendored MoltenVK source also preserves loads/stores for partial attachment rendering; correspondence to the loaded binary was not independently verified.

## Single candidate versus saved baseline

Route v3, 90 Hz guest refresh, hidden 1280×720, async submits, hoisting, C5 and presenter skipping enabled. Audit frames 4000–4499; capture 4500 is retained only for manual QA. No new baseline was run.

| Mean | Saved baseline | Candidate |
|---|---:|---:|
| Swap interval | 13.424 ms | 12.866 ms |
| Swaps/second (1000 / mean interval) | 74.49 | 77.73 |
| GPU frame | 13.363 ms | 12.847 ms |
| Draws/frame | 545.242 | 497.114 |
| Main scopes/frame | 47.636 | 33.418 |
| Transfer scopes/frame | 31.000 | 31.000 |
| Transfer-to-guest reuses/frame | unavailable | 12.994 |

This proves the continuation path executes, but does **not** establish an FPS improvement: the candidate has 8.8% fewer draws, and the saved baseline uses an earlier build. A continued scope stays counted as a transfer scope even after guest work joins it; scope counts are not bandwidth measurements. No image comparison or visual acceptance claim was used.

Build and focused compatibility test passed (12 assertions); parser regression tests passed (10 tests). All 500 audit frame IDs were checked. Job `48ddadd2b6ba4d4ba9f1116a61e76a1d`, route run `700187ffc4c946a9a0b4465203d2ddbb`, completed at capture 4500 with both cleanup flags true. Input replay ends at the selected prefix, so full-trace replay completion is false as expected.

Evidence: `out/transfer-scope-reuse-20261028/`, including build manifest, comparison JSON, candidate receipt/config/CSV/log and frame4500.ppm. Keep the candidate OFF by default pending human gameplay QA and stronger performance evidence. Next investigation should attribute GPU cost within the remaining transfer/resolve work before attempting copy pruning or attachment discard.
