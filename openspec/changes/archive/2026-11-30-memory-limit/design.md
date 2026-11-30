## Context

Today every `Session` builds its own `SessionContext` with DataFusion's default
`RuntimeEnv`, whose memory pool is unbounded (`session.rs`, `Session::open`).
Table data (`ScratchTable`, copy-on-write `Arc<Vec<RecordBatch>>` in
`table.rs`) is not counted anywhere. `Database` holds only the shared catalog.

DataFusion 56 offers:
- `MemoryPool` (trait) with `GreedyMemoryPool`, `FairSpillPool` and
  `TrackConsumersPool`; all built-in pools have a fixed size.
- `MemoryConsumer::with_can_spill`; spilling operators (sort, grouped hash
  aggregation, sort-merge/hash join where supported) react to a failed
  `try_grow` by spilling through the runtime's `DiskManager` (OS temp dir by
  default).
- `SET datafusion.runtime.memory_limit`, which rebuilds the session's
  `RuntimeEnv` with a new `GreedyMemoryPool` (`set_runtime_variable` in
  `context/mod.rs`). Other `datafusion.runtime.*` settings rebuild it with
  `RuntimeEnvBuilder::from_runtime_env`, which keeps the existing pool.
- sqlparser 0.63 parses `SET GLOBAL x = v` (`ContextModifier::Global`).

Decisions made while exploring (ROADMAP "Decided" table and the step 2d
explore session): one process-wide limit, default 80% of RAM, `SET GLOBAL`,
inserts beyond the limit fail, queries spill where DataFusion can.

## Goals / Non-Goals

**Goals:**
- One memory pool per `Database`, shared by all its sessions and by table data.
- A limit that can change at runtime, set and read through SQL.
- Clean, categorized failures (`resources`) instead of unbounded growth.

**Non-Goals:** see the proposal (session defaults via `SET GLOBAL`,
per-session/user limits, per-query details, CLI flag, spill-size limits).

## Decisions

### D1. `SET GLOBAL` covers process-wide settings only

`SET GLOBAL` accepts only settings that are inherently process-wide; today that
is `memory_limit`. `SET memory_limit` without `GLOBAL` fails and points to `SET
GLOBAL`; `SET GLOBAL` on a session setting fails with `not a global setting`.

*Alternative:* MySQL-style `SET GLOBAL` as defaults for new sessions on every
setting. Rejected for now: more spec surface (which value existing sessions
see, how `SHOW` reports where a value comes from) without a current need. It
can be added later without breaking anything that this change specifies.

"Global" means per `Database`, which is one per process in the binary; tests
create several databases in one process and must not share settings.

### D2. Statement interception

`Session::execute_statement` already routes statements by their significant
tokens (`COPY`, `DESCRIBE`). It gains (in `settings.rs`), before DataFusion sees the statement:

| Tokens | Handling |
|---|---|
| `SET GLOBAL <name> (=\|TO) <value>` | `memory_limit` → D4; known session setting → `binding` "not a global setting"; otherwise `binding` with the name |
| `SET memory_limit ...` | `binding`, hint `SET GLOBAL memory_limit` |
| `SET datafusion.runtime.memory_limit ...` | `binding`, hint `SET GLOBAL memory_limit` (it would replace the shared pool) |
| `SHOW memory_limit` | one row `(name, value)` from the pool |
| `SHOW datafusion.runtime.memory_limit` | `binding`, pointing to `memory_limit` |
| `SHOW ALL` | DataFusion's result without `datafusion.runtime.memory_limit`, plus the `memory_limit` row, sorted by name like DataFusion's |

The name is matched case-insensitively. A session setting is "known" if
DataFusion's `ConfigOptions` (or its runtime settings list) contains it.

Token-level interception (rather than parsing `SET GLOBAL` with sqlparser and
matching `Statement::Set`) follows the existing pattern and keeps the value's
original text for error messages. The value is a single string or number
literal token (optionally signed), or `NULL`.

*Alternative:* register `memory_limit` as a DataFusion `ConfigExtension`.
Rejected: extensions need a `prefix.` namespace, are per session, and would
make `SET` (session) work, which D1 forbids.

### D3. Resizable fair-spill pool (`memory.rs`)

A new `ScratchMemoryPool` (`memory.rs`) implements `MemoryPool` with the policy of
DataFusion's `FairSpillPool`, but with the limit in an `AtomicUsize` instead of
a fixed `pool_size`:

```
 limit ────────────────────────────────────────────────┐
 [ unspillable: table data + non-spilling operators | spillable: fair share ]
   each spillable consumer may hold up to
   (limit − unspillable) / number of spillable consumers
```

- Table data reserves as an **unspillable** consumer (`can_spill = false`), so
  tables always take what they need first, up to the limit, and queries share
  the rest. Unspillable reservations by operators (e.g. `array_agg` without
  grouping) compete with tables for the same remainder.
- State (`unspillable`, `spillable`, `num_spill`) is behind one
  `parking_lot`/`std` `Mutex`, as in DataFusion's pool; the limit is read under
  the same lock so `set_limit` and `try_grow` are serialized.
- The pool tracks table bytes separately (a counter updated for reservations
  whose consumer name starts with `table:`), which
  `scratchdb_memory().used_by_tables` and D5 need.
- `try_grow` failures return `DataFusionError::ResourcesExhausted` with a
  message of the form `memory limit of 4.0 GiB exceeded: failed to allocate
  1.2 MiB for <consumer>; <x> used, <y> held by tables`. Spilling operators see
  the same error type they see from DataFusion's pools and spill.

*Alternatives:* `GreedyMemoryPool` (first come, first served; one large query
can starve inserts and other queries); wrapping a fixed pool and replacing it
on change (running queries keep reservations against the old pool, so the
accounting splits). Both rejected.

`Database` builds one `RuntimeEnv` with this pool (default `DiskManager`) and
each `Session` is created with `SessionContext::new_with_config_rt` using that
`Arc<RuntimeEnv>`.

### D4. Sizes

Parsing (`memory.rs`, unit tests): trim; split number and unit; number is
`[0-9]+(\.[0-9]+)?`; unit (case-insensitive) one of none/`B`, `KB`, `MB`, `GB`,
`TB` (10³ⁿ), `KiB`, `MiB`, `GiB`, `TiB` (2¹⁰ⁿ), `%`. Computation uses `f64`
and rounds down; `%` requires 0 < n ≤ 100 and multiplies total memory (D6).
Results below 1 MiB are rejected (a smaller pool fails every query in
confusing ways). Negative numbers, `NULL`, unknown units → `type` error
containing the given text.

Formatting for `SHOW`: largest binary unit with value ≥ 1, one decimal
(`953.7 MiB`, `4.0 GiB`, `1.0 TiB`). Formatting rounds to the nearest tenth, so
`SHOW` → `SET GLOBAL` → `SHOW` is stable, while the byte value may move by up
to 0.05 of the unit; exact bytes are in `scratchdb_memory()`.

*Alternative:* DataFusion's `parse_capacity_limit` (`1G`, `512M`). Rejected:
no `%`, no decimal units, and its `G` is 1024-based, which differs from
DuckDB's convention that users (and agents) already know.

### D5. Setting the limit

`set_limit(new)` under the pool lock: if `new < table_bytes` fail with
`ResourcesExhausted` (`memory limit of 2.0 MiB is below the 7.6 MiB held by
tables`); otherwise store it. Running queries' reservations are not compared;
their next `try_grow` sees the new limit, so they spill or fail. This keeps the
outcome independent of timing.

### D6. Total memory and the default

`sysinfo` (MIT, actively maintained, already widely used) reads total physical
memory and, on Linux, `cgroup_limits()`; total memory is the smaller of the
two. The default limit is 80% of it, computed once when the `Database` is
created. If total memory cannot be determined (sysinfo returns 0), the default
is 4 GiB and `%` sizes fail with `type` (message names the reason). This
fallback is implementation-defined and not in the spec.

*Alternative:* `memory-stats`/reading `/proc/meminfo` by hand. Rejected: macOS
support and cgroup handling would be ours to maintain.

### D7. Table data accounting

`TableInner` gets a `MemoryReservation` registered with the database pool as
consumer `table:<name>` (unspillable). `ddl::create_table` takes the pool from
the session's `RuntimeEnv`, which is the database's shared runtime. `append`:

1. conforms batches and checks keys as today (nothing published yet);
2. computes the new data size: for append, current size + size of the new
   batches; for overwrite, size of the new batches;
3. `reservation.try_resize(new_size)` — on failure returns the `resources`
   error and publishes nothing (atomicity requirement unchanged);
4. publishes.

Size of a batch is `RecordBatch::get_array_memory_size()`. Batches produced by
DataFusion can be slices sharing larger buffers, so this overcounts at worst
by the unused part of shared buffers, which is memory the table actually pins.
Batches are not compacted on insert; the counted size is what is held.

The reservation lives in `TableInner`, so it is released when the last `Arc`
to the table goes away: after `DROP TABLE`/`DROP SCHEMA CASCADE`/`CREATE OR
REPLACE`, once no running query still holds a snapshot. A running query's
snapshot of replaced data is no longer counted against tables (its rows are
pinned until the query ends). This undercount is bounded by the snapshots in
flight and accepted (copy-on-write snapshots, table-storage spec).

`CREATE TABLE ... AS` already appends before registering the table, so a
failed reservation leaves no table.

### D8. `scratchdb_memory()`

A synchronous table function (`TableFunctionImpl`, like `read_parquet`) that
returns a `MemTable` with one row read from the pool at planning time: `limit`,
`reserved()` as `used`, table bytes, `limit.saturating_sub(used)` as
`available`, all `Int64`. Arguments → `binding` naming the function.

Name: `scratchdb_`-prefixed table functions are the convention for scratchdb's
own introspection until step 7 decides on system tables (DuckDB uses
`duckdb_memory()` the same way). Recorded in `ROADMAP.md` as a step 7
question: whether these become views in a system schema.

### D9. Error category `resources`

`ErrorCategory::Resources` (`as_str` → `resources`). `categorize` maps
`DataFusionError::ResourcesExhausted` to it (today `execution`), including when
wrapped (`Context`, `Shared`, `External`, `ArrowError(ExternalError)`) — spill
paths and insert sinks wrap errors. The message prefix `Resources exhausted: `
is already stripped. Breaking for anyone matching on `execution`; commit as
`feat!:`.

## Risks / Trade-offs

- [Operators that don't reserve memory (e.g. some scans, small hash tables)
  are not counted] → the limit is a budget for tracked memory, not RSS;
  documented in README. Default 80% leaves room for untracked memory.
- [Spill tests are timing- and plan-sensitive (DataFusion may change which
  operators spill)] → spill scenarios use simple plans (grouped aggregation,
  sort) and generous limits (16 MiB); they run in Rust integration tests where
  plan changes show up as clear failures, and DataFusion upgrades are already
  a change of their own.
- [A spilling query fails when the merge phase cannot get memory, even if it
  spilled] → scenario limits are chosen with headroom; error remains
  `resources`.
- [`get_array_memory_size` overcounts sliced batches] → errs on the safe side.
- [Replaced snapshots are not counted while queries still read them] → bounded,
  accepted (D7).
- [A failed query's memory is released asynchronously] → found during
  implementation: when a query fails, DataFusion drops the result stream,
  which aborts the query's spawned partition tasks; each task frees its
  reservations when it is next polled, after the error has been returned
  (immediately visible on a multi-threaded runtime within milliseconds; on a
  single-threaded runtime only after the caller awaits again). The spec
  therefore requires the memory to be released once execution has wound down
  and that the next statement can use it, not that `used` drops before the
  error is returned. Making release synchronous would need per-query consumer
  tracking, which belongs with step 7's running-query system tables.
- [Token-level `SET` interception misses unusual spellings, e.g. `SET GLOBAL
  memory_limit TO ...`] → both `=` and `TO` are handled and tested; anything
  else reaches DataFusion and fails there.

## Migration Plan

None: in-memory only. `execution` → `resources` for memory failures is the only
observable incompatibility (noted as BREAKING in the commit).

## Open Questions

- System tables vs `scratchdb_*()` table functions for introspection: decided
  for now (D8), revisited in step 7 (recorded in `ROADMAP.md`).
