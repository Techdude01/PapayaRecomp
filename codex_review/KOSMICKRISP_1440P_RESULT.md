# KosmicKrisp 1440p diagnostic — 2026-10-28

Requested 2× guest rendering (2560×1440), v3 poll-clock route, 90 Hz guest refresh, audit4000–4499, target4500. Hidden presenter swapchain remains1280×720; this is guest render resolution, not a 1440p onscreen-window benchmark. C5 was deliberately disabled to investigate the user's vertical-band defect. Other established options remained enabled; experimental scope options and detailed timestamp probe were OFF.

Job `923507b4a1554c358f2b2574d3cc2232`, route run `2b83545650104c27a969a9dfbb3d36a0`, completed. Both cleanup flags true; local MoltenVK manifest restored automatically. Driver is the same read-only installed KosmicKrisp development library recorded in `out/kosmickrisp-trial-20261028/driver-provenance.json`.

500 audit rows: mean swap31.132 ms (**32.12 swaps/s**), draws1158.960/frame, resolves17/frame, main scopes59.072/frame, transfer scopes31/frame. GPU timing remains unavailable (selected queue timestampValidBits=0). Exact CSV/config/receipts/log/reference frame are in `out/kosmickrisp-1440p-20261028/`.

Do not compare this directly to the saved 720p baseline or earlier KosmicKrisp run as a driver/resolution speed ratio: resolution, C5 and observed workload differ. There is no matched saved1440p baseline. The user-requested existing baseline was not rerun.

Mechanism evidence: the repeated columns also exist in the earlier720p authentic guest readback, before window presentation. The1440p C5-OFF readback retains repeated columns, so disabling C5 did not eliminate the defect in this diagnostic. This is not visual acceptance of faces/body/eyes; the user's rendering rejection remains in force.

Next focused lead: `VulkanRenderTargetCache` transfer shader generation explicitly swaps40-sample color/depth columns inside80-sample EDRAM tiles. The spatial resemblance motivates checking transfer formats, addressing constants and emitted SPIR-V; it is not proof that this code or the driver is wrong. No speculative workaround has been applied. KosmicKrisp remains unsuitable for default adoption until the defect is understood and human QA passes.
