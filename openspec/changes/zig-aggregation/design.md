## Context

After step 4.1, one query level is
`filter → project (+ hidden sort keys) → [distinct] → [sort | top-N] →
[offset/limit]` (`src/exec/pipeline.zig`). The sort is the only pipeline
breaker. `src/exec/hash.zig` already hashes and compares vector values
with "not distinct" semantics, and `src/exec/distinct.zig` is a streaming
hash set over copied rows. The binder already rejects every aggregate
name (`functions.aggregate_names`) with "not supported yet", and the
parser rejects `GROUP BY` and `HAVING` the same way. Extensions can
register scalar functions over `VARCHAR` through `HostApi.register_scalar`
(`src/extension/abi.zig`). The Zig wrapper (`wrapper.zig`) hides the C
boundary.

Step 4.2 adds the second breaker, hash aggregation, and the aggregate registry
it calls into. The roadmap decision "Extension points grow with the engine"
requires this registry to be open to extensions from the start.

## Goals / Non-Goals

**Goals:**
- `GROUP BY`, `HAVING` and `count`/`sum`/`avg`/`min`/`max` (with
  `DISTINCT`), as specified, over `VALUES`, derived tables and Parquet.
- One aggregation operator that serves built-in and extension aggregates,
  shaped so that later steps can parallelize it (morsel-driven) and spill
  it (step 13) without a redesign.
- Typed per-batch kernels for the built-in aggregates. No per-row `Value`
  boxing on the hot path.

**Non-Goals:**
- Grouping sets, `FILTER`, ordered-set aggregates, more aggregate
  functions (step 9 and later).
- Answering aggregates from Parquet statistics.
- Spilling and parallelism (step 13 and later), and with them the extension
  `combine` callback (D6).

## Behavior decisions

Decided with the owner on 2026-12-02, one question at a time. PostgreSQL
18.7, DuckDB 2.0.1, SQLite and ClickHouse were tested locally; other
databases are from their documentation.

1. **`sum` widens and never overflows its input type.** `sum(INTEGER)` →
   `BIGINT`, `sum(BIGINT)` → `DECIMAL(38,0)`, `sum(DECIMAL(p,s))` →
   `DECIMAL(38,s)`, `sum(DOUBLE)` → `DOUBLE`. Tested:
   - PostgreSQL: `sum(int)` is `bigint`; `sum(bigint)` and
     `sum(numeric)` are `numeric` (max BIGINT + 1 gives
     9223372036854775808).
   - DuckDB: `HUGEINT` for integers, `DECIMAL(38,s)` for decimals.
   - ClickHouse: `Int64`; max BIGINT + 1 wraps silently to
     -9223372036854775808.

   Snowflake gives `NUMBER(38,0)` (from documentation). scratchdb has no
   128-bit integer type, so `DECIMAL(38,0)` stands in for DuckDB's
   `HUGEINT`.

   Rejected:
   - `BIGINT` with an overflow error (SQLite's behavior): sums over large
     `BIGINT` columns fail.
   - Adding `HUGEINT` now: a new SQL type ahead of step 5.
2. **`avg` is `DOUBLE` for every numeric input**, as in DuckDB and
   ClickHouse (tested). PostgreSQL (tested) returns `numeric`, e.g.
   `1.5000000000000000`. Rejected: `DECIMAL` for decimal input (exact, but
   a mix of rules); PostgreSQL's `numeric` for integers too.
3. **Aliases.** `HAVING` may use select-list aliases, with input columns
   first. `GROUP BY` accepts positions and bare aliases (input column
   first), but no alias inside a key expression.
   - `HAVING n > 1` with `count(*) AS n`: DuckDB and SQLite accept it
     (tested); PostgreSQL fails with `column "n" does not exist`.
   - `GROUP BY p` and `GROUP BY 1`: all three accept them.
   - `SELECT -x AS x ... GROUP BY x`: all three group by the input
     column (tested).
   - `GROUP BY p + 0`: PostgreSQL (`column "p" does not exist`) and
     DuckDB (`aliases cannot be used as part of an expression in the GROUP
     BY`) refuse it. ClickHouse expands the alias and then fails on the
     ungrouped column. SQLite accepts it only because it never checks for
     ungrouped columns (all tested).

   First decided as "aliases everywhere" on a wrong description of DuckDB.
   Corrected with the owner the same day: such keys are almost never
   useful, because the select item behind the alias is then not grouped.
   This matches step 4.1's `ORDER BY` rule, where aliases also count only where
   an input column of that name does not exist.
4. **Extension aggregates use state and callbacks.** The state has a fixed
   size; the callbacks are `init`, `update`, `finalize` and an optional
   `destroy` (D6). This is the shape of DuckDB's C API
   (`duckdb_create_aggregate_function`), of PostgreSQL's `CREATE
   AGGREGATE` (state, combine and final functions) and of ClickHouse's
   `IAggregateFunction` (all from documentation). Rejected:
   - Whole group per call (Spark and pandas grouped UDFs): holds every
     value in memory and cannot stream.
   - Deferring extension aggregates to step 12: reverses the roadmap
     decision.

Decided with the owner on 2026-12-02 after the proposal (first written as
recommendations; all tested in PostgreSQL and DuckDB unless noted):

5. **Ungrouped columns are a binding error.** PostgreSQL, DuckDB and
   ClickHouse refuse them (tested), and so does MySQL 8 by default
   (documentation). SQLite returns a value from some row of the group
   (tested), as does MySQL with `ONLY_FULL_GROUP_BY` off. The message
   names the column and `GROUP BY`; the hint suggests adding the column
   to `GROUP BY` or wrapping it in an aggregate. DuckDB's hint suggests
   `any_value`, which scratchdb does not have yet. Rejected: a value from
   an arbitrary row (silently wrong when the group's values differ).
6. **`DISTINCT` works in every aggregate**, extension aggregates included
   (`sum(DISTINCT x)`, `avg(DISTINCT x)`), as in PostgreSQL and DuckDB;
   SQLite allows it in any one-argument aggregate (documentation).
   Rejected: `count(DISTINCT ...)` only.
7. **`min` and `max` accept `BOOLEAN`; `sum` and `avg` do not.** DuckDB
   (tested) accepts all four, and sums true as 1. PostgreSQL (tested)
   refuses all four and offers `bool_and`/`bool_or` instead. `max(b)`
   answers "is any true"; a boolean sum is better written as `sum(CASE
   ...)` or, from step 9, `count(*) FILTER (WHERE b)`. Rejected: DuckDB's
   boolean sums; PostgreSQL's refusal of `min`/`max`.
8. **`count()` is a binding error**, with a hint to write `count(*)`.
   PostgreSQL ("count(*) must be used to call a parameterless aggregate
   function") refuses it; DuckDB accepts it (both tested), as does
   ClickHouse (documentation). Rejected: `count()` as `count(*)` (one
   spelling only). Not asked, because both databases agree: `sum('1')` is
   a type error (PostgreSQL "not unique", DuckDB "could not choose a best
   candidate").
9. **`DISTINCT` or `ALL` in a scalar call is a binding error.** PostgreSQL
   ("DISTINCT specified, but upper is not an aggregate function") and
   DuckDB ("only applicable to window and aggregate functions") refuse it
   (both tested). Rejected: ignoring it, as SQLite does (tested: `upper(DISTINCT 'a')` gives `A`).
10. **Extension aggregates skip NULL rows by default, with an opt-in.** The
    host drops rows whose argument is NULL before `update`, as for
    built-in aggregates, unless the function sets the flag
    `receive_nulls` when it registers (D6). DuckDB's C API skips NULLs
    unless `duckdb_aggregate_function_set_special_handling` is set;
    PostgreSQL skips them for a `STRICT` state function; ClickHouse skips
    them unless a function opts out (all from documentation). Rejected:
    - always passing NULL rows (every aggregate must remember to skip
      them);
    - always skipping them (no extension could give NULL a meaning).
11. **`combine` comes later, and will then be required** (D6). DuckDB's C
    API and ClickHouse require it; PostgreSQL makes `COMBINEFUNC` optional
    and then runs without parallelism (from documentation). Rejected:
    - adding it now (no caller in step 4.2, so only a direct unit test could
      cover it);
    - adding it later as optional (two execution paths to keep working).

## Decisions

### D1. Plan shape: an aggregation step inside the query level

`bound.Query` gains:

```zig
aggregation: ?*const Aggregation = null,
having: ?*const Expr = null,

pub const Aggregation = struct {
    /// GROUP BY keys over the source's columns; empty for one group.
    keys: []const *const Expr,
    aggregates: []const AggregateCall,
};
pub const AggregateCall = struct {
    function: AggregateFunction, // count_star, count, sum, avg, min, max, or external
    args: []const *const Expr,   // over the source's columns
    distinct: bool,
    type: SqlType,               // result type
    span: Span,
};
```

When `aggregation` is set, the level has two row shapes. `filter` (and the
keys and arguments) are over the source's columns. `having` and
`projections` (including hidden sort keys) are over the **grouped row**:
the keys at columns `0..k-1`, then the aggregate results at columns
`k..k+m-1`. `source_types` stays the source's types. The grouped row's
types follow from `keys` and `aggregates`.

Alternative rejected: a separate `Aggregate` source wrapping the
ungrouped query as a derived table. It is simpler for execution, but
`ORDER BY`, `DISTINCT` and naming would have to reach across two levels,
and Parquet column marking would get more complicated.

### D2. Binding a grouped level

1. Bind the select list as today, with one difference: an aggregate call
   becomes a placeholder node `aggregate: u32`, an index into the level's
   list of aggregate calls. Identical calls (same function, `DISTINCT`
   and arguments by `sameExpr`) share one index. The arguments are bound
   in the input scope; an aggregate inside them fails with `nested`.
   `WHERE`, `GROUP BY` keys, `VALUES` rows and `LIMIT`/`OFFSET` are bound
   with aggregates forbidden, each with the message the spec names.
2. Bind `GROUP BY` keys, in this order:
   - an integer literal means `projections[i-1]` (it fails if that
     projection contains an aggregate placeholder);
   - a bare name means `resolveColumn` first, then the alias list;
   - any other expression is bound in the input scope without aliases.
     A name that fails to resolve but is an alias gets a hint: "aliases
     can be used only as a whole GROUP BY key".
3. Bind `HAVING` as an expression over input columns plus aliases (step 4.1's
   `ORDER BY` scope), with aggregates allowed. Bind `ORDER BY` as today,
   with aggregates allowed.
4. The level is grouped if it has `GROUP BY` or `HAVING`, or if step 1
   or 3 collected any aggregate. If it is not grouped, nothing changes.
5. **Rewrite** every projection (hidden ones included) and `having` onto
   the grouped row, top-down:
   - a node `sameExpr` to key `i` becomes `column i`;
   - `aggregate j` becomes `column k + j`;
   - a remaining input `column` fails with the column's name and
     `GROUP BY`;
   - constants stay; other nodes are rebuilt with rewritten children.

   Because the rewrite is top-down, `x % 2 * 10` with key `x % 2` matches
   the key before reaching `x`.
6. Parquet `read` marking uses `filter`, `keys` and aggregate `args` (the
   rewritten projections no longer reference source columns).

`SELECT DISTINCT`'s rule for `ORDER BY` (keys must be output columns)
applies unchanged, after the rewrite.

### D3. Pipeline: aggregation as a breaker with a second stage

A grouped level runs as

```
source → filter → Aggregate (sink)   ...source done...   Aggregate.finish →
         HAVING filter → project (+ hidden keys) → [distinct] → [sort | top-N] → [offset/limit]
```

The existing `Stage` splits into a pre-stage (filter only, pushing the
filtered batch into the aggregate) and a post-stage (`having` as a
selection vector, then projection). `runQuery` calls `aggregate.finish(post)`
after the source has ended, then `sort.finish(tail)` as today. The
aggregate sink always answers `more`: it needs all of its input, so a
`LIMIT` never stops the source of a grouped level. A `stop` received
during `finish` ends the emission of groups. Without keys, `finish` emits
exactly one row, from initial states when no rows arrived. With keys and
no rows, it emits nothing.

### D4. Hash aggregation (`src/exec/aggregate.zig`)

The group table is the same open-addressing design as `distinct.zig`:
- group keys are copied into chunked column vectors (strings into the
  table's storage arena, so they survive the release of Parquet pages);
- one stored hash per group;
- `table: []u32` of group id + 1, with linear probing, grown at 50%
  load.

Distinct's probing loop moves into a small shared `GroupTable`
(`hash.zig` or a new file) that `Distinct` reuses, so the two cannot
drift apart.

Per pushed batch:
1. Evaluate the keys and every aggregate argument (`eval.zig`) on the
   filtered rows.
2. Probe or insert every row, giving `group_ids: []u32` for the batch.
   Without keys, every id is 0, with no hashing.
3. Update every aggregate with a typed loop over the rows:
   `state[group_ids[i]] ⊕= arg[i]`, skipping invalid (NULL) rows.

States are struct-of-arrays per aggregate, grown with the group count:

| Function | Input | State | Result |
|---|---|---|---|
| `count(*)`, `count(x)` | any | `i64` | the count |
| `sum` | `INTEGER` | `i64` + "seen" bit | `BIGINT`; checked add |
| `sum` | `BIGINT`, `DECIMAL` | `i128` + "seen" bit | `DECIMAL(38,s)`; `@addWithOverflow`, then `|acc| < 10^38` |
| `sum` | `DOUBLE` | `f64` + "seen" bit | infinite at finish → `overflow` error |
| `avg` | `INTEGER`, `BIGINT`, `DECIMAL` | `i128` sum + `i64` count | `f64(sum) / 10^s / count` |
| `avg` | `DOUBLE` | `f64` sum + `i64` count | infinite sum → `overflow` error naming `avg` |
| `min`/`max` | numbers, `BOOLEAN` | value of the physical type + "seen" bit | the value |
| `min`/`max` | `VARCHAR` | owned buffer (`[]u8` + capacity) + "seen" bit | the string |

A new `min`/`max` string reuses its group's buffer when it fits, and
otherwise gets a buffer twice the needed size from the storage arena. The
discarded buffers are bounded by the final sizes: at most about twice the
memory of the kept strings.

`DISTINCT` aggregates get a second `GroupTable` per aggregate, keyed on
(group id, argument). A row updates the state only when it inserts a new
entry. NULL arguments are skipped before the probe, except for an
extension aggregate registered with `receive_nulls`, where NULL takes part
like a value (decision 10).

Output: `finish` walks the groups in insertion order, in batches of at
most `batch_size`. It builds the key vectors from the stored chunks and
the result vectors from the states, then pushes them into the post-stage.

Complexity: O(n) expected time for n input rows, plus O(g) for g groups;
memory O(g × (key width + state width)), plus O(distinct pairs) for
`DISTINCT` aggregates. Hash aggregation is the default in DuckDB,
ClickHouse and Umbra. Rejected: sort-based aggregation (O(n log n),
and it holds all rows).

### D5. Memory ownership

The group table, key chunks, states and `DISTINCT` tables live in the
allocator given to `run` (the session's accounting allocator), owned by
the `Aggregate` value. `deinit` frees them when the level is done. That
happens on success and on error, and it calls the extension `destroy`
first (D6). Per-batch work (evaluated keys and arguments, the group-id
array, output batches) lives in batch arenas reset with
`retain_capacity`, like the other stages. Running out of memory is the
usual `resources` error. Spilling comes with step 13.

### D6. Extension aggregates across the C boundary

`abi.zig` gains:

```zig
pub const AggregateFns = extern struct {
    state_size: u32,
    state_align: u32,
    /// Bit 0 (`receive_nulls`): `update` also gets rows whose argument is
    /// NULL. Otherwise the host drops them first. Other bits must be 0.
    flags: u32,
    /// Optional: states arrive zeroed; init may set them up further.
    init: ?*const fn (data: ?*anyopaque, ctx: *Context, states: [*]const *anyopaque, count: u64) callconv(.c) Status,
    /// states[i] is the state of row i's group (see `flags` for NULL rows).
    update: *const fn (data: ?*anyopaque, ctx: *Context, args: [*]const ArrowArray, arg_count: u32,
                       rows: i64, states: [*]const *anyopaque) callconv(.c) Status,
    /// Fills `out` (zeroed by the host) with one result per state.
    finalize: *const fn (data: ?*anyopaque, ctx: *Context, states: [*]const *anyopaque, count: i64,
                         out: *ArrowArray) callconv(.c) Status,
    /// Optional: frees what states own; called once per state, also after errors.
    destroy: ?*const fn (data: ?*anyopaque, ctx: *Context, states: [*]const *anyopaque, count: u64) callconv(.c) void,
};
// HostApi:
register_aggregate: *const fn (ctx: *Context, name: [*:0]const u8, arg_formats: [*]const [*:0]const u8,
    arg_count: u32, result_format: [*:0]const u8, fns: *const AggregateFns, data: ?*anyopaque) callconv(.c) Status,
```

The host keeps each group's state in a block of `state_size` bytes at
`state_align`, in the aggregate's storage. It calls `update` once per
batch, with the arguments exported as `Utf8View` (`external.zig`'s
existing export) and a state pointer per row. It calls `finalize` once per
output batch and imports the result like a scalar result.
`register_aggregate` copies `AggregateFns`. Registration is validated like
scalars: the name must not clash, the formats must be `vu`, `update` and
`finalize` must be non-null, `state_align` a power of two at most 16,
`state_size` at most 1 MiB, and unknown `flags` bits are rejected. Without
`receive_nulls`, the host compacts each batch to the rows whose arguments
are all non-NULL before exporting it.

`functions.ExternalFunction` gains a kind: `scalar` (the `ScalarFn`) or
`aggregate` (the copied `AggregateFns`). The binder routes an aggregate
kind into D2's aggregate list, and a scalar call with `DISTINCT` fails
(decision 9).

**No `combine` yet** (decision 11). Nothing in step 4.2 merges two states, so
a `combine` callback would go uncalled and untested. Since the build-id
check means the ABI promises no stability, `combine` joins
`AggregateFns` as a required callback in the step that first merges
states (parallel aggregation, or spilling in step 13). That step also gives
`longest` and `null_count` their `combine`.

**Zig wrapper.** `Loader.aggregate(name, arg_types, result_type, State,
.{ .update, .finalize, .deinit, .receive_nulls = false })` takes a Zig `State` type. Its size and
alignment come from `State` at comptime; zero-initialized states must be
valid `State` values. The callbacks are typed:

```zig
fn update(call: *Call, args: []const Column, states: []const *State) Error!void
fn finalize(call: *Call, states: []const *const State, out: *Builder) Error!void
fn deinit(call: *Call, state: *State) void
```

The wrapper exports the C shims. `Call.allocator()` gives memory from the
database (host `alloc`/`free`), which states may own across calls and free
in `deinit`.

**Test extension.** `hello.zig` gains two aggregates:
- `longest` (default: NULL rows are skipped). Its state holds an owned
  copy of the current best string (host memory), which `deinit` frees,
  so `destroy` is exercised on every query.
- `null_count` (`receive_nulls`). It returns the number of NULL arguments
  as text, so a host that drops NULL rows despite the flag fails its
  test. A unit test runs it through the
host with `std.testing.allocator` to catch leaks, including after an
error in `update`.

### D7. Parser

- After `WHERE`: `GROUP BY expr, ...` and then `HAVING expr`. The
  "not supported yet" errors go away.
- Calls accept `DISTINCT` or `ALL` before the first argument; `ast.call`
  gains `distinct: bool` and `all: bool`.
- `count(DISTINCT *)` and `count(ALL *)` are syntax errors.
- Fuzz seeds for the new clauses.

## Risks / Trade-offs

- [No spilling: many groups can exhaust memory] → `resources` error
  through the accounting allocator; step 13 adds spilling.
- [Floating-point sums depend on input order and batch boundaries] →
  plain left-to-right summation, as DuckDB's `sum` does (from
  documentation). Tests use exactly representable values.
- [Rewrite by `sameExpr` misses equivalent but differently written
  expressions (`x+1` vs `1+x`)] → PostgreSQL and DuckDB have the same
  limit (tested: `SELECT 1 + x ... GROUP BY x + 1` fails in both). The
  error names the column.
- [ABI grows again for `combine`] → no stability is promised (build-id
  lock). The step that adds it changes `abi.zig`, the wrapper and
  `longest` together.
- [`min`/`max` string buffers waste arena space] → bounded at about 2×
  the kept strings (D4).

## Migration Plan

None: new behavior only. The SLT label `aggregates` joins
`SessionEngine.supported`, and records waiting only on it lose their
`onlyif`.

## Implementation notes

What implementation settled or changed (2026-12-02):

- **Pre-stage folded into the aggregate.** D3's pre-stage is not a separate
  operator: the aggregate sink evaluates the level's `WHERE` itself (the
  shared helper `aggregate.selectRows`) and evaluates keys and arguments
  only on the selected rows. The existing `Stage` became generic over a
  filter and projections and serves as the post-stage (`HAVING`, then
  projection).
- **`GroupTable` lives in `hash.zig`.** It hands out ids in insertion order;
  rows found new in a batch refer to the batch until `commit` copies them.
- **NULL and literal arguments.** `sum(NULL)` and `avg(NULL)` take NULL as
  `BIGINT` (as arithmetic does), so `sum(NULL)` is `DECIMAL(38,0)` (DuckDB:
  `HUGEINT`, tested). `min(NULL)`/`max(NULL)` have type NULL (DuckDB too,
  tested). A quoted literal is `VARCHAR` for `count`, `min` and `max`, and
  a type error for `sum` and `avg` (decision 8). `avg(INTEGER)` is bound
  with a cast to `BIGINT`, so the kernel sees `BIGINT` and `DECIMAL` only.
- **`DOUBLE` overflow.** A sum fails when an addition of two finite values
  becomes infinite; NaN input passes through (`sum` over a NaN is NaN).
  DuckDB returns `inf` without an error (tested); the spec's error stands.
  A `DOUBLE` literal cannot be infinite or NaN, so the tests use
  `testdata/nan.parquet` for NaN.
- **`avg` of decimals divides once**, `sum / (count × 10^s)`, so it is
  rounded once: `avg` of 1.25, -3.50, 2 is -0.08333333333333333, as in
  DuckDB (tested); dividing twice gave ...334.
- **`min`/`max` of integers, decimals and booleans** share one `i128`
  state; doubles order NaN last (as the comparison operators); strings keep
  an owned buffer per group (D4).
- **Extension states move.** The states of an extension aggregate live in
  one buffer aligned to 16 that grows with the groups, so a state's address
  can change between calls; `abi.zig` says so (pointers from a state to
  memory it owns are fine). The stride is `state_size` rounded up to
  `state_align`, at least 1.
- **Memory of extension aggregates.** During `init`, `update`, `finalize`
  and `destroy`, the host's `alloc` serves the database's allocator, since
  states own memory across calls; scalar calls keep the batch arena.
  `destroy` gets pointers in slices from the stack, so it needs no
  allocation, also after running out of memory. A NULL `update` or
  `finalize` from a C extension is detected by reading the pointer words,
  since the Zig types are not optional.
- **Messages.** `DISTINCT` in a scalar call: "upper is not an aggregate
  function: DISTINCT cannot be used in its call". Aggregates in a clause:
  "aggregate functions are not allowed in WHERE: ..." (with a hint to use
  `HAVING`), "... in GROUP BY", "... in VALUES", "... in LIMIT";
  nesting: "aggregate function calls cannot be nested". Ungrouped column:
  "column "y" must appear in GROUP BY or be used in an aggregate function"
  (hint: add it to `GROUP BY`, or use it inside `max(y)`). `count(DISTINCT
  *)`: "DISTINCT * is not valid in a function call; write count(*)".
  `array_agg` stays reserved and "not supported yet".
- **Tests beyond the scenarios.** `zig build unit` runs every allocation
  failure of a grouped query with built-in, `DISTINCT` and extension
  aggregates and checks that each ends in an error without a leak; a raw
  C-ABI fake aggregate checks `destroy` after `update` and `finalize`
  errors; `tests/extensions/scope_test.zig` checks `longest` for leaks
  through `Database` after success and after an error.

## Open Questions

None.
