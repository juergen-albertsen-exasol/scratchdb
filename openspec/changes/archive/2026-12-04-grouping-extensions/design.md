## Context

Step 6.4 of `ROADMAP.md`. Today `GROUP BY` is a list of expressions
(`ast.Select.group_by`). The binder (`Binder.groupBy`, `Binder.select`)
turns it into `bound.Aggregation` (keys and aggregate calls over the source
row). The grouped row is the keys followed by the aggregate results, and
`Binder.grouped` rewrites the projections, `HAVING` and the window parts
onto it. `exec/aggregate.zig` runs one `hash.GroupTable` and one
`aggregate.States` per level. The window operator (`exec/window.zig`)
reuses `States` through `States.update` and `States.combine`.
Decorrelation (`plan/decorrelate.zig`) prepends the domain columns to the
keys, and uses a masked `domain LEFT JOIN` when the level has no keys.

The owner made these decisions on 2026-12-04, after the comparisons in
the proposal (PostgreSQL 18.7, DuckDB 2.0.1 and ClickHouse, run locally):

- `grouping()` returns `INTEGER` and takes at most 31 arguments.
- A `GROUP BY` expands to at most 4096 grouping sets.

`GROUP BY ALL` and `ORDER BY ALL` were decided on 2026-12-01 (the "Decided"
table in `ROADMAP.md`). Two points follow DuckDB and ClickHouse (both
tested) without a separate decision:

- `GROUP BY ALL` with no key behaves as if there were no `GROUP BY`.
- `HAVING` sees only the keys taken from the select list.

## Goals / Non-Goals

**Goals:** the requirements of the delta spec. A plain `GROUP BY` keeps
today's speed and code path. Grouping sets cost one pass over the input
for all sets.

**Non-Goals:** see the proposal. In particular, no rollup of coarse sets
from fine ones, no `grouping_id`, no `GROUP BY DISTINCT`.

## Decisions

### D1. AST: grouping elements, `GROUP BY ALL`, `ORDER BY ALL`, `FILTER`

```zig
pub const GroupingElement = union(enum) {
    /// A key.
    expr: *const Expr,
    /// `()` (empty) or `(a, b)`: keys kept together.
    list: []const *const Expr,
    rollup: []const GroupingElement, // items: .expr or .list
    cube: []const GroupingElement,   // items: .expr or .list
    sets: []const GroupingElement,   // any element, nested
};
pub const GroupBy = union(enum) {
    none,
    all: Span,
    elements: []const GroupingElement,
};
```

`Select.group_by` becomes a `GroupBy`. `Query` gets `order_all:
?OrderAll` (`descending`, `nulls_first: ?bool`, `span`), which is exclusive
with `order_by`. The `call` node gets `filter: ?*const Expr`, and its span
reaches the `FILTER` clause's closing parenthesis, so the column name
includes it.

Parsing:

- `GROUP BY ALL` is `ALL` right after `GROUP BY`. `all` is reserved, so it
  cannot be a column. After `ALL`, a `,` or the start of an expression is
  the `syntax` error "GROUP BY ALL cannot be combined with other grouping
  elements".
- `ROLLUP (`, `CUBE (` and `GROUPING SETS (` start their forms only at the
  start of an element and before `(`, checked with one token of lookahead.
  The words are not reserved.
- At `(` an element is `()`, or the parser scans to the matching
  parenthesis. When the next token is `,`, `)` or ends the clause (`HAVING`,
  `WINDOW`, `QUALIFY`, `ORDER`, `LIMIT`, `OFFSET`, `FETCH`, a set operator,
  `;`, the end of input), the element is a list (`(a)` is a list of one).
  Otherwise the element is an expression, as in `(a + b) * 2`.
- `ORDER BY ALL` is `ALL` right after `ORDER BY`, then the optional
  direction and `NULLS` words. A `,` after them is a `syntax` error.
- `FILTER` is accepted after a call's `)` and after `IGNORE NULLS`/`RESPECT
  NULLS`, and before `OVER`, when the word `filter` is followed by `(`. The
  form is `FILTER ( WHERE expr )`; a missing `WHERE` is a `syntax` error. In
  `count(*) filter`, `filter` stays an alias.

Rejected: parsing `(a, b)` as a row-constructor expression. The engine has
no row values, and the list form exists only in `GROUP BY`.

### D2. Binding grouping sets: unique keys plus index lists

`Binder.groupBy` binds every key that occurs in any element, by the
existing rules (position, bare name, expression), and deduplicates them by
`bound.sameExpr` into the key list. It then expands the elements into sets.
Each set is a sorted list of key indexes (`[]const u32`):

- `expr`: `[{k}]`
- `list`: `[{k1, ..., kn}]`, with `()` as `[{}]`
- `rollup(i1..in)`: `[{i1..in}, {i1..in-1}, ..., {}]`, each item contributing
  all of its keys
- `cube(i1..in)`: every subset, in PostgreSQL's order (an item is in the
  first half of the sets and missing from the second, recursively)
- `sets`: the concatenation of the item expansions

The elements of a `GROUP BY` combine by cross product (the union of one set
from each). The counts are multiplied first, with overflow checked, and
more than 4096 fails before anything is allocated. Duplicate sets are kept.
Duplicate keys inside one set merge, since a set is a set of indexes.

```zig
pub const Aggregation = struct {
    keys: []const *const Expr,
    aggregates: []const AggregateCall,
    /// Grouping sets as key indexes; empty means one set of all keys
    /// (a plain `GROUP BY`, also with no keys).
    sets: []const []const u32 = &.{},
    mask: ?u32 = null,
};
```

A plain `GROUP BY a, b` (only `expr` elements, or lists at top level)
leaves `sets` empty, so the executor takes today's path. `GROUP BY ()`
alone is a level with no keys and no sets, as an aggregate without `GROUP
BY` is today. That gives one row also over no input.

`keep_untyped` (design D4 of set-operations) is cleared for any grouped
`SELECT`, and the check moves from `group_by.len` to `group_by != .none`.

### D3. `grouping()` is an aggregate function without state

`grouping(args)` binds through `aggregateCall` as the new
`AggregateFunction.grouping`. It is collected, deduplicated and placed
like any aggregate, so `AggScope` gives the `WHERE`, nested and `GROUP BY`
errors, `outerAggregate` handles outer references, and `grouped` maps its
placeholder to a column of the grouped row. Its `args` are the bound
argument expressions; its type is `INTEGER`.

After the keys are known, `Binder.select` checks every `grouping` call:

- each argument must be `sameExpr` to a key, else the error "arguments of
  grouping() must be GROUP BY keys: n"
- a level without `GROUP BY` fails with "grouping() needs GROUP BY"

`grouping` with `OVER` fails in `windowCall` ("grouping() cannot be a
window function"). `FILTER` and `DISTINCT` on `grouping` fail as well.

`exec/aggregate.zig` gives a `grouping` call no state. It resolves the
arguments to key indexes once, in `init` (by `sameExpr` against
`aggregation.keys`; decorrelation maps keys and arguments alike, so they
stay equal). In `finish`, the call's column for a set is the constant
`Σ (1 << (n-1-i))` over the arguments `i` whose key is not in the set.

Rejected: a separate `.grouping` expression kind with its own list on
`Aggregation`. Every walker (`sameExpr`, `mapExpr`, `markColumns`,
`hasAggregate`, `usedParams`, `remap`, ...) would need a new case, and the
placement rules would be duplicated. As an aggregate, `grouping` reuses
all of them.

### D4. Executing grouping sets: one table per set, one pass

`Aggregate` holds a list of `SetState`s, one per grouping set. Each has its
own `hash.GroupTable` over its keys' types, its own `States`, and the key
indexes. With `sets` empty there is one `SetState` over all keys, which is
today's code path.

Per batch:

1. The filter selects rows.
2. All keys and all aggregate arguments (and filters, D5) are evaluated
   once.
3. Per set, the rows are found or inserted in its table with the set's
   key vectors. A set without keys uses group 0, created at `init`, so the
   empty set has its row over no input.
4. The set's `States` are updated with the shared argument vectors.

`finish` emits the sets in order and their groups in insertion order. A
key outside the set is a NULL column (an all-invalid vector of the key's
type), and each `grouping` column is a constant.

Cost: O(rows × sets) hash probes. Memory is the sum of the sets' groups and
states, all in the session's accounting allocator as today, freed in
`deinit`. Extension aggregate states exist per set, and `destroy` runs for
each set.

Rejected:

- Rewriting into `UNION ALL` of one aggregation per set: that runs the
  source (Parquet scans, joins, correlated parts) once per set.
- One table keyed by (set id, keys) with rows replicated per set: it needs
  the same probes, plus a wider key and copying.
- Computing `ROLLUP`'s coarser sets by combining finer groups
  (`States.combine`): it saves probes for wide rollups, but needs an
  ordering of sets and is wrong for `DISTINCT` aggregates without their
  tables. This is a later optimization, measured in step 17.

### D5. `FILTER`: an extra argument dropped in `States.update`

`AggregateCall` gets `filter: ?*const Expr`, bound over the level's input
like the arguments, with `agg = .{ .forbidden = "FILTER" }` and `win =
.{ .forbidden = "FILTER" }`. It must be `BOOLEAN`; an untyped NULL
coerces to it. `aggregateLevel` takes the filter's references into
account (an outer aggregate when the arguments and the filter reference
only outer columns). Deduplication compares the filters (`sameExpr`, or
both absent). `FILTER` on a name that resolves to no aggregate is checked
in `Binder.call` before dispatch: "FILTER is only allowed with aggregate
functions: abs". A window function that is not an aggregate is checked in
`windowCall` in the same way.

Whoever evaluates an aggregate's arguments appends the filter's vector as
one more argument:

- hash aggregation, in `push`
- the window operator: the filter becomes one more window input, and the
  `WindowCall.args` of an aggregate end with its column, so `gatherArgs`
  brings it along

`State.update` sees `call.filter != null`, takes the last vector off,
narrows the rows and ids to those where it is valid and true, and goes on
as today: `DISTINCT` tables, NULL-dropping, `receive_nulls`, extension
`update`. Every window path (whole partitions, growing frames, segment
tree leaves, `DISTINCT` frames) goes through `update`, so they all get
`FILTER` without changes. `combine` merges states that only ever saw
passing rows.

`joins.markColumns` marks the filter's columns for Parquet reads.
`decorrelate` maps it like the arguments (`mapExpr`/`mapAll`, `usedParams`,
`correlated`, `remap`). The window's argument walk in `assembleWindow`
includes it.

Rejected: rewriting `agg(x) FILTER (WHERE c)` into `agg(CASE WHEN c THEN x
END)`. It is wrong for `count(*)`, which needs a special case, and for
extension aggregates with `receive_nulls`, which would see the NULLs.

### D6. `GROUP BY ALL` and `ORDER BY ALL` are binder expansions

`GROUP BY ALL`: after the select list is bound, the keys are the visible
projections that reference a source column (`.column` anywhere inside; a
`.param` does not count) and contain no `.aggregate` (`grouping` included)
and no `.window`, in order and deduplicated by `sameExpr`. With no keys
and no aggregate or `HAVING`, the level is not grouped. Otherwise it is
grouped with those keys (none: one group). Nothing else changes, so
`grouped` gives the usual "must appear in GROUP BY" error for anything
else. An item with a subquery whose parameters reference source columns
counts as referencing them, so it becomes a key. It is grouped by
`sameExpr` like any other key, and the subquery reuse rule (design D7 of
zig-ctes-subqueries) keeps it to one run per tuple.

`ORDER BY ALL`: `orderBy` (and the set-operation and parenthesized-query
paths that build `SortKey`s over output columns) produces one key per
visible column, `0..visible`, each with the clause's direction and NULL
placement. No hidden projections arise.

### D7. Decorrelation of grouping sets

`decorrelate.level` prepends the domain columns to `keys` as today. For
grouping sets, it shifts every set's indexes by `p` and adds the domain
indexes `0..p` to every set, so every set groups per domain row.
`grouping` arguments stay `sameExpr` to their keys, since both are mapped,
and do not mention the domain keys, so their values are unchanged. The
grouped row now has the domain keys first; the projections are remapped
with `offsetMap(keys + aggregates, p)` as today.

A level with an empty grouping set (one whose only keys are the domain
keys after the shift) is decorrelated the way an ungrouped aggregation is:
`domain LEFT JOIN source` with the `mask` column (`ungrouped` becomes "has
no keys, or has a set without keys"). In the executor, the mask applies
per set:

- in a set with keys of its own, rows whose mask is NULL are skipped
  entirely, since they would form a group of NULL keys that the subquery
  on its own never returns
- in a set without keys of its own, they form the domain row's group and
  update nothing, as today

The scenario "ROLLUP in a LATERAL input" (`(2, NULL, 0)`) checks this.

## Risks / Trade-offs

- [Wide `CUBE`s cost sets × rows probes] → The 4096 cap bounds it. Plain
  `GROUP BY` is unchanged. Coarse-from-fine computation is noted for
  step 17.
- [`grouping` as an aggregate could leak into places that assume a state,
  such as window aggregates and extension paths] → `windowCall` refuses
  it, and `States.init` skips it (no `State`), with a unit test that a
  level with only `grouping` calls has no states.
- [The parser's scan to the matching parenthesis is a second walk over
  tokens] → It is bounded by the element's length, and only runs at `(`
  inside `GROUP BY`.
- [A NULL-mask row in a keyed set of a correlated subquery] → D7 drops
  them; the LATERAL scenario fails if they leak.

## Migration Plan

None. This only adds behavior. `GROUP BY` over no rows changes only for the
new empty grouping sets.

## Implementation Notes

What implementing the change revealed (2026-12-04):

- **Nested lists.** PostgreSQL's `groupingsets.sql` uses `GROUPING SETS
  (((a, b)))` and `(a, (a, b))`. PostgreSQL 18 and DuckDB 2.0.1 both
  accept them (tested): a list takes a nested list's keys in its place.
  The parser does the same (`Parser.listKeys`); the spec's "Grouping sets"
  requirement says so, with a scenario. `()` inside a list stays a
  `syntax` error, as in PostgreSQL 18 (DuckDB accepts it; both tested).
- **`GROUP BY ALL` and a comma.** The check after `ALL` treats `,` as
  "another element" before the clause-end test, which counts `,` as an
  end for list elements.
- **Window aggregates with `FILTER`.** `assembleWindow` splits the call's
  inputs back into `AggregateCall.args` and `AggregateCall.filter` (both
  columns of the window input), and decorrelation's `window` does the
  same after shifting, so `WindowCall.args` keeps the filter last and
  `gatherArgs` needs no change.
- **Aggregation state per set.** `Aggregate` keeps `sets_ready`, so an
  out-of-memory error halfway through `init` frees exactly the sets made;
  a pipeline test runs a `CUBE` with `DISTINCT`, `FILTER` and extension
  aggregates under a failing allocator at every allocation.
- **`grouping()` arguments** are bound like aggregate arguments, so a
  select-list alias is not visible in them (`column "k" does not
  exist`), as in PostgreSQL 18; DuckDB 2.0.1 accepts the alias (both
  tested).

## Open Questions

- **Equal keys through different select-list items.** In `SELECT g AS
  a1, g AS a2 FROM t GROUP BY a1, ROLLUP (a2)`, PostgreSQL 18 and DuckDB
  2.0.1 (tested) keep the two references apart: `a2` is NULL in the set
  `(a1)`. scratchdb deduplicates keys by `sameExpr`, so both are the key
  `g`, which is in both sets, and `a2` is never NULL (the spec's rule: a
  key outside a row's set is NULL). Matching them would need keys per
  select-list item when a key is bound through a position or alias. Left
  as it is until the owner decides; `groupingsets.sql:152` is not ported.
