# data-export Specification

## Purpose
Writing a table, view or query result to one local Parquet, CSV or JSON
file with `COPY ... TO`: syntax, options (`FORMAT`, `OVERWRITE`, `HEADER`,
`DELIMITER`), format selection, how values are written in each format,
overwrite protection and atomic writes, result and errors.

Relative paths are resolved against the process's working directory. Which
paths may be written is not restricted yet (step 18 of `ROADMAP.md`).
## Requirements
### Requirement: Copy a query or table to a file
The system SHALL accept `COPY <table> TO '<path>'` and `COPY (<query>) TO
'<path>'`, optionally followed by `[WITH] (<option>, ...)`, and write the rows of
the table or query result to exactly one file at `<path>`. `<table>` is a table
or view name, optionally schema-qualified. Relative paths are resolved against
the process's working directory; `~` and environment variables are not
expanded. The column names and types in the file SHALL be those the same query
returns as a result set. `COPY` SHALL return one row with a single column
`count` of type `BIGINT` holding the number of rows written, as `INSERT`
does. A `COPY` inside a transaction SHALL read that transaction's snapshot;
the file is written when the statement runs, and `ROLLBACK` SHALL NOT
remove it.

In the scenarios of this spec, `D` is an existing, empty, writable directory,
and `people` is a table created with
`CREATE TABLE people (id INTEGER NOT NULL, name VARCHAR, age INTEGER)` holding
the rows `(1, 'alice', 34)`, `(2, 'bob', NULL)`, `(3, 'carol', 27)`.

#### Scenario: Copy a query result to Parquet
- **WHEN** `COPY (SELECT id, name FROM people WHERE age IS NOT NULL) TO 'D/out.parquet'` is executed
- **THEN** it returns `count = 2`, and `SELECT id, name FROM 'D/out.parquet' ORDER BY id` returns `(1, 'alice')`, `(3, 'carol')`

#### Scenario: Copy a table
- **WHEN** `COPY people TO 'D/people.parquet'` is executed
- **THEN** it returns `count = 3`, and `SELECT id, name, age FROM 'D/people.parquet' ORDER BY id` returns `(1, 'alice', 34)`, `(2, 'bob', NULL)`, `(3, 'carol', 27)`

#### Scenario: Copy a schema-qualified table and a view
- **WHEN** `CREATE SCHEMA s; CREATE TABLE s.t AS SELECT 1 AS x; CREATE VIEW v AS SELECT name FROM people WHERE id = 2` is executed, then `COPY s.t TO 'D/t.parquet'` and `COPY v TO 'D/v.parquet'`
- **THEN** they return `count = 1` each, `SELECT x FROM 'D/t.parquet'` returns `(1)` and `SELECT name FROM 'D/v.parquet'` returns `('bob')`

#### Scenario: Column names follow result naming
- **WHEN** `COPY (SELECT id + 1, upper(name) FROM people WHERE id = 1) TO 'D/named.parquet'` is executed
- **THEN** `SELECT * FROM 'D/named.parquet'` returns the columns `id + 1` and `upper(name)`, the names `SELECT id + 1, upper(name) FROM people` returns, and the row `(2, 'ALICE')`

#### Scenario: Column types are preserved in Parquet
- **WHEN** `COPY (SELECT CAST(1 AS BIGINT) AS b, CAST('2024-01-02' AS DATE) AS d, CAST(1.50 AS DECIMAL(10,2)) AS m) TO 'D/types.parquet'` is executed
- **THEN** `SELECT typeof(b), typeof(d), typeof(m) FROM 'D/types.parquet'` returns `('BIGINT', 'DATE', 'DECIMAL(10,2)')`

#### Scenario: Empty result
- **WHEN** `COPY (SELECT id, name FROM people WHERE false) TO 'D/empty.parquet'` is executed
- **THEN** it returns `count = 0`, and `SELECT id, name FROM 'D/empty.parquet'` returns columns `id` and `name` and zero rows

#### Scenario: COPY in a transaction
- **WHEN** `BEGIN; INSERT INTO people VALUES (4, 'dave', 40); COPY people TO 'D/tx.parquet'; ROLLBACK` is executed
- **THEN** the `COPY` returns `count = 4`, and after the `ROLLBACK` `SELECT count(*) FROM 'D/tx.parquet'` still returns `(4)` while `SELECT count(*) FROM people` returns `(3)`

#### Scenario: Unknown source table
- **WHEN** `COPY nosuch TO 'D/x.parquet'` is executed
- **THEN** it fails with category `binding` and a message containing `nosuch`, and no file `D/x.parquet` exists

### Requirement: File format
The system SHALL choose the file format from the `FORMAT` option if given,
otherwise from the target's extension, matched case-insensitively: `.parquet`
→ Parquet, `.csv` → CSV, `.json`, `.jsonl` and `.ndjson` → JSON. `FORMAT`
accepts `parquet`, `csv` and `json`, case-insensitively, as a word or a quoted
string. A `FORMAT` that contradicts a recognized extension SHALL be a `binding`
error; with an unrecognized extension, `FORMAT` decides. A target with neither a
recognized extension nor `FORMAT` SHALL be a `binding` error that names the
`FORMAT` option.

CSV files SHALL be RFC 4180 style: fields separated by the delimiter, quoted
with `"` when they contain the delimiter, a quote or a line break, a header line
with the column names unless `HEADER false`, and NULL written as an empty field.
CSV values SHALL be their value text (as the CLI's `csv` format writes
them), an empty string SHALL be written as `""`, fields with leading or
trailing white space SHALL be quoted, and lines SHALL end with `\n`.
JSON files SHALL be newline-delimited: one JSON object per row, keyed by column
name; a NULL value SHALL be written by leaving its key out of that row's object.
Integers, decimals (with their exact digits), finite doubles and booleans
SHALL be JSON numbers and `true`/`false`; NaN and infinities SHALL be the
strings `"NaN"`, `"Infinity"` and `"-Infinity"`, as PostgreSQL's `to_json`
writes them; lists SHALL be JSON arrays (a NULL element as `null`); every
other value SHALL be a JSON string of its value text, `TIMESTAMP WITH TIME
ZONE` values in the session's time zone.

#### Scenario: CSV by extension
- **WHEN** `COPY (SELECT id, name FROM people ORDER BY id) TO 'D/p.csv'` is executed
- **THEN** it returns `count = 3` and the file contains exactly the lines `id,name`, `1,alice`, `2,bob`, `3,carol`

#### Scenario: CSV quoting and NULL
- **WHEN** `COPY (SELECT * FROM (VALUES (1, 'a,"b'), (2, NULL)) AS t(n, s)) TO 'D/q.csv'` is executed
- **THEN** the file contains exactly the lines `n,s`, `1,"a,""b"`, `2,`

#### Scenario: JSON by extension, NULL leaves the key out
- **WHEN** `COPY (SELECT id, age FROM people ORDER BY id) TO 'D/p.json'` is executed
- **THEN** it returns `count = 3` and the file contains exactly the lines `{"id":1,"age":34}`, `{"id":2}`, `{"id":3,"age":27}`

#### Scenario: JSON lines extensions and case
- **WHEN** `COPY (SELECT 1 AS a) TO 'D/a.jsonl'`, `COPY (SELECT 1 AS a) TO 'D/a.ndjson'` and `COPY (SELECT 1 AS a) TO 'D/a.PARQUET'` are executed
- **THEN** the first two files each contain exactly the line `{"a":1}` and `SELECT a FROM read_parquet('D/a.PARQUET')` returns `(1)`

#### Scenario: JSON value kinds
- **WHEN** `COPY (SELECT 1.50 AS m, true AS b, DATE '2024-01-02' AS d, 'a"b' AS s, X'01' AS x) TO 'D/kinds.json'` is executed
- **THEN** the file contains exactly the line `{"m":1.50,"b":true,"d":"2024-01-02","s":"a\"b","x":"\\x01"}`

#### Scenario: NaN in JSON
- **WHEN** `COPY (SELECT id, d FROM 'testdata/nan.parquet' ORDER BY id) TO 'D/nan.json'` is executed
- **THEN** the file contains exactly the lines `{"id":1,"d":1.5}`, `{"id":2,"d":"NaN"}`, `{"id":3}`

#### Scenario: CSV empty string and white space
- **WHEN** `COPY (SELECT '' AS e, CAST(NULL AS VARCHAR) AS n, ' x' AS w) TO 'D/ws.csv'` is executed
- **THEN** the file contains exactly the lines `e,n,w`, `"",," x"`

#### Scenario: FORMAT with an unrecognized extension
- **WHEN** `COPY (SELECT 1 AS a) TO 'D/a.txt' (FORMAT csv)` is executed
- **THEN** it returns `count = 1` and the file contains exactly the lines `a`, `1`

#### Scenario: FORMAT as a quoted string, with WITH
- **WHEN** `COPY (SELECT 1 AS a) TO 'D/b.out' WITH (FORMAT 'JSON')` is executed
- **THEN** the file contains exactly the line `{"a":1}`

#### Scenario: FORMAT contradicts the extension
- **WHEN** `COPY (SELECT 1 AS a) TO 'D/c.csv' (FORMAT parquet)` is executed
- **THEN** it fails with category `binding` and a message containing `.csv`, and no file `D/c.csv` exists

#### Scenario: No format
- **WHEN** `COPY (SELECT 1 AS a) TO 'D/noext'` is executed
- **THEN** it fails with category `binding` and a message containing `FORMAT`

#### Scenario: Unknown format
- **WHEN** `COPY (SELECT 1 AS a) TO 'D/d.out' (FORMAT xml)` is executed
- **THEN** it fails with category `binding` and a message containing `xml`

### Requirement: Parquet files written
Parquet targets SHALL hold every column as an `OPTIONAL` Parquet column of
the result's name, mapped from its SQL type so that reading the file back
returns the same type: `BOOLEAN`; `TINYINT`, `SMALLINT`, `INTEGER` as
`INT32` with the matching integer annotation; `BIGINT` as `INT64`; `REAL`
as `FLOAT`; `DOUBLE`; `DECIMAL(p,s)` as `INT32` (p ≤ 9), `INT64` (p ≤ 18)
or a 16-byte `FIXED_LEN_BYTE_ARRAY`, annotated `DECIMAL(p,s)`; `VARCHAR`
as `BYTE_ARRAY` `STRING`; `BYTEA` as `BYTE_ARRAY`; `DATE`; `TIME` and
`TIMESTAMP` as microseconds not adjusted to UTC; `TIMESTAMP WITH TIME
ZONE` as microseconds adjusted to UTC; `UUID`; `INTERVAL` as Parquet's
12-byte `INTERVAL`; a column of type `NULL` as `VARCHAR`. A column of a
type added by an extension SHALL be written as its storage type. Pages
SHALL be Snappy-compressed. Row groups SHALL hold at most 122,880 rows and
carry statistics (minimum, maximum and null count), so that scratchdb
prunes row groups of the files it writes; NaN SHALL be left out of the
minimum and maximum. Files SHALL be readable by DuckDB and pyarrow.

An `INTERVAL` with a negative part or with microseconds that are not whole
milliseconds cannot be represented in Parquet and SHALL fail the `COPY`
with category `execution`. A list column SHALL fail with category `type`
and a message naming the column, before any file is created (lists are
written with step 11).

#### Scenario: Every type round-trips
- **WHEN** `COPY (SELECT true AS bo, CAST(1 AS TINYINT) AS ti, CAST(2 AS SMALLINT) AS si, 3 AS i, CAST(4 AS BIGINT) AS bi, CAST(1.5 AS REAL) AS r, CAST(2.5 AS DOUBLE) AS db, CAST(1.25 AS DECIMAL(5,2)) AS d5, CAST(1.25 AS DECIMAL(15,2)) AS d15, CAST(1.25 AS DECIMAL(30,2)) AS d30, 'x' AS v, X'00ff' AS bt, DATE '2024-01-02' AS da, TIME '10:11:12.5' AS tm, TIMESTAMP '2024-01-02 10:11:12' AS ts, TIMESTAMPTZ '2024-01-02 10:11:12+00' AS tz, CAST('6ba7b810-9dad-11d1-80b4-00c04fd430c8' AS UUID) AS u, INTERVAL '1 month 2 days 3 seconds' AS iv, NULL AS n) TO 'D/all.parquet'` is executed
- **THEN** `SELECT * FROM 'D/all.parquet'` returns the same row with the same column types, the column `n` of type `VARCHAR` holding NULL

#### Scenario: Several row groups and pruning
- **WHEN** `COPY (WITH d(n) AS (VALUES (0), (1), (2), (3), (4), (5), (6), (7), (8), (9)) SELECT 1 + a.n + 10 * b.n + 100 * c.n + 1000 * e.n + 10000 * f.n + 100000 * g.n AS x FROM d a, d b, d c, d e, d f, (VALUES (0), (1), (2)) AS g(n) ORDER BY x) TO 'D/big.parquet'` is executed
- **THEN** it returns `count = 300000`, `SELECT count(*), sum(x) FROM 'D/big.parquet'` returns `(300000, 45000150000)`, and the file's footer lists three row groups of 122,880, 122,880 and 54,240 rows whose statistics of `x` are `(1, 122880)`, `(122881, 245760)` and `(245761, 300000)`, so `SELECT count(*) FROM 'D/big.parquet' WHERE x > 250000` (which returns `(50000)`) reads only the last one

#### Scenario: NULLs and NaN in Parquet
- **WHEN** `COPY (SELECT id, d FROM 'testdata/nan.parquet') TO 'D/nan.parquet'` is executed
- **THEN** `SELECT id, d FROM 'D/nan.parquet' ORDER BY id` returns `(1, 1.5)`, `(2, NaN)`, `(3, NULL)`, and the row group's maximum of `d` is `1.5`

#### Scenario: Interval that Parquet cannot hold
- **WHEN** `COPY (SELECT INTERVAL '-1 day' AS i) TO 'D/neg.parquet'` or `COPY (SELECT INTERVAL '1 microsecond' AS i) TO 'D/us.parquet'` is executed
- **THEN** it fails with category `execution` and a message containing `INTERVAL`, and no file is created

#### Scenario: List column in Parquet
- **WHEN** `COPY (SELECT i FROM 'testdata/lists.parquet') TO 'D/l.parquet'` is executed
- **THEN** it fails with category `type` and a message containing `i`, and no file `D/l.parquet` exists; `COPY (SELECT i FROM 'testdata/lists.parquet') TO 'D/l.json'` succeeds and writes each list as a JSON array

### Requirement: CSV options
The system SHALL accept `HEADER [boolean]` and `DELIMITER '<char>'` for CSV
targets. `HEADER` without a value means `HEADER true`; the default is `true`.
`DELIMITER` takes a quoted string of exactly one ASCII character; the default
is `,`. Either option on a Parquet or JSON target SHALL be a `binding` error
naming the option. A `DELIMITER` that is not exactly one ASCII character SHALL
be a `binding` error.

#### Scenario: No header, semicolon delimiter
- **WHEN** `COPY (SELECT id, name FROM people WHERE id = 1) TO 'D/e.csv' (HEADER false, DELIMITER ';')` is executed
- **THEN** the file contains exactly the line `1;alice`

#### Scenario: HEADER without a value
- **WHEN** `COPY (SELECT 1 AS a) TO 'D/f.csv' (HEADER)` is executed
- **THEN** the file contains exactly the lines `a`, `1`

#### Scenario: CSV option on another format
- **WHEN** `COPY (SELECT 1 AS a) TO 'D/g.parquet' (HEADER false)` is executed
- **THEN** it fails with category `binding` and a message containing `HEADER`

#### Scenario: Invalid delimiter
- **WHEN** `COPY (SELECT 1 AS a) TO 'D/h.csv' (DELIMITER ';;')` is executed
- **THEN** it fails with category `binding` and a message containing `DELIMITER`

### Requirement: Options are validated
The system SHALL accept only the options `FORMAT`, `OVERWRITE`, `HEADER` and
`DELIMITER`, case-insensitively, each at most once, separated by commas.
An unknown option SHALL be a `binding` error whose message names the option and
lists the supported ones. A repeated option SHALL be a `binding` error.
A boolean option value SHALL be `true` or `false` (case-insensitive); any
other value SHALL be a `binding` error. DataFusion's own `COPY` clauses
(`STORED AS`, `PARTITIONED BY`, `OPTIONS (...)`) SHALL be rejected with
category `syntax`.

#### Scenario: Unknown option
- **WHEN** `COPY (SELECT 1 AS a) TO 'D/i.parquet' (COMPRESSION zstd)` is executed
- **THEN** it fails with category `binding` and a message containing `COMPRESSION` and `FORMAT, OVERWRITE, HEADER, DELIMITER`

#### Scenario: Repeated option
- **WHEN** `COPY (SELECT 1 AS a) TO 'D/j.csv' (HEADER true, HEADER false)` is executed
- **THEN** it fails with category `binding` and a message containing `HEADER`

#### Scenario: Invalid boolean
- **WHEN** `COPY (SELECT 1 AS a) TO 'D/k.csv' (HEADER maybe)` is executed
- **THEN** it fails with category `binding` and a message containing `maybe`

#### Scenario: DataFusion syntax is rejected
- **WHEN** `COPY (SELECT 1 AS a) TO 'D/l.csv' STORED AS CSV` is executed
- **THEN** it fails with category `syntax`, and no file `D/l.csv` exists

#### Scenario: Missing target
- **WHEN** `COPY people TO` is executed
- **THEN** it fails with category `syntax`

### Requirement: Existing targets and OVERWRITE
The system SHALL fail with category `io` and a message containing `already
exists` when the target file exists, unless `OVERWRITE` (or `OVERWRITE true`) is
given, in which case the file SHALL be replaced. `OVERWRITE false` SHALL behave
like no `OVERWRITE`. A target that is an existing directory SHALL fail with
category `io` and a message containing `directory`, with or without
`OVERWRITE`.

#### Scenario: Target exists
- **WHEN** `COPY (SELECT 1 AS a) TO 'D/m.parquet'` is executed twice
- **THEN** the second fails with category `io` and a message containing `already exists`, and `SELECT a FROM 'D/m.parquet'` returns `(1)`

#### Scenario: OVERWRITE replaces the file
- **WHEN** `COPY (SELECT 1 AS a) TO 'D/n.parquet'` and then `COPY (SELECT 2 AS a) TO 'D/n.parquet' (OVERWRITE)` are executed
- **THEN** the second returns `count = 1` and `SELECT a FROM 'D/n.parquet'` returns `(2)`

#### Scenario: OVERWRITE false
- **WHEN** `COPY (SELECT 1 AS a) TO 'D/o.parquet'` and then `COPY (SELECT 2 AS a) TO 'D/o.parquet' (OVERWRITE false)` are executed
- **THEN** the second fails with category `io` and a message containing `already exists`

#### Scenario: OVERWRITE without a file is fine
- **WHEN** `COPY (SELECT 1 AS a) TO 'D/p.parquet' (OVERWRITE)` is executed and `D/p.parquet` does not exist
- **THEN** it returns `count = 1`

#### Scenario: Target is a directory
- **WHEN** `COPY (SELECT 1 AS a) TO 'D' (FORMAT parquet, OVERWRITE)` is executed
- **THEN** it fails with category `io` and a message containing `directory`, and `D` is still a directory

### Requirement: Targets are single files in existing directories
The system SHALL write exactly one file. A target path ending in `/` SHALL be a
`binding` error containing `file`. A target whose parent directory does not
exist SHALL fail with category `io` and a message containing `does not exist`;
no directories SHALL be created.

#### Scenario: Directory target
- **WHEN** `COPY (SELECT 1 AS a) TO 'D/out/' (FORMAT parquet)` is executed
- **THEN** it fails with category `binding` and a message containing `file`, and no `D/out` exists

#### Scenario: Missing parent directory
- **WHEN** `COPY (SELECT 1 AS a) TO 'D/sub/deep/q.csv'` is executed
- **THEN** it fails with category `io` and a message containing `does not exist`, and no `D/sub` exists

### Requirement: Atomic copy
A `COPY` that fails for any reason SHALL leave the file system as it was: no
target file is created, an existing target replaced with `OVERWRITE` keeps its
previous contents, and no temporary files remain in the target's directory.
Readers SHALL never observe a partially written target.

#### Scenario: Failing query creates no file
- **WHEN** `COPY (SELECT 1 / x FROM (VALUES (1), (0)) AS t(x)) TO 'D/r.parquet'` is executed
- **THEN** it fails with category `execution`, and `D` is empty

#### Scenario: Failing overwrite keeps the old file
- **WHEN** `COPY (SELECT 1 AS a) TO 'D/s.parquet'` and then `COPY (SELECT 1 / x AS a FROM (VALUES (0)) AS t(x)) TO 'D/s.parquet' (OVERWRITE)` are executed
- **THEN** the second fails with category `execution`, `SELECT a FROM 'D/s.parquet'` returns `(1)`, and `D` contains only `s.parquet`

### Requirement: Writing on several threads
`COPY ... TO` SHALL encode its rows on up to as many threads as the
session's setting `threads` says (see the `sql-admin` spec, "Threads
setting"), for every format. The file written SHALL NOT depend on the
number of threads: it SHALL hold the same rows in the same order, a
Parquet file the same row groups (at most 122,880 rows each, in order),
and the same bytes as a file written with `threads = 1`. When values of
several rows cannot be written (an `INTERVAL` that Parquet cannot
hold), the `COPY` SHALL fail with the error of the first such row in
the order of the query's result, and no file SHALL be created. Under a
memory limit, a `COPY` that succeeds with one thread SHALL succeed with
several.

In the scenarios of this requirement, `D` is a writable directory and
`q` is the query `SELECT x, x % 7 AS k, 'v' || (x % 1000) AS s FROM
generate_series(1, 300000) AS g(x)`.

#### Scenario: The same Parquet file at any number of threads
- **WHEN** `SET threads = 1`, `COPY (q) TO 'D/p1.parquet'`, `SET threads = 4` and `COPY (q) TO 'D/p4.parquet'` are executed
- **THEN** both return `count = 300000`; the two files have the same bytes; `SELECT x FROM 'D/p4.parquet' WHERE x % 50000 = 7` returns `7`, `50007`, `100007`, `150007`, `200007`, `250007` in this order, and `SELECT count(*), sum(x), sum(k), count(DISTINCT s) FROM 'D/p4.parquet'` returns `(300000, 45000150000, 899998, 1000)`

#### Scenario: The same CSV and JSON files at any number of threads
- **WHEN** `COPY (q) TO 'D/c<n>.csv'` and `COPY (q) TO 'D/j<n>.json'` are executed with `threads` 1 and with 4
- **THEN** the files written at both values have the same bytes; `D/c4.csv` has 300,001 lines, the first two `x,k,s` and `1,1,v1`, the last `300000,1,v0`; `D/j4.json` has 300,000 lines, the last `{"x":300000,"k":1,"s":"v0"}`

#### Scenario: The first failing row's error
- **WHEN** `SET threads = 4` and `COPY (SELECT x, CASE x WHEN 130000 THEN INTERVAL '-1 day' WHEN 250000 THEN INTERVAL '-2 days' ELSE INTERVAL '1 day' END AS i FROM generate_series(1, 300000) AS g(x)) TO 'D/bad.parquet'` are executed
- **THEN** it fails with category `execution` and a message containing `INTERVAL '-1 day'`, and no file `D/bad.parquet` exists

#### Scenario: Writing under a memory limit
- **WHEN** `SET GLOBAL memory_limit = '16MiB'`, `SET threads = 4` and `COPY (SELECT x, x * 2 AS y FROM generate_series(1, 4000000) AS g(x)) TO 'D/big.parquet'` are executed
- **THEN** it returns `count = 4000000`, and `SELECT count(*), sum(y) FROM 'D/big.parquet'` returns `(4000000, 16000004000000)`

