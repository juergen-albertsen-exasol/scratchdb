## Why

Step 4.5.1 brought window functions over whole partitions and the default
frame. Moving averages (`avg(x) OVER (ORDER BY d ROWS 6 PRECEDING)`),
"the first value of the group", quartiles (`ntile(4)`) and percentiles of
rank are still missing, and today they fail with "not supported yet". TPC-DS
and everyday reporting SQL use them, and the `WINDOW` clause is how such
queries avoid repeating a window five times.

This is roadmap step 4.5.2, the second half of step 4.5 and the last part
of step 4.

## What Changes

- **Frames.** After a window's `ORDER BY`, or in an empty window, a frame
  clause chooses the rows each row's function sees:
  `{ROWS | RANGE | GROUPS} {start | BETWEEN start AND end} [EXCLUDE ...]`.
  - The bounds are `UNBOUNDED PRECEDING`, `n PRECEDING`, `CURRENT ROW`,
    `n FOLLOWING` and `UNBOUNDED FOLLOWING`. The short form `start` means
    `BETWEEN start AND CURRENT ROW`.
  - `ROWS` counts rows, `GROUPS` counts peer groups, and `RANGE` compares
    the value of the single `ORDER BY` key (`x - n` through `x + n`).
  - The offset `n` is a constant, as in PostgreSQL and the SQL standard
    (decided 2026-12-03). A column reference is a `binding` error. A
    negative or NULL offset is an `execution` error. A `ROWS`/`GROUPS`
    offset converts like a `LIMIT` value. A `RANGE` offset is a number
    added to and subtracted from the key; if the result would overflow,
    the bound is treated as unbounded, as in PostgreSQL.
  - `EXCLUDE CURRENT ROW | GROUP | TIES | NO OTHERS` removes the current
    row, its peers, or its other peers from the frame.
  - Without a frame clause nothing changes: the default frame of 4.5.1
    stays.
  - Frames apply to aggregates and to `first_value`, `last_value` and
    `nth_value`. Ranking functions, `lag`, `lead`, `ntile`,
    `percent_rank` and `cume_dist` ignore them, as in PostgreSQL and
    DuckDB (tested).
- **New window functions:**
  - `first_value(x)`, `last_value(x)` and `nth_value(x, n)` over the frame;
  - `ntile(n)` (`BIGINT`);
  - `percent_rank()` and `cume_dist()` (`DOUBLE`).
  - `n` of `nth_value` and `ntile` is evaluated per row, as in DuckDB
    (decided 2026-12-03). `n < 1` is an `execution` error and a NULL `n`
    gives NULL.
- **`IGNORE NULLS` / `RESPECT NULLS`** for `lag`, `lead`, `first_value`,
  `last_value` and `nth_value`, in both spellings (decided 2026-12-03):
  - the standard `lag(x) IGNORE NULLS OVER (...)`, as in Snowflake,
    Oracle and BigQuery;
  - DuckDB's `lag(x IGNORE NULLS) OVER (...)`.

  With `IGNORE NULLS`, offsets and positions count only rows where `x` is
  not NULL. On any other function the clause is a `binding` error.
- **Named windows.** `WINDOW w AS (...)` after `HAVING` defines windows for
  the `SELECT`. They are used as `OVER w`, or extended as `OVER (w ORDER BY
  ...)` or `OVER (w ROWS ...)`.
  - The rules are PostgreSQL's (tested): a window that is extended may not
    have its `PARTITION BY` replaced, its `ORDER BY` replaced if it already
    has one, or be copied if it has a frame.
  - Names are case-insensitive and visible only in their own `SELECT`.
  - Every definition is bound, also an unused one.
- **`DISTINCT` aggregates over every frame**, sliding ones included
  (decided 2026-12-03, as in DuckDB and ClickHouse; PostgreSQL refuses
  `DISTINCT` in windows).
- **Extension aggregates over every frame.**
  - **BREAKING** for extensions: `AggregateFns` gets a required `combine`
    callback, which merges states without changing the source (decided in
    step 4.2 and again on 2026-12-03, like DuckDB's required `combine`).
    Registering an aggregate without it fails `LOAD`.
  - Every extension is rebuilt anyway, because of the build-id check.

SQL surface:
- The frame clause in `OVER (...)` and in `WINDOW` definitions.
- `OVER name`, `OVER (name ...)`, and the `WINDOW` clause of `SELECT`.
- The window functions `first_value`, `last_value`, `nth_value`, `ntile`,
  `percent_rank` and `cume_dist`. Their names were already reserved for
  built-ins in 4.5.1.
- `IGNORE NULLS` / `RESPECT NULLS` in both positions.
- No new reserved words: `ROWS`, `RANGE`, `GROUPS`, `EXCLUDE`, `IGNORE`,
  `RESPECT`, `PRECEDING`, `FOLLOWING`, `UNBOUNDED`, `TIES` and `OTHERS`
  are recognized only in their positions. `WINDOW` was already reserved.
- No new statements, settings or system tables.

## Capabilities

### New Capabilities

None.

### Modified Capabilities

- `query-execution`:
  - Added:
    - "Window frames": `ROWS`, `RANGE` and `GROUPS` bounds, offsets,
      defaults, frame errors.
    - "Frame exclusion".
    - "Value window functions": `first_value`, `last_value`,
      `nth_value`.
    - "Distribution window functions": `ntile`, `percent_rank`,
      `cume_dist`.
    - "IGNORE NULLS".
    - "Named windows".
  - Modified:
    - "Window functions": the syntax with frames and window names, and
      which functions use the frame.
    - "Aggregate window functions": aggregates over any frame, with
      `DISTINCT`.
    - "Misplaced window functions": the "not supported yet" errors are
      gone.
- `extensions`:
  - Modified: "Aggregate functions from extensions". Extension aggregates
    work over every frame, `combine` is required, and an aggregate
    registered without it fails `LOAD`.

## Non-goals

- Frame offsets that reference columns (per-row frame sizes, as DuckDB
  allows). Constants only, decided 2026-12-03. Per-row offsets can be
  allowed later without breaking anything.
- `RANGE` offsets over dates, timestamps and intervals. Those types come
  with step 5, which extends `RANGE` to them.
- `nth_value(...) FROM FIRST | FROM LAST`. PostgreSQL 18 and DuckDB 2.0.1
  accept neither (tested).
- `IGNORE NULLS` on aggregates and on the other window functions. DuckDB
  refuses it on window aggregates (tested).
- `QUALIFY` and aggregate `FILTER (WHERE ...)` (step 9).
- Window functions from extensions. Only extension aggregates get `OVER`.
- Spilling. The window operator holds its input in memory (step 12).

## Impact

- Code:
  - `src/sql/`:
    - frames, `EXCLUDE`, window names in `OVER`, and the `WINDOW` clause
      in the AST and the parser;
    - both `IGNORE NULLS` positions;
    - the "not supported yet" errors are removed.
  - `src/plan/`:
    - `bound.Frame` on `WindowCall`, frame checks, and offsets bound as
      constants;
    - named windows resolved per `SELECT`;
    - the six new functions and `ignore_nulls`;
    - `later_window_names` is emptied.
  - `src/exec/`:
    - `window.zig` computes frame bounds per row, aggregates over sliding
      frames through a segment tree (`combine` on the built-in states and
      through the ABI), the value and distribution functions, and
      `IGNORE NULLS`;
    - `aggregate.zig` gets `combine` for every built-in state.
  - `src/extension/`: `combine` in `AggregateFns` (`abi.zig`), the
    wrapper and its validation; `tests/extensions/hello.zig` implements
    it.
- Tests:
  - New `.slt` files under `tests/slt/query-execution/`;
    `misplaced_window_functions.slt` and
    `aggregate_functions_from_extensions.slt` change.
  - More ported window cases.
  - Unit tests for the parser, frame bounds, the segment tree, and leaks
    under out-of-memory.
  - Parser fuzz seeds with frames and `WINDOW`.
- Dependencies: none.
- Docs:
  - `README.md` (SQL section);
  - `AGENTS.md` (engine notes);
  - `ARCHITECTURE.md` (the window operator, the extension ABI);
  - `ROADMAP.md`.
