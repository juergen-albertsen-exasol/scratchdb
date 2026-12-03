## Why

A query reads from exactly one table reference, so no two sources can be
combined: there is no join, and `FROM a, b` is a syntax error. Joins are
the next core operation of analytical SQL after filters, sorting and
aggregation. TPC-H and TPC-DS, the checklists of steps 9 and 17, use them
in almost every query. This is roadmap step 4.3, the third sub-step of
step 4. It brings the join operator: a hash join, which is a pipeline
breaker for its build side, plus a nested-loop join for conditions
without an equality.

## What Changes

- **Join types:** `[INNER] JOIN`, `LEFT [OUTER] JOIN`, `RIGHT [OUTER]
  JOIN`, `FULL [OUTER] JOIN` with `ON` or `USING`, and `CROSS JOIN`. Joins
  chain left to right, and parentheses group them (`a JOIN (b JOIN c ON
  ...) ON ...`). The join inputs can be any existing table reference:
  derived tables, `VALUES`, Parquet paths and `read_parquet(...)`.
- **`ON` conditions:** any `BOOLEAN` expression over both sides, with the
  usual NULL semantics: a pair matches only when the condition is true,
  so NULL keys never match.
  - Equalities between the two sides become hash-join keys; the rest of
    the condition is checked on each pair that matches the keys.
  - A condition without such an equality (`ON a.ts BETWEEN b.lo AND
    b.hi`, `ON true`, `OR` of equalities) runs as a nested-loop join.
  - Both work for every join type. Decided with the owner on
    2026-12-03; PostgreSQL, DuckDB and SQLite run both kinds (tested).
- **`USING (c, ...)`** merges each named column (SQL standard; decided
  with the owner on 2026-12-03; tested in PostgreSQL 18, DuckDB 2.0.1 and
  SQLite):
  - `SELECT *` shows the merged column once, first.
  - Its value is the left one for `INNER` and `LEFT` joins, the right one
    for `RIGHT` joins, and `coalesce(left, right)` for `FULL` joins.
  - Its type is the type both sides are compared in.
  - `l.c` and `r.c` stay addressable, and `l.*` includes `l.c`.
- **`NATURAL [INNER | LEFT | RIGHT | FULL] JOIN`** is `USING` over every
  column name the two sides share. When they share none, the query fails
  with a `binding` error that suggests `CROSS JOIN`. This follows DuckDB
  2.0.1 (tested) and deliberately deviates from the standard and from
  PostgreSQL and SQLite, which return a cross product. Decided with the
  owner on 2026-12-03.
- **Comma lists:** `FROM a, b, ...` is a cross product of its items.
  - Equalities in `WHERE` between the items become hash-join keys, so
    TPC-H-style queries do not run as cross products.
  - `JOIN` binds tighter than the comma. The `ON` of a join after a comma
    may still reference items before the comma: `FROM a, b JOIN c ON a.x
    = c.z` is accepted. This is lenient like DuckDB 2.0.1 and SQLite
    (tested); PostgreSQL 18 refuses it. Decided with the owner on
    2026-12-03.
  - For `RIGHT` and `FULL` joins, such a reference would need lateral
    evaluation (`LATERAL` comes in step 9), so it is a `binding` error for
    now (design D6).
- **Names:**
  - A column name that both sides have must be qualified.
  - Two table references with the same alias (`FROM t AS a, u AS a`) are
    a `binding` error, as in PostgreSQL 18 (tested; DuckDB 2.0.1 accepts
    it).
  - An `ON` condition may reference only the tables joined so far (plus
    the comma items before it, see above).
  - Aggregates in `ON` are a `binding` error.
- **Pushdown:** `WHERE` conditions on one join input filter that input
  before the join. A `WHERE` condition on the Parquet side of a join skips
  that side's row groups as for a single file, except on the
  NULL-supplying side of an outer join, where the condition must see the
  join's NULLs.
- **Queries over joins:** joins can be used with `WHERE`, `GROUP BY` and
  aggregates, `HAVING`, `DISTINCT`, `ORDER BY` and `LIMIT`, and inside
  derived tables.

SQL surface: the `JOIN` clauses above and comma lists in `FROM`. No new
statements, functions, settings or system tables. The SLT label `joins`
becomes supported; no existing record carries it, so nothing pending is
unblocked.

## Capabilities

### New Capabilities

None.

### Modified Capabilities

- `query-execution`:
  - Modified: "Execute SQL queries without tables", whose `FROM` gains
    several table references and joins instead of exactly one table
    reference.
  - Added:
    - "Joins": join types, `ON`, NULL keys, outer-join padding, chains
      and parentheses, joins over Parquet, and queries over joins.
    - "USING and NATURAL joins".
    - "Comma joins".
    - "Names in joins": qualification, ambiguity, duplicate aliases,
      `*` and `t.*`, and visibility in `ON`.
    - "Join pushdown": `WHERE` conditions filter, and prune, one input.

## Non-goals

- Join reordering and choosing the build side from statistics. Joins run
  in the order written, building on the right input. This changes no
  results, and an optimizer can add it later.
- Faster range joins (DuckDB's IEJoin, sort-merge joins). Non-equi
  conditions use the nested loop.
- `LATERAL`, semi- and anti-join syntax, and `ASOF` joins (step 9 or
  later). Subqueries in `ON` (step 4.4).
- An alias on a parenthesized join (`(a JOIN b ON ...) AS j`): a `syntax`
  error for now.
- `USING (...) AS alias` (SQL:2016 join-using alias) and `IS NOT
  DISTINCT FROM` join keys: the operator does not exist yet.
- Spilling the build side to disk (step 13) and parallel joins.

## Impact

- Code:
  - `src/sql/`: the parser gets join trees and comma lists in `FROM`
    (`ast.FromItem`), and the "JOIN is not supported yet" error goes.
  - `src/plan/binder.zig` and `bound.zig`: join scopes, `USING`/`NATURAL`
    merging, the `bound.Join` source, splitting conditions into keys and
    residual, and pushdown of `WHERE` conjuncts into inputs and inner
    joins.
  - `src/exec/`: a new `join.zig` with the hash join (build and probe)
    and the nested-loop join; `pipeline.zig` runs the build side first
    and then pushes the probe side through the join; `hash.zig` is reused
    for the build table.
- Tests:
  - New `.slt` files under `tests/slt/query-execution/`.
  - Unit tests for the hash table with duplicates across batches, output
    longer than one batch, outer-join padding and leaks.
  - Parser fuzz seeds with joins.
- Dependencies: none.
- Docs: `README.md` (SQL section), `AGENTS.md` (engine notes, labels),
  `ROADMAP.md`.
