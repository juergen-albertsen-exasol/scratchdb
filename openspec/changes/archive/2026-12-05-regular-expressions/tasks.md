## 1. Tests from the spec scenarios

- [x] 1.1 `tests/slt/query-execution/regular_expression_matching.slt` (query-execution "Regular expression matching"): scenarios "Operators and regexp_like", "Syntax", "Flags and newlines", "Invalid patterns and flags".
- [x] 1.2 `tests/slt/query-execution/regular_expression_replacement.slt` (query-execution "Regular expression replacement and extraction"): scenarios "Replacing", "Extracting and counting", "Positions and groups".
- [x] 1.3 `tests/slt/query-execution/similar_to.slt` (query-execution "SIMILAR TO"): scenarios "Standard patterns", "Escapes".
- [x] 1.4 `tests/slt/query-execution/bounded_regex_time.slt` (query-execution "Bounded regular expression matching time"): scenario "No catastrophic backtracking".
- [x] 1.5 Run `zig build slt` and confirm that the new records fail for the expected reasons before implementing.

## 2. Engine

- [x] 2.1 `src/types/regex.zig`: parser, compiler and limits (D1, D3), with unit tests for every syntax element and every error.
- [x] 2.2 Pike VM with captures, flags (D4), leftmost-first priority (D2) and the literal prefix; unit tests, also for empty loops (`(a*)*`), invalid UTF-8 and case-insensitive classes.
- [x] 2.3 `SIMILAR TO` translation (D6) with unit tests.
- [x] 2.4 A fuzz test over random patterns and texts, with seed inputs.

## 3. SQL

- [x] 3.1 Tokenizer: `~`, `~*`, `!~`, `!~*`; parser: the operators at `||`'s power, `[NOT] SIMILAR TO ... [ESCAPE ...]`, the `ast.like` kind (D5, D6), with parser tests.
- [x] 3.2 Binder: `regexp_like`, `regexp_replace`, `regexp_substr`, `regexp_extract`, `regexp_count`, `similar_to` and the operators (D5).
- [x] 3.3 `exec/eval.zig`: one regex call path with the compiled-program cache (D5).

## 4. Docs and gate

- [x] 4.1 AGENTS.md engine notes and repository layout line for `src/types/`, ARCHITECTURE.md if it lists the types module's parts, README, ROADMAP open question for `regexp_matches`.
- [x] 4.2 `zig build check`.
