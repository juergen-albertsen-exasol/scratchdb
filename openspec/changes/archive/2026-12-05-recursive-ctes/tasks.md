## 1. Tests from the spec scenarios

- [x] 1.1 `tests/slt/query-execution/recursive_ctes.slt` (query-execution "Recursive CTEs"). Scenarios:
  - "Counting up";
  - "A path built per row, names from the starting part";
  - "UNION ends cycles in graph data";
  - "UNION compares NULL as equal";
  - "An empty starting part";
  - "Over a Parquet file";
  - "Parenthesized parts with ORDER BY and LIMIT per run";
  - "Referenced several times, materialized or not";
  - "Recursive and plain CTEs in one list";
  - "WITH RECURSIVE without a recursive CTE";
  - "Inside a subquery and a derived table";
  - "Invalid forms";
  - "ORDER BY and LIMIT on the whole recursive query";
  - "Correlated recursive CTE";
  - "The word stays a name".

  Also cover:
  - `WITH recursive AS (SELECT 1 AS x) SELECT * FROM recursive` (a CTE named `recursive`);
  - a recursion over more rows than a batch (e.g. each run doubling until 5,000 rows, `count(*)` checked);
  - `UNION` over list columns failing with `type`, `UNION ALL` over them working.
- [x] 1.2 `tests/slt/query-execution/recursive_references.slt` (query-execution "Recursive references"). Scenarios:
  - "Two references in one run";
  - "Two recursive branches in parentheses";
  - "Aggregates, window functions and outer joins over the previous run";
  - "Derived tables, LATERAL inputs and inner CTEs";
  - "Subqueries that do not read the CTE";
  - "A reference inside a subquery".

  Also a correlated subquery over the previous run's column (`WHERE EXISTS (SELECT 1 FROM ... WHERE y = t.n)`).
- [x] 1.3 `tests/slt/query-execution/recursive_cte_types.slt` (query-execution "Recursive CTE column types"). Scenarios:
  - "Integer and date columns";
  - "A decimal counter does not overflow its literal's precision";
  - "NULL, strings and an untyped literal in the recursive part";
  - "A value out of the column's range";
  - "Types that do not convert".

  Also:
  - `REAL` into `DOUBLE`;
  - a smaller decimal scale into a larger one (`SELECT 1.00 UNION ALL SELECT n + 0.5 ...`, typeof `DECIMAL(38,2)`).
- [x] 1.4 `tests/slt/query-execution/runaway_recursion.slt` (query-execution "Runaway recursion"). Scenarios:
  - "The limit";
  - "No stopping condition";
  - "LIMIT and EXISTS stop the recursion" (the `LIMIT` case with `rowsort`);
  - "A materialized recursive CTE runs to its end".

  Time the 1,000,000-run records in a debug build. If they take more than a few seconds, follow design "Risks": cheaper records, and a unit test with a lowered limit (task 4.4).
- [x] 1.5 `tests/slt/query-execution/common_table_expressions.slt`: replace the `WITH RECURSIVE ... syntax` record with the forward-reference error under `RECURSIVE` (query-execution "Common table expressions", scenario "CTE errors").
- [x] 1.6 Port the recursive cases of PostgreSQL's `src/test/regress/sql/with.sql` that need no tables, or that work with `VALUES` tables, into `tests/slt/query-execution/ported_recursive_ctes.slt`:
  - check each against PostgreSQL 18 and DuckDB 2.0.1 locally, and put its source in a comment;
  - adapt them to the decided deviations: several references, aggregates and outer joins work as in DuckDB; type mismatches follow "Recursive CTE column types";
  - leave out `SEARCH`/`CYCLE` cases.
- [x] 1.7 Run `zig build slt` and confirm that the new records fail for the expected reasons before implementing.

## 2. Parser

- [x] 2.1 `ast.Query.recursive`; `Parser.withClause` reads `RECURSIVE` when a name follows it, and drops the "not supported yet" error (design D1).
- [x] 2.2 Parser unit tests and fuzz seeds:
  - `WITH RECURSIVE` sets the flag;
  - `WITH recursive AS (...)` and `WITH recursive(x) AS (...)` define a CTE named `recursive`;
  - replace the "not supported yet" test;
  - add `WITH RECURSIVE` forms to the parser fuzz seeds.

## 3. Binder

- [x] 3.1 `bound.Recursive`, `Source.recursive` and `Source.working` (design D2). Add both kinds to every switch over `bound.Source` in `plan/` (design D6; grep `\.cte =>` and `.domain`):
  - `.working` is a leaf;
  - `.recursive` visits both parts;
  - a domain rewrite of `.recursive` is an `internal` error.
- [x] 3.2 Split `setOperation` into binding the operands and `combineSetOperation` (no behavior change; the existing set-operation SLT files pass).
- [x] 3.3 `CteEntry.state` and `withClause` under `RECURSIVE` (design D3): the states and their errors in `tableRef`; the candidate path; the ordinary-`UNION` fallback; the outer-query check; the slot ranges. Binder unit tests:
  - a recursive CTE's plan shape (level over `.recursive`, `.working` in the step, slot ranges);
  - a `UNION` without a self-reference typed as today;
  - each error state.
- [x] 3.4 Column types (design D4): the starting part's types with `DECIMAL(38,s)`, `recursiveConversion`, and the `type` error with its hint. Binder unit test of `recursiveConversion` over the type families.
- [x] 3.5 `Binder.open_recursions` and the `readsWorking` check after a subquery is bound (design D3). Binder unit test: direct and indirect (through an inner CTE) references refused; a recursive CTE inside a subquery accepted.

## 4. Execution

- [x] 4.1 Move `subquery.Buffer`'s batch copy into a helper shared with `Rounds` (no behavior change).
- [x] 4.2 `Runner.working` per CTE slot, `Runner.resetSlots` over CTE buffer and kept-build ranges, and the `.working` source in `pipeline.runQuery` (design D5).
- [x] 4.3 `runRecursive` with `Rounds` (two alternating arenas over the session allocator), `Distinct` for `UNION`, `stop` handling, the limit check and its message (design D5). Restore the previous working table on exit, also on errors.
- [x] 4.4 `pipeline.Env.recursion_limit` (default 1,000,000). Unit tests in `exec/`:
  - with the limit lowered to 1,000, counting to 1,000 succeeds and to 1,001 fails;
  - an inner materialized CTE and a `LATERAL` build side inside the recursive part are refilled every run (`Runner.runs`/`kept_fills` counts);
  - no leaks under `std.testing.allocator`, also when the limit fails.
- [x] 4.5 Update `exec/pipeline.zig`'s `//!` doc comment: the recursive source and its loop.

## 5. Docs

- [x] 5.1 `AGENTS.md` "Engine notes":
  - `WITH RECURSIVE` parsing;
  - `CteEntry.state`, the candidate path and `open_recursions`;
  - the recursive types;
  - `Source.recursive`/`working`;
  - `runRecursive`, the slot resets and the limit.
- [x] 5.2 `ARCHITECTURE.md`: how a statement runs (the recursive CTE loop), and the part of "Where the planned parts attach" this step touches.
- [x] 5.3 `README.md`: `WITH RECURSIVE` with an example.
- [x] 5.4 `ROADMAP.md`:
  - step 6.6 `in progress` with a link to this change (at proposal);
  - when archiving, remove the step 6.6 row from the "Decided" table, since its decisions live in this change;
  - the two open questions stay.
- [x] 5.5 Record in this `design.md` whatever the implementation changed or revealed.

## 6. Verification

- [x] 6.1 `zig build check` passes.
- [x] 6.2 `openspec validate recursive-ctes --strict` passes.
