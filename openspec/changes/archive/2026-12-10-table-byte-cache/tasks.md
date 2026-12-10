## 1. Tests first

- [x] 1.1 SLT `tests/slt/memory-management/table_byte_cache.slt`: every scenario of "Table byte cache"
- [x] 1.2 SLT `tests/slt/memory-management/cache_contents.slt`: every scenario of "Cache contents through SQL"
- [x] 1.3 SLT `tests/slt/memory-management/memory_usage.slt`: the modified scenarios of "Memory usage through SQL"
- [x] 1.4 Zig tests: `exec/cache.zig` (hit and miss, promotion, demotion beyond 80%, eviction order probationary first, pinned entries skipped, a released file's entries dropped and pinned ones freed at unpin, reclaim under a taken lock frees nothing), `session/accounting.zig` (the reclaimer runs before a refusal; refused when it frees too little)

## 2. Implementation

- [x] 2.1 `exec/cache.zig`: `Cache` with SLRU lists, keys, pinning, `reclaim`, `dropFile`, stats and listing (D2, D4, D7)
- [x] 2.2 `session/accounting.zig`: `Reclaimer`, called in `reserve` before refusing (D1)
- [x] 2.3 `exec/stored.zig`: `File.id`, `File.cache`; `Group.open` through the cache for `push`, not for `Cursor` (D3, D4)
- [x] 2.4 `exec/pipeline.zig`: `Env.cache` into `stored.push`
- [x] 2.5 `session/session.zig`: the cache in `Database` (hook installed at the final address, trimmed by `applyMemoryLimit`, freed after the catalogs), spill gauge with evictable bytes, `scratchdb_memory()`'s `used_by_cache`, rows of `scratchdb_cache()` with names from the current snapshots and `scratchdb_cache_stats()` (D1, D5)
- [x] 2.6 `plan/binder.zig`: the two table functions and the new column (D5)

## 3. Docs

- [x] 3.1 `AGENTS.md` (engine notes, layout of `src/exec/`), `ARCHITECTURE.md` (memory, Parquet scan, modules), `README.md` (functions), `ROADMAP.md` (14.2 done, 14.3 next) — `ROADMAP.md` when archiving

## 4. Verification

- [x] 4.1 `zig build check` passes
- [x] 4.2 `openspec validate table-byte-cache --strict` passes
