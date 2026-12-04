## Context

Step 6.3 of `ROADMAP.md`. The parser stops at `UNION`, `INTERSECT` and
`EXCEPT` with "... is not supported yet" (`later_clauses` in
`src/sql/parser.zig`); all three words are reserved already. A query is
`ast.Query` (`WITH`, a body that is `SELECT` or `VALUES`, then `ORDER BY`,
`LIMIT`, `OFFSET`, `FETCH`); the binder turns it into one `bound.Query`
level whose source is `one_row`, `values`, `query`, `parquet`, `join`, `cte`
or `domain`; `exec/pipeline.zig` runs a level as a push pipeline with the
operators filter → projection → distinct → sort → limit.

The owner decided the dialect on 2026-12-04 (comparisons with PostgreSQL 18,
DuckDB 2.0.1, SQLite and ClickHouse were run locally and are in the
proposal and the delta spec): standard precedence; types by the `VALUES`
rule; `ORDER BY` over output columns with expressions (DuckDB); `UNION [ALL]
BY NAME`; no `MINUS`.

## Goals / Non-Goals

**Goals:** the six requirements of the delta spec, at the speed of the
existing operators: `UNION ALL` without copying, `UNION` through the
existing distinct operator, `INTERSECT`/`EXCEPT` by one hash table over the
right input.

**Non-Goals:** see the proposal (no `MINUS`, `CORRESPONDING`, `INTERSECT` /
`EXCEPT BY NAME`, `WITH RECURSIVE`; no pushdown or pruning through a set
operation; `((` at the start of a derived table or subquery).

## Decisions

### D1. AST: a set-operation body and nested queries

`ast.Body` gets two variants:

```zig
pub const SetOp = enum { @"union", intersect, except };
pub const SetOperation = struct {
    op: SetOp,
    all: bool,      // ALL; DISTINCT and nothing are false
    by_name: bool,  // UNION [ALL] BY NAME
    left: *const Query,
    right: *const Query,
    span: Span,     // the operator words, for messages
};
pub const Body = union(enum) {
    select: Select,
    values: Values,
    set_operation: *const SetOperation,
    /// A query in parentheses: `(SELECT ... LIMIT 3)`.
    query: *const Query,
};
```

Operands are `ast.Query`, so a parenthesized operand keeps its own `WITH`,
`ORDER BY` and `LIMIT`; an operand without parentheses is a `Query` with
only a body.

Rejected: a flat list of operands with operators (needs a second precedence
pass in the binder); operands as `Body` (cannot carry `ORDER BY`/`LIMIT`).

### D2. Parsing by precedence climbing

`Parser.query` parses `WITH`, then `setExpression(0)`, then `ORDER BY`,
`LIMIT`, `OFFSET`, `FETCH` as today. `setExpression(min)` reads a primary
(`SELECT`, `VALUES`, or `(` query `)`) and then, while the next word is an
operator whose binding power is at least `min` (`UNION`, `EXCEPT`: 1;
`INTERSECT`: 2), the operator, `ALL` or `DISTINCT`, `BY NAME` (only after
`UNION`; elsewhere a `syntax` error "BY NAME is only supported with UNION"),
and the right operand with `setExpression(power + 1)`: left-associative,
`INTERSECT` tighter.

A parenthesized primary that is the whole body of a query without its own
clauses is returned as that query (`((SELECT 1))` is `SELECT 1`), so
`Body.query` appears only where an outer clause applies to it.

`Parser.unexpected` reports `UNION`, `INTERSECT` and `EXCEPT` (the only way
to reach them is after `ORDER BY`, `LIMIT`, `OFFSET` or `FETCH` of an
operand) as "UNION cannot follow ORDER BY, LIMIT, OFFSET or FETCH; put
the query before it in parentheses" (the word as written, upper case). `later_clauses` keeps only
`qualify`. `queryAhead` (derived tables and subqueries after `(`) is
unchanged, which is the `((` limitation of the spec: telling `((SELECT 1)
UNION ...)` from `((SELECT 1) + 1)` or `((SELECT ...) AS a JOIN b ...)`
needs backtracking, which the parser does not do anywhere.

### D3. Bound plan: a `set_operation` source under a level of its own

```zig
pub const SetOperation = struct {
    op: ast.SetOp,
    all: bool,
    left: *const Query,
    right: *const Query, // same column count and types as left
};
// in Source:
set_operation: *const SetOperation,
```

A set operation binds to a `bound.Query` level whose source is the
operation, `source_types` the result types, projections the identity (plus
hidden `ORDER BY` keys, D6), `distinct = !all`, and the query's `ORDER BY`,
`LIMIT` and `OFFSET`. A chain nests: `a UNION b INTERSECT c` is a level over
`union(a, level over intersect(b, c))`. `UNION` without `ALL` is `UNION ALL`
plus the level's distinct; `INTERSECT` and `EXCEPT` without `ALL` set the
operator's mode (D7) and also the level's distinct.

`Body.query` binds the inner query and, when the outer query has `ORDER BY`,
`LIMIT` or `OFFSET`, a level over it with source `.query` (as a derived
table with identity projections).

`WITH` of the whole query is bound once before the body (as today), so every
operand sees its CTEs; a CTE used in two operands counts two uses and is
materialized, as for any query.

### D4. Columns, names and types

`Binder.setOperation` binds the left, then the right operand as queries of
their own, checks the column counts (`binding`, "each side of UNION must
have the same number of columns: 2 and 1"), and computes each result type
with `Binder.unify` over the pair of projections, named `UNION column "a"`
(message: `UNION column "a" has values of types BIGINT and VARCHAR`, hint
`CAST`). A side whose projection does not have the result type gets it
converted: the operand's projection is replaced by `coerce(projection,
type)` (in a copy of its projection slice, and its `columns[i].type`
updated). For an operand that is itself a set-operation level the
projection is the identity column, so the cast lands in that level's
projection; no extra level is needed.

Quoted literals adapt only while they are untyped, but a select list fixes
an untyped projection to `VARCHAR` at once (`Binder.select`). A new
`Binder.keep_untyped` flag, set while the select list of a set operation's
operand is bound (only that `SELECT`, not its subqueries or derived tables),
keeps such projections untyped; `setOperation` resolves them through
`unify`, and a literal still untyped at the top of the chain becomes
`VARCHAR`. A `VALUES` operand resolves its literals itself (as today), so
`VALUES ('1') UNION SELECT 2` is a `type` error.

Lists: `UNION ALL` passes list columns through; for every other kind the
binder calls `refuseList` per column, as for `SELECT DISTINCT`.

Names come from the left operand's `columns`.

### D5. UNION BY NAME

Binder only. After binding both operands, the result columns are the left
columns, then the right columns whose names the left lacks (names compared
with `std.ascii.eqlIgnoreCase`; a name twice within one side is the
`binding` error "column name \"a\" occurs more than once in UNION BY NAME").
Each side is then wrapped in a level over its query (source `.query`) whose
projections are, per result column, its matching column or a `NULL`
constant of the result type; the pair is then an ordinary positional `UNION
[ALL]` with types unified as in D4 (a column only one side has takes that
side's type, since `NULL` combines with anything). In a chain, `a UNION BY
NAME b UNION BY NAME c` matches `c` against the result of `a ∪ b`.

### D6. ORDER BY on a set operation

The level of D3 binds `ORDER BY` with `Binder.orderBy` over a scope made of
the result columns only (no qualifier, `has_from = true`), with aggregates
and window functions forbidden (`agg`/`win` set to `forbidden` "ORDER BY of
UNION"). Positions and names resolve as today; an expression becomes a
hidden projection over the result columns. A name not found gets a
dedicated message instead of the generic one: `orderBy` takes an optional
"set operation" context and fails with `binding`, "ORDER BY of a UNION can
only use its output columns: a, b" (operator named), hint "use a column
position, or wrap the UNION in a derived table".

The level's distinct must not let hidden keys decide what a duplicate is
(a hidden `CAST(a AS VARCHAR)` tells `-0.0` from `0.0`). `exec/distinct.zig`
gets a key width: it hashes and compares only the first `q.columns.len`
columns and carries the hidden ones along from the first row of each group.
`SELECT DISTINCT` keeps its rule that hidden keys are refused, so nothing
changes there.

### D7. Execution

`runQuery` gets a `.set_operation` case:

- `UNION ALL`: `runQuery(left, sink)`, then, unless the sink said `stop`,
  `runQuery(right, sink)`. Batches pass through without copying. The `stop`
  of a reached `LIMIT` must end both: `runQuery` returns after `stop` today
  without reporting it, so the case tracks it with a small forwarding sink
  that remembers whether `stop` was returned.
- `INTERSECT` and `EXCEPT`: a new operator `exec/setop.zig`, `SetOp`, like
  the join's build and probe sides. Build: the right input is run into a
  `hash.GroupTable` keyed by all columns (NULL equals NULL, as distinct
  does), with a `u64` count per group in a parallel array (accounting
  allocator, freed when the operator ends). Probe: the left input is run
  through; per row, the group's count `c` (0 when absent) decides:

  | op | `all` | row passes when | then |
  |---|---|---|---|
  | `INTERSECT` | yes | `c > 0` | `c -= 1` |
  | `INTERSECT` | no | `c > 0` | — (level distinct removes repeats) |
  | `EXCEPT` | yes | `c == 0` | otherwise `c -= 1` |
  | `EXCEPT` | no | `c == 0` | — (level distinct) |

  Passing rows leave as a selection of the probe batch (gathered like
  distinct does). An empty build side ends `INTERSECT` without running the
  left input (as an inner join does), and lets `EXCEPT` pass every row.

Cost: `UNION ALL` O(n) without copies; `UNION` O(n) expected with all
distinct rows held; `INTERSECT`/`EXCEPT` O(n + m) expected, memory
proportional to the right input's distinct rows (and the left's distinct
rows for the non-`ALL` forms).

Rejected: `INTERSECT`/`EXCEPT` as null-safe semi- and anti-joins over all
columns (the join keeps every build row instead of a count, and `ALL`
needs counts anyway); sorting both sides (a breaker on both inputs).

### D8. Correlated set operations

`plan/decorrelate.zig` rewrites a correlated query level over a domain
(its output starts with the domain columns). For a `.set_operation` source
it rewrites both operands over the same domain (an uncorrelated operand
becomes `domain ⋈ operand`, as an uncorrelated source does today), so both
start with the domain columns; the operation then compares whole rows,
domain columns included, so each domain tuple gets its own set operation
(NULL-safe, since the domain columns are compared as not distinct). The
level's projections, `ORDER BY` and `LIMIT` are adapted as for any level
(`limit_groups`). `correlated`, `usedParams` and `remap` get the
`set_operation` case (both operands).

The operands bound inside a subquery frame keep reporting outer references
through the frames as today: `setOperation` binds each operand with
`Binder.query`, which needs no change for that.

### D9. Tests

SQL logic tests in `tests/slt/query-execution/`, one file per requirement
(`set_operations.slt`, `set_operation_precedence.slt`,
`set_operation_columns.slt`, `set_operation_order_by.slt`,
`union_by_name.slt`, `set_operations_in_subqueries.slt`), plus
`ported_set_operations.slt` with cases from PostgreSQL's
`src/test/regress/sql/union.sql` that need no tables (each checked against
PostgreSQL 18 and DuckDB 2.0.1 locally, the source named per record). Parser
unit tests for precedence, parentheses and the error messages; a unit test
in `exec/setop.zig` over batches larger than `batch_size`; a fuzz seed with
set operations for the parser fuzz test.

## Implementation notes

What applying the change revealed or settled (2026-12-04):

- **Parser message (D2):** a set operator is reachable after more than an
  operand's clauses (`SELECT (1 UNION SELECT 2)`), so the "cannot follow
  ORDER BY, LIMIT, OFFSET or FETCH" message is given only when the
  operator comes right after such a clause (`Parser.clauses_end`, the
  token index where a query's clauses ended); elsewhere it is the usual
  "syntax error at or near".
- **Untyped literals (D4):** `keep_untyped` applies only to an operand
  that is a `SELECT` without its own `ORDER BY`/`LIMIT`/`OFFSET`, and
  `select` honors it only without `GROUP BY` and `HAVING` (a key or a
  `HAVING` operand must not stay untyped). A nested set operation
  resolves its literals before the operation around it sees them: `SELECT
  1 UNION ALL (SELECT '2' UNION ALL SELECT '3')` is a `type` error, as in
  PostgreSQL 18 (tested; DuckDB 2.0.1 returns `VARCHAR`). This is the
  spec's "operation by operation" rule; a record in
  `set_operation_columns.slt` pins it.
- **BY NAME (D5):** instead of always wrapping both sides in a level,
  `matchByName` rearranges an operand's projections and columns in place
  (a missing column becomes a NULL constant, typed by `unify`); only an
  operand with `ORDER BY` (whose sort keys index its projections) gets a
  level around it first.
- **ORDER BY (D6):** names are checked before binding (every column
  reference must be an unqualified output column name, or a clock word
  such as `current_date`), so outer references never resolve there. The
  message is "ORDER BY of a UNION can only use its output columns: a, b"
  with the hint "use a column position, or wrap the query in a derived
  table: SELECT ... FROM (...) AS t ORDER BY ...". A parenthesized query
  under outer `ORDER BY`/`LIMIT` gets the same level (`resultLevel`),
  with "ORDER BY of a query in parentheses" in its messages.
- **Distinct key width (D6):** `Distinct.init` takes the key types (the
  first `columns.len` projections); keys are hashed and committed alone,
  the other columns pass through with the first row of each group.
- **Executor (D7):** `exec/setop.zig` imports `bound` (for `SetOp`, which
  `bound` re-exports from `ast`) rather than `sql`, keeping `exec`'s
  imports as they were.
- **Ported tests:** `ported_set_operations.slt` inlines PostgreSQL's
  `int8_tbl` as a CTE; two cases differ between PostgreSQL 18 and DuckDB
  2.0.1 (an `ORDER BY` name that is no output column; `'3.4'::numeric
  UNION SELECT 'foo'`), and scratchdb follows PostgreSQL in both.

## Risks / Trade-offs

- [`keep_untyped` leaks to places that expect typed projections] → set only
  for the operand's own select list, resolved before the operand's level is
  used; a binder unit test checks that no bound query leaves the binder with
  an untyped projection.
- [Hidden keys in distinct] → D6's key width; tested by a scenario with an
  `ORDER BY` expression on `UNION`.
- [Memory] → `UNION`, `INTERSECT` and `EXCEPT` hold distinct rows like
  `SELECT DISTINCT`; spilling comes with step 13.
- [`UNION ALL` order] → the rows come left operand first today, but the spec
  does not promise it; tests always sort.

## Migration Plan

None: queries that failed with "not supported yet" now run.

## Open Questions

None.
