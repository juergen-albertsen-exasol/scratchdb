## Context

The Zig branch starts from a scaffold (`build.zig`, a binary that prints its
version). The Rust version's behavior is the target (`openspec/reference/`),
but Z1 deliberately deviates from it where the SQL dialect decisions in
`ROADMAP.md` say so (exact decimals, non-truncating division, 64-bit integer
arithmetic, literal adaptation, case-insensitive names). Goals that shape the
design (`AGENTS.md` "Goals"): speed, a small binary, ease of use of the SQL
dialect; everything database-related is our own code. Z1 uses only Zig's
standard library.

## Goals / Non-Goals

**Goals:**
- An end-to-end path (SQL text → tokens → AST → bound plan → push pipeline →
  result → CLI/SLT) whose shape later steps extend rather than replace: the
  vector layout, the pipeline model, the error model and the session API.
- The Z1 dialect rules implemented exactly as specified, including the
  numeric rules (decimal scales, overflow, rounding) that are hard to change
  later.
- A SQL logic test runner that runs every `.slt` file from day one, with
  `onlyif` labels marking what is not built yet.
- The release build mode decided by measurement.

**Non-Goals:**
- Parallelism, an optimizer, spilling, a memory limit (memory is counted,
  not limited).
- Performance tuning beyond choosing the right layout and kernel shape;
  benchmarks come with step 5.
- Anything listed under the proposal's non-goals.

## Decisions

### D1. Source layout

| Directory | Contents | May import |
|---|---|---|
| `src/types/` | SQL types and their physical representation, decimal arithmetic (scale rules, rounding, overflow), value text, scalar casts | std |
| `src/sql/` | tokenizer (with byte spans), statement splitter, AST, recursive-descent parser | std |
| `src/plan/` | binder: name resolution, type checking and coercion, output column names; bound expressions and plan nodes | `types`, `sql` |
| `src/exec/` | vectors and batches, kernels, expression evaluator, pipelines and operators | `types`, `plan` |
| `src/session/` | `Database`, `Session`, `Result`, error categories and diagnostics, accounting allocator | all of the above |
| `src/cli/` | argument parsing, output formats (table, CSV, JSON), the `run` entry point | `session` |
| `src/slt/` | SQL logic test runner: file parser, regex matcher, runner executable | `session` |

`src/root.zig` exports the public API (`Database`, `Session`, `Result`,
`Error`); `src/main.zig` calls `cli.run`. Dependencies point one way (`types`
← `sql` ← `plan` ← `exec` ← `session` ← `cli`/`slt`).

### D2. Error model

Zig errors carry no payload. Every fallible engine function returns
`error.Sql` (or `error.OutOfMemory`) and fills a `Diagnostic { category,
message, hint }` owned by the statement. `error.OutOfMemory` becomes category
`resources` ("out of memory") at the session boundary. Messages name the SQL
text of the failing expression using the tokenizer's byte spans (`division
by zero in x / y`). A defect detected at run time (an impossible state) is
`internal`; panics remain bugs. The CLI writes `Error [<category>]:
<message>` and, when present, `Hint: <hint>` on the next line; the SLT runner
matches error regexes against the same text with the line break replaced by
a space.

### D3. Execution model: push pipelines (ROADMAP decision)

A bound query becomes one or more pipelines: a source, a chain of operators,
a sink. A pipeline breaks only at operators that need all their input first
(hash build, sort, aggregation: none in Z1). The source pushes each batch
through the operators into the sink. Z1 has one pipeline per query: a
`VALUES` source (or a single-row source for `SELECT` without `FROM`),
optional filter, projection, and a result sink. A derived table does not
break the pipeline: its filter and projection become further operators in the
same chain.

Alternatives (recorded in `ROADMAP.md`): pull/Volcano (PostgreSQL, SQLite and
MySQL by row; MonetDB/X100 by batch) needs exchange operators for
parallelism; compiled pipelines (HyPer/Umbra, Spark) need a code generator
too large for a small binary. Parallelism arrives later as morsel-driven
execution over the same pipelines.

### D4. Batches and vectors (ROADMAP decisions: 2,048 values, Arrow layout, string views)

A batch holds up to `batch_size` = 2,048 rows (comptime constant, build
option `-Dbatch-size`) and one vector per column, plus an optional selection
vector (`[]u16` of row indexes) produced by filters, so filtering does not
copy column data. A vector is either flat or constant (one value standing
for every row: literals, and results computed only from constants).

Physical layout per type, following Arrow where it costs nothing:
- validity: Arrow bitmap (bit set = value present), as `u64` words so null
  propagation is one AND per 64 rows;
- `INTEGER` `i32`, `BIGINT` `i64`, `DOUBLE` `f64`;
- `DECIMAL(p,s)`: `i64` for p ≤ 18, `i128` for p ≤ 38 (ROADMAP decision);
- `BOOLEAN`: one byte per value (0/1). Arrow bit-packs booleans; bytes keep
  kernels simple and branch-free, as DuckDB does. Converted when Flight SQL
  sends results (Z9), like string views;
- `VARCHAR`: 16-byte string views (Arrow `Utf8View` layout: length, then 12
  inline bytes or a 4-byte prefix plus buffer index and offset); longer
  strings live in data buffers attached to the vector.

### D5. Memory ownership

- `Database` owns an accounting allocator that wraps the backing allocator
  (Zig's `DebugAllocator` in debug builds and tests, so leaks fail tests;
  `smp_allocator` in release builds) and counts bytes in an atomic counter.
  Z8 adds the limit; until then the counter is only observable in tests.
- Each statement gets an arena (on the accounting allocator) for the AST, the
  bound plan, the diagnostic and the pipeline's working vectors. Working
  vectors are allocated once per pipeline and reused for every batch; only
  string data may grow.
- The result sink copies each output batch into memory owned by the `Result`
  (its own arena, including string bytes over 12), so the statement arena is
  freed when execution ends. The caller frees a `Result` with `deinit`.

### D6. Tokenizer and parser

Hand-written: a tokenizer producing tokens with byte spans, a
recursive-descent parser for statements, and a Pratt (precedence-climbing)
parser for expressions with the precedence of the spec. Keywords match
case-insensitively; reserved words cannot be unquoted names. AST nodes keep
their spans, which give column names (the text as written, whitespace runs
collapsed) and error messages. A statement splitter runs the tokenizer to
split a script at `;` outside strings, quoted names and comments, so every
interface splits the same way.

Alternatives: a parser generator, e.g. Lemon (SQLite) or Bison
(PostgreSQL). Rejected for Z1 because hand-written parsers give better error
messages and room for a friendlier dialect, and no generator step is needed;
it would also need the owner's confirmation as a tool dependency.

### D7. Binder and types

The binder resolves names in scopes (a derived table's columns are one
scope), case-insensitively with exact-spelling preference, checks types and
inserts casts. A quoted literal is bound as an *untyped literal* until its
context fixes the type, then parsed as a literal of that type at bind time,
so `1 = 'abc'` fails before execution. Numeric widening: `INTEGER` →
`BIGINT` → `DECIMAL` → `DOUBLE`, with `INTEGER` as `DECIMAL(10,0)` and
`BIGINT` as `DECIMAL(19,0)` in decimal rules. Constant expressions are not
folded in Z1 (no optimizer), but constant vectors make them cheap.

### D8. Kernels

Kernels are generic functions specialized at compile time per operator and
physical type (`comptime`), looping over a batch's selected rows into flat
output vectors. NULL handling ANDs validity words and computes values for all
rows (no branching), except where computing on a NULL slot could fail
(division by zero, overflow, casts), which check only valid rows. Integer
and decimal arithmetic uses Zig's overflow builtins (`@addWithOverflow`,
`@mulWithOverflow`) in every build mode; decimal rescaling, multiplication
and division of `i128` values use `i256` intermediates (native in Zig) and
then check the result against 10^p. Division rounds half away from zero from
the remainder. Each kernel is O(n) per batch; the comptime specialization
multiplies code size by the number of type combinations, which is the main
reason for two decimal widths instead of DuckDB's four.

### D9. Value text and casts

`src/types/` implements value text once; `CAST(... AS VARCHAR)`, `||`, the
CLI formats and the SLT runner all use it. `DOUBLE` text uses Zig's shortest
round-trip float formatting, then applies the spec's notation rules (plain
for 1e-4 ≤ |x| < 1e16 with at least one fractional digit, else `1e+16`
style). Text-to-number casts parse in our code (no locale), accepting
surrounding whitespace.

### D10. CLI

Hand-parsed arguments (`-c`, `--format`, `--version`, `--help`): four options
do not justify a library. `cli.run(allocator, args, stdin, stdout, stderr)`
returns the exit code and is tested in-process; a few `zig build test`
cases also run the real binary (build `Run` steps checking stdout and the
exit code) for `--version`, stdin and exit codes. Without `-c`, the CLI reads
stdin to the end and executes it as a script; Z1b replaces this for
terminals.

### D11. SQL logic test runner

An executable `scratchdb-slt` (`src/slt/main.zig`), run by `zig build slt [--
<path filter>]`, and by `zig build test` and `check`. It supports the
records used under `tests/slt/`: `statement ok`, `statement error <regex>`,
`query <type letters> [nosort|rowsort|valuesort]` with expected rows after
`----`, `query error <regex>`, `onlyif <label>`, `skipif <label>`, and
`control substitution on` with `$__TEST_DIR__` (a fresh temporary directory
per file). Each file runs in a fresh `Database`. Values render as value text,
NULL as `NULL`, the empty string as `(empty)`; a row's values are joined by
one space. Type letters are checked: `I` integer types, `R` `DECIMAL` and
`DOUBLE`, `T` `VARCHAR`, `?` anything.

Error regexes need a small regex engine: a backtracking matcher for
literals, escapes, `.`, `*`, `+`, `?`, character classes, groups,
alternation, `^`/`$`, and the flags `(?i)` and `(?i:...)` (what the files
use). Matching is unanchored search, as in sqllogictest-rs.

**Labels.** A record with `onlyif <label>` runs only if the runner supports
the label; a record may carry several. Unknown labels fail the run (typo
protection). At the end the runner prints files, records run, and records
waiting per label. Labels and the steps that add them:

| Label | Feature | Step |
|---|---|---|
| `parquet` | Parquet paths, `read_parquet` | Z2 |
| `aggregates` | aggregate functions, `GROUP BY` | Z3 |
| `order_by`, `limit` | `ORDER BY`, `LIMIT` | Z3 |
| `cte`, `window`, `joins` | `WITH`, window functions, joins | Z3 |
| `types` | types and functions beyond Z1 (`SMALLINT`, `REAL`, dates, `make_array`, `generate_series`, ...) | Z4 |
| `settings`, `introspection` | `SET`/`SHOW`, `DESCRIBE`, `version()`, `information_schema` | Z5 |
| `tables`, `transactions` | `CREATE`/`INSERT`/`DROP`, views, schemas; transaction statements | Z6 |
| `copy` | `COPY ... TO` | Z7 |
| `memory_limit` | `memory_limit`, `scratchdb_memory()` | Z8 |
| `server` | `flight_port` and server settings | Z9 |

Column names are not part of sqllogictest; the "Result column names" and
"Name matching" scenarios that check names are Zig tests against the
`Session` API (`src/session/`).

### D12. Release build mode (open question due by Z1)

Measured at the end of Z1, on the dist targets: binary size of `small`
vs `safe`, and the time of a kernel benchmark (arithmetic and filter over
10 million values, as a Zig test-only benchmark). Candidates: `small`;
`safe`; `safe` with hot kernels marked `@setRuntimeSafety(false)`. The result
and the decision go into this file and `ROADMAP.md`. Overflow checks on user
data stay in every mode (D8), so the choice concerns bounds checks and
internal invariants only.

### D13. Decisions made while writing the specs (for review)

These were not discussed explicitly; each follows PostgreSQL or DuckDB
(tested 2.0.1) unless noted:
- exponent literals (`1e20`) are `DOUBLE` (DuckDB; PostgreSQL makes them
  `numeric`);
- decimal literal precision counts at least one integer digit: `0.3` is
  `DECIMAL(2,1)` (DuckDB);
- `DOUBLE` → integer rounds half to even, `DECIMAL` → integer and to a
  smaller scale half away from zero (both PostgreSQL and DuckDB);
- `DECIMAL` without precision is `DECIMAL(18,3)` (DuckDB; PostgreSQL's is
  unconstrained, which we cannot store);
- `//` accepts integers only; `%` takes the sign of the dividend (both
  DuckDB);
- `||` accepts one non-text operand and uses its value text (PostgreSQL,
  DuckDB);
- `VARCHAR` compares by UTF-8 byte order, i.e. code point order (DuckDB's
  default; PostgreSQL uses the database's locale collation);
- `upper`/`lower` change ASCII letters only, because Unicode case tables
  cost binary size (DuckDB and PostgreSQL map all of Unicode). Revisit with
  Z4;
- text casts to `DOUBLE` do not accept `NaN`/`Infinity` in Z1 (no `DOUBLE`
  operation produces them, since overflow and division by zero are errors);
- CSV writes an empty string as `""` to tell it from NULL (PostgreSQL's
  `COPY ... CSV`; DuckDB writes an empty field for both) and quotes fields
  with leading or trailing whitespace;
- table output right-aligns numeric columns (DuckDB);
- errors may carry a hint printed as `Hint: ...` (PostgreSQL's `HINT:`).

## Risks / Trade-offs

- [Zig 0.17 standard library changes, e.g. I/O and formatting APIs] → pinned
  version; build against it from the first task; note surprises under
  "Engine notes" in `AGENTS.md`.
- [Numeric rules are intricate and easy to get subtly wrong] → each rule has a
  spec scenario; decimal kernels get unit tests at type boundaries (18/19 and
  38 digits, negative values, rounding ties) and a property test comparing
  decimal results with `i256` reference arithmetic.
- [Hand-written regex and SLT parser may disagree with sqllogictest-rs] →
  only the subset used by our files; unit tests per construct; unknown
  directives fail loudly.
- [Labeling every existing record by hand can hide a missing label as a test
  failure, or a wrong label as silently skipped coverage] → the runner's
  waiting-per-label report is reviewed when labeling, and each later step
  removes its label's records from "waiting".
- [Z1 is large for one change] → tasks are ordered so each group ends in
  passing tests; work can stop between groups.
- [Diverging from the reference specs] → each deviation is recorded in
  `ROADMAP.md` with the databases that behave each way.

## Open Questions

- Release build mode: decided by the D12 measurement within this change.
