## 1. Tests from the spec scenarios

- [x] 1.1 `tests/slt/query-execution/distinct_on.slt` (query-execution "DISTINCT ON"). Scenarios: "The first row per key in ORDER BY order", "ORDER BY need not start with the keys", "Positions, aliases, expressions and keys outside the select list", "Without ORDER BY one row per key" (`rowsort`), "LIMIT and OFFSET count the remaining rows", "After aggregation and window functions", "Invalid DISTINCT ON". Also cover:
  - NaN and -0.0/0.0 keys as one key;
  - a `DISTINCT ON` over `testdata/many_rows.parquet` with more rows than a batch;
  - a `LIST` key failing with `type`.
- [x] 1.2 `tests/slt/query-execution/qualify.slt` (query-execution "QUALIFY"). Scenarios: "The first row per partition", "Through a select-list alias and a named window", "Window functions only in QUALIFY, with other conditions", "A NULL condition drops the row", "QUALIFY in a grouped query", "DISTINCT, ORDER BY and LIMIT come after QUALIFY", "QUALIFY without FROM", "Invalid QUALIFY". Also `QUALIFY` together with `DISTINCT ON`.
- [x] 1.3 `tests/slt/query-execution/select_star_exclude_replace.slt` (query-execution "SELECT * EXCLUDE and REPLACE"). Scenarios: "Excluding columns", "Excluding a name that several columns have", "Replacing columns" (with `typeof` for the `VARCHAR` column), "Replacing a name that several columns have", "ORDER BY and GROUP BY ALL see the output columns", "Invalid EXCLUDE and REPLACE", "Excluding every star column next to other items", "The words stay names". Also cover:
  - `EXCLUDE` and `REPLACE` over a Parquet file;
  - a `REPLACE` with an aggregate under `GROUP BY`.
- [x] 1.4 `tests/slt/query-execution/row_selection_in_subqueries.slt` (query-execution "Row selection conveniences in subqueries"). Scenarios: "DISTINCT ON in a correlated subquery", "QUALIFY in a LATERAL input and with an outer reference", "EXCLUDE and REPLACE over a CTE, DISTINCT ON in a set operation".
- [x] 1.5 `tests/slt/query-execution/misplaced_window_functions.slt`: add "Window functions inside a window function in QUALIFY" (query-execution "Misplaced window functions").
- [x] 1.6 Port the `DISTINCT ON` cases of PostgreSQL's `src/test/regress/sql/select_distinct_on.sql` that use no tables (or that can use `VALUES` tables) into `tests/slt/query-execution/ported_distinct_on.slt`.
  - Check each case against PostgreSQL 18 and DuckDB 2.0.1 locally, and put its source in a comment.
  - Adapt each case to the decided deviations: NULLs last for `DESC`, and any `ORDER BY` allowed. PostgreSQL's "must match initial ORDER BY" errors become successful queries with DuckDB's result.
- [x] 1.7 Run `zig build slt` and confirm that the new records fail for the expected reasons before implementing.

## 2. Parser

- [x] 2.1 `ast.zig` (design D1):
  - `Select.distinct_on` and `Select.qualify`;
  - `SelectItem.star` and `qualified_star` as structs with `exclude` (`ColumnName`) and `replace` (`Replacement`) lists.
- [x] 2.2 `parser.zig` (design D1):
  - `DISTINCT ON (...)`, with `()` as a `syntax` error;
  - `QUALIFY` after `WINDOW`; remove `later_clauses` and its "not supported yet" check;
  - `EXCLUDE`/`REPLACE` after `*` and `t.*`, with or without parentheses, `AS` required in `REPLACE`.
- [x] 2.3 Parser unit tests and fuzz seeds:
  - spans of the new nodes;
  - `exclude`/`replace` as aliases and column names, and `replace(...)` as a function;
  - `QUALIFY` before `HAVING`/`WINDOW` failing;
  - replace the "QUALIFY is not supported yet" test;
  - add the new forms to the parser fuzz seeds.

## 3. Binder

- [x] 3.1 Star expansion with `EXCLUDE`/`REPLACE` (design D2):
  - name matching (exact spelling first; qualified names; every column with the name);
  - the errors for unknown, twice, both lists, and an empty select list;
  - replacements bound as select items, named after the column;
  - `outerStar` stars included.
  - Binder unit tests for column names and types.
- [x] 3.2 Split the per-key resolution out of `orderBy` into a helper that takes the clause name. Bind `DISTINCT ON` keys into `bound.Query.distinct_on`, hidden keys appended, lists refused (design D3). Binder unit test: `distinct_on` indexes and `hidden` counts for positions, names, expressions, and expressions shared with `ORDER BY`.
- [x] 3.3 Bind `QUALIFY` into `bound.Query.qualify` (design D5):
  - alias scope, aggregates and windows collected;
  - `BOOLEAN` check;
  - the "needs a window function" check after `ORDER BY`;
  - rewritten by `grouped` and by `assembleWindow` (extra expressions parameter).
- [x] 3.4 Walkers (design D6):
  - `qualify` in `decorrelate`'s `mapExpr`, `usedParams`, `correlated` and `remap`, and wherever `having` is walked (grep `\.having`);
  - `distinct_on` shifted, with the domain columns prepended, in decorrelation;
  - a decorrelation unit test for a level with `distinct_on` and `qualify`.

## 4. Execution

- [x] 4.1 `exec/distinct.zig`: key column indexes and an output `width` (design D4). Unit tests:
  - keys that are not the leading columns;
  - a width that drops trailing columns;
  - today's `SELECT DISTINCT` behavior unchanged.
- [x] 4.2 `exec/sort.zig`: an output width parameter (default: the output columns), so `DISTINCT ON` gets its hidden keys in sorted order. Unit test of both widths.
- [x] 4.3 `exec/pipeline.zig` (design D4, D5):
  - `DISTINCT ON` placed after the sort when there is `ORDER BY` (top-N off), and in place of distinct without it;
  - `post.filter = q.qualify`;
  - update the module's `//!` pipeline diagram.

## 5. Docs

- [x] 5.1 `AGENTS.md` "Engine notes":
  - parsing of `DISTINCT ON`, `QUALIFY` and the star modifiers;
  - `Query.distinct_on` and `Query.qualify`;
  - the star expansion rules;
  - `DISTINCT ON` after the sort, and `QUALIFY` as the post-window stage's filter.
- [x] 5.2 `ARCHITECTURE.md`: the level's operator chain (`DISTINCT ON` after the sort, `QUALIFY` after the window), and how a statement runs.
- [x] 5.3 `README.md`: `DISTINCT ON`, `QUALIFY`, `SELECT * EXCLUDE/REPLACE`.
- [x] 5.4 `ROADMAP.md`:
  - step 6.5 is `in progress` with a link to this change (done at proposal);
  - remove the step 6.5 row from the "Decided" table when archiving, since its decisions live in this change.
  - Record whatever the implementation changed or revealed in this change's `design.md`.

## 6. Verification

- [x] 6.1 `zig build check` passes.
- [x] 6.2 `openspec validate row-selection-conveniences --strict` passes.
