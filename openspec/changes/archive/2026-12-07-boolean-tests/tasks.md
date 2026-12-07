## 1. Tests from the spec scenarios

- [x] 1.1 `tests/slt/query-execution/boolean_tests.slt` (`# spec: openspec/specs/query-execution/spec.md — Boolean tests`), one record group per scenario: "Truth table over true, false and NULL", "IS NOT TRUE keeps the rows a condition does not keep", "Boolean tests bind tighter than NOT and looser than comparisons", "NULL and quoted literals as operands", "A quoted literal that is no BOOLEAN", "An operand of another type" (both queries, plus `DATE` and a list operand), "The word after IS is no expression" (also `true IS 1`, `true IS DISTINCT FROM false`), "Column names of boolean tests" (via a derived table selecting the column by its name). Also: an empty input (`WHERE false`) gives no rows; `x IS NULL IS FALSE` chains; `unknown` as a column name (`SELECT unknown IS UNKNOWN FROM (VALUES (NULL::BOOLEAN)) AS t(unknown)`); a test in `GROUP BY` matched by the select list; a test inside a correlated subquery's `WHERE` and in an aggregate's `FILTER`; cases ported from PostgreSQL's `src/test/regress/sql/boolean.sql` (the `IS [NOT] TRUE/FALSE/UNKNOWN` queries over a table of true, false and NULL).
- [x] 1.2 Parser unit tests in `src/sql/parser.zig`: the four words with and without `NOT`, spans ending at the word, chaining, `IS (TRUE)` and `IS 1` as syntax errors; fuzz seed inputs `x IS NOT UNKNOWN`, `a = b IS TRUE`.

## 2. Implementation

- [x] 2.1 `src/sql/ast.zig` and `src/sql/parser.zig`: `IsTest` and the `test` field of `is_null` (D1).
- [x] 2.2 `src/plan/binder.zig`: operand check and the rewrite (D2, D3).
- [x] 2.3 `tests/iceberg/tool.zig`: write the delete as `WHERE (cond) IS NOT TRUE`; `zig build conformance -- iceberg` still passes.

## 3. Docs and verification

- [x] 3.1 `AGENTS.md` "Engine notes": the `IS` tests in the parser and their rewrite in the binder.
- [x] 3.2 `zig build check` passes and `openspec validate boolean-tests --strict` passes.
