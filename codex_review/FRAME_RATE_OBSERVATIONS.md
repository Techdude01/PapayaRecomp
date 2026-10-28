# User frame-rate observations — 2026-10-28

User observations from the live Route v3 recording with guest video mode
configured to 90 Hz:

- Frame rate varies considerably by area.
- Some areas appear to exceed 90 FPS/Hz.
- Opening sections, including the credits, appear to run around 30 FPS/Hz.
- The cutscene before gameplay also appears to run around 30 FPS/Hz.

These are user-reported observations, not independently verified telemetry.
The displayed rate, guest swap rate, and physical display refresh may differ;
the reported values above should not be treated as interchangeable measurements.
No cause or additional cap has been established for these sections.

## Priority

**Prioritize gameplay performance.** Defer investigation of opening credits,
cutscene pacing, and apparent rates above 90 until later. These observations
do not authorize changing guest timing, bypassing original branches, or
removing required work to improve benchmark numbers.

For gameplay comparisons, use the portion of Route v3 after the user skips
the cutscene and reaches gameplay. Establish its actual frame/poll boundaries
from retained evidence before selecting a timing window; do not assume the
older Route v2 window still identifies the same scene.

Recording: `26ee0dc58432418bb169c0fd32d99e03`.
The completed trace contains 7,490 polls over approximately 115.44 seconds.
Local evidence: [Route v3 recording](../out/input-recording-v3-20261028/).
