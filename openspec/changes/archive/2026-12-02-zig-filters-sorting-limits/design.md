## Context

Today a query level is one `bound.Query` (source, filter, projections) and
the pipeline (`src/exec/pipeline.zig`) is a chain without breakers: a
source pushes batches of at most `batch_size` rows through one `Stage` per
query level (filter as a selection vector, then projection) into a sink.
Derived tables add stages to the same pipeline. Sinks return nothing, so a
source always runs to its end. Pruning (`src/exec/prune.zig`) handles
comparisons of a column with a constant, `IS [NOT] NULL`, `AND` and `OR`.

Z3a adds the first operator that must see all input before it emits
anything (the sort), the first that can end a source early (`LIMIT`), a
streaming hash operator (`DISTINCT`), and two predicates (`BETWEEN`, `IN`).
Z3b (hash aggregation), Z3c (hash join) and Z3e (window functions) reuse
the breaker shape and the hash table introduced here.

## Behavior decisions

Z3 is split into five sub-steps, one new operator per change (decided
2026-12-02): Z3a filters, sorting and limits; Z3b aggregation; Z3c joins;
Z3d subqueries and CTEs; Z3e window functions.

Z3a behavior (decided with the owner on 2026-12-02; PostgreSQL 18.7, DuckDB
2.0.1 and SQLite tested locally, others from documentation):

1. **Default NULL order: NULLs last in both directions.** `ORDER BY x` gives
   1, 2, NULL and `ORDER BY x DESC` gives 2, 1, NULL. DuckDB (tested,
   `default_null_order = NULLS_LAST`) and ClickHouse do the same. PostgreSQL
   (tested), Oracle and Snowflake treat NULL as the largest value (NULL
   first for `DESC`); SQLite (tested), MySQL and SQL Server as the smallest
   (NULL first for `ASC`). Reason: missing values never crowd the top of a
   "top 10 by revenue `DESC`" list. Deviation from PostgreSQL, recorded in
   the spec. Explicit `NULLS FIRST`/`NULLS LAST` are accepted.
2. **Aliases inside `ORDER BY` expressions, input columns first.** `SELECT
   price * qty AS revenue ... ORDER BY revenue / 1000 DESC` works. DuckDB
   and SQLite (tested), MySQL, Snowflake, ClickHouse (documentation) accept
   it; PostgreSQL 18 (tested) accepts only bare aliases and fails with
   `column "revenue" does not exist`. A bare name means the output column
   everywhere (`SELECT -x AS x ... ORDER BY x` gives -3, -2, -1 in all
   three, tested); inside an expression a name that is both an alias and
   an input column means the input column (`ORDER BY x + 0` gives -1, -2,
   -3 in PostgreSQL, DuckDB and SQLite, tested), so scratchdb agrees with
   PostgreSQL on every query PostgreSQL accepts. First recorded as "alias
   first" on a wrong description of DuckDB; corrected with the owner the
   same day. Rejected: PostgreSQL's rule; alias first (no tested database
   does it).
3. **`SELECT DISTINCT` with an `ORDER BY` key outside the select list is a
   binding error.** PostgreSQL (tested: "for SELECT DISTINCT, ORDER BY
   expressions must appear in select list"), MySQL 8 by default,
   Snowflake, SQL Server (documentation). DuckDB and SQLite (tested) accept
   it and sort by the value of an arbitrary row of each group, so the
   order is not deterministic. Rejected: DuckDB's behavior.
4. **`LIMIT` forms: only those PostgreSQL and DuckDB share** (both tested):
   `LIMIT n`, `OFFSET m` (also alone), `OFFSET m ROW[S] FETCH FIRST|NEXT
   [n] ROW[S] ONLY`, `LIMIT ALL` and `LIMIT NULL` (no limit), constant
   expressions (`LIMIT 1+1`, `LIMIT '2'`), `LIMIT 2.5` rounds to 3, a
   negative value fails. Rejected: MySQL's and SQLite's `LIMIT m, n`
   (PostgreSQL and DuckDB refuse it; the order of offset and count is easy
   to misread), which gets a syntax error with a hint; DuckDB's `LIMIT
   50%`, which may come later.

Recommendations made with the proposal, for review (not asked separately):

5. **Strings sort by code point**, as `<` on `VARCHAR` already compares
   (DuckDB's default; PostgreSQL sorts by the database's locale, e.g.
   `a ä Ä b B Z` under `en_US.UTF-8`, tested). Collations are a later
   question.
6. **No `BETWEEN SYMMETRIC`** (PostgreSQL has it; DuckDB 2.0.1 gives a
   syntax error, tested).
7. **`IN ()` is a syntax error** (PostgreSQL, tested; DuckDB returns
   `false`).
8. **`ORDER BY` with a non-integer constant (`ORDER BY 'a'`) is a binding
   error** (PostgreSQL "non-integer constant in ORDER BY"; DuckDB errors
   too unless a setting allows it; both tested). A bare integer literal is
   an ordinal; any other constant expression (`ORDER BY 1 + 0`) sorts by
   that constant, i.e. does nothing (both tested).
9. **An `ORDER BY` name matching two different select-list expressions is
   ambiguous** (binding error containing `ambiguous`), as "Name matching"
   already requires for input columns; PostgreSQL does the same (tested),
   DuckDB picks one. `SELECT x, x ... ORDER BY x` is not ambiguous (both
   tested).
10. **`BETWEEN` and `IN` bind tighter than comparisons and looser than
    `||`**, as in PostgreSQL (`x BETWEEN 1 AND 2 = true` compares the
    `BETWEEN` result; `'x' || 'a' IN ('xa')` is true; both tested in
    PostgreSQL and DuckDB). The bounds of `BETWEEN` are parsed at the
    `||` level, so the `AND` after the lower bound belongs to `BETWEEN`.

## Goals / Non-Goals

**Goals:**
- The clauses and operators of the proposal with the semantics above.
- A pipeline shape with breakers and a stop signal that Z3b, Z3c and Z3e
  extend rather than replace.
- `ORDER BY ... LIMIT n` that keeps only `n + offset` rows in memory.
- Pruning on `BETWEEN` and `IN` through the existing `prune.zig`.

**Non-Goals:**
- See the proposal. Also: normalized (memcmp-able) sort keys, radix sort,
  and spilling; a performance contract for sorting (none is specified, so
  no benchmark is required).

## Decisions

### D1. Parsing

- `ast.Query` becomes a struct: `body` (the current union of `select` and
  `values`), `order_by: []const OrderItem`, `limit: ?*const Expr`,
  `offset: ?*const Expr`, `limit_all: bool`. `OrderItem = { expr,
  descending: bool, nulls_first: ?bool, span }`. Clauses are parsed after
  the body in the order `ORDER BY`, then `LIMIT`/`OFFSET` in either order
  (both PostgreSQL and DuckDB accept `OFFSET 1 LIMIT 2`), or `OFFSET ...
  FETCH ...`. `LIMIT` and `FETCH` together, or a clause twice, is a syntax
  error.
- `LIMIT <expr> ,` fails with a syntax error whose hint says "write LIMIT
  <count> OFFSET <offset>".
- `ast.Select` gains `distinct: bool` (`SELECT ALL` is accepted and is the
  default).
- New expression kinds: `between: { operand, low, high, negated }` and
  `in_list: { operand, items: []const *Expr, negated }`, parsed in a new
  precedence level between `||` and the comparisons (decision 10). `NOT`
  directly before `BETWEEN`/`IN` makes the negated form.
- `ASC`, `DESC`, `NULLS`, `FIRST`, `LAST`, `NEXT`, `ROW`, `ROWS`, `ONLY`
  are recognized in context only, not reserved, so they stay usable as
  column names; `limit`, `offset`, `fetch`, `order`, `distinct`, `between`,
  `in` are already reserved.

### D2. Binding

- **`BETWEEN`** is rewritten to `operand >= low AND operand <= high` (and
  `NOT (...)` when negated) using the existing comparison binding, so
  coercion and NULL logic are exactly those of `>=`/`<=` and pruning gets
  it for free. The operand is evaluated twice; it is almost always a
  column, and the cost of a second evaluation of an expression is
  acceptable until common-subexpression reuse exists.
  Rejected: a `between` bound node (needs its own kernel and pruning case).
- **`IN`** binds each item against the operand as `operand = item` would
  (same coercion and literal adaptation), then forms a bound `in_list {
  operand, items, negated }` with every item cast to one comparison type
  (the type `=` would compare in; when items need different comparison
  types, the binder falls back to an `OR` chain of `=`). Rejected: always
  an `OR` chain (slow and deeply nested for lists of hundreds of
  constants).
- **`ORDER BY` keys** resolve in this order: a bare integer literal is an
  ordinal (1-based; out of range is a binding error naming the position
  and the column count); a bare name matching an output column name is
  that output column (decision 9 for ambiguity); otherwise the expression
  is bound over the input columns, with select-list aliases as a fallback
  for names no input column has (decision 2); an alias used this way
  stands for its select-list expression. A non-integer constant fails (decision 8). Keys that are
  not output columns become hidden projections appended after the output
  columns and dropped after the sort.
- **`DISTINCT` and `ORDER BY`**: a key must be an output column by
  ordinal, by name, or an expression structurally equal to a select-list
  expression (`SELECT DISTINCT x + 1 ... ORDER BY x + 1` works, as in
  PostgreSQL); otherwise a binding error with a hint to add it to the
  select list.
- **`LIMIT`/`OFFSET`** are bound with no columns in scope (a column
  reference is a binding error naming the column, found in the AST before
  binding) and converted as by `CAST(... AS BIGINT)` (so `2.5` → 3, `'2'`
  → 2, `'abc'` fails with category `type`). They stay bound constant
  expressions, which the executor evaluates once when the query level
  starts (changed during implementation: evaluating `1 + 1` needs
  `exec/eval.zig`, and `plan` must not import `exec`). NULL and `ALL` mean
  no limit; a NULL offset means 0; a negative value fails (in the
  executor) with category `binding` and a message containing `LIMIT` or
  `OFFSET`. `FETCH FIRST ROW ONLY` without a count means 1 (the parser
  puts a literal `1` there).
- `bound.Query` gains `distinct: bool`, `order: []const SortKey` (`{
  column: u32, descending, nulls_first }` over the projected columns
  including hidden ones), `hidden: u32` (number of trailing hidden
  columns), `limit: ?*const Expr`, `offset: ?*const Expr`.

### D3. Pipeline: breakers and the stop signal

`Sink.push` returns `Error!Flow` with `Flow = enum { more, stop }`. A
source checks it after every push and stops: `VALUES` stops emitting, the
Parquet scan stops before reading the next row group or file (so with
`LIMIT` no further column chunks are read). Every stage forwards `stop`
upstream. Rejected: a special error such as `error.LimitReached` (errors
as control flow, and it would have to be told apart from failures in every
`catch`).

A query level now runs as:

```
source → [filter → project (+ hidden keys)] → [distinct] → [sort | top-N] → [offset/limit] → downstream
```

- **Without `ORDER BY`** everything streams. `LIMIT` counts rows (after
  `OFFSET` skipped its rows), pushes at most the remaining count (cutting
  the last batch with a selection), and returns `stop` once the limit is
  reached. `LIMIT 0` returns `stop` on the first push and the source is
  never read further (an empty result still has its columns).
- **With `ORDER BY`** the sort is a sink for the level's input pipeline:
  `runQuery` runs the input into the sort, then calls the sort's `finish`,
  which pushes the sorted rows downstream in batches of `batch_size` and
  honors `stop` from downstream. This is the breaker shape Z3b and Z3c
  reuse (a sink with `finish` that becomes the source of the next part).

### D4. Sort (`src/exec/sort.zig`)

- **Materialize:** each incoming batch is copied (flattened through its
  selection, strings copied) into the sort's chunk list; memory comes from
  the operator's allocator, which is the session's accounting allocator
  (so Z8's `memory_limit` and spilling attach here). Rows are addressed by
  a `u32` row id over the concatenated chunks.
- **Order:** an array of row ids sorted with `std.sort.pdq` and a
  comparator that walks the keys: per key, NULL handling first (NULLs last
  unless `nulls_first`), then the type's comparison, the same functions
  that implement `<` (`DOUBLE`: NaN above every number and equal to NaN,
  -0.0 equal to 0.0; `VARCHAR`: byte order; `DECIMAL` of any scale after
  the binder's casts), negated for `DESC`. Ties keep no particular order
  (not specified; pdq is not stable). O(n log n) comparisons; a key
  comparison costs a type switch per key, acceptable for Z3a.
  Rejected for now: normalized binary keys with radix sort (DuckDB's
  approach; faster, more code, worth it once a benchmark asks).
- **Top-N:** with `LIMIT n` (and `OFFSET m`), the sort keeps a binary heap
  of at most `n + m` row ids; a row that is not smaller than the heap's
  largest is not kept, and chunks are compacted when more than half of
  their rows are dead. Memory O(n + m) instead of O(rows).
- **Emit:** gather rows by id into fresh vectors, `batch_size` at a time,
  dropping hidden columns; the downstream `LIMIT`/`OFFSET` stage then
  works unchanged (top-N already holds only `n + m` rows).

### D5. Distinct (`src/exec/distinct.zig`)

A streaming hash set over the output columns: each batch's rows are hashed
(per type; NULL hashes to a fixed value, `DOUBLE` hashes NaN to one value
and -0.0 as 0.0), probed, and new rows are copied into the set's storage
and passed downstream through a selection vector; the first row of each
group is the one kept. Equality is "not distinct": NULL equals NULL, NaN
equals NaN, -0.0 equals 0.0. Open addressing with linear probing over row
ids and stored hashes; grows at 50% load. Memory O(distinct rows), from the
accounting allocator. Z3b's hash aggregation reuses the hashing and
equality functions (they go into `src/exec/hash.zig`).

### D6. `IN` evaluation and pruning

- `eval.zig` evaluates `in_list` per batch: operand vector once, then for
  each item a typed equality loop OR-ed into the result with three-valued
  logic (true if any equal; else NULL if the operand or any item is NULL;
  else false), then negated for `NOT IN`. For lists of more than 16
  constant items, a hash set of the constants is built once per statement
  (reusing D5's hashing) and probed per row.
- `prune.zig`: `in_list` (not negated) with a column operand and constant
  items skips when every non-NULL item skips as `=` would (an all-NULL
  list skips, since the predicate is never true). `BETWEEN` needs no case
  (D2's rewrite). `NOT BETWEEN` becomes `NOT (...)`, which prunes nothing,
  as before. File skipping by `filename` and partition values uses the
  same function, so it gains both forms.

### D7. Module boundaries

`sort.zig`, `distinct.zig` and `hash.zig` live in `src/exec/` (no new
directory). `src/exec.zig` exports them for unit tests only.

### Implementation notes

Found or decided while implementing:

- **Aliases in `ORDER BY` expressions follow "Name matching"**: the same
  spelling first, else case-insensitively; two aliases of that name for
  different expressions are a binding error containing `ambiguous`.
- **An `ORDER BY` expression equal to a select-list expression reuses its
  column** (with or without `DISTINCT`), so `SELECT x + 1 ... ORDER BY x +
  1` computes it once; a key repeated in `ORDER BY` is one hidden column.
- **`IN` with decimal items of different scales** (`x IN (1.5, 2.25)`)
  becomes the `OR` chain: `=` compares each in a different `DECIMAL`
  type, so there is no single comparison type.
- **The hash set of a long `IN` list is built per batch**, not per
  statement: expressions have no state across batches yet, and building
  it is O(items) per batch of up to 2,048 rows.
- **Stored rows are addressed as (chunk, row) pairs**, not one `u32` row
  id; chunks have varying lengths (filtered batches).
- **Sort and distinct copy values through `Vector.get`/`set`** (a type
  switch per value, long strings duplicated); typed copy loops can come
  with a benchmark.
- **`ORDER BY ... LIMIT 0` still reads its input** (the top-N keeps no
  rows), in line with "a query that sorts reads every row group".
- **Syntax errors can carry a hint**: `parser.Failure` gained `hint`, which
  the session passes on (`LIMIT 1, 2` → "write LIMIT <count> OFFSET
  <offset>, e.g. LIMIT 2 OFFSET 1").
- `ORDER`, `LIMIT`, `OFFSET`, `FETCH` and `DISTINCT` left the parser's list
  of "not supported yet" clauses; misplaced ones are plain syntax errors.

## Risks / Trade-offs

- [Sorting holds the whole input in memory] → Until Z8 a large `ORDER BY`
  can exhaust memory; the failure is a `resources` error through the
  accounting allocator, never a crash. Top-N keeps `ORDER BY ... LIMIT`
  small.
- [`Sink.push` signature change touches every sink] → Few sinks exist
  (pipeline stage, session result sink, scan test sinks); mechanical.
- [`BETWEEN` rewrite evaluates the operand twice] → Columns are cheap;
  revisit with common-subexpression reuse.
- [Order of rows without `ORDER BY`] → Unchanged: Parquet scans and
  `VALUES` keep input order (specified), so `LIMIT` without `ORDER BY` is
  deterministic over them. `DISTINCT` keeps first-seen order and a sorted
  derived table keeps its order through the outer query, but the specs do
  not promise either; tests use `rowsort` there.

## Open Questions

None. Decisions 5–10 are recommendations to confirm at review.
