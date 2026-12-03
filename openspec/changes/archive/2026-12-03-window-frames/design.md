## Context

This is step 4.5.2 of `ROADMAP.md`, the second half of step 4.5 and the
last part of step 4. Step 4.5.1 (archived as
`2026-12-03-zig-window-functions`) built these parts, which this change
extends:
- the window operator, `exec/window.zig`. It copies rows into chunks,
  sorts positions once per specification (partition and order keys), and
  finds partition and peer boundaries (`parts`, `peers`). It fills one
  result column per call;
- aggregates through `aggregate.States`, with two paths: whole partitions
  (`update` every row, then one `finalize` per partition) and the default
  frame (per peer group `update`, then `finalize`, never resetting);
- the parser's `OVER (...)` and `ast.Over`, with "not supported yet"
  errors for frames, named windows and the `WINDOW` clause;
- in the binder: `Binder.win`, window placeholders, `assembleWindow`, and
  `functions.later_window_names` for the six functions of this step.

Behavior was compared against PostgreSQL 18.7 (a scratch cluster) and
DuckDB 2.0.1, both run locally on 2026-12-03, and ClickHouse local where
noted. Every scenario of the delta spec was run in both, apart from the
scenarios that need `hello.sdbx`. They agree everywhere except in these
places, each recorded in the spec:
- `DISTINCT` in window aggregates: DuckDB and ClickHouse allow it, and we
  follow them.
- `IGNORE NULLS`: we accept both spellings. PostgreSQL has neither.
- Per-row `n` of `ntile`: we follow DuckDB.
- `nth_value(x, 0)`: an error, as in PostgreSQL.
- `GROUPS` without `ORDER BY` and an override of `PARTITION BY`: errors,
  as in PostgreSQL. DuckDB allows both.
- Unused `WINDOW` definitions are bound, as in PostgreSQL.
- `RANGE` bounds that overflow are unbounded, as in PostgreSQL. DuckDB
  fails.
- A `NULL` frame offset is an error, as in PostgreSQL. DuckDB ignores it
  for an end.
- Decimal `RANGE` offsets over integer keys are allowed, as in DuckDB.
  PostgreSQL refuses them.
- Using a named window in the query's `ORDER BY` works, as in
  PostgreSQL. DuckDB says the window does not exist.

Decisions made with the owner on 2026-12-03 (`ROADMAP.md`, "Decided"):
- `DISTINCT` over every frame.
- `combine` required for extension aggregates, with a segment tree.
- `IGNORE NULLS` in both spellings.
- Constant frame offsets only.
- `n` of `ntile`/`nth_value` evaluated per row.

## Goals / Non-Goals

**Goals:**
- `ROWS`, `RANGE` and `GROUPS` frames with every bound and exclusion,
  for every aggregate (`DISTINCT` and extension aggregates included) and
  for the value functions.
- `first_value`, `last_value`, `nth_value`, `ntile`, `percent_rank`,
  `cume_dist`; `IGNORE NULLS`.
- Named windows and the `WINDOW` clause.
- O(n log n) per sliding aggregate, not O(n × frame).
- No change in cost for queries without frames.

**Non-Goals:** see the proposal:
- per-row frame offsets;
- `RANGE` over dates (step 5);
- `FROM FIRST`/`FROM LAST`;
- `IGNORE NULLS` on aggregates;
- `QUALIFY`, `FILTER`;
- window functions from extensions;
- spilling.

## Decisions

### D1. Parser and AST

`ast.Over` grows:

```
Over = struct {
    base: ?Name,             // OVER (w ...) or OVER w
    named_only: bool,        // OVER w, without parentheses
    partition, order,        // as before
    frame: ?Frame,
    span: Span,
}
Frame = struct { units: enum { rows, range, groups }, start: Bound, end: Bound,
                 exclude: enum { no_others, current_row, group, ties }, span: Span }
Bound = struct { kind: enum { unbounded_preceding, preceding, current_row,
                              following, unbounded_following },
                 offset: ?*const Expr, span: Span }
```

- `OVER name` sets `base` and `named_only`. Inside the parentheses, an
  identifier first that is not `PARTITION`, `ORDER`, `ROWS`, `RANGE` or
  `GROUPS` is the base name. A window called `rows` must therefore be
  quoted to be used as a base, as in PostgreSQL.
- After `ORDER BY` (or directly), `ROWS`/`RANGE`/`GROUPS` starts the
  frame. A bound is `UNBOUNDED PRECEDING|FOLLOWING`, `CURRENT ROW`, or
  `expr PRECEDING|FOLLOWING`. The expression is parsed with
  `p.expr(0)`, and `PRECEDING`/`FOLLOWING` end it, because they are not
  operators.
- After `BETWEEN start`, `AND` is the bound separator. The offset
  expression is parsed above the precedence of `AND`, so `ROWS BETWEEN 1
  PRECEDING AND ...` works. The same trick is used for `BETWEEN`
  expressions.
- `EXCLUDE CURRENT ROW | GROUP | TIES | NO OTHERS` is accepted only after
  a frame. `EXCLUDE` without a frame is the parser's usual "unexpected"
  `syntax` error.
- The bound-order rules of the "Window frames" requirement are checked
  here (`syntax`, messages as in PostgreSQL: "frame start cannot be
  UNBOUNDED FOLLOWING", "frame starting from current row cannot have
  preceding rows", ...). PostgreSQL also reports them as parse errors.
- `ast.Expr.call` gets `nulls: enum { default, respect, ignore }`. It is
  set by `IGNORE NULLS`/`RESPECT NULLS` after the last argument (before
  `)`) or after `)` (before `OVER`). Giving it in both places is a
  `syntax` error ("IGNORE NULLS or RESPECT NULLS is given twice"). After
  `)`, `IGNORE`/`RESPECT` count only when `NULLS` follows, so `SELECT
  lag(x) ignore` stays an alias.
- `ast.Select` gets `windows: []const WindowDef { name: Name, over:
  *const Over }`. The definitions are parsed after `HAVING` (`WINDOW name
  AS (...)`, comma-separated). `window` leaves `later_clauses`, and it
  stays reserved.
- No new reserved words. Fuzz seeds get frames, exclusions, both
  `IGNORE NULLS` places and `WINDOW`.

### D2. Bound plan

- `WindowFunction` gains `first_value`, `last_value`, `nth_value`,
  `ntile`, `percent_rank` and `cume_dist`.
- `WindowCall` gains `frame: Frame` and `ignore_nulls: bool`.
- `bound.Frame`:
  - `units`, `exclude`;
  - `start`, `end: Bound { kind, offset: ?*const Expr }`;
  - `range_type: SqlType` (for `RANGE` with an offset).

  Every call has a resolved frame. Without a frame clause it is `RANGE
  BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW`, which over a partition
  without order is the whole partition, as before. Functions that ignore
  frames get this default too, so it never splits a specification.
- Offsets are bound expressions without columns, evaluated once when the
  window starts (D5):
  - `ROWS`/`GROUPS`: converted to `BIGINT` as `limitValue` does.
  - `RANGE`: cast to `range_type`. That is the type `+` gives for the
    key's type and the offset's type (`DECIMAL` widening, `DOUBLE` if
    either is `DOUBLE`), and the key is compared in it.
- Specifications (one sort each) are still formed by `partition` and
  `order` only. Calls with different frames share a sort.

### D3. Binding

- **Named windows.** `select()` resolves `Select.windows` first, in
  order. Each definition becomes a merged `ast.Over`, built on its base
  if it has one, with the PostgreSQL rules:
  - no `PARTITION BY` with a base;
  - an `ORDER BY` only if the base has none;
  - no base with a frame unless `named_only`.

  A name already in the list is "already defined". The list is kept in
  `Binder.windows` for the current `SELECT`. It is saved and cleared for
  subqueries, so their calls do not see it. A call's `over` is merged the
  same way before binding (`resolveOver`). Its span stays the call's
  text, so the column is named `sum(i) OVER w`.

  After the select list and `ORDER BY` are bound, every definition is
  bound once more for its errors. Its partition and order expressions are
  bound with `win = .nested` and `agg` as for the select list, and then
  dropped. In a grouped level they go through the grouped check. The
  result is not added to the window.
- **Frames.** `windowFrame()` binds offsets with a `frameOffset()` that
  shares `limitValue`'s checks:
  - a column reference is "... must be a constant";
  - aggregates and window functions are forbidden with the clause name
    `window frames`;
  - outer references are refused through `limit_floor`.

  `RANGE` with an offset checks for one order key and a numeric key type.
  A quoted literal offset adapts to the key's type. `GROUPS` checks for
  an order key.
- **Functions.**
  - `first_value`/`last_value`: one argument, of any type.
  - `nth_value`: two arguments; `n` of an integer type (an untyped
    literal is coerced to `BIGINT`), checked like `lag`'s offset.
  - `ntile`: one integer argument.
  - `percent_rank`/`cume_dist`: none.
  - The names leave `later_window_names` and join `window_names`. That
    list becomes empty and is removed with its message.
- **`IGNORE NULLS`.**
  - `nulls == .ignore` sets `ignore_nulls`.
  - `.respect` and `.default` are the same.
  - On a function other than the five, `nulls != .default` is a
    `binding` error naming the function. This is also checked for calls
    without `OVER`.
  - Calls without `OVER` fail on the existing "needs an OVER clause"
    first.
- `sameExpr` and the deduplication of identical window calls also
  compare `frame` and `ignore_nulls`.

### D4. Frame bounds (`exec/window.zig`)

For a specification, `finish` has, as today:
- `positions` (the sorted row positions);
- `parts` (partition starts);
- `peers` (peer-group starts).

It adds `group_of: []u32`, the index of each sorted row's peer group,
built in the same pass. For each call whose function uses the frame, a
`frames` step computes, per sorted index `k` in partition `[ps, pe)`, the
half-open frame `[fs, fe)` (clipped to the partition, `fs >= fe` means
empty):
- `UNBOUNDED`: `ps` / `pe`.
- `CURRENT ROW`: `ROWS`: `k` (start) / `k + 1` (end); `RANGE`/`GROUPS`:
  the peer group's start / end.
- `ROWS n`: `k - n` / `k + n + 1`, with saturating arithmetic on `u64`.
- `GROUPS n`: the start of group `group_of[k] - n`, or the end of group
  `group_of[k] + n`, clipped to the partition's groups.
- `RANGE n`:
  - The keys are read as `range_type`: `i128` at its scale, or `f64`.
  - The target is `key - n` or `key + n` (directions swapped for `DESC`)
    with `std.math` checked arithmetic. An overflow means unbounded.
  - Two pointers per bound move forward through the partition, because
    targets are monotonic in sorted order. Both bounds together are O(n)
    per call.
  - The NULL keys are one peer group at one end of the partition
    (`NULLS FIRST`/`LAST`). A NULL current row's bound is its group, and
    the pointers skip that group for non-NULL rows.
  - NaN sorts after every number and forms its own peer group. It is
    handled like NULL.

The exclusion gives a segment `[xs, xe)`:
- `CURRENT ROW`: `[k, k+1)`;
- `GROUP`: the peer group;
- `TIES`: the peer group, with `k` added back afterwards.

So a frame is at most three *pieces*: `[fs, min(fe, xs))`, the current row
for `TIES` if `fs <= k < fe`, and `[max(fs, xe), fe)`. The pieces are
listed in window order. All bounds are `u32` (rows are below `2^32`, as
today) and are computed into an arena array per call. They are freed
before the next call.

### D5. Offsets at execution

The window evaluates each offset expression once in `finish`, before any
call, with the statement's eval context (subqueries included). Then it
checks:
- NULL: "frame starting/ending offset must not be NULL" (`execution`);
- negative: "... must not be negative";
- NaN: "... must not be NaN".

This is PostgreSQL's wording. An empty input never evaluates them, as with
`LIMIT` and as in PostgreSQL. The plan keeps the offsets in `bound.Frame`
and `pipeline.zig` passes the eval context to `window.init`.

### D6. Aggregates over frames

`aggregates()` picks one of four paths per call:
1. **Whole partition**: the frame starts at `UNBOUNDED PRECEDING` and
   ends at `UNBOUNDED FOLLOWING`, or it is the default frame without a
   window order, and there is no exclusion. Every row, then one
   `finalize` per partition (today's path).
2. **Growing frame**: the frame starts at `UNBOUNDED PRECEDING` with no
   exclusion. For every row in order, `fe` never decreases. So rows are
   added up to `fe`, and `finalize` is called whenever `fe` changes and
   then used for all rows with that `fe`. This is today's default-frame
   path, generalized from "end of peer group" to any monotonic end, and
   it works for `DISTINCT` and every aggregate.
3. **Segment tree**: any other frame, without `DISTINCT`.
4. **Recompute**: any other frame, with `DISTINCT`.

**Segment tree (path 3).** It is built over the sorted positions of all
partitions, since queries never cross a partition. The fanout is 16, as in
DuckDB:
- Level 0 is the rows themselves, never stored as states.
- Level 1 has one state per 16 rows, filled by `update` (ids = `k / 16`).
- Level `j + 1` has one state per 16 states of level `j`, filled by
  `combine`.

All levels live in one `aggregate.States` with consecutive group ids, so
there are about `n / 15` states. A frame piece `[a, b)` is decomposed
bottom-up: ragged rows at both ends go to `update`, and full nodes to
`combine`. That is at most `2 × 15` rows and `2 × 15` nodes per level,
O(log n) work.

Results are computed per output batch of up to `batch_size` rows:
1. A second `States` with one fresh group per row is grown.
2. All (row → group) pairs of the batch are collected into one `update`
   call (gathered arguments, ids).
3. All (node → group) pairs are collected into one `combine` call.
4. One `finalize` gives the batch's values.
5. The result states are freed.

Batching keeps extension calls at a few per batch rather than per row.

**Recompute (path 4).** Per output batch, a fresh `States` with one
group per row is fed every row of every piece of each row's frame. The
`DISTINCT` table is keyed by (group, value), as today, so it deduplicates
per row. That costs O(n × frame). DuckDB uses a merge-sort tree for
`DISTINCT` (O(n log² n)). Writing one is deferred until the step 16
benchmarks show a need. Path 2 already covers the common growing frames
in O(n).

**`combine` on `aggregate.States`.**
`combine(ba, i, from: *const States, src: []const u32, dst: []const u32)`
merges group `src[r]` of `from` into group `dst[r]` of this `States`
(same call):
- `count`: add.
- `sum_*`: checked add, with the overflow errors of `update`.
- `avg_*`: add sums (checked) and counts.
- `min_max_*`: compare. Strings are copied into the target's storage.
- `min_max_null`: nothing.
- `external`: the ABI `combine` (D7).

`DISTINCT` calls never reach `combine` (path 4).

### D7. The extension ABI

`AggregateFns` gets, after `finalize`:

```zig
/// Merges `sources[i]` into `targets[i]` for `count` pairs. It must leave
/// the sources unchanged; a target is never also a source in one call.
combine: *const fn (data: ?*anyopaque, ctx: *Context,
    sources: [*]const *const anyopaque, targets: [*]const *anyopaque,
    count: u64) callconv(.c) Status,
```

- A required, non-optional field. `register_aggregate` rejects a null
  pointer with "aggregate <name> has no combine callback" (`binding`).
  This is the same path as the alignment checks, so nothing of that
  extension stays registered. C callers can pass a null function pointer
  through the C ABI, so the check is real.
- The Zig wrapper's `AggregateFns(State)` gets a required `.combine: fn
  (*Call, []const *const State, []const *State) Error!void`. A missing
  one is a compile error.
- `hello.sdbx` implements `combine` for `longest` (keep the longer,
  ties by code point) and `null_count` (add).
- During `combine` the host's `alloc` serves the database's allocator,
  as during `update`.
- An error from `combine` fails the statement with category
  `execution`, like `update`.
- The `combine` contract is in `abi.zig`, the wrapper doc and
  `ARCHITECTURE.md`. The build id changes with every build, so older
  extensions are refused anyway.

### D8. Value, distribution and offset functions

- **`first_value`, `last_value`, `nth_value`** walk the pieces of D4:
  - the first row of the first non-empty piece;
  - the last row of the last;
  - the `n`-th row across pieces.

  `n` is read per row from its input column: NULL gives NULL, and `n < 1`
  fails ("argument of nth_value must be greater than zero",
  `execution`).
- **`IGNORE NULLS`.** The call gets a prefix count `nn[k]` (the number of
  non-NULL `x` among sorted indexes `< k`) and the list `nonnull` of
  those indexes, for the whole sorted array (O(n), `u32`):
  - The `j`-th non-NULL of a piece `[a, b)` is `nonnull[nn[a] + j - 1]`
    if `nn[a] + j <= nn[b]`.
  - `lag(x, o)` with `o > 0` is `nonnull[nn[k] - o]`, if that index is
    `>= nn[ps]`.
  - `lead(x, o)` is `nonnull[nn[k + 1] + o - 1]`, if that index is
    `< nn[pe]`.
  - A negative `o` swaps the two. `o = 0` is the current row.
- **`ntile(n)`**, partition size `s`, index `p = k - ps`:
  - `q = s / n`, `r = s % n`;
  - if `p < r × (q + 1)`, the bucket is `p / (q + 1) + 1`;
  - otherwise it is `r + (p - r × (q + 1)) / q + 1`.

  For `n > s`, `q = 0`, every row is in the first case, and the bucket is
  `p + 1`. The arithmetic is on `u64`, with `n` clipped to `s`.
- **`percent_rank`**: `(rank - 1) / (s - 1)`, or `0.0` if `s = 1`.
- **`cume_dist`**: `(end of the peer group - ps) / s`, as `f64`.

### D9. Decorrelation

Nothing changes. Domain columns are prepended to every call's `partition`
(D7 of zig-window-functions). Frames, offsets and named windows work
within partitions. Offsets have no columns, so there is nothing to remap.
The scenario "Frames in a LATERAL derived table" checks it.

### D10. Errors

| Case | Category | Message fragment |
|---|---|---|
| Bound order (`UNBOUNDED FOLLOWING` start, ...) | syntax | `frame` |
| `EXCLUDE` without a frame | syntax | the parser's usual "unexpected" |
| `IGNORE NULLS` twice | syntax | `NULLS` |
| Offset with a column | binding | `must be a constant` |
| Aggregate or window function in an offset | binding | `window frames` |
| `RANGE` offset, not one order key | binding | `RANGE`, `ORDER BY` |
| `RANGE` offset, non-numeric key or offset | type | `RANGE` |
| `GROUPS` without order | binding | `GROUPS`, `ORDER BY` |
| Offset NULL / negative / NaN | execution | `NULL` / `negative` / `NaN` |
| `nth_value` or `ntile` with `n < 1` | execution | the function name |
| Non-integer `n` | type | the function name |
| `IGNORE NULLS` on another function | binding | the function name, `NULLS` |
| Unknown / duplicate window name | binding | `does not exist` / `already defined` |
| Overriding `PARTITION BY` / `ORDER BY`, copying a frame | binding | `PARTITION BY` / `ORDER BY` / `frame` |
| Aggregate without `combine` at `LOAD` | binding | the name, `combine` |
| Error reported by `combine` | execution | the function name and its message |

### D11. Ported tests

`ported_window_functions.slt` grows by the frame, value-function,
`ntile`, `percent_rank`, `cume_dist`, `EXCLUDE` and named-window cases from:
- PostgreSQL's `window.sql`, over the same `VALUES` CTEs as before;
- DuckDB's `test/sql/window/` (`test_window_range`, `test_window_rows`,
  `test_window_groups`, `test_window_exclude`, `test_nth_value`,
  `test_ntile`, `test_ignore_nulls`, ...).

They are generated by running each case in scratchdb and in PostgreSQL
18.7 or DuckDB 2.0.1, and kept when the results agree. A case is also
kept when it differs only by a decided deviation, with the expected rows
of the engine we follow. Cases that need dates, `INTERVAL`, tables,
`UNION` or `FILTER` are left out. Each record names its source.

## Complexity

For `n` rows in a specification and one call:
- Frame bounds: O(n), with two pointers for `RANGE` and direct
  arithmetic otherwise.
- Paths 1 and 2: O(n) `update` work, plus `finalize` once per partition
  (path 1) or per distinct frame end (path 2).
- Path 3: O(n) to build (`n` rows and `n / 15` combines), then O(log₁₆ n
  × 30) updates and combines per row, so O(n log n) in total.
  Extension calls stay at a few per batch of 2,048 rows.
- Path 4: O(n × frame size).
- Value functions: O(1) per row, O(1) with `IGNORE NULLS` through `nn`.
- `ntile`, `percent_rank`, `cume_dist`: O(1) per row.

Memory on top of 4.5.1:
- `group_of` and the frame bounds: 4 × 3 `u32` per row, one call at a
  time;
- `nn`/`nonnull` for calls with `IGNORE NULLS`;
- the tree's `n / 15` states;
- one batch of result states.

All of it comes from the session's accounting allocator, as today.

## Rejected alternatives

- **Recomputing every sliding frame** (PostgreSQL without a
  moving-aggregate inverse): O(n × frame) for every aggregate. A 30-row
  moving average over 10 million rows would be 300 million updates.
- **Inverse transition functions** (PostgreSQL's moving aggregates):
  they do not exist for `min`/`max`, they would need a second callback
  from extensions, and they do not handle exclusions.
- **One segment tree per partition.** Frames never cross partitions, so
  a global tree over the sorted positions is equivalent. It allocates
  once.
- **A merge-sort tree for `DISTINCT` now.** It is DuckDB's approach, but
  it is a second large structure for a rare case. Recompute plus the
  growing-frame path covers it until benchmarks ask for more.
- **Per-row frame offsets** (DuckDB): decided against on 2026-12-03.
  Monotonic bounds keep `RANGE` at O(n), and the frames of the growing
  path predictable.
- **Expanding named windows in the parser**: errors need the binder
  (names are per `SELECT`, unused definitions are bound), so it happens
  in the binder on the AST.
- **Making `ROWS`, `RANGE`, `GROUPS`, `EXCLUDE`, ... reserved**: none of
  them is reserved in PostgreSQL or DuckDB, and positional recognition is
  unambiguous.

## Risks / Trade-offs

- **`combine` correctness in extensions.** A wrong `combine` gives wrong
  sliding results but not wrong grouped ones. The test extension's
  combines are covered by the sliding scenarios, and a unit test
  compares the segment-tree path with the recompute path for every
  built-in aggregate over random frames.
- **Path 4 is quadratic for wide `DISTINCT` frames** that are not
  growing. This is documented here. The step 16 benchmarks decide.
- **Breaking ABI change.** No extensions exist outside this repository,
  and the build-id check already refuses old ones.

## Migration Plan

- SQL: nothing breaks. Queries that failed with "not supported yet" now
  run. `SELECT lag(x) ignore FROM t` still names a column `ignore`.
- Extensions: an aggregate must implement `combine`. Rebuilding is
  already required by the build-id check.

## Implementation notes

What implementation changed or settled (task 7.5):
- **`range_type`** is always `DOUBLE` (key or offset `DOUBLE`) or
  `DECIMAL(38,s)` with the larger scale of key and offset, also for
  integer keys and offsets, so the executor reads every key as an `i128`
  at that scale or as an `f64`. Targets are computed exactly in `i128`:
  a target beyond the key type's range already reaches every row in that
  direction, which is PostgreSQL's "overflow means unbounded"; only a sum
  beyond `i128` itself (`DECIMAL(38)` keys) is mapped to "every row".
- **NaN keys** follow PostgreSQL's `in_range` rather than being handled
  like NULL (D4): NaN is larger than every number and equal to itself, so
  a NaN row's offset bounds are its NaN peers, and NaN rows lie after every
  numeric target. A NaN target from non-NaN values (infinity minus
  infinity) reaches every non-NULL row, as PostgreSQL returns "in range"
  there. NULL keys work as D4 says.
- **Path 1** (whole partition) is also taken for any frame without
  exclusion when the window has no `ORDER BY` and the units are `RANGE`
  or `GROUPS` (all rows are peers, offsets need an order).
- **Paths 3 and 4** buffer (row, result group) and (node, result group)
  pairs and send them in `update` and `combine` calls of at most
  `batch_size` pairs, so memory per output batch stays bounded also for
  wide `DISTINCT` frames.
- **`combine` in the ABI** stays a non-optional field, as `update` and
  `finalize`; `register_aggregate` checks its raw pointer word, as it
  does theirs.
- **Messages:** offsets: "frame starting offset must not be negative:
  <offset text>" (`NULL`, `NaN` likewise); `nth_value`/`ntile`: "argument
  of nth_value must be greater than zero, not 0"; `IGNORE NULLS`
  elsewhere: "sum cannot take IGNORE NULLS or RESPECT NULLS; only lag,
  lead, first_value, last_value and nth_value can"; named windows:
  "window "w" does not exist", "window "w" is already defined", "cannot
  override the PARTITION BY of window "w"", "cannot copy window "w"
  because it has a frame clause".
- **Spec corrections** found while writing the tests: scratchdb cannot
  write NaN or infinity as SQL text yet (`CAST('NaN' AS DOUBLE)` is a
  `type` error, `DOUBLE` overflow an `execution` error), so the scenarios
  "RANGE over doubles" and "Negative, NULL and NaN offsets" take NaN from
  `testdata/nan.parquet`, and the infinity row is left out; "IGNORE NULLS
  across batches" used `greatest`, which scratchdb does not have, and now
  uses `CASE`.
- **Tests:** `window.test_force_recompute` (tests only) makes sliding
  aggregates without `DISTINCT` take path 4, so a unit test compares the
  segment tree with recomputation for every built-in aggregate over random
  frames and exclusions. The 88 ported cases (D11) were generated by a
  script that ran each in scratchdb, PostgreSQL 18.7 and/or DuckDB 2.0.1;
  all agreed once cases whose result depends on the order of peers got a
  tie-breaking key (noted per record).

## Open Questions

None.
