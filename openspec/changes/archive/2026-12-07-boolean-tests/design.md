## Context

`IS [NOT] NULL` is the only `IS` predicate the parser reads today
(`src/sql/parser.zig`, the `IS` branch of the binary-operator loop): after
`IS [NOT]` it expects `NULL`, so `x IS TRUE` is a syntax error. The AST
node is `ast.Expr.is_null { operand, negated }`; the binder makes a bound
`is_null` of type `BOOLEAN`, which a dozen walkers know (binder, `bound`,
`decorrelate`, `joins`, `eval`, `prune`). The step 10.1 spike had to write
`NOT coalesce((cond), false)` for "delete where cond is true", which is
what `cond IS NOT TRUE` says (step 10.2.1, `ROADMAP.md`).

How other databases do it:

- PostgreSQL (documentation): all six tests; the operand must be
  `boolean` (an unknown-typed literal resolves to it); `IS` binds looser
  than comparisons and tighter than `NOT` (since 9.5).
- DuckDB 2.0.1 (tested): all six, rewritten to `CAST(x AS BOOLEAN) IS
  [NOT] DISTINCT FROM true/false`; `1 IS TRUE` is true, `'x' IS UNKNOWN`
  false (any type), `'f' IS NOT FALSE` false; same precedence as
  PostgreSQL; `true IS (TRUE)` is a syntax error.
- SQLite 3 (tested): `IS TRUE`/`IS FALSE` and their negations on any
  value by truthiness (`2 IS TRUE` = 1, `'x' IS TRUE` = 0); no `IS
  UNKNOWN`.
- MySQL (documentation): all six, by truthiness like SQLite.

## Goals / Non-Goals

**Goals:** the six tests with the truth table and precedence of PostgreSQL
and DuckDB; a `type` error for non-boolean operands; nothing changes after
the binder.

**Non-Goals:** `IS [NOT] DISTINCT FROM` (its own feature; it would be a
null-safe comparison of any two types, not a boolean test); boolean tests
on lists.

## Decisions

### D1 Parsing

`ast.Expr.is_null` gains `test: IsTest` (`null`, `true`, `false`,
`unknown`); the node keeps its name, so the walkers that only recurse
(`parser.zig`'s span walker) stay unchanged. After `IS [NOT]` the parser
reads `NULL`, `TRUE`, `FALSE` (keywords already) or the name `unknown`
(not reserved: read only in this position, so `unknown` stays a column
name everywhere else); anything else is the existing syntax error, now
listing the four words. The span ends at that word, so the column name is
the text, `b IS NOT TRUE`. The precedence is that of `IS [NOT] NULL`
(already PostgreSQL's: `1 = 1 IS NULL` is `(1 = 1) IS NULL`, `NOT false
IS NULL` is `NOT (false IS NULL)`, tested), and tests chain left to
right (`x IS NULL IS FALSE`).

### D2 Binding as existing expressions

The binder rewrites the four truth tests into nodes the engine has, so no
walker, kernel, pruning rule or decorrelation case changes:

| test | bound expression |
|---|---|
| `x IS TRUE` | `coalesce(x, false)` |
| `x IS NOT TRUE` | `coalesce(NOT x, true)` |
| `x IS FALSE` | `coalesce(NOT x, false)` |
| `x IS NOT FALSE` | `coalesce(x, true)` |
| `x IS UNKNOWN` | `x IS NULL` |
| `x IS NOT UNKNOWN` | `x IS NOT NULL` |

Each node gets the span of the whole test (column names, error quotes).
`x` is bound once and shared by pointer; it is evaluated once per row.
`coalesce` (`call` with `Function.coalesce`) evaluates its second argument
only on rows where `x` is NULL, and the constant costs nothing there.
`GROUP BY x IS TRUE` matches `SELECT x IS TRUE` through `sameExpr` on the
bound trees, as for any expression.

### D3 Operand type

Before the rewrite the operand goes through `booleanOperand` (a quoted
literal or `NULL` becomes `BOOLEAN`: `'x'` fails with the existing "'x' is
not a valid BOOLEAN"). `IS [NOT] UNKNOWN` takes the same path, although
`IS NULL` would accept anything, so that the six tests agree. Then any
type but `BOOLEAN` fails with `type`: "IS TRUE needs a BOOLEAN operand,
not BIGINT" (the test spelled as written with `NOT`, upper case; the type
as `{f}` prints it). Lists are refused by the same check.

This follows PostgreSQL and deviates from DuckDB, MySQL and SQLite, which
convert (`1 IS TRUE` true). The reason is ease of use through consistency:
no other boolean context of scratchdb converts numbers (`WHERE 1`, `1 AND
true` are `type` errors), and `x IS UNKNOWN` on a non-boolean is almost
always a mistake for `IS NULL`. Allowing the conversion later would not
break any query that works today.

## Risks / Trade-offs

- **Pruning:** `prune.zig` understands `is_null` and comparisons, not
  `coalesce`; `WHERE b IS TRUE` over a Parquet `BOOLEAN` column prunes
  nothing, while `WHERE b` would not prune either today. Acceptable; a
  later pruning change can recognize the shape.
- **Explain output:** once `EXPLAIN` exists (step 12) it shows the
  rewritten form, as DuckDB's does.

## Alternatives considered

- **A bound node `truth_test` with a kernel:** clearer in plans, but every
  walker (about twelve) and the evaluator need a case, for no speed gain.
- **`x IS NOT DISTINCT FROM true`, as DuckDB:** needs `IS DISTINCT FROM`
  first, which is a non-goal.
- **Converting the operand to `BOOLEAN` (DuckDB, MySQL, SQLite):** rejected
  in D3.

## Implementation notes

- `IS NOT TRUE` binds as `coalesce(NOT x, true)` rather than `NOT
  coalesce(x, false)` (same results): every truth test is then
  `coalesce(x or NOT x, constant)`, the constant being `true` exactly for
  the negated tests (`Binder.booleanTest`).
- The AST field is `test`, a Zig keyword, so the code spells it
  `@"test"`.
- A word after `IS [NOT]` that is none of the four keeps the existing
  message (`syntax error at or near "1"`) and gets the hint "IS [NOT] is
  followed by NULL, TRUE, FALSE or UNKNOWN".
- The list operand's message names its type as `INTEGER[]`
  (`testdata/lists.parquet`).
