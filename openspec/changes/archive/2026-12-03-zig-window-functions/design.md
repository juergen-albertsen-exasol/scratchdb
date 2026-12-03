## Context

This is step 4.5.1 of `ROADMAP.md`, the first half of step 4.5 (split on
2026-12-03). Step 4 so far brought these operators, each a sink with a
`finish`:
- filter and projection (`Stage`);
- the sort (`exec/sort.zig`, the first breaker);
- distinct;
- hash aggregation (`exec/aggregate.zig`);
- joins;
- subqueries, CTE buffers and decorrelation.

The window operator is the last new operator of step 4. Frames and the
remaining window functions follow in step 4.5.2.

These parts exist and are reused:
- `sort.orderAt` and `sort.copyRows` order and copy rows of `Vector`s.
  `orderAt` uses the comparison order, with NaN and -0.0 handled.
- `hash.equalAt` compares values as `GROUP BY` and `DISTINCT` do.
- The aggregate states of `exec/aggregate.zig`: per call, a
  struct-of-arrays state per group id, `update(args, ids)` and
  `finalize(start, len)`. They cover `DISTINCT` (a table of (group id,
  arguments)), extension aggregates and the overflow errors.
- In the binder, the aggregate machinery: `Binder.agg` says where
  aggregates may appear, placeholders (`.aggregate = j`) go into the
  level's list, and `grouped()` rewrites expressions onto the grouped row.
  The `GROUP BY` rule for aliases is in `Binder.groupBy` and
  `resolveAlias`.
- Decorrelation (`plan/decorrelate.zig`) rewrites a level over a domain
  of parameter tuples.

Behavior was compared against PostgreSQL 18.7 (a scratch cluster) and
DuckDB 2.0.1, both run locally on 2026-12-03. Every scenario of the delta
spec was run in both. They agree everywhere except in the decided
deviations:
- NULL placement for `DESC` (we follow DuckDB, as our `ORDER BY` does);
- `DISTINCT` in window aggregates (we follow DuckDB);
- the type of `lag`/`lead` with a default (we follow PostgreSQL);
- aliases in `OVER` (we follow DuckDB);
- `lag` offsets of type `BIGINT`, which PostgreSQL refuses because it
  takes only `integer` (we accept every integer type).

## Goals / Non-Goals

**Goals:**
- `OVER (PARTITION BY ... ORDER BY ...)` on the five window functions and
  on every aggregate, extension aggregates included.
- Whole partitions and the default frame.
- Window functions in grouped queries, in subqueries (correlated ones and
  `LATERAL` included), and in CTEs.
- One sort per distinct window specification.
- The aggregate states are reused, not duplicated.

**Non-Goals:** see the proposal. Frames, named windows, the other window
functions, `IGNORE NULLS`, `QUALIFY`, `FILTER`, spilling, and sharing a
sort with the query's `ORDER BY`.

## Decisions

### D1. Parser

`ast.Expr.Kind.call` gains `over: ?*const Over`, where `Over = struct {
partition: []const *const Expr, order: []const OrderItem, span: Span }`.
After a call's closing parenthesis, the keyword `OVER` must be followed by
`(`:
- an identifier there is a named window: "named windows are not supported
  yet" (`syntax`);
- inside the parentheses come an optional `PARTITION BY` list and an
  optional `ORDER BY` list (parsed by the query's `ORDER BY` item parser,
  so `ASC`/`DESC`/`NULLS` are the same), then `)`;
- `ROWS`, `RANGE` or `GROUPS` where `)` is expected: "window frames are
  not supported yet" (`syntax`).

These three words are not reserved. They are recognized only in that
position.

`over` joins the `reserved` list, so it cannot be a bare alias, as in
PostgreSQL and DuckDB. `window` is already reserved and its clause is
already "not supported yet". The call's span covers the `OVER (...)`
part, so the result column is named after the whole text. Fuzz seeds get
calls with `OVER`.

### D2. Bound plan

- `Expr.Kind.window: u32`: a placeholder into the level's list of window
  calls, used only while binding. Like `.aggregate`, it never survives
  into an executed plan: the level rewrites it into a column (D4).
  `eval` answers a stray one with an `internal` error, not a panic.
- `WindowFunction = union(enum) { row_number, rank, dense_rank, lag, lead,
  aggregate: AggregateCall }`.
- `WindowCall`:
  - `function`;
  - `args: []const *const Expr`;
  - `partition: []const u32`;
  - `order: []const SortKey`;
  - `type`;
  - `span`.

  After D4, `args` are `.column` references into the window's input row,
  and `partition` and `order` name input columns. An aggregate's
  `AggregateCall.args` are the same column references, so
  `aggregate.zig`'s states take them unchanged.
- `Window = struct { inputs: []const *const Expr, calls: []const
  WindowCall }`. `inputs` are expressions over the level row: the source
  row, or the grouped row for a grouped level.
- `Query.window: ?*const Window`. With a window, `projections` and the
  hidden `ORDER BY` columns are over the row `inputs ++ results` (one
  result column per call).

### D3. Binding window calls

`Binder.win` (like `Binder.agg`) says what a window call may do at the
current point:
- `.collect = *list`: allowed. This is the state for the select list and
  the query's `ORDER BY` of a `SELECT`.
- `.forbidden = clause`: refused. Clauses: `WHERE`, `GROUP BY`, `HAVING`,
  `JOIN conditions`, `VALUES`, `LIMIT`/`OFFSET`, and "this clause" as the
  default. The message is "window functions are not allowed in <clause>".
- `.in_aggregate`: inside an aggregate's argument. The message is
  "aggregate function calls cannot contain window functions".
- `.nested`: inside a window call's arguments or `OVER`. The message is
  "window function calls cannot be nested".

`call()` with `over` set:
- A window function name binds its arguments:
  - `row_number`, `rank` and `dense_rank` take none.
  - `lag`/`lead` take 1 to 3:
    - the offset must be of an integer type (`.null` and untyped
      literals are coerced to `BIGINT`);
    - `x` and the default are unified as in `coalesce` (`unify`,
      `coerce`), so `lag(int, 1, 1.5)` is a `DECIMAL`.
- An aggregate name goes through the checks and typing of
  `aggregateCall`. These are split out into `aggregateSignature`, which
  `aggregateCall` keeps using.
  - The call is not collected as an aggregate.
  - `aggregateLevel` is skipped, so a window aggregate always belongs to
    the level it is written in. PostgreSQL and DuckDB do the same
    (tested).
- Anything else fails with "<name> is not a window function or an
  aggregate function, so OVER cannot follow it" (`binding`).

Without `over`, a window function name fails with "window function <name>
needs an OVER clause". The step-4.5.2 names (`first_value`, ...) join
`functions.later_names` with the message "window function <name> is not
supported yet". The five window function names become
`functions.window_names`, part of `builtin_names`, so extensions cannot
register them.

While its arguments are bound, `win` is `.nested` and `agg` keeps the
level's state, so `sum(sum(x)) OVER ()` collects the inner `sum` as an
aggregate of the level. `PARTITION BY` and `ORDER BY` items are bound with
the same states, with the `GROUP BY` resolution of `Binder.groupBy`
(decided with the owner on 2026-12-03):
- a bare name that is no input column resolves through `resolveAlias`;
- an alias whose expression contains a window placeholder is the
  "nested" error.

Unlike `GROUP BY`, an integer is a constant, not a position. Identical
calls (`sameExpr` on function, arguments, keys, directions and NULL
placement) share one placeholder.

`aggregateCall` sets `win = .in_aggregate` while it binds its arguments.
`select()` sets `win = .collect` for the select list and `ORDER BY`, and
the other clauses use `.forbidden`, as `agg` does today.

### D4. Assembling a level with windows

After the grouped rewrite (`grouped()`), which now also visits window
calls' arguments and keys, so an ungrouped column there is the usual
`GROUP BY` error, `select()` builds the `Window`:

1. `inputs` starts empty. A helper `input(e)` returns the index of an
   input equal to `e` (`sameExpr`), adding `e` if there is none.
2. For each call, its arguments, partition keys and order keys become
   `input(...)` indexes, and the arguments are rewritten to `.column`
   references to those indexes. A constant key stays a constant input, so
   all rows are peers.
3. `windowed(e)` rewrites projections (hidden ones included):
   - `.window = j` becomes `.column = inputs.len + j`;
   - every `.column = i` of the level row becomes `.column =
     input(column i)`;
   - parameters stay as they are;
   - a subquery's `params` are rewritten the same way.
4. Parquet `read` flags are taken from `inputs` (plus filter, keys and
   aggregate arguments) instead of from the projections.

Calls with the same `partition` and `order` form one *specification*.
They are grouped at execution time (D5), not in the plan.

`SELECT DISTINCT`, `ORDER BY` and `LIMIT` stay where they are. They work
on the projected row, which now comes after the window.

### D5. The window operator (`exec/window.zig`)

Pipeline of a level with a window:

```
filter → [aggregate → HAVING] → project(inputs) → window   ...source done...
    window.finish → project(projections) → [distinct] → [sort | top-N] → [limit]
```

`pipeline.runQuery` builds two `Stage`s:
- the first does the filter (or `HAVING`) and projects `inputs`;
- the second projects the final projections.

The second stage has no filter.

**Sink.** Each batch's input columns are copied into chunks
(`sort.copyRows`, strings included) in the operator's storage arena. A
`[]Ref` (chunk, row) lists all rows in arrival order.

**finish.**
1. Specifications are formed by comparing calls' `partition` and `order`.
2. For each specification:
   1. The positions `0..n` are sorted (`std.sort.pdq`) by the partition
      columns, then the order keys (`orderAt`, directions and NULL
      placement applied). The partition columns are sorted ascending with
      NULLs last. Any fixed order works there, because only equality
      matters.
   2. One pass over the sorted positions finds partition boundaries
      (`hash.equalAt` on the partition columns, so NULL equals NULL) and
      peer boundaries (`orderAt == .eq` on the order keys; without order
      keys, the whole partition is one peer group).
   3. Each call fills its result `Vector` of `n` rows, indexed by
      arrival position:
      - `row_number`: the position within the partition, plus 1.
      - `rank`: the position of the peer group's first row in the
        partition, plus 1.
      - `dense_rank`: the number of the peer group in the partition,
        plus 1.
      - `lag`/`lead`: the offset and default columns are read at the
        current row. The target is `pos ∓ offset`, computed with
        `std.math.sub`/`add` on `i64`. An overflow or a target outside
        `[partition start, partition end)` gives the default. A NULL
        offset gives NULL. Otherwise the result is `x` at the target
        row.
      - Aggregates: an `aggregate.States` (D6) per specification, with
        one group id per partition.
        - Without order keys: the rows go to `update` in batches of
          `batch_size` (the arguments gathered from the chunks, ids =
          partition number). Then one `finalize(0, partitions)`, and
          each row takes its partition's value.
        - With order keys (the default frame): per peer group, its rows
          go to `update` with the partition's id. Then `finalize(id, 1)`
          gives the value for all of the group's rows. States are never
          reset; a partition's later peer groups keep adding to them.
          This is why extension `finalize` must not change a state.
3. The output goes out in the last specification's sorted order, in
   batches of `batch_size`: the input columns gathered by `Ref`, plus the
   result columns. `stop` is honored. Using the last specification's
   order is not observable, because the result order is unspecified
   without `ORDER BY`. It does make the common `SELECT ...,
   row_number() OVER (ORDER BY x) ... ORDER BY x` arrive almost sorted.

**Memory.** These live in the allocator given to `init` (the session's
accounting allocator) until `deinit`:
- the chunks;
- the `Ref`s;
- the sorted position arrays (one specification at a time);
- the result vectors (strings of `lag`/`lead` point into the chunks);
- the aggregate states.

Per-batch work uses an arena reset between batches, as in the other
operators. Row positions are `u32`. A window input over `2^32 - 1` rows
fails with category `resources` ("too many rows for a window function"),
not with an overflow.

### D6. Sharing aggregate states (`exec/aggregate.zig`)

`Aggregate` is split. The new `pub const States` holds:
- `gpa`, `d`, `text`;
- the calls;
- `[]State`;
- `group_count`;
- `grow`, `update(ba, call index, args, ids)` and `finalize(ba, call
  index, start, len)`;
- the overflow error.

`Aggregate` keeps the group table, the filter and the mask, and holds a
`States`. Hash aggregation does not change. The window operator creates a
`States` over its aggregate calls. `State.update` already takes per-row
group ids, and `finalize` a range of ids, so nothing in the per-function
code changes. The `DISTINCT` tables are keyed by (group id, arguments),
which is per partition, as the window needs.

### D7. Decorrelation

A correlated subquery level, or a `LATERAL` input, with a window is
computed per domain row (D5 of zig-correlated-subqueries). `level()` in
`decorrelate.zig` therefore:
- adds the domain columns as the first inputs of the window, mapped like
  everything else (from the source row, or from the grouped row);
- prepends them to every call's `partition`;
- shifts the other input indexes.

So each domain row gets its own partitions, and the rows of different
outer values are never ranked together. An uncorrelated level is not
touched. A test checks the rewritten plan shape. The two correlated
scenarios check the results.

### D8. The extension ABI

There is no ABI change. Only the documentation changes:
- `AggregateFns.finalize` in `abi.zig` may be called several times for
  one state, with `update` calls in between, and must leave the states it
  reads unchanged.
- The wrapper's `finalize` takes `[]const *const State`, which already
  says so. Its doc comment gets the same sentence.

The build id changes with every build anyway, so old extensions are
refused, as always.

### D9. Errors

| Case | Category | Message fragment |
|---|---|---|
| Window function in `WHERE`, `GROUP BY`, `HAVING`, `ON`, `VALUES`, `LIMIT`, `OFFSET` | binding | `window functions are not allowed in <clause>` |
| Inside an aggregate's argument | binding | `aggregate function calls cannot contain window functions` |
| Inside a window call (arguments, keys, via alias) | binding | `window function calls cannot be nested` |
| `OVER` after a scalar function | binding | `<name> is not a window function or an aggregate function` |
| Window function without `OVER` | binding | `window function <name> needs an OVER clause` |
| Wrong argument count, `*`, `DISTINCT`/`ALL` on a window function | binding | the function name |
| Non-integer `lag`/`lead` offset | type | `<name> needs an integer offset` |
| Default without a common type | type | as `coalesce`: `<name> has values of types ...` |
| Frame clause, named window | syntax | `not supported yet` |
| `first_value`, ... | binding | `window function <name> is not supported yet` |

### D10. Ported tests

`tests/slt/query-execution/ported_window_functions.slt` ports cases from
two places:
- PostgreSQL's `src/test/regress/sql/window.sql`. Its `empsalary` and
  `tenk1` queries are rewritten over `VALUES` CTEs with the same rows
  (`tenk1` reduced to a slice). Expected results are from PostgreSQL
  18.7, except where a decided deviation applies; those rows use DuckDB
  2.0.1's results.
- DuckDB's `test/sql/window/` (`test_window_rank`, `test_lead_lag`,
  `test_window_distinct`, `test_partition_by`, ...).

Each record names its source. Cases that need frames, named windows,
other window functions, tables, `UNION` or types of step 5 are left out.

## Complexity

For `n` rows, `k` distinct specifications and `c` calls:
- the sink costs O(n) copies;
- each specification costs one O(n log n) sort plus an O(n) pass;
- each call costs O(n) on top.

Running aggregates call `finalize` once per peer group. For built-in
aggregates that is a read. For an extension aggregate it is one FFI call
per peer group, O(n) calls in the worst case (all keys distinct). That
fits a row-at-a-time running frame, and 4.5.2's segment tree replaces it
for sliding frames.

Memory is O(n × (input columns + calls)), plus O(n) for the positions.

## Rejected alternatives

- **Evaluating window expressions per call inside the operator**
  instead of projecting `inputs` first. Shared inputs would be evaluated
  and stored once per call, and the projections after the window would
  need the whole level row.
- **Sorting the stored rows themselves** (moving data) per
  specification, instead of sorting positions. Several specifications
  would reorder the same rows again and again, and the results would
  need a scatter back anyway.
- **Hash partitioning first, then a sort per partition.** It is faster
  for many small partitions, but it is a second code path. The single
  sort is simpler and good enough until the benchmarks of step 16 say
  otherwise.
- **Recomputing a running aggregate from scratch per peer group**, or
  snapshotting extension states. That is O(n²), or it needs a `copy`
  callback. The no-mutation rule of `finalize` (decided 2026-12-03) makes
  both unnecessary.
- **A separate window state implementation for aggregates.** It would
  duplicate the overflow, `DISTINCT` and extension handling of
  `aggregate.zig`.
- **Window function names as reserved words.** PostgreSQL and DuckDB
  keep them as names. Only `over` becomes reserved.

## Risks / Trade-offs

- **All input is held in memory.** That holds until step 12 (spilling),
  like the sort and hash aggregation.
- **Peer-group `finalize` for extension aggregates.** An extension that
  mutates its state in `finalize` gives wrong running results. The ABI
  documentation now forbids it. The test extension's `longest` is pure,
  and a unit test with a counting `finalize` checks the call pattern.
- **Two stages per windowed level.** The extra projection of `inputs` is
  a copy of the needed columns. It is cheap next to the copy into the
  operator.

## Migration Plan

`over` becomes a reserved word. A query that used `over` as a bare alias
or unquoted name (`SELECT 1 over`) now fails with a `syntax` error. It
must quote it (`"over"`). No test or fixture uses it. Everything else
that failed with a syntax error at `OVER` now runs.

## Implementation notes

What implementation added to or changed in the decisions above:

- **Names of step 4.5.2 (D3).** They are a list of their own,
  `functions.later_window_names`, not part of `later_names`, because
  their message differs ("window function ... is not supported yet").
  Both lists are in `builtin_names`.
- **Aliases in `OVER` (D3).** Only aliases bound so far are visible: in
  `SELECT sum(x) OVER (PARTITION BY p), x % 2 AS p` the name `p` is
  unknown. DuckDB 2.0.1 refuses this too ("cannot be referenced before it
  is defined", tested). In `ORDER BY` every alias is known.
- **Windows through `GROUP BY` and `HAVING`.** A `GROUP BY` position or
  alias that refers to a select-list expression with a window function,
  and a `HAVING` that reaches one through an alias, fail with "window
  functions are not allowed in GROUP BY" / "... in HAVING".
- **`OVER` after an unknown name** fails with "function ... does not
  exist", like a call without `OVER`. A built-in or extension scalar
  function gets the "OVER cannot follow it" message.
- **The rewrite of projections (D4)** reuses `decorrelate.mapExpr`, which
  is public now: its `Map` gains `keep_params` (parameters stay) and
  `window_base` (placeholder `j` becomes column `window_base + j`). The
  level columns the projections use are found with `joins.markColumns`
  and added to `inputs` after the calls' parts.
- **Aggregate states (D5, D6).** Each aggregate call gets its own
  `aggregate.States` (of one call) rather than one per specification; it
  is created and freed per call within `finish`. `States.init` takes the
  call list; `Aggregate.init` grows the one group without keys before it
  builds the struct, so an error frees everything through `errdefer`.
- **The `resources` error past `2^32 - 2` rows (D5)** is checked in the
  window's sink before a batch is copied. No test reaches it (it needs
  four billion rows); the out-of-memory loop covers the error paths of
  the sink.
- **Ported tests (D10).** `ported_window_functions.slt` was generated by a
  script that ran every case in scratchdb and in PostgreSQL 18.7 (a
  scratch cluster) or DuckDB 2.0.1 and kept it only when the results
  agreed (numerically equal, same order where the query orders); 39
  result cases and 9 error cases, all agreeing. `tenk1` is its slice
  `unique2 < 10` from PostgreSQL's `tenk.data` (eight columns). Integer
  division `thousand / 100` is written `thousand // 100`; `random()` in
  error cases is written `length(...)`; named windows are written out.

## Open Questions

None.
