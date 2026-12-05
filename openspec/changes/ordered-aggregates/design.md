## Context

This is step 6.7.3 of `ROADMAP.md`. An aggregate call is parsed as an
`ast` call with `distinct`, `filter` and `over`; `Binder.aggregateSignature`
types it into a `bound.AggregateCall` (function, arguments, `distinct`,
`filter`, type). Whoever evaluates a call's arguments (hash aggregation,
the window) evaluates `args` and appends the filter's vector, and plan
walkers (`sameExpr`, decorrelation's remapping, `grouped`) visit `args`.
`exec/aggregate.zig` keeps a `State` per call: `update` per batch (rows
with a NULL argument dropped first), `combine` for the window's segment
tree, `finalize` per batch of groups. The window feeds a sliding frame's
rows and tree nodes in two separate buffers, so a state cannot rely on
receiving values in order there.

Comparisons with PostgreSQL 18.7 and DuckDB 2.0.1 were run locally; the
decisions follow the recommendations of the 2026-12-05 session.

## Goals / Non-Goals

**Goals:** `string_agg` with and without `ORDER BY`, the two
ordered-set aggregates of the SQL standard with `WITHIN GROUP`, and
`median`.

**Non-Goals:** ordered-set aggregates as window functions,
`percentile_cont` over dates, timestamps and intervals, arrays of
fractions (`percentile_cont(ARRAY[0.25, 0.5])`), `mode()`, hypothetical-set
aggregates (`rank(x) WITHIN GROUP`), `listagg`/`group_concat`,
`array_agg` (step 11 brings list functions).

## Decisions

### D1. Keys travel as arguments

`AggregateCall` gains `order_by: []const AggregateOrder` (`arg`: an index
into `args`, `descending`, `nulls_first`). A key that is not already an
argument (`sameExpr`) is appended to `args`. So every evaluator and plan
walker handles keys without change, and `AggregateCall.same` compares the
directions on top. `required` arguments (`AggregateCall.required`, 1 for
`string_agg`, 2 for the percentiles, all otherwise) decide which NULL
arguments drop a row: a NULL key must not.

For aggregates whose result does not depend on order (`sum`, `min`,
`count`, ...), keys are bound (so their errors show) and dropped. With
`DISTINCT`, PostgreSQL's rule holds: each key must be an argument, so the
distinct rows are well defined. DuckDB accepts other keys there (tested).

### D2. string_agg

The value is cast to `VARCHAR` when binding (any type but a list, as
`CAST` writes it); the separator must be a constant (`VARCHAR`, quoted
literal adapts) and a NULL constant becomes `''`, so rows are never
dropped for it. Without keys the state is one growing string per group
(`Concat`, in the aggregation's storage, doubling like `min`/`max`
strings): `update` appends separator and value, `combine` appends a
group's text in call order. With keys the ordered state of D3 is used.

Over windows, `string_agg` takes the per-row path for sliding frames
(the one `DISTINCT` takes), where rows of each frame come in order; whole
partitions and growing frames already feed rows in order. The separator
is a constant, so every frame joins with the same one.

### D3. An ordered state

`Ordered` keeps every row it gets (copied into its own arena with
`sort.copyRows`) with its group id. The first `finalize` sorts all rows by
group, then by the keys (`sort.orderAt`, the query's NULL placement), then
by arrival, and records where each group starts; later updates mark it
unsorted again. Then:
- `string_agg`: the values joined;
- `percentile_disc(f)`: the value at position `max(ceil(f × n), 1)`;
- `percentile_cont(f)` and `median`: interpolation in `DOUBLE` (the
  argument is cast when binding), `v[lo] + (p - lo) × (v[hi] - v[lo])`.

`combine` is never needed (none of these is a sliding window aggregate)
and fails with `internal`.

### D4. Fractions are constants

`f` is bound like a `LIMIT` value (no columns, no aggregates) and cast to
`DOUBLE`; a constant outside `[0, 1]` fails when binding with category
`execution` (the category PostgreSQL gives it, at run time). A NULL
fraction stays an argument, and since `required` covers it every row is
dropped, giving NULL. DuckDB also requires a constant; PostgreSQL allows
any expression constant within the group.

### D5. Syntax

`ORDER BY` after the last argument inside the parentheses (before `)` or
`IGNORE NULLS`), and `WITHIN GROUP (ORDER BY key)` after `)`, before
`FILTER` and `OVER`, as in PostgreSQL. `within` stays a name: the clause
starts only at `WITHIN GROUP (`. `median` is a plain aggregate name, and
`percentile_cont`/`percentile_disc` without `WITHIN GROUP` fail with
`binding` naming the clause.
