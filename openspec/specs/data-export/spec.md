# data-export Specification

## Purpose
Writing a table or query result to one local Parquet, CSV or JSON file with
`COPY ... TO`: syntax, options (`FORMAT`, `OVERWRITE`, `HEADER`, `DELIMITER`),
format selection, overwrite protection, atomic writes, result and errors.

Relative paths are resolved against the process's working directory. Which
paths may be written is not restricted yet (see `ROADMAP.md`).
## Requirements
### Requirement: Copy a query or table to a file
The system SHALL accept `COPY <table> TO '<path>'` and `COPY (<query>) TO
'<path>'`, optionally followed by `[WITH] (<option>, ...)`, and write the rows of
the table or query result to exactly one file at `<path>`. `<table>` is a table
or view name, optionally schema-qualified. Relative paths are resolved against
the process's working directory; `~` and environment variables are not
expanded. The column names and types in the file SHALL be those the same query
returns as a result set. `COPY` SHALL return one row with a single column
`count` of type `BIGINT UNSIGNED` holding the number of rows written, as
`INSERT` does.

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
- **THEN** `DESCRIBE 'D/named.parquet'` lists the columns `id + 1` and `upper(name)`, the names `SELECT id + 1, upper(name) FROM people` returns

#### Scenario: Column types are preserved in Parquet
- **WHEN** `COPY (SELECT CAST(1 AS BIGINT) AS b, CAST('2024-01-02' AS DATE) AS d, CAST(1.50 AS DECIMAL(10,2)) AS m) TO 'D/types.parquet'` is executed
- **THEN** `DESCRIBE 'D/types.parquet'` reports the types `BIGINT`, `DATE` and `DECIMAL(10,2)`

#### Scenario: Empty result
- **WHEN** `COPY (SELECT id, name FROM people WHERE false) TO 'D/empty.parquet'` is executed
- **THEN** it returns `count = 0`, and `SELECT id, name FROM 'D/empty.parquet'` returns columns `id` and `name` and zero rows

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
JSON files SHALL be newline-delimited: one JSON object per row, keyed by column
name; a NULL value SHALL be written by leaving its key out of that row's object.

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

