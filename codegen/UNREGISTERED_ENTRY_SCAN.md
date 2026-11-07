# Unregistered entry-point scan — 2026-11-07

Companion to `thunk_bctr_gap_scan_20261103.toml`. That include seeds only gaps
ending in `mtctr; bctr`. This scan covers the *other* classes, after the
`0x8210BB88` fatal.

## Method

1. Registered set: `generated/default/cosmic_destruct_init.cpp` (21,395 entries).
2. Old-cosmic bodies: all 14 `evidence/legacy-ppc/ppc/ppc_recomp.*.cpp`
   (21,906 functions) — read-only corroboration.
3. Missing = old-cosmic function not registered in the new tree: **522**.
4. Drop bodies with no terminator (416): these are runtime-function emissions
   whose trace `lwz r18,-3024(r5)` / `lwz r16,N(0)` parse is a disassembler
   artifact and which fall off the end without `blr`/`bctr`/`b`. Not code.
5. Of the 106 terminated survivors, keep only those that appear as a literal
   address anywhere in old-cosmic (4) — an address nothing references cannot be
   entered — plus `0x8210BB88`, proven at runtime.
6. Exclude anything already in `codegen/thunk*.toml` (25 seeded).

## Result: 5 to add

| Address | Body | Gap before next | Why it is a real entry |
| --- | --- | --- | --- |
| `0x8210BB88` | `mr r3,r4; li r4,0; b 0x82132d38` | +16 B | **FATAL in run 008 at 14:14:16** — proven entry |
| `0x822006F8` | `li r3,0; blr` | +24 B | clean 8-byte accessor, next func starts after |
| `0x82200700` | `li r3,1; blr` | +16 B | same |
| `0x82203240` | `li r3,4; blr` | +8 B | same |
| `0x82208ECC` | `li r3,0; blr` | +20 B | same |

None has a direct `bl` caller — that is why the analyzer never seeded them. All
five are reached through a computed pointer (function table / vtable). This is
the same root class as the bctr thunks, but the bodies are tail-calls and
constant accessors, so they are seeded here rather than in the bctr include.

## Deliberately not seeded (101)

- 75 single-`blr` bodies. Old-cosmic emits a bare `blr` function at every
  apparent boundary; with no distinguishing body there is no way to tell a real
  virtual slot from boundary noise. Seeding them would add 75 registrations of
  unknown validity.
- 26 tail-call fragments that sit inside a longer neighbour body (for example
  `0x82407DC8`, whose `b 0x82407E3C` jumps *forward* within its predecessor —
  evidence of mis-decoded boundary, not a separable function).
- Plus the 416 unterminated artifacts from step 4.

## Re-running

Rebuild the evidence-backed set with the same rules:

```sh
# 1. registered set from the current tree
grep -oE '\{ 0x[0-9A-F]+, sub_' generated/default/cosmic_destruct_init.cpp
# 2. old-cosmic bodies
grep -oh "PPC_FUNC_IMPL(__imp__sub_[0-9A-F]*)" evidence/legacy-ppc/ppc/*.cpp
# 3. set difference, then keep bodies ending in blr/bctr/bdz/b, then keep those
#    appearing as a literal 0xADDRESS in the same sources.
```

Re-run after a fatal, not on a schedule: the entry set is stable, so a new
address here means new code was reached, which is itself the finding.
