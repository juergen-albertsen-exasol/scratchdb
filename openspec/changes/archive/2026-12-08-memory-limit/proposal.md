## Why

scratchdb holds every table and every running query in memory, and
nothing stops it from taking all of the machine's memory until the
operating system kills the process. Step 13.1 of `ROADMAP.md` bounds it:
one limit per database, set through SQL, enforced by the accounting
allocator that every counted allocation already goes through, with a
clean `resources` error at the limit instead of a dead process. It is
the base for spilling (steps 13.2–13.4) and for the table cache of step
14, which `memory_limit` will size.

## What Changes

- New global setting `memory_limit` (`SET GLOBAL memory_limit = '4GiB'`,
  `RESET GLOBAL`, `SHOW`, the config file, saved in a data directory like
  every global setting). Sizes as `checkpoint_threshold` takes them, plus
  a percentage of the total memory (`'50%'`); at least 1 MiB. The default
  is 80% of the machine's memory, or of the container's (cgroup) limit
  when that is lower.
- The accounting allocator refuses an allocation that would take the
  memory it counts beyond the limit. The statement fails with category
  `resources` and the message `memory limit exceeded` (with a hint), and
  changes nothing; everything it held is released before the next
  statement.
- Table data counts against the limit, so `INSERT`, `CREATE TABLE ...
  AS`, `UPDATE` and the rest fail at the limit and leave the table as it
  was. Dropping a table releases its rows.
- `SET GLOBAL memory_limit` (and `RESET GLOBAL`) below the memory table
  data holds fails with `resources`, naming both sizes.
- New table function `scratchdb_memory()`: one row of `memory_limit`,
  `used`, `used_by_tables` and `available` (`BIGINT`, bytes).
- `SHOW ALL` and `information_schema.settings` list `memory_limit`.

SQL surface: the setting `memory_limit`; the table function
`scratchdb_memory()`.

## Capabilities

### New Capabilities

- `memory-management`: the memory limit, sizes, table data and queries
  at the limit, lowering it, `scratchdb_memory()`. Taken from
  `openspec/reference/memory-management/`, adapted (design D1–D9); the
  reference's spilling requirements stay there for steps 13.2–13.4.

### Modified Capabilities

- `sql-admin`: "Listing settings" (the `memory_limit` row in `SHOW ALL`
  and `information_schema.settings`).
- `query-execution`: "Categorized errors" (a scenario for the memory
  limit).

## Non-goals

- Spilling sorts, aggregations and joins to temporary files (steps
  13.2–13.4): under the limit they fail with `resources` for now.
- Memory outside the accounting allocator: the time-zone cache, the
  Brotli dictionary, list types, the stack, code, and the backing
  allocator's own overhead. The limit is not the process's resident
  size.
- One limit shared by several databases of one process (design D1).
- Tables larger than memory (step 14), and a memory limit per session
  or per query.
- Thread safety beyond what the accounting allocator has today (step 15).

## Impact

- `src/session/accounting.zig`: the limit and the refusal.
- `src/session/system_memory.zig` (new): total memory of the machine or
  container, for every release target.
- `src/session/settings.zig`: `memory_limit`, percentages, the minimum.
- `src/session/session.zig`: applying the limit, the error, lowering it,
  `used_by_tables`, `scratchdb_memory()` values for the binder.
- `src/plan/binder.zig`: `scratchdb_memory()` in `FROM`.
- `src/slt.zig`: the `memory_limit` label supported.
- No new dependency.
