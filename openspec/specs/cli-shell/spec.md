# cli-shell Specification

## Purpose
The `scratchdb` binary as a command-line interface for humans and scripts:
an interactive shell, non-interactive execution from `-c` or stdin, output as
table, CSV or JSON, and consistent error output and exit codes. Like every
interface, it only transports SQL; meta commands are client-side conveniences.

## Requirements
### Requirement: Single binary
The system SHALL ship as one executable named `scratchdb`. `scratchdb --version`
SHALL print `scratchdb <version>` and exit with code 0.

#### Scenario: Version
- **WHEN** `scratchdb --version` is run
- **THEN** stdout is `scratchdb ` followed by the package version, and the exit code is 0

#### Scenario: Unknown option
- **WHEN** `scratchdb --no-such-flag` is run
- **THEN** a usage message is written to stderr and the exit code is 2

### Requirement: Non-interactive execution
The binary SHALL execute SQL given with `-c <sql>`, or read from stdin when
stdin is not a terminal. Input MAY contain several statements separated by `;`;
they SHALL run in order and each result SHALL be printed in order. On the first
failing statement the binary SHALL write the error to stderr, run no further
statements, and exit with code 1. Otherwise it SHALL exit with code 0.

#### Scenario: Single statement with -c
- **WHEN** `scratchdb -c "SELECT 1 AS a" --format csv` is run
- **THEN** stdout is `a\n1\n` and the exit code is 0

#### Scenario: Several statements
- **WHEN** `scratchdb -c "SELECT 1 AS a; SELECT 2 AS b" --format csv` is run
- **THEN** stdout contains the result for `a` followed by the result for `b`, and the exit code is 0

#### Scenario: SQL from stdin
- **WHEN** `SELECT 1 AS a;` is piped into `scratchdb --format csv`
- **THEN** stdout is `a\n1\n` and the exit code is 0

#### Scenario: Error stops execution
- **WHEN** `scratchdb -c "SELECT 1 AS a; SELEC 2; SELECT 3 AS c" --format csv` is run
- **THEN** stdout contains the result for `a` and not for `c`, stderr contains `Error [syntax]:`, and the exit code is 1

### Requirement: Output formats
The binary SHALL support `--format table|csv|json`, with `table` as default.
- `table`: a bordered text table with a header row of column names; NULL shown as `NULL`.
- `csv`: a header line of column names, then one line per row; NULL as an empty field; values quoted per RFC 4180 when needed.
- `json`: a JSON array with one object per row, keyed by column name; NULL as `null`; numbers as JSON numbers; an empty result as `[]`.

#### Scenario: Table output
- **WHEN** `scratchdb -c "SELECT 1 AS a, NULL AS b"` is run
- **THEN** stdout contains a header row with `a` and `b`, and a data row with `1` and `NULL`

#### Scenario: CSV output with NULL and quoting
- **WHEN** `scratchdb -c "SELECT 'x,y' AS s, CAST(NULL AS INTEGER) AS n" --format csv` is run
- **THEN** stdout is `s,n\n"x,y",\n`

#### Scenario: JSON output
- **WHEN** `scratchdb -c "SELECT id, age FROM 'testdata/people.parquet' ORDER BY id" --format json` is run
- **THEN** stdout parses as `[{"id":1,"age":34},{"id":2,"age":null},{"id":3,"age":27}]`

#### Scenario: JSON output of empty result
- **WHEN** `scratchdb -c "SELECT 1 AS x WHERE false" --format json` is run
- **THEN** stdout parses as `[]`

### Requirement: Error output
Errors SHALL be written to stderr as `Error [<category>]: <message>`, using the
categories defined by `query-execution`.

#### Scenario: Binding error message
- **WHEN** `scratchdb -c "SELECT foo"` is run
- **THEN** stderr contains `Error [binding]:` and `foo`, and the exit code is 1

### Requirement: Interactive shell
The binary SHALL run an interactive shell when started without `-c` and with
stdin attached to a terminal: prompt `scratchdb> `, continuation prompt
`     -> ` until a statement ends with `;`, line editing and in-session history.
An error SHALL be printed and the shell SHALL continue. Meta commands start with
`.` and are client-side only: `.help` lists the meta commands and points to
SQL introspection (`SHOW TABLES`, `DESCRIBE`, `SHOW ALL`), and `.quit` exits.
The shell SHALL NOT offer meta commands that inspect or change the database;
those are SQL statements. End of input (Ctrl-D) exits with
code 0.

#### Scenario: Multi-line statement
- **WHEN** the lines `SELECT 1` and `AS a;` are entered
- **THEN** the continuation prompt is shown after the first line and the result for `a` is printed after the second

#### Scenario: Error does not end the session
- **WHEN** `SELEC 1;` and then `SELECT 2 AS b;` are entered
- **THEN** an `Error [syntax]:` message is printed, then the result for `b`

#### Scenario: Help and quit
- **WHEN** `.help` and then `.quit` are entered
- **THEN** output containing `.help`, `.quit` and `SHOW TABLES` is printed and the shell exits with code 0

#### Scenario: Unknown meta command
- **WHEN** `.nope` is entered
- **THEN** a message containing `.nope` and `.help` is printed and the shell continues

