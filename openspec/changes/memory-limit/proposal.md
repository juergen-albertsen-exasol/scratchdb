## Why

scratchdb holds all table data in memory and runs every query in memory with no
bound: each session has its own unbounded DataFusion runtime, and table data is
not counted at all. A large `INSERT` or a sort over a big Parquet file can take
the whole machine down instead of failing cleanly or spilling. Before more
interfaces (Postgres wire, HTTP, MCP) let several clients share one process,
the process needs one memory budget that is set and inspected through SQL.

## What Changes

- **`SET GLOBAL <name> = <value>`**: new statement for settings that apply to
  the whole process. In this change the only global setting is `memory_limit`.
  `SET GLOBAL` on a session setting fails; `SET memory_limit` (without
  `GLOBAL`) fails with a hint to use `SET GLOBAL`.
- **`memory_limit` setting**: one limit for the whole process, covering both
  table data and query memory. Default 80% of the machine's memory (or of the
  container's memory limit, if lower). Sizes are written as `'4GB'` (1000-based
  units `B, KB, MB, GB, TB`), `'4GiB'` (1024-based units `KiB, MiB, GiB, TiB`),
  plain bytes, or `'80%'` of memory; units are case-insensitive. `SHOW
  memory_limit` and `SHOW ALL` show it in a binary unit (`'4.0 GiB'`), which
  `SET GLOBAL` accepts again.
- **Lowering the limit** below the memory held by table data fails; memory held
  by running queries does not count.
- **Inserts beyond the limit fail**: `INSERT` and `CREATE TABLE ... AS` that
  would push table data past the limit fail and change nothing. Queries share
  the memory that tables do not hold; operators that can spill (sort, grouped
  aggregation, join) spill to temporary files, and queries that cannot spill
  fail.
- **New error category `resources`**, with the stable message fragment
  `memory limit`, for failures caused by the limit. **BREAKING**: DataFusion's
  resource-exhaustion errors were reported as `execution` until now.
- **`scratchdb_memory()` table function**: one row with `memory_limit`, `used`,
  `used_by_tables` and `available`, all in bytes.
- **`SET datafusion.runtime.memory_limit` is rejected** with a hint to use
  `SET GLOBAL memory_limit`: DataFusion's own per-session setting would replace
  the shared memory pool and escape the limit.

SQL surface: `SET GLOBAL`, the `memory_limit` setting (`SET GLOBAL`, `SHOW`,
`SHOW ALL`), the table function `scratchdb_memory()`, the error category
`resources`.

## Non-goals

- Global defaults for session settings (`SET GLOBAL datafusion.execution.batch_size`).
  `SET GLOBAL` can be extended to them later without breaking anything.
- Per-session, per-query or per-user memory limits (user limits belong with
  step 4, users and permissions).
- Per-query memory details and running-query system tables (step 7).
- A command-line option for the memory limit; `scratchdb -c "SET GLOBAL ..."`
  covers scripted use. Global settings do not survive a restart.
- Limits on temporary spill files (`datafusion.runtime.max_temp_directory_size`
  keeps DataFusion's default) and evicting table data to disk.
- Fixing the category of other invalid `SET` values (today an invalid
  `batch_size` reports `internal`); only `memory_limit` values are specified here.

## Capabilities

### New Capabilities
- `memory-management`: the process-wide memory limit (`SET GLOBAL
  memory_limit`, `SHOW`), size formats, what counts against the limit, inserts
  and queries at the limit, lowering the limit, and `scratchdb_memory()`.

### Modified Capabilities
- `sql-admin`: new requirement "Global settings" (`SET GLOBAL` semantics, errors
  for non-global settings and for `SET` on a global setting).
- `query-execution`: "Categorized errors" gains the category `resources`.

## Impact

- `crates/core`: `Database` owns one `RuntimeEnv` with a new resizable fair-spill
  memory pool (new module `memory.rs`), and global settings; `Session` uses the
  shared runtime instead of creating its own; `ScratchTable` holds a memory
  reservation for its data; `session.rs` intercepts `SET GLOBAL`, `SET
  memory_limit`, `SHOW memory_limit`, `SHOW ALL` and `SET
  datafusion.runtime.memory_limit`; `error.rs` gains `ErrorCategory::Resources`.
- CLI: error output shows the new category; no other change.
- New dependency: `sysinfo` (MIT) to read total memory and the cgroup limit.
- Docs: `AGENTS.md` capability list and integration notes, `openspec/config.yaml`
  naming rule, `README.md`, `ROADMAP.md`.
