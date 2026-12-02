## Why

Queries can filter, sort and page, but cannot summarize: there is no
`GROUP BY`, no `HAVING` and no aggregate function, so even `SELECT count(*)`
fails. Aggregation is the core of analytical SQL and the most common
operation over Parquet data. This is roadmap step 4.2, the second sub-step
of step 4. It brings the second pipeline breaker (hash aggregation), and with it
the aggregate-function registry. Following the decision that each step opens
its registry to extensions, step 4.2 opens this one too.

## What Changes

- **Aggregate functions** `count(*)`, `count(x)`, `sum(x)`, `avg(x)`,
  `min(x)`, `max(x)`, each also with `DISTINCT` (`count(DISTINCT x)`,
  `sum(DISTINCT x)`, ...) and the optional `ALL`. NULL arguments are ignored,
  and so is a row whose argument is NULL. Over no rows, `count` gives 0 and
  the others give NULL.
- **Result types**, decided with the owner on 2026-12-02:
  - `count` → `BIGINT`.
  - `sum` widens and never overflows: `sum(INTEGER)` → `BIGINT`,
    `sum(BIGINT)` → `DECIMAL(38,0)`, `sum(DECIMAL(p,s))` → `DECIMAL(38,s)`,
    `sum(DOUBLE)` → `DOUBLE`. A result beyond 38 digits, or an infinite
    `DOUBLE`, is an `execution` error.
  - `avg` → `DOUBLE` for every numeric input (as DuckDB and ClickHouse; a
    deviation from PostgreSQL's `numeric`).
  - `min` and `max` keep their input type, and also work on `VARCHAR` and
    `BOOLEAN`.
- **`GROUP BY`** with keys that are output positions, bare select-list
  aliases, or expressions over input columns. A bare name means an input
  column when one exists, otherwise an alias. An alias inside a key
  expression is a binding error, as in PostgreSQL and DuckDB (tested;
  first decided otherwise, corrected with the owner the same day). NULL
  keys form one group. Without `GROUP BY`, a query with an aggregate (or a
  `HAVING`) is one group and returns exactly one row, even over no input.
- **`HAVING`** filters groups. It may use aggregates, group keys and
  select-list aliases (input columns first; a deviation from PostgreSQL,
  as in DuckDB and SQLite).
- **Grouped queries** with `ORDER BY` (also by aggregates that are not in
  the select list), `DISTINCT`, `LIMIT`, and inside derived tables.
- **Errors** (binding): a column that is neither grouped nor inside an
  aggregate; aggregates in `WHERE` or `GROUP BY`; nested aggregates; a
  `GROUP BY` position out of range. **Errors** (type): `sum`/`avg` of a
  non-numeric argument.
- **Extension aggregates**: an extension can register an aggregate
  function through the host table. It declares a fixed state size and
  `init`, `update`, `finalize` and an optional `destroy` callback (state +
  callbacks, decided with the owner; like DuckDB's C API and PostgreSQL's
  `CREATE AGGREGATE`). Rows with a NULL argument are skipped, as for
  built-in aggregates, unless the function asks for them when it
  registers. The `scratchdb-extension` Zig wrapper gains a matching
  helper. The test extension `hello.sdbx` gains `longest(VARCHAR) →
  VARCHAR` and `null_count(VARCHAR) → VARCHAR` (which asks for NULL rows).
  Extension aggregates work with `DISTINCT` and `GROUP BY` like built-in
  ones.
- **Hash aggregation** is the second pipeline breaker. It holds its groups in
  the session's accounting allocator.

SQL surface: the `GROUP BY` and `HAVING` clauses and the five aggregate
functions above. No new statements, settings or system tables. The SLT
label `aggregates` becomes supported.

## Capabilities

### New Capabilities

None.

### Modified Capabilities

- `query-execution`:
  - Modified: "Execute SQL queries without tables" (the clauses of a
    `SELECT` gain `GROUP BY` and `HAVING`).
  - Added: "Aggregate functions" (with the reference scenarios
    "Aggregates ignore NULL" and "Aggregate over only NULLs" from "NULL
    semantics", and `count(*)` from "Result column names"); "GROUP BY"
    (with the reference scenario "Grouping and ordering by expressions
    still work"); "HAVING"; "Grouped queries" (what a grouped select
    list, `HAVING` and `ORDER BY` may reference, and the errors).
- `extensions`: Added: "Aggregate functions from extensions" (the existing
  "Function name conflicts" already covers aggregate names, since the
  built-in aggregate names are reserved and an aggregate is a function).

`parquet-reader` already specifies `count(*)` and `GROUP BY` over
`read_parquet` ("read_parquet table function"). Those records only lose
their `onlyif aggregates`; there is no delta.

## Non-goals

- `GROUPING SETS`, `ROLLUP`, `CUBE`, `GROUP BY ALL`, `GROUP BY ()`, the
  aggregate `FILTER (WHERE ...)`, ordered-set aggregates and `string_agg`
  (step 9); `array_agg` (step 10, lists); `any_value`, `bool_and`/`bool_or`,
  statistics aggregates (`stddev`, `variance`) (later function library).
- Window functions (step 4.5). Aggregates over joins come with joins (step 4.3).
- Answering `count(*)` or `min`/`max` from Parquet statistics without
  reading data. That is a later optimization; it changes no results.
- Spilling to disk (step 13). Parallel aggregation, and with it a `combine`
  callback for extension aggregates (see design D6).
- Extension aggregates over types other than `VARCHAR`. The boundary
  carries only `VARCHAR` until steps 5 and 12 widen it.

## Impact

- Code:
  - `src/sql/` (parser: `GROUP BY`, `HAVING`, `DISTINCT`/`ALL` inside
    calls).
  - `src/plan/binder.zig`, `bound.zig` and `functions.zig` (aggregate
    calls, grouped scopes, the aggregate registry).
  - `src/exec/` (new `aggregate.zig`: hash aggregation and the built-in
    aggregate kernels; `pipeline.zig` gains the aggregate breaker and a
    `HAVING` stage; `external.zig` calls extension aggregates).
  - `src/extension/abi.zig` and `wrapper.zig` (`register_aggregate` and its
    callbacks).
  - `src/session/extensions.zig` (registration).
  - `tests/extensions/hello.zig` (`longest`).
- Tests:
  - New `.slt` files under `tests/slt/query-execution/` and
    `tests/slt/extensions/`.
  - The `onlyif aggregates` records become active where nothing else is
    missing.
  - Unit tests for the hash table across batches, sum overflow and the
    kernels; parser fuzz seeds.
- Dependencies: none.
- Docs: `README.md`, `AGENTS.md` (engine notes, labels), `ROADMAP.md`.
