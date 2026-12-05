## 1. Tests from the spec scenarios

- [x] 1.1 `tests/slt/query-execution/grouping_sets.slt`: "Equal keys through different aliases and positions", "An expression key belongs to the first equal select-list item", "Other expressions see a value while an equal key is in the set", "Equal keys from different aliases under a plain GROUP BY" (query-execution "Grouping sets"). Also: NULL in the data next to subtotal NULLs with repeated keys (`VALUES (1), (NULL)` under `ROLLUP (a2, a1)`), a window function over a repeated key (`rank() OVER (ORDER BY g)` under `ROLLUP (a1, a2)`), and a correlated scalar subquery that references the repeated `g`
- [x] 1.2 `tests/slt/query-execution/grouping_function.slt`: "grouping() of an expression that is several keys" (query-execution "grouping()")
- [x] 1.3 `tests/slt/query-execution/ported_grouping_sets.slt`: port `groupingsets.sql:152` (`group by alias1, rollup(alias2)`, with `VALUES (1), (2), (3)` for `generate_series(1,3)`, `rowsort`), checked against PostgreSQL 18 and DuckDB 2.0.1
- [x] 1.4 Run `zig build slt -- grouping` and confirm that the new records fail for the expected reasons (repeated keys never NULL) and that the existing ones pass

## 2. Binder

- [x] 2.1 `Alias` gets the index of the projection it names, set where `select` appends aliases (design D1)
- [x] 2.2 `groupKey` returns the key's select-list item (position, alias, or first `sameExpr` visible projection) along with the bound expression; `itemKeys` deduplicates by item, else by `sameExpr` among keys without an item; `Grouping.item_keys` maps visible projections to key indexes (design D1)
- [x] 2.3 `groupBy`: without grouping sets (both plain return paths) deduplicate the keys by `sameExpr` and return empty `item_keys`, as before (design D3)
- [x] 2.4 Grouped rewrite: projections with an item key become that key's column; `grouped` maps a part equal to several keys to `coalesce` of their columns in key order, one key to its column (design D2)
- [x] 2.5 Binder unit tests: keys and `item_keys` of `GROUP BY a1, ROLLUP (a2)`, `GROUP BY 1, ROLLUP (2)`, `GROUP BY g, ROLLUP (a2)`, `GROUP BY a1, ROLLUP (g)` and plain `GROUP BY a1, a2`; the `coalesce` shape of a non-key `g * 10`

## 3. Execution

- [x] 3.1 `exec/aggregate.zig`: `grouping_keys` per argument holds every key index `sameExpr` to it; the bit is 1 only when none is in the set; allocation and `deinit` updated (design D4)

## 4. Docs

- [x] 4.1 `AGENTS.md` "Engine notes" step 3: keys per select-list item under grouping sets, `Grouping.item_keys`, and the `coalesce` of equal keys in the grouped rewrite
- [x] 4.2 `ROADMAP.md`: remove the "Equal `GROUP BY` keys" row from the "Decided" table when archiving (the spec now holds it)

## 5. Verification

- [x] 5.1 `openspec validate grouping-keys-per-item --strict` passes
- [x] 5.2 `zig build check` passes
