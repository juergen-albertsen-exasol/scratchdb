# cli-shell Specification

## Purpose
The `scratchdb` binary as a command-line interface for humans and scripts:
non-interactive execution from `-c` or stdin, output as table, CSV or JSON,
and consistent error output and exit codes. Like every interface, it only
transports SQL. The interactive shell comes with step Z1b
(`openspec/reference/cli-shell`).
## Requirements
### Requirement: Single binary
The system SHALL ship as one executable named `scratchdb`. `scratchdb
--version` SHALL print `scratchdb <version>` and exit with code 0. `scratchdb
--help` SHALL print a usage message to stdout listing `-c`, `--format` with
its values `table`, `csv` and `json`, `--version` and `--help`, and exit with
code 0. An unknown option, a missing option value, or an unknown `--format`
value SHALL write a usage message naming the problem to stderr and exit with
code 2.

#### Scenario: Version
- **WHEN** `scratchdb --version` is run
- **THEN** stdout is `scratchdb ` followed by the package version and a line break, and the exit code is 0

#### Scenario: Help
- **WHEN** `scratchdb --help` is run
- **THEN** stdout contains `-c`, `--format`, `table`, `csv` and `json`, and the exit code is 0

#### Scenario: Unknown option
- **WHEN** `scratchdb --no-such-flag` is run
- **THEN** stderr contains `--no-such-flag` and a usage message, and the exit code is 2

#### Scenario: Unknown format
- **WHEN** `scratchdb -c "SELECT 1" --format xml` is run
- **THEN** stderr contains `xml`, nothing is executed, and the exit code is 2

### Requirement: Non-interactive execution
The binary SHALL execute SQL given with `-c <sql>`; without `-c` it SHALL read
SQL from stdin until end of input, whether or not stdin is a terminal. Input
MAY contain several statements separated by `;`, outside string literals,
quoted names and comments; empty statements are ignored. Statements SHALL run
in order and each result SHALL be printed in order, separated by an empty
line. On the first failing statement the binary SHALL write the error to
stderr, run no further statements, and exit with code 1. Otherwise it SHALL
exit with code 0, also when the input contains no statement.

#### Scenario: Single statement with -c
- **WHEN** `scratchdb -c "SELECT 1 AS a" --format csv` is run
- **THEN** stdout is `a\n1\n` and the exit code is 0

#### Scenario: Several statements
- **WHEN** `scratchdb -c "SELECT 1 AS a; SELECT 2 AS b" --format csv` is run
- **THEN** stdout is `a\n1\n\nb\n2\n` and the exit code is 0

#### Scenario: Semicolons inside strings and comments
- **WHEN** `scratchdb -c "SELECT 'x;y' AS s; -- a; comment" --format csv` is run
- **THEN** stdout is `s\nx;y\n` and the exit code is 0

#### Scenario: SQL from stdin
- **WHEN** `SELECT 1 AS a;` is piped into `scratchdb --format csv`
- **THEN** stdout is `a\n1\n` and the exit code is 0

#### Scenario: Empty input
- **WHEN** an empty input is piped into `scratchdb`
- **THEN** stdout is empty and the exit code is 0

#### Scenario: Error stops execution
- **WHEN** `scratchdb -c "SELECT 1 AS a; SELEC 2; SELECT 3 AS c" --format csv` is run
- **THEN** stdout contains the result for `a` and not for `c`, stderr contains `Error [syntax]:`, and the exit code is 1

### Requirement: Output formats
The binary SHALL support `--format table|csv|json`, with `table` as default.
Values are written as their value text (see the `query-execution` spec,
"Value text").
- `table`: a bordered text table; a border line of `+`, `-`; a header row of
  column names; a border line; one row per result row; a closing border line.
  Cells are padded with one space on each side; columns of numeric types
  (`INTEGER`, `BIGINT`, `DECIMAL`, `DOUBLE`) are right-aligned, including
  their header, all others left-aligned; widths count Unicode code points.
  NULL is shown as `NULL`. A result without rows shows the header between
  its border lines.
- `csv`: a header line of column names, then one line per row, lines ending
  in `\n`; NULL as an empty field; an empty string as `""`; fields containing
  `,`, `"`, a line break, or leading or trailing whitespace are quoted per RFC
  4180 (`"` doubled).
- `json`: a JSON array with one object per row, keyed by column name in
  column order; NULL as `null`; integers, decimals (with their exact digits)
  and doubles as JSON numbers; booleans as `true`/`false`; strings with JSON
  escapes; an empty result as `[]`; the whole array on one line.

#### Scenario: Table output
- **WHEN** `scratchdb -c "SELECT 10 AS a, 'x' AS name, NULL AS b"` is run
- **THEN** stdout is:
  ```
  +----+------+------+
  |  a | name | b    |
  +----+------+------+
  | 10 | x    | NULL |
  +----+------+------+
  ```

#### Scenario: Table output without rows
- **WHEN** `scratchdb -c "SELECT 1 AS x WHERE false"` is run
- **THEN** stdout is:
  ```
  +---+
  | x |
  +---+
  +---+
  ```

#### Scenario: CSV output with NULL, empty string and quoting
- **WHEN** `scratchdb -c "SELECT 'x,y' AS s, CAST(NULL AS INTEGER) AS n, '' AS e, 'say \"hi\"' AS q" --format csv` is run
- **THEN** stdout is `s,n,e,q\n"x,y",,"","say ""hi"""\n`

#### Scenario: JSON output
- **WHEN** `scratchdb -c "SELECT x AS id, y AS amount, z AS ok FROM (VALUES (1, 1.50, true), (2, NULL, false)) AS t(x, y, z)" --format json` is run
- **THEN** stdout is `[{"id":1,"amount":1.50,"ok":true},{"id":2,"amount":null,"ok":false}]` followed by a line break

#### Scenario: JSON output of empty result
- **WHEN** `scratchdb -c "SELECT 1 AS x WHERE false" --format json` is run
- **THEN** stdout is `[]` followed by a line break

### Requirement: Error output
Errors SHALL be written to stderr as `Error [<category>]: <message>`, using the
categories defined by `query-execution`, followed by the hint on its own line
as `Hint: <hint>` when the error has one.

#### Scenario: Binding error message
- **WHEN** `scratchdb -c "SELECT foo"` is run
- **THEN** stderr contains `Error [binding]:` and `foo`, and the exit code is 1

#### Scenario: Error with a hint
- **WHEN** `scratchdb -c "SELECT 1 / 0"` is run
- **THEN** stderr contains `Error [execution]:`, `division by zero` and a line starting with `Hint:` that contains `NULLIF`, and the exit code is 1

