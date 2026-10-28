# Cleanup executed — 2026-10-27

The user subsequently authorized removing unneeded files. This first batch
reclaimed **3.029 GiB of logical file data**, with approximately **3.0 GiB**
less project block usage after including compressed archives and metadata.

| Action | Count | Before | Retained |
| --- | ---: | ---: | ---: |
| Losslessly archive historical closed logs, then remove originals | 1,006 | 2,800,488,943 bytes | 75,881,729 compressed bytes |
| Remove regenerable inactive LTO `.o`/`.pch` files | 947 | 527,854,524 bytes | Source, configuration, binaries and other build files preserved |

Log selection was limited to regular top-level `.log` files in
`out/cosmic-compat-probe/build/logs/` modified before October 27 local time,
plus the closed historical
`out/face-stage-20261020/tf14-fp32-probe/status.log`.
The exact manifest, rather than this selection description, records the
files actually processed.

Project usage was approximately **30,645 MiB before** this batch and
**27,541 MiB afterward** (29.9 → 26.9 GiB). The volume reported **23 GiB
available afterward**, versus about 19 GiB at the start. Volume-wide free
space can also change due to other processes and APFS accounting.

## Verification and preserved material

- Bridge reported idle before deletion and afterward. `lsof` reported no open
  files in the selected log/LTO locations. No job or service was stopped.
- Every archived log was fully decompressed and its SHA-256 checked against
  the original before deletion. Original size, mode, mtime, path, and hash are
  retained. Files were rechecked for changes before unlinking.
- All 1,953 selected originals were confirmed absent, and all 1,006 archives
  remained present. Seven protected file hashes were unchanged, including the
  active executable, runtime and GPU plugin, app CMake files, original XEX,
  and legacy-reference provenance manifest.
- Game resources, private recovery/reference archives, Git data, SDK source
  and build outputs, active app binaries, test build, generated PPC, captures,
  current FPS workspace and October 27 app logs were preserved.
- Alternate LTO binaries and the entire TF14 reference build were retained;
  only the explicitly listed LTO object/header-cache files were removed.
- No build or runtime validation was needed for log compaction and removal of
  inactive intermediate files. No guest progression or rendering claim follows.

## Recovery and audit trail

All cleanup artifacts are local under
[out/storage-cleanup-20261027](../out/storage-cleanup-20261027):

- [manifest.json](../out/storage-cleanup-20261027/manifest.json): exact file
  actions, hashes, metadata, archive paths, and completion state.
- [archives/](../out/storage-cleanup-20261027/archives): gzip logs arranged by
  original relative path, with `.gz` appended.
- [protected-files.json](../out/storage-cleanup-20261027/protected-files.json):
  before/after sentinel checksums.
- [cleanup.rb](../out/storage-cleanup-20261027/cleanup.rb): executed planning,
  archive-verification and allowlist deletion script. Its completed manifest
  prevents repeating the deletion mode.
- [restore-log.rb](../out/storage-cleanup-20261027/restore-log.rb): restores
  one manifest-listed log, verifies content and restores mode/mtime; refuses
  to overwrite an existing path. Syntax checked; no original was restored
  during this batch because all archive contents were already readback-verified.

Example recovery, from the project root:

```sh
/usr/bin/ruby out/storage-cleanup-20261027/restore-log.rb \
  out/cosmic-compat-probe/build/logs/memseed3.log
```

The LTO intermediates are regenerable through the existing CMake build;
removing them can make a later LTO rebuild slower. They were not archived.

## Remaining storage

The largest remaining pool is captures and diagnostic evidence. No images,
snapshots, or sibling runner jobs were pruned in this batch. Their retention,
reference mapping, and possible exact-content deduplication still require
the separate review described in [CLEANUP_SPEC.md](CLEANUP_SPEC.md). This
batch does not classify unresolved rendering evidence as unneeded.
