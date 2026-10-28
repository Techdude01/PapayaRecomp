# KosmicKrisp local driver trial — 2026-10-28

**Subsequent manual QA rejected this driver trial due to vertical bands. See [rendering defect](KOSMICKRISP_RENDERING_DEFECT.md). Do not adopt it based on the FPS figures below.**

Completed a v3 replay through frame 4500 with **zero source-code changes**. The existing Vulkan loader loaded `/Applications/Astris.app/Contents/Frameworks/libvulkan_kosmickrisp.dylib` read-only. Runtime logs confirm `driverName: KosmicKrisp`, `driverID: MesaKosmickrisp`, `driverInfo: Mesa 26.2.0-devel (git-c5fb1c3265)`. This is an installed development driver, not a newly downloaded current SDK release or an approved redistributable dependency.

Only the local ignored MoltenVK ICD manifest was temporarily replaced with a manifest selecting that absolute library path. Original bytes were backed up and restored exactly after completion. No application, source, or resource from Astris was modified or copied into the project. Driver path/hash and executable/runtime/plugin/loader hashes are recorded in `out/kosmickrisp-trial-20261028/driver-provenance.json`.

## Historical baseline comparison

V3 recorded inputs, poll clock, 90 Hz guest refresh, hidden 1280×720, frames 4000–4499, capture4500 only. Hoisting, C5 and presenter skip ON; both experimental rendering-scope options and transfer timestamp probe OFF. Existing async MoltenVK environment value was retained for configuration consistency; it does not establish any KosmicKrisp setting.

| Mean | Saved MoltenVK baseline | KosmicKrisp trial |
|---|---:|---:|
| Swap interval | 13.424 ms | 11.111 ms |
| Swaps/s (1000 / mean interval) | 74.49 | 90.00 |
| Draws/frame | 545.242 | 391.430 |
| Successful resolves/frame | 17 | 17 |
| Main scopes/frame | 47.636 | 50.914 |
| Transfer scopes/frame | 31 | 31 |
| Reported GPU frame | 13.363 ms | 0 — unusable |

The candidate reaches the configured 90 Hz rate in this window, but **does not prove a matched-workload driver speedup**: average draw count is 28.2% lower, the route can diverge with timing, the driver has different pipeline compilation behavior, and the saved baseline uses an earlier application build. No new baseline was run. Zero GPU telemetry must not be interpreted as zero GPU work or compared numerically to the baseline. Further work should diagnose timestamp support separately and obtain human gameplay QA before adopting this driver. Frame4500 is a QA reference only; no pixel comparison or model visual acceptance was performed.

Job `568b4e8e8c534f738465b6a7ef71f64b`, route run `b7927db68c8441aba58c1f467b46e473`: capture complete, all 500 expected audit rows present, both cleanup flags true. Full input replay completion is false because capture4500 intentionally stops before the end of the recorded trace. Evidence/config/receipts/CSV/log/reference frame and summary are under `out/kosmickrisp-trial-20261028/`.

The runtime reports `timestampValidBits=0` for the selected queue, explaining why the existing audit reports zero GPU timing: timestamp queries are unsupported there. A future report should mark those fields unavailable rather than zero.

MoltenVK remains the normal driver. This trial neither changes distribution packaging nor promotes KosmicKrisp to the default.
