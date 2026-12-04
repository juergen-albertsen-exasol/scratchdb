## Context

This is step 6.1 of `ROADMAP.md`, the first sub-step of SQL breadth (step
6, moved before Parquet writers and TPC-H and split into 6.1–6.8 on
2026-12-04). The dialect was decided with the owner on 2026-12-04:
backslash as the default `LIKE` escape, Unicode simple case mapping for
`ILIKE`, `upper` and `lower`, the union of PostgreSQL's and DuckDB's string
functions, and the SQL standard's `substring`. Behavior was compared with
PostgreSQL 18.7 and DuckDB 2.0.1, both run locally, and SQLite; the specs
quote the results.

The engine today:
- `upper`, `lower` and `length` are the only string functions
  (`binder.call`'s `known` table, `bound.Function`, `eval.call`); `upper`
  and `lower` map ASCII bytes in place.
- `LIKE`, `ILIKE` and `ESCAPE` are not parsed: `LIKE` and `ILIKE` are
  already reserved words in the tokenizer, so `x LIKE 'a'` is a syntax
  error. `LEFT` and `RIGHT` are reserved (join keywords), so `left(s, 2)`
  is a syntax error too.
- Special call syntax exists for `EXTRACT(field FROM x)` (`parser.extract`,
  rewritten into a call of `date_part`).
- `exec/prune.zig` skips row groups for comparisons, `IS [NOT] NULL` and
  `IN` lists of a column with constants.
- TPC-H at SF 0.01 (DuckDB's generator, Parquet): queries 2, 9, 13, 14, 16
  and 20 fail on `LIKE`, query 22 on `substring(... FROM ... FOR ...)`.

## Goals / Non-Goals

**Goals:**
- `LIKE`/`ILIKE` with `NOT` and `ESCAPE`, correct for every pattern and
  never slower than linear-times-pattern on any input (patterns come from
  users and from columns).
- The 29 string functions of the proposal, with PostgreSQL's results on
  every edge case except where a spec says otherwise.
- One Unicode case table for `upper`, `lower`, `ILIKE` and `initcap`.
- Row-group pruning for `LIKE 'prefix%'`.

**Non-Goals:** see the proposal (regular expressions, `string_agg`, hashes,
`~~` operators, collations, full case mapping, `BYTEA` string functions,
`OR` join keys).

## Decisions

### D1. Parsing (`src/sql/`)

`LIKE` and `ILIKE` are infix operators at `bp_between`, like `BETWEEN` and
`IN` (PostgreSQL's precedence: tighter than comparisons, looser than `||`
and arithmetic); `NOT LIKE`/`NOT ILIKE` are recognized where `NOT BETWEEN`
is. The pattern is parsed above that power, then an optional `ESCAPE
<expr>` (also above it). New AST node:

```zig
like: struct { operand: *const Expr, pattern: *const Expr, escape: ?*const Expr, negated: bool, insensitive: bool },
```

`ESCAPE` becomes a keyword (not reserved: it is a name everywhere else).

Special call forms are rewritten into ordinary calls in the parser, as
`EXTRACT` is, so the binder sees one shape per function:

| Written | Becomes |
|---|---|
| `substring(s FROM a FOR n)`, `substring(s FROM a)` | `substring(s, a, n)`, `substring(s, a)` |
| `substring(s FOR n)` | `substring(s, 1, n)` (the `1` spans the word `FOR`) |
| `position(x IN s)` | `strpos(s, x)` |
| `trim([BOTH\|LEADING\|TRAILING] [chars] FROM s)` | `btrim`/`ltrim`/`rtrim(s[, chars])` |
| `overlay(s PLACING r FROM a [FOR n])` | `overlay(s, r, a[, n])` |

Each form is detected after `name(` by looking at the tokens: `substring`
when `FROM` or `FOR` follows its first argument (`FROM` and `FOR` are
reserved, so an expression stops before them), `position` when its first
argument (parsed above `bp_between`, so `IN` is not taken as an `IN` list)
is followed by `IN`, `trim` when `BOTH`/`LEADING`/`TRAILING` or a `FROM`
appears, `overlay` when `PLACING` follows. Otherwise the call is an
ordinary call (`substring(s, 2, 3)`, `trim(s)`). `BOTH`, `LEADING`,
`TRAILING` and `PLACING` are keywords only in these positions.

`left` and `right` followed by `(` in an expression's prefix position are
calls; everywhere else they stay join keywords. Column names keep being
the source text (`substring('hello' FROM 2 FOR 3)`).

### D2. Binding (`src/plan/`)

`like` binds to a new bound node `.like` with the same fields. Operand,
pattern and escape must each be `VARCHAR`, `NULL` or an untyped literal
(adapted to `VARCHAR`); anything else is a `type` error naming `LIKE` or
`ILIKE`. A `NULL` operand, pattern or escape constant folds the node to a
NULL `BOOLEAN` constant.

The `known` table in `binder.call` grows into a table of signatures: per
name the function, the argument count range and the kind of each argument
(`text`: `VARCHAR`/literal; `int`: any integer type or literal, cast to
`BIGINT`; `any`: `concat`'s arguments, which the evaluator turns into
value text as `||` does, refusing lists). One generic check produces the
`binding` (count) and `type` (kind) errors with the function's name;
`length`/`octet_length` keep their extra `BYTEA` case. Aliases share a
function (`substr` → `substring`, `position` → `strpos`, `character_length`
and `char_length` → `length` for `VARCHAR`). `functions.scalar_names`
gets every new name, so extensions cannot register them.

### D3. The `LIKE` matcher (`src/types/like.zig`)

A pattern is compiled into segments: the pattern is split at unescaped
`%`, and each segment is a list of items (a literal byte run, or a count
of `_`). Compiling checks the escape rules (trailing escape, escape longer
than one character) and returns a `Pattern` that refers to the pattern's
bytes and an item array in the caller's allocator.

Matching:
1. The first segment must match at the start of the string, the last at
   its end (if there is no `%`, the one segment must match the whole
   string).
2. Each middle segment is placed at its leftmost match after the previous
   one. Leftmost placement is always right for patterns with only `%` and
   `_` (it leaves the most text for the rest), so there is no
   backtracking: the cost is O(|s| × |segment|) per segment in the worst
   case, and the usual case is linear.
3. `_` skips one code point (UTF-8 sequence length from the lead byte; an
   invalid byte counts as one character, see D9); literal runs compare
   bytes (UTF-8 makes code-point equality byte equality).

Fast paths chosen at compile time: no wildcard (equality), `abc%`
(prefix), `%abc` (suffix), `%abc%` (`std.mem.indexOf`), `%` (non-NULL).
`ILIKE` lowercases the string and the pattern with the case table (D4)
before matching, except the escape character, which is recognized as
written (the escaped character is lowered too, as the spec says: `'a'
ILIKE '\A'` is true); ASCII-only strings take a byte loop.

Evaluation (`exec/eval.zig`): when pattern and escape are constants, the
pattern is compiled once per batch in the batch arena; otherwise per row.
So a bad pattern fails only when a row reaches it, with category
`execution`, as other per-row errors do.

### D4. Unicode case table (`src/types/unicode_case.zig`, generated)

`scripts/unicode.py` downloads `UnicodeData.txt` of Unicode 17.0.0 from
`https://www.unicode.org/Public/17.0.0/ucd/`, checks its SHA-256 (pinned in
the script), and writes `src/types/unicode_case.zig` from fields 12
(simple uppercase) and 13 (simple lowercase). The generated file is
committed, so builds need no network; `zig build unicode` (uv, like
`zig build fixtures`) regenerates it when the Unicode version changes.

Layout: per direction, a sorted array of ranges `{ start: u21, count: u16,
delta: i32, stride: u2 }`, where `stride` 1 covers contiguous blocks
(`А`–`Я` → `а`–`я`) and 2 the alternating pairs of Latin Extended and
Cyrillic (`Ā ā Ă ă ...`). About 1,400 mappings per direction compress to a
few hundred ranges, an estimated 5–10 KB in all. Lookup: ASCII by
arithmetic, otherwise binary search. `types.case.upper(cp)`,
`types.case.lower(cp)` and `types.case.mapString(alloc, s, dir)` (which
measures first, so the result is allocated once) are the interface.

Rejected: Zig's std (it has no Unicode case mapping); a library (a
dependency for a table); full case mapping (`SpecialCasing.txt`: `ß` →
`SS`), which PostgreSQL's `upper` and DuckDB's do not apply either (both
tested: `upper('ß')` is `ß` in PostgreSQL 18, `ẞ` in DuckDB 2.0.1).

### D5. String functions (`src/types/strings.zig`)

Each function is a pure function over UTF-8 slices that takes an allocator
for its result and returns a slice or an error (`NegativeLength`,
`FieldPosition`, `InvalidCodePoint`, `TooLong`), unit-tested on its own.
`eval.call` evaluates the arguments as vectors, loops over rows, skips
NULLs (except `concat`/`concat_ws`), calls the function with the batch
arena, and turns errors into `execution` diagnostics with the spec's
message fragments. Constant arguments are evaluated once per batch as
constant vectors, as today. Results that are a slice of an argument
(`substring`, `left`, `right`, `trim`, `split_part`) are returned without
copying: the argument's bytes live at least as long as the batch (Parquet
page bytes until the push ends; sinks copy, as for every string).

Positions and lengths count code points. Results that grow (`repeat`,
`lpad`, `rpad`, `replace`, `concat`, `overlay`, `translate`, case mapping)
compute their byte length with checked arithmetic first; above 1 GiB they
fail with `TooLong` before allocating anything.

### D6. Row-group pruning (`src/exec/prune.zig`)

A `.like` node with a column operand of type `VARCHAR`, a constant
pattern and a constant (or absent) escape, not negated and not
`insensitive`, gives a literal prefix: the pattern's characters up to the
first unescaped `%` or `_`, unescaped. No wildcard at all: handled as
`c = prefix`. An empty prefix: no skip. Otherwise skip when `max <
prefix` or when `min >= succ(prefix)`, where `succ` drops trailing `0xFF`
bytes and increments the last byte (no upper bound if none remain).
`VARCHAR` compares by bytes (code-point order), so these bounds are exact;
Parquet's truncated string statistics stay valid bounds. The same code
serves `filename` and partition columns (file constants).

### D7. `initcap` words

A word is a run of ASCII letters, ASCII digits and non-ASCII characters;
any other ASCII character separates words. PostgreSQL uses the locale's
alphanumeric class; this rule gives the same results for Latin, Greek,
Cyrillic and CJK text without a second Unicode table, and differs only for
non-ASCII punctuation and spaces (`«a»` stays `«a»` instead of `«A»`).

### D8. `upper`/`lower` change

`upper`/`lower` use `types.case.mapString`, with a byte loop when the
string is ASCII. Archived design D13 of zig-walking-skeleton (ASCII only)
is superseded; the `String functions` requirement is modified accordingly.

### D9. Smaller choices (follow PostgreSQL unless noted)

Made while specifying; the owner reviews them with this design.

- A pattern that ends with its escape character always fails (DuckDB);
  PostgreSQL fails only when matching reaches it (`'a' LIKE 'a!' ESCAPE
  '!'` is false there).
- An `ESCAPE` longer than one character fails with `execution` (it may be
  computed per row), not `syntax`.
- `LIKE` on `BYTEA` is a `type` error (DuckDB); PostgreSQL matches bytes.
- `concat(true)` writes `true` (our value text, as `'a' || true` does;
  DuckDB too); PostgreSQL writes `t`.
- `chr(0)` fails (PostgreSQL; DuckDB returns a NUL character).
- `split_part(s, d, 0)` fails (PostgreSQL; DuckDB returns `''`).
- `overlay` with a start below 1 fails (PostgreSQL; DuckDB prepends).
- `lpad`/`rpad` with an empty fill return `s` cut to `n` (PostgreSQL;
  DuckDB fails).
- `octet_length` accepts `VARCHAR` (PostgreSQL; DuckDB only `BLOB`).
- Invalid UTF-8 in a `VARCHAR` (possible from Parquet files) counts one
  character per invalid byte and is never repaired; nothing panics.
- Results above 1 GiB fail with `execution` (PostgreSQL's limit for a
  text value).

### D10. Tests

Every scenario becomes an SLT record in
`tests/slt/query-execution/like.slt`, `substrings.slt`,
`searching_strings.slt`, `trimming_and_padding.slt`,
`building_strings.slt`, `character_codes.slt`, the modified
`string_functions.slt`, and `tests/slt/parquet-reader/pruning.slt`. Unit
tests cover the matcher (fast paths against the general path on generated
patterns), the case table (spot checks, every mapping round-trips where
Unicode says so), each function in `strings.zig`, the parser rewrites, and
prefix extraction in `prune.zig`. The `LIKE` pattern compiler gets a fuzz
test with seed inputs (patterns come from users). The TPC-H queries 2, 9,
13, 14, 16, 20 and 22 are run by hand against DuckDB at SF 0.01 as a
check; the conformance step itself is step 7.

## Implementation notes

What implementation changed or revealed (2026-12-04):

- **`LIKE` binds as a call, not a new bound node** (changes D2): `.like`
  and `.ilike` are `bound.Function`s with three `VARCHAR` arguments
  (operand, pattern, escape; the escape is the constant `'\'` without an
  `ESCAPE` clause), and `NOT LIKE` is `not` around the call. Every plan
  walker (grouping, decorrelation, join pushdown, subquery parameters)
  already handles calls, so none needed a new case; `exec/prune.zig`
  recognizes the `like` call (an `ilike` call or a `not` never prunes).
- **D3's `ILIKE` rule corrected**: the character after the escape is
  lowered like every other pattern character; only the escape character
  itself is compared as written. The earlier text ("the character after
  it stays as written") contradicted the spec and made `'a' ILIKE '\A'`
  false.
- **`types/utf8.zig`** (new, small): tolerant stepping (`next`, `count`,
  `offset`), `encode` without error paths, and `max_len` (1 GiB), shared
  by `case.zig`, `like.zig` and `strings.zig`. `length` now counts an
  invalid byte as one character too (before: the byte length of the whole
  string when any byte was invalid), as D9 says.
- **Accepted beyond the spec, as in PostgreSQL or DuckDB**:
  `substring(s FOR n FROM a)` (PostgreSQL), `trim(FROM s)` (PostgreSQL),
  `trim(s, chars)` (DuckDB) and `position(s, x)` as a plain call with
  `strpos`'s argument order (`position` is one of the 29 names).
- **Parser detail**: `BOTH`, `LEADING` and `TRAILING` are keywords in
  `trim(` only when something other than `)`, `,` or an operator follows,
  so `trim(both)` still reads a column named `both`.
- **Case table**: 1,479 upper and 1,462 lower mappings in 388 ranges.
- **Ported tests**: `ported_strings.slt` has 116 records from
  PostgreSQL's `strings.sql` (REL_18_STABLE) and DuckDB's
  `test/sql/function/string/` (v2.0.1); all pass.
- **TPC-H check (task 4.9)**: queries 2, 9, 13, 14, 16, 20 and 22 over
  DuckDB-generated Parquet at SF 0.01 (each table a CTE over its file)
  return the same rows as DuckDB 2.0.1 (row counts 4, 173, 33, 1, 296, 1,
  7; numbers compared to two decimals).

## Risks / Trade-offs

- [Middle segments with `_` placed leftmost are wrong in some case] →
  the unit test compares the matcher with a naive recursive matcher on
  generated strings and patterns.
- [`upper`/`lower` change observable output] → a breaking change, marked
  in the proposal; the commit is `feat!:` with a `BREAKING CHANGE:`
  footer.
- [The case table grows the binary] → estimated 5–10 KB; the owner's
  size spot checks catch surprises.
- [Per-row pattern compilation is slow for column patterns] → patterns
  from columns are rare; the compile is cheap and allocation-light.

## Migration Plan

None: no stored data. `upper`/`lower` results change for non-ASCII
letters.

## Open Questions

None. The generated table from the Unicode Character Database (`zig build
unicode`, data under the Unicode License v3, not a library) was confirmed
by the owner on 2026-12-04.
