## 1. Tests from the spec scenarios

- [ ] 1.1 `tests/slt/query-execution/string_functions.slt`: replace "Only ASCII letters change case" by "Non-ASCII letters change case"; add "Case mapping may change the byte length" (query-execution "String functions")
- [ ] 1.2 `tests/slt/query-execution/like.slt`: "Wildcards", "An underscore matches one character, not one byte", "NOT LIKE and NULL", "Backslash escapes by default", "ESCAPE names another escape character or none", "Pattern ending in the escape character", "ESCAPE longer than one character", "ILIKE ignores case", "Patterns from columns", "Precedence", "LIKE needs text", "LIKE in a WHERE clause" (query-execution "LIKE and ILIKE")
- [ ] 1.3 `tests/slt/query-execution/substrings.slt`: "Both spellings of substring", "Positions outside the string", "Negative substring length", "NULL arguments of substring", "left and right", "overlay", "split_part", "Argument types of substring functions" (query-execution "Substrings")
- [ ] 1.4 `tests/slt/query-execution/searching_strings.slt`: "Positions", "Prefixes, suffixes and containment" (query-execution "Searching strings")
- [ ] 1.5 `tests/slt/query-execution/trimming_and_padding.slt`: "trim forms", "btrim, ltrim and rtrim", "Padding", "repeat", "Results that are too long" (query-execution "Trimming and padding")
- [ ] 1.6 `tests/slt/query-execution/building_strings.slt`: "concat and concat_ws", "concat needs arguments", "replace and translate", "reverse and initcap" (query-execution "Building and changing strings")
- [ ] 1.7 `tests/slt/query-execution/character_codes.slt`: "Character codes", "Invalid code points", "Lengths in characters and bytes" (query-execution "Character codes and lengths")
- [ ] 1.8 `tests/slt/parquet-reader/pruning.slt`: "LIKE with a literal prefix skips a row group", "Other pattern conditions read every row group" (parquet-reader "Row-group pruning")
- [ ] 1.9 Port cases from PostgreSQL's `strings` regression test (`LIKE`/`ILIKE` and the functions of this change) and DuckDB's `test/sql/function/string/` into `tests/slt/query-execution/ported_strings.slt`, adapted to the decided deviations (design D9), each with its source in a comment
- [ ] 1.10 Run `zig build slt` and confirm the new records fail for the expected reasons before implementing

## 2. Unicode case table

- [ ] 2.1 `scripts/unicode.py`: download `UnicodeData.txt` 17.0.0, check the pinned SHA-256, write `src/types/unicode_case.zig` (ranges with delta and stride, design D4); `zig build unicode` step in `build.zig`; run it and commit the generated file
- [ ] 2.2 `src/types/case.zig`: `upper`, `lower` per code point (ASCII fast path, binary search), `mapString` (measure, then allocate once); unit tests: spot checks from the spec (`é`, `İ`, `ǅ`, `ß`, `ı`), every ASCII letter, invalid UTF-8 bytes kept
- [ ] 2.3 `upper`/`lower` in `exec/eval.zig` through `case.mapString` (design D8)

## 3. LIKE

- [ ] 3.1 Parser: `LIKE`/`ILIKE`/`NOT LIKE`/`NOT ILIKE` at `bp_between`, optional `ESCAPE`, the `like` AST node; parser unit tests for precedence and `ESCAPE`; extend the parser fuzz seeds with `LIKE` inputs (design D1)
- [ ] 3.2 `src/types/like.zig`: pattern compiler (escape rules, segments, fast paths) and matcher, `ILIKE` lowering; unit tests per spec rule, and a test comparing the matcher with a naive recursive matcher on generated strings and patterns; fuzz test of the compiler and matcher with seed patterns (design D3)
- [ ] 3.3 Binder: `.like` bound node, operand/pattern/escape type checks and NULL folding; binder unit tests for the `type` errors (design D2)
- [ ] 3.4 Evaluator: `.like` per batch (constant pattern compiled once per batch, else per row), errors as `execution` diagnostics (design D3)
- [ ] 3.5 `exec/prune.zig`: literal prefix of a constant pattern, `succ`, the `=` case; unit tests for prefix extraction with escapes and for bytes `0xFF` (design D6)

## 4. String functions

- [ ] 4.1 Parser: call forms of `substring`, `position`, `trim`, `overlay`; `left(`/`right(` as calls; parser unit tests for every row of the table in design D1, and that `left join` still parses
- [ ] 4.2 Binder: signature table (text, int, any), aliases, count and type errors with the function's name; `functions.scalar_names` with every new name; binder unit tests (design D2)
- [ ] 4.3 `src/types/strings.zig`: substrings (`substring`, `left`, `right`, `overlay`, `split_part`) with unit tests (design D5)
- [ ] 4.4 `strings.zig`: searching (`strpos`, `starts_with`, `ends_with`, `contains`) with unit tests
- [ ] 4.5 `strings.zig`: trimming and padding (`btrim`, `ltrim`, `rtrim`, `lpad`, `rpad`, `repeat`) with the 1 GiB check before allocating; unit tests
- [ ] 4.6 `strings.zig`: building and changing (`concat`, `concat_ws`, `replace`, `translate`, `reverse`, `initcap`) with unit tests (design D7)
- [ ] 4.7 `strings.zig`: `ascii`, `chr`, `octet_length`; `char_length`/`character_length` as `length`; unit tests
- [ ] 4.8 Evaluator: dispatch of every function in `eval.call`, NULL handling, error mapping to `execution` with the spec's message fragments (design D5)
- [ ] 4.9 Run TPC-H queries 2, 9, 13, 14, 16, 20 and 22 over DuckDB-generated Parquet at SF 0.01 and compare with DuckDB 2.0.1 by hand; record the result in this change's `design.md`

## 5. Docs

- [ ] 5.1 `AGENTS.md`: "Engine notes" (the `like` node and matcher, the call-form rewrites, the case table, string results as slices of their arguments); "Building and testing": `zig build unicode` and its prerequisites (uv, network)
- [ ] 5.2 `ARCHITECTURE.md`: types (case table, strings, matcher), pruning (`LIKE` prefixes); `src/types/` line under "Repository layout" if its scope text changes
- [ ] 5.3 `README.md`: `LIKE`/`ILIKE` and the string functions
- [ ] 5.4 `ROADMAP.md`: step 6.1 `in progress` with a link to this change when proposed; record in this change's `design.md` whatever implementation changed or revealed (spec corrections, pitfalls)

## 6. Verification

- [ ] 6.1 `zig build check` passes
- [ ] 6.2 `openspec validate like-and-string-functions --strict` passes
