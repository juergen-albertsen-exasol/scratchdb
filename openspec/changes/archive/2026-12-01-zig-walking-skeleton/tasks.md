## 1. Layout and build

- [x] 1.1 Create `src/types/`, `src/sql/`, `src/plan/`, `src/exec/`, `src/session/`, `src/cli/`, `src/slt/` with `//!` doc comments stating each directory's contents and allowed imports (design D1); list them in `AGENTS.md` "Repository layout"
- [x] 1.2 `build.zig`: build option `-Dbatch-size` (default 2048); the `scratchdb-slt` executable; a `slt` step that runs it on `tests/slt/` with an optional path filter after `--`; `test` and `check` depend on `slt`; document `zig build slt` in `AGENTS.md` (checked by `check-docs.sh`)

## 2. SQL logic test runner (design D11)

- [x] 2.1 Unit tests for the regex matcher: literals, escapes (`\[`, `\.`, `\*`), `.`, `*`, `+`, `?`, classes and ranges, groups, alternation, `^`/`$`, `(?i)`, `(?i:...)`, unanchored search, and the patterns used in `tests/slt/`
- [x] 2.2 Implement the regex matcher (`src/slt/regex.zig`)
- [x] 2.3 Unit tests for the `.slt` parser: every record kind of D11, multi-line SQL, `----` results, `onlyif`/`skipif`, `control substitution on`, comments, and an error with line number for unknown directives
- [x] 2.4 Implement the `.slt` parser (`src/slt/parser.zig`)
- [x] 2.5 Unit tests for the runner against a fake engine: value rendering (`NULL`, `(empty)`), type-letter checks, `rowsort`/`valuesort`, error matching on `Error [<category>]: <message> Hint: <hint>`, `onlyif` with several labels, unknown label fails, `$__TEST_DIR__` substitution, the waiting-per-label report
- [x] 2.6 Implement the runner and its executable (`src/slt/runner.zig`, `src/slt/main.zig`) with the label table of D11; the runner talks to the engine through a small interface so 2.5 can use a fake

## 3. SQL logic tests (tests first)

- [x] 3.1 Label every record in `tests/slt/` that needs a later feature with `onlyif <label>` (D11 table); point every `# spec:` header at `openspec/specs/`; drop references to Rust test files from comments; run `zig build slt` with all labels unsupported and check that only Z1-feature records remain
- [x] 3.2 `query-execution/queries_without_tables.slt`: update to the requirement "Execute SQL queries without tables" (all its scenarios; `7 / 2` and `7.0 / 2` corrected to `3.500000` and `3.5000000`, moved to `arithmetic.slt`; CTE scenario `onlyif cte`, `window`, `order_by`)
- [x] 3.3 `query-execution/literals_and_types.slt`: all scenarios of "Literals and their types"
- [x] 3.4 `query-execution/arithmetic.slt`: all scenarios of "Arithmetic"
- [x] 3.5 `git mv` `null_semantics.slt` to `comparison_and_null_semantics.slt`: all scenarios of "Comparison, boolean logic and NULL semantics"; the aggregate scenarios stay with `onlyif aggregates`
- [x] 3.6 `query-execution/literals_adapt.slt`: all scenarios of "Literals adapt to their context"
- [x] 3.7 `query-execution/case_and_conditionals.slt`: all scenarios of "CASE and conditional functions"
- [x] 3.8 `query-execution/casts.slt`: all scenarios of "Casts"
- [x] 3.9 `query-execution/string_functions.slt`: all scenarios of "String functions"
- [x] 3.10 `query-execution/value_text.slt`: all scenarios of "Value text"
- [x] 3.11 `query-execution/categorized_errors.slt`: all scenarios of "Categorized errors" (unterminated string, no partial result added; constraint `onlyif tables`, memory `onlyif memory_limit` and `aggregates`, `types`)
- [x] 3.12 `query-execution/result_column_names.slt`: values of "Result column names" (first scenario updated to the new spec); the grouping scenario stays with `onlyif aggregates`, `order_by`
- [x] 3.13 `query-execution/name_matching.slt`: values and errors of "Name matching"

## 4. Types (`src/types/`, design D4, D8, D9)

- [x] 4.1 Unit tests for SQL types: type names (`DECIMAL(p,s)` text), physical representation per type, numeric widening and common types (incl. `DECIMAL(20,1)` from `BIGINT` and `DECIMAL(2,1)`)
- [x] 4.2 Implement SQL types and common-type rules
- [x] 4.3 Unit tests for decimal arithmetic: result precision and scale of `+ - * / %`, rescaling, rounding half away from zero, overflow at 18/19 and 38 digits, negative values; a property test against `i256` reference arithmetic
- [x] 4.4 Implement decimal arithmetic (`i64`/`i128` with `i256` intermediates)
- [x] 4.5 Unit tests for value text: integers, decimals at their scale, doubles (shortest digits, `.0`, notation thresholds 1e-4 and 1e16, `0.0`), booleans
- [x] 4.6 Implement value text
- [x] 4.7 Unit tests for scalar casts: text to every type (whitespace, invalid text, out of range, boolean words), numeric conversions with both rounding modes, integer ↔ boolean, NULL
- [x] 4.8 Implement scalar casts

## 5. SQL front end (`src/sql/`, design D6)

- [x] 5.1 Unit tests for the tokenizer: keywords in any case, identifiers and quoted names, integer/decimal/exponent literals, strings with `''`, operators incl. `//`, `||`, `::`, `!=`, comments, spans, unterminated string and invalid UTF-8 as `syntax` errors
- [x] 5.2 Implement the tokenizer
- [x] 5.3 Unit tests for the statement splitter (`;` in strings, quoted names and comments; empty statements)
- [x] 5.4 Implement the statement splitter
- [x] 5.5 Unit tests for the parser: `SELECT` forms, `VALUES`, derived tables with and without aliases and column lists, `WHERE`, every operator and the precedence of the spec, `CASE` forms, `CAST`/`::` with every type name, function calls, `syntax` errors with positions
- [x] 5.6 Implement the AST and parser
- [x] 5.7 Fuzz tests (`std.testing.fuzz`) for tokenizer and parser: no panics or leaks on arbitrary input

## 6. Binder (`src/plan/`, design D7)

- [x] 6.1 Unit tests for binding: scopes of derived tables, `*` and `t.*`, case-insensitive matching with exact-spelling preference, ambiguous names, unknown column/table/function/type, column alias lists, `VALUES` column types, untyped literals in every context, type errors with both type names and `CAST` hint, output column names (text as written, whitespace collapsed, suffixes)
- [x] 6.2 Implement bound expressions, plan nodes and the binder

## 7. Execution (`src/exec/`, design D3, D4, D8)

- [x] 7.1 Unit tests for vectors and batches: validity bitmaps, flat and constant vectors, string views inline and in buffers, selection vectors
- [x] 7.2 Implement vectors and batches
- [x] 7.3 Unit tests for kernels: arithmetic per type pair with NULLs, overflow and division-by-zero errors naming the expression, comparisons, three-valued logic, `||`, casts, `CASE`, `coalesce`, `nullif`, `upper`/`lower`/`length`, `typeof`
- [x] 7.4 Implement kernels and the expression evaluator
- [x] 7.5 Unit tests for pipelines: `VALUES` source over more than one batch (> 2,048 rows), single-row source, filter with selection vectors, projection, result sink copying string data; no partial result on error
- [x] 7.6 Implement pipelines, operators and the planner from bound plans to pipelines

## 8. Session layer (`src/session/`, design D2, D5)

- [x] 8.1 Tests: `Database`/`Session` execute a script and return results with names and types; errors carry category, message, hint; out of memory becomes `resources` (failing allocator); statement memory is freed (accounting allocator back to the result's size, no leaks); "Result column names" and "Name matching" scenarios that assert names ("Empty result keeps its columns" type `BIGINT` too)
- [x] 8.2 Implement the accounting allocator, `Database`, `Session`, `Result`, diagnostics; export them from `src/root.zig`
- [x] 8.3 Enable the runner: `zig build slt` passes for every record without a pending label

## 9. CLI (`src/cli/`, design D10)

- [x] 9.1 In-process tests for `cli.run` covering every `cli-shell` scenario: version, help, unknown option, unknown format, `-c`, several statements, semicolons in strings and comments, stdin, empty input, error stops execution, table/CSV/JSON output (exact text), error output with hint
- [x] 9.2 Implement argument parsing, the output formats and `cli.run`; `src/main.zig` calls it
- [x] 9.3 `build.zig`: run-the-binary checks in `zig build test` for `--version`, SQL from stdin (exit 0) and an error (exit 1)
- [x] 9.4 Test for "Same result through library and CLI" (`Session` API and `cli.run -c ... --format csv` give the same column and value)

## 10. Release build mode (design D12)

- [x] 10.1 Add a kernel benchmark (`zig build bench`, arithmetic and filter over about 10 million values) and measure its speed in `small`, `safe` and `fast`. Binary sizes are not measured: the project owner checks them (decision 2026-12-01)
- [x] 10.2 Record the speed measurements in D12; the release-mode decision stays open in `ROADMAP.md` for the owner's size check

## 11. Docs and roadmap

- [x] 11.1 `AGENTS.md`: "Engine notes" (statement flow: split → tokenize → parse → bind → pipeline → result; pitfalls found), "Building and testing" (SLT runner, labels, `zig build slt`), remove the walking-skeleton placeholders
- [x] 11.2 `README.md`: usage of `-c`, stdin, `--format`, and the dialect highlights (exact decimals, `/` vs `//`, literal adaptation, case-insensitive names)
- [x] 11.3 `ROADMAP.md`: Z1 in progress with a link to this change; when archiving, done with the archive link and Z1b next; remove the Z1-only rows from "Decided, not yet in a change" (now in this design and the specs)

## 12. Verification

- [x] 12.1 `openspec validate zig-walking-skeleton --strict` passes
- [x] 12.2 `zig build check` passes (docs, fmt, unit tests, SLT runner with no failing record, openspec validate)
- [x] 12.3 (Dropped: binary sizes and dist builds are the owner's spot checks, not part of the change.)
