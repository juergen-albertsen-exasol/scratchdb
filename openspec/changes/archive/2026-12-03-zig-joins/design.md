## Context

Step 4.3 of `ROADMAP.md`. A `SELECT` reads at most one table reference
(`ast.Select.from: ?TableRef`). The binder turns that reference into one
`bound.Source` (`one_row`, `values`, `query`, `parquet`), and
`exec/pipeline.zig` runs each query level as a single push pipeline from
that source. The Parquet scan prunes row groups with the level's `WHERE`
(`exec/prune.zig`). `exec/hash.zig` has the hashing and "not distinct"
equality that `DISTINCT`, `IN` lists and hash aggregation share (NaN
equals NaN, -0.0 equals 0.0; NULLs are not distinct), and `GroupTable`, a
hash table of distinct key rows.

There is no reference spec for joins (`openspec/reference/query-execution`
has none) and no pending `.slt` record with `onlyif joins`. The behavior
is specified against PostgreSQL 18 and DuckDB 2.0.1, both tested locally
on 2026-12-03 (PostgreSQL in a scratch cluster), and SQLite.

## Goals / Non-Goals

**Goals:**
- Inner, left, right, full and cross joins with `ON`, `USING` and
  `NATURAL`; comma lists; nested and parenthesized joins.
- A hash join for conditions with at least one cross-side equality,
  checking the rest of the condition per candidate pair, and a nested-loop
  join for every other condition, for every join type.
- `WHERE` and `ON` conjuncts pushed into the join inputs, so Parquet inputs
  prune row groups, and `WHERE` equalities over comma lists become join
  keys.

**Non-Goals:**
- Join reordering and cost-based choice of the build side. Range-join
  algorithms. Spilling. Parallelism.
- `LATERAL`, semi-/anti-join syntax, `ASOF`, subqueries in `ON`, aliases on
  parenthesized joins, `USING ... AS alias`.

## Decisions

Dialect decisions, made with the owner on 2026-12-03, one at a time:

1. **`USING` merges columns** as the SQL standard says: one column, first
   in `*`, equal to the left value (`INNER`, `LEFT`), the right value
   (`RIGHT`) or `coalesce(left, right)` (`FULL`). `l.c` and `r.c` stay
   addressable. PostgreSQL 18, DuckDB 2.0.1 and SQLite give identical
   results (tested: `l(k,x) FULL JOIN r(k,y) USING (k)` → `k, x, y`; `l.k,
   r.k, k` → `(1, NULL, 1)`, `(2, 2, 2)`, `(NULL, 3, 3)`). MySQL and
   Snowflake do the same (from documentation). Rejected: no merging (USING
   as shorthand for `ON`), which no compared database does.
2. **`NATURAL JOIN` is supported**, and sharing no column name is a
   `binding` error with the hint `CROSS JOIN`, as DuckDB 2.0.1 does (tested:
   "No columns found to join on in NATURAL JOIN. Use CROSS JOIN if you
   intended for this to be a cross-product"). PostgreSQL 18 and SQLite
   return the cross product (tested), as the standard and MySQL do.
   Rejected: the standard behavior, because a silent cross product is
   almost always a mistake (ease of use, AGENTS.md goal 3); leaving
   `NATURAL` out, because every major database has it.
3. **Comma lists are lenient**: in `FROM a, b JOIN c ON a.x = c.z` the
   `ON` may reference `a`. DuckDB 2.0.1 and SQLite return `(1, 1, 1)`;
   PostgreSQL 18 fails ("invalid reference to FROM-clause entry for table
   "a""), as MySQL does (from documentation). Rejected: the standard
   refusal. The limits for right and full joins are in D6.
4. **Every `ON` condition runs**: hash join on the cross-side equalities
   plus a per-pair residual, and a block nested-loop join when there is no
   such equality, for every join type. PostgreSQL (nested loop, merge),
   DuckDB (piecewise merge, IEJoin, nested loop) and SQLite (nested loop)
   run them all; ClickHouse since 23.x (from documentation). Rejected:
   requiring an equality.

Decided without a separate question, following PostgreSQL:

5. **The same alias twice in one `FROM`** is a `binding` error ("table name
   "a" specified more than once" in PostgreSQL 18, tested). DuckDB 2.0.1
   accepts it and then cannot tell the columns apart. This includes the
   default alias of Parquet paths (`'x/people.parquet'` and
   `'y/people.parquet'` are both `people`); the error's hint suggests `AS`.
6. **Duplicate output names are kept** (`SELECT *` over `ON l.k = r.k`
   gives `k, k`). The engine already does this for derived tables, as
   PostgreSQL 18 and DuckDB 2.0.1 do for joins (tested).

### D1. Syntax tree

`ast.Select.from` becomes `[]const FromItem` (empty without `FROM`; one per
comma-separated item):

```zig
pub const FromItem = union(enum) {
    table: TableRef,
    join: *const Join,
};
pub const JoinKind = enum { inner, left, right, full, cross };
pub const Join = struct {
    kind: JoinKind,
    left: FromItem,
    right: FromItem,
    condition: union(enum) { none, on: *const Expr, using: []const Name, natural },
    span: Span,
};
```

The parser reads a primary item (a table reference or a parenthesized join
tree; `(` followed by `SELECT`/`VALUES` stays a derived table), then loops
over `[NATURAL] [INNER | LEFT [OUTER] | RIGHT [OUTER] | FULL [OUTER]] JOIN
item (ON expr | USING (names))` and `CROSS JOIN item`, building a
left-deep tree. A missing condition, or a condition on `CROSS` or
`NATURAL`, is a `syntax` error. The existing "JOIN is not supported yet"
error goes. An alias after a parenthesized join is a `syntax` error ("an
alias on a parenthesized join is not supported").

### D2. Bound plan

A new source kind:

```zig
pub const Source = union(enum) { ..., join: *const Join };

pub const Join = struct {
    kind: ast.JoinKind,
    /// The two inputs, each a full query level: its `filter` holds the
    /// conjuncts pushed into it (D4), and a Parquet input prunes with it.
    /// Projections are the identity over the input's source.
    left: *const Query,
    right: *const Query,
    /// Equalities: `left_keys[i]` over the left input's columns equals
    /// `right_keys[i]` over the right input's columns; same types pairwise.
    left_keys: []const *const Expr,
    right_keys: []const *const Expr,
    /// The rest of the condition, over the pair row (left columns, then
    /// right columns); null when the keys are the whole condition.
    residual: ?*const Expr,
    /// USING/NATURAL merged columns, over the pair row: `column` (left or
    /// right) or a `coalesce` call for FULL.
    merged: []const *const Expr,
};
```

A join's output row is the left input's columns, then the right input's
columns, then the merged columns. The scope (D3) decides which of them `*`
shows and in which order; the level's projections index the output row as
for any other source. An input is wrapped in a `Query` (not a bare
`Source`) so that pushed conjuncts have a place to live and the existing
`runQuery` and Parquet scan use them unchanged. A nested join is an input
whose source is again `.join`.

Rejected: a flat n-ary join node (needs an order anyway, and outer joins
are binary); merged columns as scope expressions instead of output columns
(every place that resolves a name to a column index would have to accept
expressions).

### D3. Binding the FROM list and names

`ScopeColumn` gains `index: u32` (into the source's output row, since the
scope order is no longer the row order), `table: u32` (which table
reference of the `FROM` it belongs to, for visibility checks), and
`merged_away: bool` (a `USING` column of a side: found only when
qualified, left out of `*`, kept in `t.*`). Merged columns have no
qualifier.

Binding order for a `FROM` list:
1. Collect every alias in the list, nested items included, and fail on
   duplicates (decision 5). The full list is kept, so that a reference to
   an alias that exists but is not visible yet gets the message "table "c"
   cannot be referenced in this JOIN condition", with the hint that a
   condition sees only the tables joined before it. A missing alias gets
   "table "c" is not in FROM".
2. Bind each item. For a join, bind both sides and then the condition, in
   a scope of the two sides' columns (plus the earlier comma items, D6).
   - `ON`: a `BOOLEAN` check (type error "JOIN ... ON condition must be
     BOOLEAN"), and aggregates refused (`b.agg = .{ .forbidden = "JOIN
     conditions" }`).
   - `USING`: each name is resolved unqualified in each side's scope. The
     errors are missing, ambiguous within a side, or repeated in the list.
     The names become `compare(.eq, l.c, r.c)` conjuncts, so the type rules
     and casts are those of `=`. The merged expression is built from the
     cast operands, so its type is the comparison type.
   - `NATURAL`: the left side's names (in order, excluding `merged_away`
     and virtual columns) that the right side also has, then as `USING`.
3. Combine comma items left to right as cross joins.
4. The level's scope: merged columns first (in `USING` order), then the
   left columns that are not `merged_away`, then the right ones,
   recursively, so `*` is in the order of decision 1.

The Parquet `filename` column stays virtual per input; with two Parquet
inputs an unqualified `filename` is ambiguous, as any shared name is.

### D4. Splitting conditions and pushdown

After the level's `WHERE` is bound, conjuncts are distributed top-down over
the join tree (`plan/joins.zig`, a new file in `src/plan/`):

- References to merged columns are first replaced by their expression
  (left column, right column, or `coalesce`), so a conjunct on `k` of an
  inner `USING (k)` join is a left-side conjunct.
- Each conjunct is classified by the inputs it references: none, left
  only, right only, or both. Where it goes depends on the join kind:

| Join | left-only | right-only | both |
|---|---|---|---|
| inner, cross | push into left | push into right | join condition |
| left | push into left | stays above | stays above |
| right | stays above | push into right | stays above |
| full | stays above | stays above | stays above |

  "Push into" recurses when that input is itself a join. A conjunct that
  stays above remains in the level's `filter`. Constant conjuncts stay in
  the level's `filter`.
- The join's own `ON` conjuncts follow the same classification, except
  that one-sided conjuncts may be pushed only into the input whose rows
  they cannot remove from the result: for inner and cross joins both, for
  left joins the right input, for right joins the left input, for full
  joins neither. The rest stays in the condition.
- The condition is then split. A conjunct `compare(.eq, x, y)` with `x`
  over left columns only and `y` over right columns only (or the reverse)
  becomes a key pair, with the right side's indexes shifted to the right
  input's own columns. Everything else is ANDed into `residual`.
- A pushed conjunct is ANDed into the input's `filter`, with its column
  indexes remapped to the input's source. Parquet pruning then works
  unchanged on that input.

All of this changes no result. It only decides where a condition is
evaluated.

After pushdown the binder marks used columns: every column the level, the
join keys, the residuals, the merged expressions and the pushed filters
reference, mapped into each input, sets that Parquet input's `read` flags.
Unused Parquet columns come out as NULL, as before.

### D5. Execution: `exec/join.zig`

`pipeline.runQuery` handles `.join` by running the right input into the
join's build sink (`runQuery(join.right, build)`), then the left input
into its probe sink (`runQuery(join.left, probe)`), then `finish`. The
probe side pushes on into the rest of the level as any source does. If
the build side is empty and the join is inner, right or cross, the probe
side is not run at all, because it cannot produce rows.

**Build** (the breaker):
- Each build batch is copied (`sort.copyRows`, strings copied) into
  chunks owned by the join. The right key expressions are evaluated per
  batch and their values stored alongside.
- Rows whose keys are all non-NULL are entered into a `GroupTable` over
  the key columns. Its group id indexes `heads: []u32` (the first build
  row of each key), and `next: []u32` chains the build rows of the same
  key.
- Rows with a NULL key never match. They are kept only for right and full
  joins, which must emit them unmatched.
- For right and full joins a `matched` bitset over all build rows is kept.
- Without keys (nested loop), only the chunks are kept.

**Probe**, per left batch:
- Evaluate the left keys, look up each row whose keys are all non-NULL
  (`GroupTable` lookup without insert), and walk its chain. Without keys,
  every build row is a candidate.
- Candidate pairs `(probe row, build row)` are collected into a pair
  buffer of at most `batch_size` pairs.
- When the buffer is full or the batch ends, gather a pair batch: left
  columns by probe row, right columns from the build chunks. Evaluate the
  `residual` on it into a selection, and mark matched probe rows (left and
  full joins) and matched build rows (right and full joins). Compute the
  merged columns and push the selected rows.
- After the batch, left and full joins push the probe rows that matched
  nothing, with NULL right columns (constant NULL vectors) and merged
  columns.
- A downstream `stop` ends the probe loop and is returned upstream, so a
  `LIMIT` stops the probe source.

**Finish** (right and full joins): push the build rows whose `matched` bit
is not set, in batches, with NULL left columns.

Memory:
- Build chunks, key columns, the `GroupTable`, `heads`, `next` and
  `matched` are allocated from the allocator given to `run` (the
  session's accounting allocator) and freed by `deinit` when the level
  ends, also after errors.
- Pair batches and evaluation results use a stage arena that is reset per
  flush.
- Probe-side strings may point into Parquet pages. They are valid during
  the push, which is all a pair batch needs, and sinks copy what they keep
  (as before).

Complexity:
- Hash join: build O(m), probe O(n + candidate pairs), memory O(m).
- Nested loop: O(n·m) residual evaluations, done in batches of 2,048
  pairs, so the per-pair cost is vectorized.

Building on the right input is the written order, not a choice by size.
For TPC-H-style queries over comma lists that can put a large table on
the build side. Choosing the side from Parquet row counts is a later
optimization and changes no result.

Rejected:
- Sort-merge join, which sorts both inputs, a cost the common
  fact-to-dimension join does not need.
- A separate operator per join type, which would duplicate the pair
  handling.
- Materializing the probe side.

### D6. Comma items referenced from a later `ON` (decision 3)

While binding the comma item `i`, the scope of its join conditions also
contains the columns of items `0..i-1`, marked as "outer". If a condition
references them, the binder rebinds item `i` with the accumulated items
`0..i-1` cross-joined to its leftmost table reference, instead of
cross-joining them with the whole item. That is valid only if every join
on the path from that leftmost table reference up to the referencing join
is inner, cross or left, because then the earlier items are on the
preserved side of each of those joins and the result equals the lateral
reading that DuckDB gives (tested with `LEFT JOIN`: `(1, 10, 1)`, `(2, 10,
NULL)`).

A reference from a right or full join on that path, or from a join inside
a parenthesized right operand, is a `binding` error naming the table and
suggesting to write the join without the comma. It would need `LATERAL`
(step 9). A right join after a comma that does not reference earlier items
keeps the standard reading (`a × (b ⟖ c)`, as PostgreSQL and DuckDB give).
SQLite reads it left-associatively and gives a different result (tested),
which we do not follow.

### D7. Errors

| Case | Category | Message fragment |
|---|---|---|
| `JOIN` without a condition, `CROSS JOIN ... ON` | syntax | `JOIN` |
| alias after a parenthesized join | syntax | `alias` |
| `ON` not `BOOLEAN` | type | `ON` |
| aggregate in `ON` | binding | `JOIN` |
| `USING` name missing on a side | binding | the name, `USING` |
| `USING` name repeated, or ambiguous within a side | binding | the name |
| `USING`/`ON` types not comparable | type | both type names (as `=`) |
| `NATURAL` without shared names | binding | `NATURAL`, hint `CROSS JOIN` |
| same alias twice | binding | the alias, `more than once` |
| condition referencing a table not visible to it | binding | the alias |
| right/full join referencing an earlier comma item | binding | the alias |

## Implementation notes

What implementation changed or settled, against the decisions above:

- **D3, scope columns:** `ScopeColumn` gained `index` and `merged_away`,
  but no `table`: aliases are unique within a `FROM` (decision 5), so the
  qualifier identifies the table. `Binder.from_aliases` holds every alias
  of the `FROM` for the "cannot be referenced in this JOIN condition"
  message.
- **D6, how the earlier comma items are seen:** they are a fallback scope
  (`Scope.fallback`), searched only when the join's own two sides have no
  match, so a name both have means the item's own column (as PostgreSQL
  scopes it). A reference marks `Binder.lateral` and aborts the item; the
  item is then bound again with the earlier items cross-joined to its
  leftmost table.
- **D6, the path check covers the whole leftmost path of the item**, not
  only the joins up to the referencing one: a right or full join *above*
  the referencing join changes the result too. DuckDB 2.0.1 (tested):
  `FROM (VALUES (1), (2)) a(x), (VALUES (10)) b(y) JOIN (VALUES (1)) c(z)
  ON a.x = c.z RIGHT JOIN (VALUES (5)) d(w) ON true` gives `(1, 10, 1, 5)`
  and `(2, NULL, NULL, 5)` (lateral reading), which rebinding cannot give.
  Such queries are the `binding` error of D6; a test pins it.
- **D2:** `bound.Join` has a binder-only `pending` list (the condition's
  conjuncts until `joins.finish` splits them), and the join inputs are
  mutable `*Query` so pushdown can add to their filters.
- **D5:** `hash.GroupTable` gained `find` (lookup without insert) for the
  probe. The operator's tests run SQL through the pipeline with the
  testing allocator (`src/exec/pipeline.zig`), including an
  out-of-memory loop over a join query; expected values of the larger
  ones were computed with DuckDB 2.0.1.
- **Spec correction:** the scenario "Several USING columns" had a right
  row `(1, 2, 'r')` for `r(b, a, y)`, which is `a = 2, b = 1` and matches
  no left row (DuckDB 2.0.1 returns no rows). The row is now `(2, 1, 'r')`,
  so the scenario shows what it meant to: the columns are matched by
  name, in another order on the right.

## Risks / Trade-offs

- [The build side is the right input, as written] → A large right input
  costs memory and time. It is mitigated later by side selection from
  statistics; the accounting allocator turns exhaustion into a
  `resources` error, not a crash.
- [The nested loop is quadratic] → Range joins over large inputs are slow.
  They are still correct, and IEJoin-style algorithms can replace it later
  without changing results.
- [Pushdown rules decide correctness for outer joins] → The table in D4
  is the whole rule set. The scenarios "A left-side condition keeps left
  rows", "ON and WHERE differ for outer joins" and "ON does not filter
  the preserved side" pin it.
- [Merged-column rewriting before classification] → For full joins the
  `coalesce` references both sides, so such conjuncts stay above the join,
  which is correct.

## Migration Plan

None: new SQL only. The syntax error "JOIN is not supported yet" turns
into working joins.

## Open Questions

None.
