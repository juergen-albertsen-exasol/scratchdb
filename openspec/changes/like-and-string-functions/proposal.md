## Why

scratchdb has three string functions (`upper`, `lower`, `length`) and no
pattern matching, so everyday filters such as `WHERE name LIKE 'A%'` fail
with a syntax error, and 7 of the 22 TPC-H queries (2, 9, 13, 14, 16, 20,
22) cannot run. Step 6.1 (`ROADMAP.md`) adds pattern matching and the
string functions PostgreSQL and DuckDB users expect.

## What Changes

- `s [NOT] LIKE p [ESCAPE e]` and `s [NOT] ILIKE p [ESCAPE e]`: `_` matches
  one character, `%` any run of characters. Backslash is the escape
  character when no `ESCAPE` clause is given (as in PostgreSQL; the SQL
  standard, DuckDB and SQLite have no default escape: a recorded
  deviation, decided 2026-12-04); `ESCAPE ''` turns escaping off.
- `ILIKE` ignores case by Unicode's simple case mapping.
- **BREAKING**: `upper` and `lower` change every letter that has a simple
  Unicode case mapping, not only ASCII letters (`upper('é')` is now `'É'`;
  decided 2026-12-04).
- String functions, the union of what PostgreSQL 18 and DuckDB 2.0.1 offer
  (decided 2026-12-04):
  - substrings: `substring` (`s FROM a FOR n`, `s FROM a`, `s FOR n` and
    `substring(s, a[, n])`), `substr`, `left`, `right`, `overlay(s PLACING r
    FROM a [FOR n])`, `split_part`;
  - searching: `position(x IN s)`, `strpos`, `starts_with`, `ends_with`,
    `contains`;
  - trimming and padding: `trim([BOTH | LEADING | TRAILING] [chars] FROM s)`,
    `trim(s)`, `ltrim`, `rtrim`, `btrim`, `lpad`, `rpad`, `repeat`;
  - building and changing: `concat`, `concat_ws`, `replace`, `translate`,
    `reverse`, `initcap`;
  - codes and lengths: `ascii`, `chr`, `char_length`, `character_length`,
    `octet_length`.
- `substring` follows the SQL standard for starts below 1 and negative
  lengths (as PostgreSQL; DuckDB and SQLite count from the end; decided
  2026-12-04).
- A Parquet row group is skipped when the statistics of a string column
  prove that no value starts with the literal prefix of a `LIKE` pattern
  (`s LIKE 'abc%'`).

SQL surface: the operators `LIKE`, `NOT LIKE`, `ILIKE`, `NOT ILIKE` with
`ESCAPE`; the special call forms of `substring`, `position`, `trim` and
`overlay`; 29 function names. No statements, settings or system tables.

## Non-goals

- Regular expressions and `SIMILAR TO` (step 6.8), `string_agg` (step 6.7),
  hashes and formatting (`md5`, `to_hex`, `format`: step 6.7).
- The operator spellings `~~`, `!~~`, `~~*`, `!~~*`.
- Collations and locale-dependent case rules; full case mapping (`ß` to
  `SS`) and case folding beyond the simple mapping.
- String functions over `BYTEA` other than `length` and `octet_length`
  (`LIKE`, `substring` and the others take text only).
- `OR` conditions as join keys, which TPC-H query 19 needs (step 6.2).

## Capabilities

### New Capabilities

None.

### Modified Capabilities

- `query-execution`: `String functions` changes (Unicode case mapping in
  `upper`/`lower`); new requirements for `LIKE`/`ILIKE`, substrings,
  searching, trimming and padding, building strings, and character codes
  and lengths.
- `parquet-reader`: `Row-group pruning` also uses `LIKE` patterns with a
  literal prefix.

## Impact

- `src/sql/`: `LIKE`/`ILIKE` as infix operators (with `NOT` and `ESCAPE`);
  the call forms of `substring`, `position`, `trim` and `overlay`.
- `src/plan/`: binding of the new operator and functions; the list of
  built-in names extensions may not take (`plan/functions.zig`).
- `src/types/`: a Unicode case table (generated) and the string algorithms.
- `src/exec/`: evaluation of `LIKE` and the functions; `prune.zig` for
  `LIKE` prefixes.
- New build step `zig build unicode`, which regenerates the case table from
  the Unicode Character Database (`UnicodeData.txt`, Unicode License v3) with
  `uv`; the generated Zig file is committed. This is data, not a library,
  and adds no runtime dependency; the table costs an estimated 5–10 KB of
  binary size. The owner confirms this before implementation starts.
- No new library.
