## Why

Text columns in analytics often need pattern matching beyond `LIKE`:
"does the code look like `AB-1234`?", "pull out the domain of an e-mail
address", "remove everything that is not a digit". Every analytical
database offers regular expressions for this. This is step 6.8 of
`ROADMAP.md`. The decision of 2026-12-03 ("Regular expressions" under
"Decided") says they run on our own engine, with bounded matching time.

## What Changes

- **Our own regex engine** (`src/types/regex.zig`): a parser and a Pike
  VM (Thompson NFA simulation with capture groups). Its matching time
  grows linearly with the text's length times the pattern's size. A
  pattern such as `(a+)+b` cannot take exponential time. The syntax is
  the common one of RE2, Perl and POSIX extended expressions: `.`,
  classes with ranges and `[:alpha:]` names, `\d \w \s`, anchors and `\b`,
  greedy and lazy quantifiers with `{n,m}`, groups, `(?:...)` and `|`.
  Backreferences in a pattern are refused, as in RE2 and DuckDB. They
  would make matching time unbounded.
- **`s ~ p`, `s ~* p`, `s !~ p`, `s !~* p`**: matching anywhere in `s`,
  `*` ignoring case (PostgreSQL's operators; DuckDB has them too, tested).
- **`regexp_like(s, p [, flags])`**: the same as a function (PostgreSQL
  15+, MySQL, Oracle, Snowflake).
- **`regexp_replace(s, p, replacement [, flags])`**: the first match, or
  every match with flag `g`; `\1` to `\9` insert groups, `\0` and `\&` the
  whole match (PostgreSQL and DuckDB, tested).
- **`regexp_substr(s, p [, start [, n [, flags [, group]]]])`** and
  **`regexp_count(s, p [, start [, flags]])`** (PostgreSQL 15+, tested),
  and **`regexp_extract(s, p [, group [, flags]])`** (DuckDB). No match
  gives NULL in all of them. DuckDB's `regexp_extract` gives an empty
  string instead.
- **`s [NOT] SIMILAR TO p [ESCAPE e]`**: the SQL standard's pattern
  language (`%`, `_`, `|`, `*`, `+`, `()`, `[]`), matched against the
  whole string, as PostgreSQL does (tested). DuckDB treats `SIMILAR TO`
  as a full regular-expression match (`'abc' SIMILAR TO 'a%'` is false
  there, tested). Here it follows the standard.
- Flags (PostgreSQL's letters, which DuckDB shares): `i` ignore case, `c`
  respect case, `n` (also `m`) newline-sensitive, `s` (the default) not
  newline-sensitive, `g` global, for `regexp_replace` only.

`regexp_matches` is left out (open question in `ROADMAP.md`). PostgreSQL
returns a set of text arrays and DuckDB a boolean. Either choice would
silently give the other's users different results. Sets and list
results come with later steps. `regexp_split_to_array` and
`regexp_split_to_table` wait for them too.

## Capabilities

### New Capabilities

### Modified Capabilities

- `query-execution`: new requirements "Regular expression matching",
  "Regular expression replacement and extraction", "SIMILAR TO" and
  "Bounded regular expression matching time".

## Impact

- New `src/types/regex.zig` (parser, compiler, Pike VM, `SIMILAR TO`
  translation).
- `src/sql/tokenizer.zig` (`~`, `~*`, `!~`, `!~*`), `src/sql/ast.zig` and
  `src/sql/parser.zig` (`LIKE` node gains a kind; `SIMILAR TO`, the
  operators), `src/plan/bound.zig`, `src/plan/functions.zig`,
  `src/plan/binder.zig`, `src/exec/eval.zig`.
- New SQL logic tests, unit tests and fuzz tests; no new dependency.
