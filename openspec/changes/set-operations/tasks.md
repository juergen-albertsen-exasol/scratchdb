## 1. Tests from the spec scenarios

- [ ] 1.1 `tests/slt/query-execution/set_operations.slt`: "UNION removes duplicates and keeps one NULL", "UNION ALL keeps every row", "UNION DISTINCT is UNION", "INTERSECT and INTERSECT ALL", "EXCEPT and EXCEPT ALL", "Rows of several columns", "Empty inputs", "Parquet inputs", "MINUS is not EXCEPT" (query-execution "Set operations"); also NaN and -0.0 rows as one row in `UNION`, `INTERSECT` and `EXCEPT`
- [ ] 1.2 `tests/slt/query-execution/set_operation_precedence.slt`: "INTERSECT before UNION", "UNION and EXCEPT from left to right", "Parenthesized operands with their own ORDER BY and LIMIT", "A parenthesized query as a statement", "WITH applies to every operand", "An operand with ORDER BY needs parentheses", "A first operand in parentheses inside FROM" (query-execution "Set operation precedence and parentheses")
- [ ] 1.3 `tests/slt/query-execution/set_operation_columns.slt`: "Different numbers of columns", "Names come from the first operand", "Types widen to a common type", "Literals adapt to the other side", "Types without a common type", "List columns" (query-execution "Set operation columns and types")
- [ ] 1.4 `tests/slt/query-execution/set_operation_order_by.slt`: "Names, positions and expressions", "Names match case-insensitively", "Names that are no result column", "Aggregates in ORDER BY of a set operation", "LIMIT and OFFSET apply to the whole result" (query-execution "ORDER BY and LIMIT on set operations"); also `ORDER BY CAST(a AS VARCHAR)` on a `UNION` of `0.0` and `-0.0` returns one row (design D6)
- [ ] 1.5 `tests/slt/query-execution/union_by_name.slt`: "Columns matched by name", "Names match case-insensitively and keep the left spelling", "Without ALL duplicates are removed", "Chains and types", "Duplicate names in one input", "BY NAME only after UNION" (query-execution "UNION BY NAME")
- [ ] 1.6 `tests/slt/query-execution/set_operations_in_subqueries.slt`: "Derived tables, CTEs and uncorrelated subqueries", "Correlated operands", "Correlated INTERSECT ALL and EXCEPT", "LATERAL input with a set operation" (query-execution "Set operations in subqueries")
- [ ] 1.7 Port cases without tables from PostgreSQL's `src/test/regress/sql/union.sql` into `tests/slt/query-execution/ported_set_operations.slt`, each checked against PostgreSQL 18 and DuckDB 2.0.1 locally, with its source in a comment; adapt to the decided deviations (`ORDER BY` expressions)
- [ ] 1.8 Run `zig build slt` and confirm the new records fail for the expected reasons before implementing

## 2. Parser

- [ ] 2.1 `ast.zig`: `SetOp`, `SetOperation`, `Body.set_operation` and `Body.query` (design D1)
- [ ] 2.2 `parser.zig`: `setExpression` with precedence climbing, `ALL`/`DISTINCT`, `BY NAME` only after `UNION`, parenthesized operands and statements, collapsing `((q))`; the "cannot follow ORDER BY ..." message in `unexpected`; `later_clauses` without the three words (design D2)
- [ ] 2.3 Parser unit tests: precedence and associativity (tree shape), parentheses, `UNION DISTINCT`, `BY NAME` errors, the parentheses message, `SELECT 1 MINUS SELECT 2`; replace the two "UNION is not supported yet" tests; add set-operation inputs to the parser fuzz seeds

## 3. Binder

- [ ] 3.1 `bound.zig`: `SetOperation` and `Source.set_operation`; every switch over `Source` handles it (design D3)
- [ ] 3.2 `Binder.setOperation`: operands bound as queries, column count check, `unify` per column and `coerce` into the operands' projections, names from the left, `distinct = !all`, list refusal except for `UNION ALL`; `Body.query` with and without outer clauses (design D3, D4)
- [ ] 3.3 `Binder.keep_untyped` for an operand's select list; binder unit test that no bound query has an untyped projection (design D4)
- [ ] 3.4 `UNION BY NAME`: matching, duplicate-name error, NULL-filled levels (design D5)
- [ ] 3.5 `ORDER BY` over the result columns with the set-operation message, aggregates and window functions forbidden (design D6)

## 4. Execution

- [ ] 4.1 `exec/distinct.zig`: key width (only visible columns decide, hidden ones carried); unit test (design D6)
- [ ] 4.2 `pipeline.zig`: `UNION ALL` runs both operands into the level, `stop` ends both (design D7)
- [ ] 4.3 `exec/setop.zig`: build side with counts, probe per the table of design D7, empty build side; unit tests over more rows than `batch_size`, NULL keys and every mode
- [ ] 4.4 `plan/decorrelate.zig`: `set_operation` in the level rewrite, `correlated`, `usedParams`, `remap` (design D8)

## 5. Docs

- [ ] 5.1 `AGENTS.md` "Engine notes": the set-operation body and its parsing, the `set_operation` source and level, `keep_untyped`, the `SetOp` operator, distinct's key width
- [ ] 5.2 `ARCHITECTURE.md`: the new operator in the pipeline and module table (`exec/setop.zig`), how a statement runs; `src/exec/` line under "Repository layout" in `AGENTS.md`
- [ ] 5.3 `README.md`: set operations and `UNION BY NAME`
- [ ] 5.4 `ROADMAP.md`: step 6.3 `in progress` with a link to this change; record in this change's `design.md` whatever implementation changed or revealed (spec corrections, pitfalls)

## 6. Verification

- [ ] 6.1 `zig build check` passes
- [ ] 6.2 `openspec validate set-operations --strict` passes
