## Context

Step 4.4.2 of `ROADMAP.md`, the second half of step 4.4 (split on
2026-12-03). Step 4.4.1 (`changes/archive/2026-12-03-zig-ctes-subqueries/`)
brought CTEs and uncorrelated subqueries. Each subquery is an entry of
`bound.Plan.subqueries`, run at most once by `exec/subquery.zig`'s
`Runner` when the first row reaches it. While a subquery is bound, the
scopes around it are on `Binder.outer_scopes`. A name found only there
fails in `Binder.outerReference` with "correlated subqueries are not
supported yet". This change replaces that error with decorrelation.

What exists and is reused:
- Joins (`bound.Join`, `exec/join.zig`). The right input is the build
  side (chunks plus a `hash.GroupTable` on the keys, nested loop without
  keys) and the left input is probed. `plan/joins.zig` distributes `WHERE`
  and `ON` conjuncts and splits a condition into key pairs and a residual.
- Hash aggregation with `GROUP BY` keys. `hash.GroupTable` treats NULL as
  a value of its own, as `GROUP BY` must.
- Sort with top-N, and the `Limit` stage.
- The `Runner` with lazily filled result slots, and `eval.decide` for the
  three-valued `IN`/`ANY`/`ALL` rules over a set summary (distinct values,
  whether a NULL came, count, min, max).

Behavior was compared against PostgreSQL 18.7 (a scratch cluster) and
DuckDB 2.0.1, both run locally on 2026-12-03. Every scenario of the delta
spec was run in both. Where they differ, the decisions below say which
one we follow.

## Goals / Non-Goals

**Goals:**
- Outer references from any clause of a subquery except `LIMIT`/`OFFSET`,
  across any number of levels.
- Execution without per-row runs: the subquery is rewritten over a
  *domain* of distinct outer values, into joins and aggregations.
- Evaluation only for the outer values of the rows that reach the
  subquery (4.4.1's rule, extended).
- Outer aggregates, the grouped-outer-query rule, and `LATERAL`.

**Non-Goals:** see the proposal. Correlated `LIMIT`/`OFFSET`, implicit
`LATERAL`, `LATERAL` before table functions, row-valued subqueries, window
functions, pruning with correlated values.

## Decisions

Dialect and design decisions made with the owner on 2026-12-03, one at a
time:

1. **`LATERAL`, with the keyword required.** PostgreSQL 18.7 requires it
   ("you must mark this subquery with LATERAL", tested), as do MySQL 8 and
   Snowflake (documentation). DuckDB 2.0.1 accepts it with or without the
   keyword (tested). SQLite has none. Rejected: the keyword optional (a
   name could resolve differently than in PostgreSQL); deferring
   `LATERAL`.
2. **Outer aggregates follow the standard.** `SELECT (SELECT sum(o.x))
   FROM (VALUES (10), (20)) AS o(x)` is `30` in PostgreSQL 18.7 and DuckDB
   2.0.1 (tested). Rejected: a "not supported yet" error.
3. **Outer references in `LIMIT`/`OFFSET` are refused**, as in DuckDB
   2.0.1 ("Correlated columns not supported in LIMIT/OFFSET", tested).
   PostgreSQL 18.7 accepts them. A per-row limit does not decorrelate; it
   would need per-row runs. Rejected: allowing it.
4. **Decorrelate per batch, for the rows that reach the subquery.**
   PostgreSQL 18.7 runs a correlated subquery per outer row that reaches
   it. DuckDB 2.0.1 decorrelates over all outer values first, so `CASE
   WHEN x <> 'a' THEN (SELECT CAST(o.x AS INT)) END` over `'a'` and `'2'`
   fails there but returns NULL and `2` in PostgreSQL (tested). We
   decorrelate, as DuckDB and HyPer/Umbra do, but per batch over the
   distinct outer values of the rows that reach the subquery. That gives
   PostgreSQL's result and keeps 4.4.1's rule. Rejected: one global run
   (DuckDB: it breaks that rule, and the outer input must be buffered);
   per-value re-runs with a cache (PostgreSQL: O(outer × inner)).

Decided without a separate question, because PostgreSQL 18.7 and DuckDB
2.0.1 agree (tested):

5. The count bug: `count(*)` over no matching rows is `0`, other
   aggregates over no rows are NULL, per outer row.
6. Name resolution goes from the innermost query outwards; the
   subquery's own columns win.
7. In a grouped outer query, a subquery may reference only `GROUP BY`
   keys and outer aggregates. PostgreSQL: "subquery uses ungrouped column
   "o.x" from outer query"; DuckDB: "must appear in the GROUP BY clause".
8. An outer aggregate where its level allows no aggregates is an error.
   PostgreSQL: "aggregate functions are not allowed in WHERE"; DuckDB:
   "WHERE clause cannot contain aggregates".
9. `LATERAL` on the right of a `RIGHT` or `FULL` join may not reference
   that join's left side ("The combining JOIN type must be INNER or LEFT
   for a LATERAL reference", both). Deviation: we also refuse references
   to items before a comma there, which both accept (`FROM a, b RIGHT JOIN
   LATERAL (SELECT a.x) l ON true`). Comma items join a join tree at its
   leftmost table (design D6 of zig-joins), which is not equivalent across
   a `RIGHT` or `FULL` join. "Comma joins" already refuses the same for
   join conditions.
10. Correlated `VALUES` lists (`FROM (VALUES (o.x), (o.x + 1))`) and
    correlated CTE bodies work. A correlated CTE is always inlined; a
    `MATERIALIZED` hint on it has no effect on results, which are the
    same either way.

### D1. Parser

- `LATERAL` stays unreserved, as `ANY` and `SOME` did in 4.4.1: at the
  start of a `FROM` item, the name `LATERAL` followed by `(` starts a
  `LATERAL` derived table, which must be a query (`SELECT`, `VALUES` or
  `WITH`). Anything else in the parentheses is a `syntax` error,
  "LATERAL needs a subquery in parentheses". Elsewhere `lateral` is an
  ordinary name, so no existing query breaks. (PostgreSQL 18.7 and DuckDB
  2.0.1 reserve it, tested; so does the standard.)
- `ast.TableRef` gains `lateral: bool`, set only on derived tables.

### D2. Bound plan

```zig
// bound.Expr.Kind gains:
/// A parameter of the subquery or LATERAL input being bound: an outer
/// value, index into its `params` (binder only; gone after D5).
param: u32,
// The subquery node gains its parameters, over the row of the level that
// evaluates it:
subquery: struct { index: u32, operand: ?*const Expr, params: []const *const Expr = &.{} },

// bound.Subquery gains:
/// Number of parameters; 0 for an uncorrelated subquery. For a correlated
/// one, `query` is the decorrelated query (D5): its first `params.len`
/// columns are the domain values.
params: []const SqlType = &.{},
/// The domain slot its decorrelated query reads (D6).
domain: u32 = 0,

// bound.Source gains:
/// The current domain rows of a correlated subquery or LATERAL input
/// (slot index): one row per distinct tuple of outer values.
domain: u32,

// bound.Join gains:
/// The first `null_safe` key pairs match NULL with NULL (domain columns).
null_safe: u32 = 0,
/// Keep the build side across runs of the query this join is in (runner
/// slot), because its right input is uncorrelated (D8).
keep_build: ?u32 = null,
/// A LATERAL join (D7): the right input is decorrelated over `params`,
/// which are over the left input's columns.
lateral: ?struct { params: []const *const Expr, domain: u32 } = null,

// bound.Aggregation gains:
/// A source column whose NULL rows only form their group and update no
/// aggregate: the NULL-extended rows of a domain's left join (D5).
mask: ?u32 = null,

// bound.Query gains:
/// LIMIT and OFFSET apply per group of the first `limit_groups` ORDER BY
/// keys (the domain columns, D5); the sort then keeps all rows.
limit_groups: u32 = 0,

// bound.Plan gains:
domains: u32 = 0,
kept_builds: u32 = 0,
```

- The walkers (`eachChild`, `sameExpr`, `grouped`, `markColumns`,
  `rewrite`) visit `params` like `operand`. So pushdown, `GROUP BY`
  matching, the grouped rewrite and column marking all see the outer
  columns a subquery uses. A subquery with params references columns, so
  it is no longer constant for pushdown.
- `Binder.addSubquery`'s reuse key adds the params (`sameExprs`). Two
  subqueries with the same text but different outer columns stay
  separate.

### D3. Binding outer references

- `Binder.outer_scopes` becomes a stack of frames, one per subquery
  being bound, innermost last:
  - the scope around the subquery (the level that will evaluate it);
  - that level's aggregate state (`AggScope`, for D4);
  - the subquery's parameter list;
  - the frame's kind: `subquery`, or `lateral` for a `LATERAL` input (D7).
- `resolveColumn`, when a name is not in its own scope or fallback, looks
  through the frames from the innermost out (`outerReference`, now
  returning a value). A name found in frame `k`'s scope becomes:
  - a column expression over frame `k`'s row, added (deduplicated by
    `sameExpr`) to the params of frame `k`'s subquery, giving index `j`;
  - for each frame inside `k`, a `.param j` expression added to that
    frame's params, giving the next index;
  - in the innermost subquery, the node `.param` with the last index.
  So every level sees only parameters of the level directly around it.
  A subquery nested two levels deep passes its outer value through the
  middle level, which is how its decorrelation (D5) finds it.
- The subquery node gets its frame's params as `params` when it is
  added (`addSubquery`).
- In a grouped level, `grouped()` rewrites the node's params like any
  other expression over the source. A param that is not a key (nor an
  aggregate placeholder, D4) fails with category `binding`: "subquery
  uses ungrouped column "x" from the query around it" (decision 7).
- `LIMIT`/`OFFSET` (`limitValue`) are bound with a flag that turns any
  outer reference (also inside a nested subquery) into the `binding`
  error "LIMIT cannot reference columns of the query around the
  subquery" (decision 3).
- The "correlated subqueries are not supported yet" error goes.

### D4. Outer aggregates

- Before binding an aggregate call, `aggregateLevel` walks the arguments'
  AST and resolves each column reference's level without binding it
  (`findColumn` against the own scope, then the frames).
  - All references are outer and at least one exists: the call belongs
    to the innermost frame `k` they reference.
  - Otherwise (an own column, no column at all as in `count(*)`, or an
    argument containing a subquery) it belongs to the current level.
    The subquery case is a simplification, recorded here; the standard
    looks into nested subqueries too.
- An outer call is bound in frame `k`'s scope, with the frames outside
  `k` as outer scopes, and appended to frame `k`'s aggregate state. If
  that state forbids aggregates, it fails with that clause's name
  (decision 8). The resulting `.aggregate` placeholder is passed into
  the subquery as a parameter chain, exactly like a column (D3).
  `grouped()` of frame `k` then turns the placeholder param into the
  grouped row's column.
- Since the call joins frame `k`'s aggregate list, frame `k` becomes a
  grouped level (one group without `GROUP BY`), as the standard says.

### D5. Decorrelation (`plan/decorrelate.zig`)

`decorrelate(q, p)` takes a bound query whose expressions contain
`.param` nodes (`p` parameters of known types). It returns a query `q'`
whose output is the `p` domain columns followed by `q`'s columns. For
every domain row `d`, the rows of `q'` that start with `d` (compared
null-safely) are exactly the rows of `q` with the params set to `d`. It
runs right after a correlated subquery or `LATERAL` input is bound.

A level is *correlated* if a `.param` occurs in its expressions or,
recursively, in its source. Rewriting a correlated level:

1. **Source.**
   - Uncorrelated source: it becomes a join, `domain ⋈ source`. The
     left input is the domain level (`.domain` source, the `p` columns).
     The right input is the old source, with `keep_build` set (D8).
     - The kind is `left` if the level is an ungrouped aggregation (step
       4), else `inner`.
     - For `inner`, the level's `WHERE` conjuncts, with params replaced
       by domain columns, go through `joins.pushWhere` and
       `joins.finish`. So `i.k = o.x` becomes a hash key, and `y < o.x`
       a residual or a filter.
     - For `left`, all of `WHERE` becomes the `ON` condition (rows that
       pass `WHERE` are the matches), and the right input gets a constant
       `TRUE` marker column for step 4.
   - `.one_row` source: it becomes the domain level itself.
   - `.query` (derived table, or the inlined body of a correlated CTE)
     with correlation: rewritten recursively. Its first `p` columns are
     the domain.
   - `.join` with correlation in an input or the condition:
     - Inner and cross joins: each correlated input is rewritten. If both
       are, the first `p` key pairs equate their domain columns, and
       `null_safe = p`. If only the `ON` condition is correlated, the
       left input is rewritten as `domain ⋈ input`.
     - Left, right and full joins: both inputs are rewritten (an
       uncorrelated one as `domain ⋈ input`), with the null-safe domain
       key pairs.
     - The level's domain columns are the left side's (inner, left), the
       right side's (right), or `coalesce` of both (full).
     - Params in the condition become those columns.
   - `.values` with params in its rows (`k` rows, `w` columns): `domain ×
     (VALUES (0), ..., (k-1))` under a level whose columns are the domain
     columns followed by `CASE idx WHEN i THEN row_i[c] END` per column
     `c`, with params replaced by domain columns.
   - `.cte` with a correlated body is treated as the `.query` of its body
     (decision 10).
   - Parquet sources are never correlated.
2. **Expressions** (filter, keys, aggregate arguments, `HAVING`,
   projections): `.param i` becomes the level's domain column `i`. The
   other column indexes shift by the columns the rewritten source added.
   The params of nested subquery nodes are rewritten the same way, so a
   nested subquery that used `o.x` is now correlated with this level's
   domain column. It is evaluated in this level's pipeline (D6).
3. **Output.** The domain columns are prepended to the projections and
   columns. `DISTINCT` then holds per domain row by construction.
4. **Aggregation.** The domain columns are prepended to the `GROUP BY`
   keys. For an ungrouped aggregation (no keys), every domain row must
   yield its one row even without matches (decision 5). So its source is
   the `left` join from step 1, or `domain LEFT JOIN source'` on the
   null-safe domain keys when the source was rewritten recursively.
   `mask` is the marker column: a NULL-extended row forms its group but
   updates no aggregate. `count(*)` is then `0`, `sum` NULL, and the
   projections and `HAVING` work on that row as on any other.
5. **`ORDER BY` / `LIMIT` / `OFFSET`.** With a limit or offset, the
   domain columns are prepended as sort keys and `limit_groups = p`. The
   sort keeps every row, and the limit counts per domain group. Without
   a limit or offset, `ORDER BY` is dropped: a subquery's row order is
   not observable.

The result has no `.param` nodes left. A nested subquery's own
decorrelated query was produced when it was bound, so `decorrelate` does
not descend into `Plan.subqueries`; it only rewrites the params of the
nodes it meets.

### D6. Executing correlated subqueries

`eval` of a subquery node with params:
1. Take the rows that reach it (`rows.count == 0`: nothing, as in 4.4.1),
   and evaluate its params on them.
2. Call `runner.correlated(index, params, rows)`. The runner keeps, per
   correlated subquery:
   - a `hash.GroupTable` over the parameter tuples. NULL is a value
     there, so a NULL outer value is a tuple like any other;
   - per tuple id, an entry.
   The tuples not seen before (distinct, at most one batch's worth) form
   the domain batch. The runner puts it into the subquery's domain slot
   and runs the decorrelated query once with `runQuery`. A collector
   looks up each output row's leading domain columns in the table to
   find its entry, and accumulates:
   - scalar: the value. A second row for the same entry is the `more than
     one row` error;
   - `exists`: a flag;
   - `in` and quantified: per entry the 4.4.1 summary (count, whether a
     NULL came, min, max), and the distinct values in a `GroupTable` over
     `(entry id, value)`.
   An entry without rows is the empty result (NULL, false, the empty-set
   rules).
3. Answer per row from its entry: a vector for scalars, flags for
   `exists`, `eval.decide` with the entry's summary for `in` and
   quantified.

Entries live until the statement ends, so a tuple seen in a later batch
runs nothing. The decorrelated query runs at most once per outer batch
that brings new tuples, and only for those tuples (decision 4). A nested
correlated subquery inside it has its own entries and domain slot.
Entries stay valid across runs, because a subquery's result depends only
on its parameter values.

Memory: the runner's allocator (the session's accounting allocator).
Tuples and entries take O(distinct tuples), sets O(distinct (tuple,
value) pairs). The domain batch is freed after each run. Everything is
freed with the runner, also after errors.

### D7. LATERAL

- Binding: a derived table with `lateral` is bound with a `lateral`
  frame whose scope is what it may reference:
  - after a comma, the items before it (`Binder.outer`);
  - as the right side of a join, the join's left side.
  A reference from inside a join tree to an item before a comma goes
  through the existing rebinding (design D6 of zig-joins: `b.lateral`),
  which puts the earlier items into the left side. The same rules refuse
  it across `RIGHT` and `FULL` joins.
  If the frame collected params, the input is decorrelated (D5) and the
  join gets `lateral = { params, domain }`. The right input is then the
  decorrelated query: domain columns, then the derived table's columns.
  The scope sees only the latter; the domain columns are hidden columns
  of the pair row.
- Errors:
  - A `LATERAL` derived table that is the right side of a `RIGHT` or
    `FULL` join and references anything: `binding`, "LATERAL ... cannot
    reference ... across a RIGHT JOIN" (decision 9).
  - Without `LATERAL`, a reference to an earlier item (a qualifier among
    `from_aliases`, or a name in `Binder.outer`): `binding`, "table "o"
    cannot be referenced from a derived table without LATERAL", with the
    hint "write LATERAL before the subquery".
- Execution, a dependent join in `exec/join.zig`, for `inner`, `cross`
  and `left` only:
  - For each left batch: evaluate the params, form the distinct tuples
    into the domain slot, and run the right input into a fresh build
    side keyed by its domain columns (`null_safe = p`).
  - Probe the batch with the params as keys. The `ON` condition is the
    residual; `left` emits unmatched rows NULL-extended.
  - The build side is freed after each batch. Unlike D6 there is no
    cache across batches, so memory stays bounded by one batch's results.

### D8. Operators

- **Kept build sides.** `exec/join.zig` splits its build state (chunks,
  refs, table, heads, next) into `Join.Build`. A join with `keep_build`
  takes its build from the runner's slot: the first run fills it, later
  runs (per outer batch, D6/D7) only probe. The right input of such a
  join is uncorrelated by construction (D5 step 1), so its rows never
  change. Right and full joins never get `keep_build`, because they track
  matched build rows per run. Only a `domain ⋈ source` join's right input
  is kept, and that join is inner or left.
- **Null-safe keys.** For the first `null_safe` key pairs, a NULL key
  is a value. The build side keeps such rows in the table, and the probe
  looks them up instead of skipping them.
- **Aggregation mask.** `exec/aggregate.zig` finds or creates each row's
  group as before, then drops rows whose mask column is NULL from the
  update selection of every aggregate, extension aggregates included.
- **Per-group limit.** With `limit_groups > 0`, the sort is a full sort
  (no top-N). The `Limit` stage compares each row's first
  `limit_groups` sort columns with the previous row's, using the
  null-safe equality of `GROUP BY`. It restarts its counts on a change
  and skips rows past the group's limit rather than stopping the source.

### D9. Errors

| Case | Category | Message fragment |
|---|---|---|
| ungrouped outer column | binding | `ungrouped`, the column |
| outer reference in `LIMIT`/`OFFSET` | binding | `LIMIT` or `OFFSET` |
| outer aggregate where its level forbids aggregates | binding | `aggregate`, the clause (as today) |
| derived table referencing an earlier item without `LATERAL` | binding | the table; hint `LATERAL` |
| `LATERAL` on the right of `RIGHT`/`FULL` with references | binding | `LATERAL` |
| `LATERAL` not followed by a parenthesized query | syntax | `LATERAL` |
| scalar subquery with 2+ rows for one outer row | execution | `more than one row` (as in 4.4.1) |

### D10. Ported tests

As `ROADMAP.md` asks of step-4 changes, this change ports into
`tests/slt/query-execution/ported_correlated_subqueries.slt`:
- the correlated cases of PostgreSQL's `subselect.sql` and the `LATERAL`
  cases of `join.sql` (`REL_18_STABLE`);
- DuckDB's `test/sql/subquery/scalar`, `exists`, `any_all` and `lateral`
  (`v2.0.1`).
Only cases that need no stored table, or whose tables fit in `VALUES`,
are ported. Each record notes its source; expected results come from the
files, or from running the source database. Cases that need tables
(step 6), window functions (step 4.5) or `UNION` are left out.

### D11. What implementation changed

Recorded while applying the change:

- **`Join.lateral` is only the domain slot.** D2 gave it `{ params, domain
  }`. Instead the parameters are the join's first `null_safe` left keys and
  the right input's domain columns their partners, so the existing hash
  join matches each left row to its tuple's rows; `runLateral` reads the
  parameters from those keys.
- **`joins.finish` is additive.** It keeps the keys and residual a join
  already has and appends what was pushed since, so decorrelation can push
  conjuncts into joins it builds around finished ones.
- **Bound objects are never changed.** Decorrelation builds new levels and
  joins and shares the rest; a join source on the kept side of `domain ⋈
  source` gets a level of its own below, so conjuncts pushed there never
  reach a join that is not decorrelation's own (it may be a shared CTE
  body). `decorrelate.remap` copies a correlated CTE body with its
  parameters renumbered when it is referenced from a subquery inside the
  one that defines it (decision 10): the body's parameters are passed in
  through every frame on the way, as `chain` does for columns.
- **Correlated joins.** An inner or cross join gets domain columns only on
  the inputs that use parameters; an unchanged right input keeps its build
  side. A left join always gets them on the left, a right join on the
  right, a full join on both, with the domain as `coalesce` of the two.
- **Parameters are columns.** A parameter is an outer *column* (or an
  outer aggregate), never an expression: `WHERE i.k = a.n % 3` has the
  tuples of `a.n`, not of `a.n % 3`. So a subquery runs again for every
  outer batch with new values of the columns it uses.
- **`t.*` of an outer table and output names** (added to the spec): `t.*`
  naming a table of a query around stands for its columns as outer
  references (`outerStar`), and an outer reference in a select list is
  named after its column (`outerName`), as in PostgreSQL and DuckDB.
  Porting PostgreSQL's `join.sql` found the second.
- **One summary for `decide`.** `eval.decide` takes a `Summary` (rows,
  NULL seen, distinct count, the first value, min, max, whether the value
  was found), built from an uncorrelated set (`setSummary`) or from a
  correlated subquery's entry.
- **Tests:** the runner counts fills of kept build sides (`kept_fills`)
  next to its runs.
- **Ported tests (D10):** 31 records from PostgreSQL, whose expected rows
  come from running PostgreSQL 18.7 on the small regression tables, and
  163 from DuckDB's files; the file header lists what is left out.

### Complexity

- Equality correlation (`i.k = o.x`, plus any residual):
  - the inner side is read and built once per statement, O(m);
  - each outer batch costs O(batch + new tuples + their matches);
  - in total O(n + m + matches), as DuckDB's plan.
- Other correlation (`y < o.x`): a nested loop of the new tuples of each
  batch against the kept build rows, O(distinct outer tuples × m) in
  total. That is inherent to a non-equi correlation without a sorted
  index. It is still never per row: rows repeating a tuple cost a lookup.
- `LATERAL`: as above, but tuples are not cached across batches.

### Rejected alternatives

- Running the decorrelated query once over all outer values (decision 4).
- A "decoupled" mode that groups the inner side by its key and never
  builds a domain. It evaluates projections and aggregates for inner
  rows that no outer value needs, so errors there would surface (DuckDB's
  behavior). A kept build side gives the same cost without that.
- Re-running the subquery per distinct outer value, with a cache
  (decision 4).
- `row_number()` for per-group limits: there are no window functions
  yet (step 4.5), and a group-aware `Limit` is small.

## Risks / Trade-offs

- **A run per batch.** A run of the decorrelated query per outer batch
  with new tuples sets up a pipeline each time. For equality correlation
  the expensive part (the build) is kept. For non-equi correlation the
  nested loop dominates anyway.
- **Memory.** The cache of correlated results lives for the statement:
  O(distinct outer tuples), plus sets for `IN`/`ANY`/`ALL`. A kept build
  side holds the filtered inner rows like any hash join. Both go through
  the accounting allocator, so `memory_limit` (step 12) will bound them.
- **Outer aggregates whose argument contains a subquery** belong to the
  subquery (D4), a simplification of the standard. It is rare, and
  recorded here.
- **Plan shape.** Decorrelation rewrites bound queries in place of the
  originals. Bugs show up as wrong results, not crashes. The scenarios
  cover each rewrite rule (joins, aggregates, the count bug, limits,
  `VALUES`, CTEs, nesting, outer joins), and the ported suites add many
  more.

## Migration Plan

None. Queries that failed with "correlated subqueries are not supported
yet" now run. `LATERAL` is not reserved (D1), so no query that worked
before changes.

## Open Questions

None.
