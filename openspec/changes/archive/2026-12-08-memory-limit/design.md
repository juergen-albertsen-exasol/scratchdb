## Context

Every allocation that is the database's (catalog, table rows and key
indexes, statement arenas, operator state, results, extension states)
already goes through `Database.accounting`, an `AccountingAllocator`
that counts bytes (`src/session/accounting.zig`, design D5 of the
walking skeleton). Settings have scopes, sources, `SET GLOBAL` saved in a
data directory and a config file (steps 12.2, 12.3); sizes parse and
print through `settings.parseSize`/`formatSize` (`checkpoint_threshold`).
Out of memory is already reported as a `resources` failure without
allocating (`Session.execute`), and a failed statement already changes
nothing: its transaction's `work` is restored and its keys undone.

The reference capability `openspec/reference/memory-management/` was
written for the earlier DataFusion implementation. Step 13 is split into
13.1 (this change: the limit) and 13.2–13.4 (sort, aggregation and join
spills; decided 2026-12-08). The owner asked for the change "with your
recommendations", so the decisions below were taken with the recommended
options and are open to review.

## Goals / Non-Goals

**Goals:** the `memory_limit` setting, its enforcement, table data under
it, failing cleanly at it, lowering it, `scratchdb_memory()`.

**Non-Goals:** see the proposal; spilling is steps 13.2–13.4.

## Decisions

### D1. One limit per database, not per process

The reference says "one memory limit for the whole process". Settings,
however, belong to a database (sql-admin "Setting scopes": "another
database in the same process does not see them"), the accounting
allocator is the database's, and the SQL logic test runner gives every
file a database of its own in one process, so a process-wide value would
leak between test files. Every interface opens one `Database` per
process (CLI, later the server), so per database is per process in
practice. The spec says "for the database"; `ATTACH`ed catalogs are
part of the database and share its limit.

Rejected: a process-wide global (one more piece of global state, and
tests could not run in parallel).

### D2. Enforcement in the accounting allocator

`AccountingAllocator` gets `limit: std.atomic.Value(usize)` (default
`maxInt(usize)`: no limit) and `exceeded: std.atomic.Value(bool)`.
`alloc`, and `resize`/`remap` when they grow, first add the bytes with
`fetchAdd`; if the new total is above the limit they take them back,
set `exceeded` and return failure without asking the child allocator.
Frees and shrinks are never refused. The check costs one atomic add per
allocation, which the counter already paid. `suspendLimit()` /
`resumeLimit(saved)` lift it for the places of D7.

`Session.execute` clears `exceeded` before a statement. When the
statement ends with `error.OutOfMemory` and `exceeded` is set, the
failure is `resources` with the static message `memory limit exceeded`
and the static hint `SET GLOBAL memory_limit raises it; SELECT * FROM
scratchdb_memory() shows what uses memory` (no allocation: memory has
just run out). Without `exceeded`, it stays `out of memory` (the backing
allocator failed). Every `error.OutOfMemory` path already unwinds with
`errdefer`, and the transaction's `restore` puts back the catalog, so
nothing new is needed for "changes nothing"; the statement arena, the
result and operator state are freed as on any failure, before
`execute` returns, so the next statement has the memory again.

DuckDB fails with "Out of Memory Error: could not allocate block ...
(x/y used)"; ClickHouse with `MEMORY_LIMIT_EXCEEDED` "Memory limit
(total) exceeded: would use ..., maximum: ..." (both from
documentation). Ours names the limit and the setting, and adds the
sizes only where it can allocate (D8).

### D3. What counts

Everything through `Database.allocator()`: catalog snapshots, tables'
segments and key indexes, transactions' private rows and keys, statement
arenas, operator state (sort, aggregation, join build sides, windows,
CTE buffers, subquery results), the `Result` a statement returns (it is
materialized), extension states, the log and checkpoint buffers. Not
counted, as before: the time-zone cache, the Brotli dictionary and list
types (fixed parts of the engine, through `backing`), stacks, code, and
the backing allocator's own overhead. So the limit bounds what the
database holds, not the process's resident size; the spec says so.

Results count because they are memory the database hands out; a query
whose result does not fit fails. Streaming results is a later concern of
the server (step 16).

### D4. `used_by_tables`

The memory held by committed table data: for every catalog's current
snapshot, every table entry's version, the sum of its segments' arena
capacity (`ArenaAllocator.queryCapacity`) plus its version's segment
list, and its key indexes' allocated memory
(`hash.GroupTable.bytesAllocated`). Computed when asked
(`scratchdb_memory()`, `SET GLOBAL memory_limit`), by walking the
snapshots under the database lock: O(segments), about 500 for a million
rows. Rows an open transaction inserted but did not commit are in `used`,
not in `used_by_tables`. An empty table, and a database without tables,
hold 0.

Rejected: a second counter fed by a table allocator wrapping the
accounting one. Every segment would need it threaded through
`Segment.create`'s callers (insert, rewrite, rebase, replay, checkpoint
loading), and uncommitted or about-to-be-freed segments would count as
table data.

### D5. The default and the total memory

`src/session/system_memory.zig` gives the total memory available to the
process: `std.process.totalSystemMemory()` (Linux `sysinfo`, macOS
`hw.memsize`), lowered on Linux to the cgroup limit when one is set
(`/sys/fs/cgroup/memory.max`, cgroup v2, a number or `max`; else
`/sys/fs/cgroup/memory/memory.limit_in_bytes`, cgroup v1, where a value
near `maxInt(i64)` means none). `Database.init` reads it once into
`Defaults.total_memory`; the default limit is 80% of it, rounded down.
When the total is unknown (another operating system), the default is no
limit and a percentage fails with `type` ("the total memory is
unknown"). DuckDB defaults to 80% of RAM; ClickHouse's
`max_server_memory_usage_to_ram_ratio` is 0.9 (both from
documentation); PostgreSQL has no overall limit (`work_mem` per
operation).

Rejected: the whole limit counting from `/proc/self/status` (the
resident size includes what we do not count, D3, and cannot be
enforced at an allocation).

### D6. Sizes

`memory_limit` takes what `checkpoint_threshold` takes (`settings.parseSize`:
a number with fractions, `B`, `KB` ... `TB`, `KiB` ... `TiB`, or an
integer literal of bytes), plus `<number>%` of the total memory (D5),
greater than 0 and at most 100, converted to bytes when set (the saved
text is the bytes, so a restart on another machine keeps the value). The
result must be at least 1 MiB. `SHOW` prints it with `formatSize`, as
`checkpoint_threshold` and DuckDB do (truncated to one decimal: `'1gb'`
is `953.6 MiB`; the reference's `953.7` assumed rounding), and that
text reads back to a value that prints the same. Errors are those of
`checkpoint_threshold`: `type` with `invalid value for memory_limit:
"<text>"` and a hint, so the message contains the value; a value that is
no literal (also `NULL`) is `binding` ("takes a string literal"), where
the reference wanted `type` for `NULL`: one rule for every size setting.

### D7. When the limit is not enforced

- **Opening a data directory** (`Database.openDirectory`): the limit is
  lifted while the log and the tables are loaded and applied afterwards,
  so a database opens even when its tables no longer fit (a smaller
  machine, a lower value in the config file). Statements that need memory
  then fail until the limit is raised.
- **`SET` and `RESET`** (any setting): run with the limit lifted, so
  raising it always works, also when nothing is left (their memory is a
  value's text and, with a data directory, one log record). Then
  the new value is checked against `used_by_tables` (D8), saved, and
  applied.
- **Parsing**: every statement is parsed with the limit lifted, since
  the session learns that a statement is a `SET` only from its parse
  (found in implementation: with the limit used up, parsing `SET GLOBAL
  memory_limit = '64MiB'` failed first). A parse's memory is bounded by
  the statement's text; binding and execution run under the limit.

`ATTACH` loads under the limit, like any other statement that adds table
data.

### D8. Lowering the limit

`SET GLOBAL memory_limit` or `RESET GLOBAL memory_limit` to a value
below `used_by_tables` fails with `resources`: `memory limit 2.0 MiB is
below the 8.0 MiB that table data holds`, with the hint `drop tables or
choose a larger value`, and changes nothing (checked before saving).
Memory held by running queries and results is not considered: they end.

### D9. `scratchdb_memory()`

A table function in `FROM`, as `generate_series` is, bound to a one-row
`.values` source of four `BIGINT` constants: `memory_limit`, `used`,
`used_by_tables`, `available` (`max(0, memory_limit - used)`). The
binder reads them through a new `Env.memory` callback (null: the
function is unknown) when it binds the call, so `used` includes the
statement's memory so far. No limit (D5) shows as `maxInt(i64)`.
Arguments fail with `binding`: `scratchdb_memory takes no arguments`.
Called in an expression it gets the table-function message. The open
question "Introspection surface" (`ROADMAP.md`, decide by step 25) keeps
the function as the reference names it.

### D10. Adapted reference scenarios

- DataFusion's `datafusion.runtime.memory_limit` scenarios are dropped
  (no DataFusion), with the two records in
  `tests/slt/memory-management/show_memory_limit.slt`.
- "Recovery after a failed query" ran a spilling aggregation; here the
  failed query is followed by an insert that fits and by `used -
  used_by_tables < 1 MiB` (the catalog, the statement and its result are
  `used` but not table data). The spilling scenarios stay in the
  reference for steps 13.2–13.4.
- `'0'` fails as below the minimum with the message `invalid value for
  memory_limit: "0"` (the test's regex expected single quotes).

### D11. Tests

SQL logic tests carry every scenario that SQL can check
(`tests/slt/memory-management/`, the `memory_limit` records in
`sql-admin` and `query-execution`). Zig tests cover the rest: the
default and percentages against `system_memory.total()`, `SHOW ALL`'s
row, sessions of one database seeing `SET GLOBAL`, the limit applied
from the config file and from a saved value after a restart, opening a
directory whose tables exceed the limit and raising it, and the
allocator's refusal, `exceeded` flag and suspension. A session test runs
one `INSERT` under every limit from just above the idle use up to where
it succeeds (in steps), with `std.testing.allocator`: every run either
succeeds or fails with `resources`, leaks nothing, and leaves the table
as it was — a small first piece of step 21's allocation-failure
injection.

## Risks / Trade-offs

- [Error paths that never ran] Allocation failures now happen at many
  points that tests never reached → the sweep test of D11 and the SLT
  scenarios run the insert, query and aggregation paths under the limit;
  step 21 injects failures everywhere.
- [Results count] A large `SELECT` result fails rather than streaming →
  documented; the server (step 16) can stream.
- [Free outside the lock] Results are freed outside the database lock;
  the counter is atomic, so the accounting stays right, and the
  `exceeded` flag is only read for the statement that holds the lock.
