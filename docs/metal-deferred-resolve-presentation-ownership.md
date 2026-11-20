# GPU color resolve batching and presentation ownership

Fast-mode color resolves now defer completion synchronization to active submission
boundaries rather than stalling on per-resolve CPU waits. Color resolves encode compute
directly into the shared `SubmissionBatch`, preserving exact command-encoder order
relative to preceding and succeeding draws and clears.

## Resolution Attribution Breakdown

With explicit timing scopes (`timing::ResolveCpuValidationEncoding`,
`timing::ResolveOffsetHandling`, `timing::ResolveCompletionWait`):
- `resolve_cpu_validation_encoding`: ~0.05-0.07 ms (validation, pipeline & buffer binding, thread dispatch)
- `resolve_offset_handling`: ~0.0008-0.0010 ms (cached offset map lookups and max-offset bounds checks)
- `resolve_completion_wait`: 0.0 ms when deferred (previously ~10-11 ms of `GpuWait` per resolve)
- Total resolve CPU wall time dropped from ~16.7 ms to ~4.8-5.9 ms per present interval.

## Reversible Experimental Path: Defer Color Resolve

A new init-only cvar `native_metal_defer_color_resolve` (default `true`) controls whether
fast-path GPU color resolves defer completion:
- **Assumption 1**: Guest CPU does not synchronously read scattered color bytes from
  guest physical memory prior to submission boundaries (`kPresent`, `kEndTiling`,
  `kFrameEnd`, or depth resolve).
- **Assumption 2**: Subsequent GPU draws consuming the resolved texture as an SRV
  read from the private Metal texture via Metal's automatic hazard tracking and encoder
  ordering within the shared command queue/buffer.
- **Assumption 3**: Submission boundaries call `submission.Flush(error)` before presentation
  or tile completion, guaranteeing all GPU writes have completed.
- Setting `--native_metal_defer_color_resolve=false` reverts immediately to synchronous
  per-resolve `waitUntilCompleted`.

## Completion-Fenced Draw Pool (Priority 4)

In `src/native_metal_draw.mm`, deferred draws now reuse uniform/descriptor buffers,
vertex fetch staging buffers, and planar video textures from a completion-fenced
slot pool (`DrawResourceSlot`):
- `batch_id` on `SubmissionBatch` increments upon GPU completion of each batch.
- Each deferred draw in a batch claims a unique slot index; once the batch flushes
  and finishes on the GPU, the pool slot index resets to 0 and all buffers/textures
  are safely reused without allocation.
- In `ExecuteStencilDraw`, buffers are statically reused across synchronous draws.
- Completely eliminated the ~13 `newBufferWithLength` calls per draw, dropping peak
  draw execution latency from 27.6 ms to 7.0 ms.

## GPU Depth Resolve & Writeback (Priority 5)

Depth resolves (`ResolveDepth`) now use a GPU compute scatter kernel (`ResolveDepthGpu` in
`src/native_metal_depth_resolve.mm`):
- Packs D24S8 low-byte-first (`z24 << 8 | stencil`), applies Xenos `Endian::k8in32`
  swapping, and scatters directly into shared guest physical memory in one GPU compute pass.
- In fast mode, depth resolves encode into the active `SubmissionBatch` and defer completion
  synchronization to boundary points (`kPresent`, `kEndTiling`, `kFrameEnd`).
- `resolve_guest_writeback_and_evidence` dropped from 0.96 ms to 0.000 ms (eliminated CPU loop).
- `depth_readback` dropped from 1.34 ms to 0.045 ms.
- Total `resolve` CPU wall time dropped to ~1.00 ms (down 94% from baseline 16.74 ms).

Presentation (`case Command::Type::kPresent` and `Backend::PresentQuad`) now directly
binds and presents from the resolved private `MTLTexture` when:
1. Physical destination address matches front-buffer base (`r.address == f.physical_address`).
2. Format is RGBA8 (`r.format == 6`), endian matches (`r.endian == f.endian`), and dimensions
   match or exceed front buffer (`r.width >= f.width && r.height >= f.height`).
3. Covered region spans the full front buffer rect (`covered_min_x == 0 && covered_min_y == 0 && covered_max_x >= f.width && covered_max_y >= f.height`).
4. Resolved texture is fresh and has not been invalidated by CPU writes (`!r.dirty_by_cpu`).

When authoritative ownership is satisfied:
- Bypasses redundant guest-memory `FrontBufferAddresses` generation (921,600 addresses) and `std::max_element` scan.
- Bypasses `ValidateFrontBufferWrites` 921,600-element loops.
- Bypasses staging buffer allocation and 3.6 MB CPU `memcpy`.
- Bypasses GPU compute `decode` dispatch pass, binding the resolved texture directly to the quad render pass.
- Present CPU acquire/upload/encode/submit dropped from ~5.3 ms down to ~0.04-0.07 ms.
- If any check fails, presentation seamlessly falls back to guest-memory decode.
