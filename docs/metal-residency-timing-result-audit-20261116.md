# Residency/timing verification audit — 2026-11-16

Read-only audit of `carbon-metal-residency-timing-results.txt` against run `out/runs/20261116T125732Z-metal-edram-180-verification-bcb29f`. No new game run or source change.

Final 100 complete frames (12740–12839), valid_capture=true:

- Interval 6.202835 ms, reciprocal-mean guest timing FPS 161.2166.
- Draw inclusive 2.871157 ms, residency/binding 0.469285 ms.
- Previous fc7144: interval 6.418280 ms, draw 3.116233 ms, binding 0.766437 ms. Improvements are 0.215445, 0.245077 and 0.297153 ms respectively. Do not add inclusive scope savings together.
- Original 91a0df interval 6.790404 ms: overall saved-baseline improvement 0.587568 ms, which merits review under the 0.5 ms policy but does not reach the 1 ms automatic performance acceptance threshold. This is one candidate observation, not a replicated pair.
- Shader borrowing remains effective: parent 0.125726 ms. Texture hash 0.668323 ms; GPU wait 0.002363 ms. Draw parent is now measurably cheaper; the original linear-residency penalty is largely removed.
- Signed outside-executor balance +0.040272 ms; previous-frame serialization 0.095495 ms. The earlier systematic negative balance is repaired in this window; this does not prove every path is perfectly attributed.

## Correction to the GPU section

The reported last-100 submission statistics pool two streams: 57 executor command buffers plus 43 drawable presentation buffers. Their 3.613326 ms completion spacing is a mixed-stream event spacing and cannot directly establish ~160 guest FPS. It also explains the reported 3.923267 ms mixed mean envelope.

Filtering by presentation=false gives 100 executor submissions from guest frames 12740–12839:

- Mean executor command-buffer envelope: 6.296848 ms.
- Mean completion spacing (99 intervals): 6.342138 ms, about 157.7 executor completions/s for this window.
- Frame-timing reclaim-based envelope mean: 6.281981 ms; results are associated with observation/reclaim time, so this is a slightly shifted sample.

Presentation-only last 100 has mean envelope 0.556018 ms and completion spacing 8.336637 ms, about 120 display submissions/s. These IDs are a separate namespace, 8753–8852, and are not guest frame IDs.

Guest interval timing excludes the serialization performed after its timestamp and before resetting frame_start. Therefore reciprocal reported interval (~161.2) need not equal executor completion or drawable cadence. Preserve these separate metrics. Envelope duration is not exclusive hardware busy time.

The performance fix is supported; the GPU paragraph needs corrected stream separation. Native-1440p per-pass GPU attribution remains pending, and shader/resolve changes should be selected using that evidence rather than the mixed submission average.
