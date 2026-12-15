# cli-shell Specification

## Purpose
The `scratchdb` binary as a command-line interface for humans and scripts:
an interactive shell with line editing and in-session history when stdin is
a terminal, non-interactive execution from `-c` or stdin otherwise, output
as table, CSV or JSON, the data directory (`--data-dir`) and the config
file (`--config`) it opens the database with, and consistent error output
and exit codes. Like
every interface, it only transports SQL; meta commands (`.help`, `.quit`)
are client-side conveniences. More shell comforts (multi-line editing, a
history file, completion) are roadmap step 17.
## Requirements
### Requirement: Single binary
The system SHALL ship as one executable named `scratchdb`. `scratchdb
--version` SHALL print `scratchdb <version>` and exit with code 0. `scratchdb
--help` SHALL print a usage message to stdout listing `-c`, `--format` with
its values `table`, `csv` and `json`, `--data-dir`, `--version` and `--help`,
the subcommand `serve` with its options `--listen` and `--memory` (see the
`server` spec), and stating that without `-c` SQL is read from stdin, or an
interactive shell starts when stdin is a terminal; it SHALL exit with code 0.
`scratchdb serve --help` SHALL print the same message. An unknown option, a
missing option value, or an unknown `--format` value SHALL write a usage
message naming the problem to stderr and exit with code 2.

#### Scenario: Version
- **WHEN** `scratchdb --version` is run
- **THEN** stdout is `scratchdb ` followed by the package version and a line break, and the exit code is 0

#### Scenario: Help
- **WHEN** `scratchdb --help` is run
- **THEN** stdout contains `-c`, `--format`, `table`, `csv`, `json`, `--data-dir`, `SCRATCHDB_DATA_DIR`, `interactive`, `serve`, `--listen`, `--memory` and `SCRATCHDB_PASSWORD`, and the exit code is 0

#### Scenario: Help of serve
- **WHEN** `scratchdb serve --help` is run
- **THEN** stdout contains `serve`, `--listen` and `--memory`, no server starts, and the exit code is 0

#### Scenario: Unknown option
- **WHEN** `scratchdb --no-such-flag` is run
- **THEN** stderr contains `--no-such-flag` and a usage message, and the exit code is 2

#### Scenario: Unknown format
- **WHEN** `scratchdb -c "SELECT 1" --format xml` is run
- **THEN** stderr contains `xml`, nothing is executed, and the exit code is 2

#### Scenario: A missing --listen value
- **WHEN** `scratchdb serve --memory --listen` is run
- **THEN** stderr contains `--listen` and a usage message, and the exit code is 2

### Requirement: Non-interactive execution
The binary SHALL execute SQL given with `-c <sql>`; without `-c` and with
stdin not attached to a terminal (a pipe or a file), it SHALL read SQL from
stdin until end of input. With stdin attached to a terminal and no `-c`, the
interactive shell runs instead (see "Interactive shell"). Input MAY contain
several statements separated by `;`, outside string literals, quoted names
and comments; empty statements are ignored. Statements SHALL run in order and
each result SHALL be printed in order, separated by an empty line. On the
first failing statement the binary SHALL write the error to stderr, run no
further statements, and exit with code 1. Otherwise it SHALL exit with code
0, also when the input contains no statement.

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

#### Scenario: -c with a terminal on stdin
- **WHEN** `scratchdb -c "SELECT 1 AS a" --format csv` is run with stdin attached to a terminal
- **THEN** no prompt is shown, stdout is `a\n1\n` and the exit code is 0

### Requirement: Output formats
The binary SHALL support `--format table|csv|json`, with `table` as default.
Values are written as their value text (see the `query-execution` spec,
"Value text").
- `table`: a bordered text table; a border line of `+`, `-`; a header row of
  column names; a border line; one row per result row; a closing border line.
  Cells are padded with one space on each side; columns of numeric types
  (see the `sql-types` spec, "Numeric types") are right-aligned, including
  their header, all others (dates, times and intervals among them)
  left-aligned; widths count Unicode code points.
  NULL is shown as `NULL`. A result without rows shows the header between
  its border lines.
- `csv`: a header line of column names, then one line per row, lines ending
  in `\n`; NULL as an empty field; an empty string as `""`; fields containing
  `,`, `"`, a line break, or leading or trailing whitespace are quoted per RFC
  4180 (`"` doubled).
- `json`: a JSON array with one object per row, keyed by column name in
  column order; NULL as `null`; integers, decimals (with their exact digits)
  and doubles as JSON numbers; booleans as `true`/`false`; strings with JSON
  escapes; `DATE`, `TIME`, `TIMESTAMP` and `INTERVAL` values as JSON
  strings of their value text, as DuckDB writes them (tested); an empty result as `[]`; the whole array on one line.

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

#### Scenario: Dates in table and JSON output
- **WHEN** `scratchdb -c "SELECT DATE '2024-01-05' AS d, 1 AS n"` is run, and then `scratchdb -c "SELECT DATE '2024-01-05' AS d, INTERVAL '1 day' AS i, TIMESTAMP '2024-01-05 10:00' AS ts, TIME '10:00:01.5' AS t" --format json`
- **THEN** the first writes:
  ```
  +------------+---+
  | d          | n |
  +------------+---+
  | 2024-01-05 | 1 |
  +------------+---+
  ```
  and the second `[{"d":"2024-01-05","i":"1 day","ts":"2024-01-05 10:00:00","t":"10:00:01.5"}]` followed by a line break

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

### Requirement: Interactive shell
The binary SHALL run an interactive shell when started without `-c` and with
stdin attached to a terminal. It SHALL first print `scratchdb <version>` and,
on a second line, `Enter ".help" for usage hints.` to stdout. It SHALL then
show the prompt `scratchdb> ` and read lines. Input SHALL be collected across
lines, showing the continuation prompt `     -> ` before each further line,
until it ends with `;` outside string literals, quoted names and comments;
then every complete statement in the collected input SHALL run in order, its
result printed in the `--format` (default `table`) followed by an empty line,
and text after the last `;` SHALL stay as the start of the next input. A line
with nothing but whitespace or comments at the prompt SHALL show the prompt
again. A failing statement SHALL print its error to stderr as specified in
"Error output"; the statements after it in the same input SHALL not run, and
the shell SHALL continue with a new prompt.

A line whose first non-blank character is `.`, entered at the prompt (not
the continuation prompt), SHALL be a meta command. Meta commands are
client-side only: `.help` SHALL list the meta commands and point to SQL
introspection (`SHOW TABLES`, `DESCRIBE`, `SHOW ALL`); `.quit` SHALL exit
with code 0. Any other meta command SHALL print a message naming it and
`.help`, and the shell SHALL continue. The shell SHALL NOT offer meta
commands that inspect or change the database; those are SQL statements.

End of input (Ctrl-D on an empty line) SHALL exit with code 0, discarding an
incomplete statement. Ctrl-C SHALL discard the current line and any
collected incomplete statement and show the prompt again; it SHALL NOT exit.
The exit code SHALL be 0 also when statements failed during the session.

#### Scenario: Start-up line
- **WHEN** the shell starts
- **THEN** stdout begins with `scratchdb ` followed by the package version, and the next line contains `.help`, followed by the prompt `scratchdb> `

#### Scenario: Single-line statement
- **WHEN** `SELECT 1 AS a;` is entered with `--format csv`
- **THEN** stdout shows `a\n1\n` followed by an empty line and the prompt `scratchdb> `

#### Scenario: Multi-line statement
- **WHEN** the lines `SELECT 1` and `AS a;` are entered
- **THEN** the continuation prompt `     -> ` is shown after the first line and the result for `a` is printed after the second

#### Scenario: Semicolon inside a string continues the statement
- **WHEN** the lines `SELECT 'x;` and `y' AS s;` are entered with `--format csv`
- **THEN** the continuation prompt is shown after the first line, and the result is a column `s` whose value is `x;` and `y` separated by a line break

#### Scenario: Several statements on one line
- **WHEN** `SELECT 1 AS a; SELECT 2 AS b;` is entered
- **THEN** the result for `a` is printed, then the result for `b`

#### Scenario: Text after the last semicolon starts the next statement
- **WHEN** the lines `SELECT 1 AS a; SELECT 2` and `AS b;` are entered
- **THEN** the result for `a` is printed after the first line, followed by the continuation prompt, and the result for `b` after the second

#### Scenario: Empty line
- **WHEN** an empty line and then a line `-- just a comment` are entered at the prompt
- **THEN** the prompt `scratchdb> ` is shown again after each, and nothing else is printed

#### Scenario: Error does not end the session
- **WHEN** `SELEC 1;` and then `SELECT 2 AS b;` are entered
- **THEN** an `Error [syntax]:` message is printed to stderr, then the result for `b`

#### Scenario: Error skips the rest of its input
- **WHEN** `SELECT 1 / 0; SELECT 2 AS b;` is entered, then `SELECT 3 AS c;`
- **THEN** stderr contains `Error [execution]:` and `division by zero`, the result for `b` is not printed, and the result for `c` is

#### Scenario: Help and quit
- **WHEN** `.help` and then `.quit` are entered
- **THEN** output containing `.help`, `.quit` and `SHOW TABLES` is printed and the shell exits with code 0

#### Scenario: Unknown meta command
- **WHEN** `.nope` is entered
- **THEN** a message containing `.nope` and `.help` is printed and the shell continues

#### Scenario: A dot inside a statement is not a meta command
- **WHEN** the lines `SELECT` and `.5 AS x;` are entered with `--format csv`
- **THEN** stdout shows `x\n0.5\n`

#### Scenario: End of input
- **WHEN** `SELECT 1` is entered and then end of input (Ctrl-D) is given at the continuation prompt
- **THEN** no result is printed and the shell exits with code 0

#### Scenario: Ctrl-C discards the input
- **WHEN** `SELECT 1 AS a` is entered, then Ctrl-C at the continuation prompt, then `SELECT 2 AS b;`
- **THEN** the prompt `scratchdb> ` is shown after Ctrl-C, only the result for `b` is printed, and the shell keeps running

#### Scenario: Exit code after errors
- **WHEN** `SELEC 1;` and then `.quit` are entered
- **THEN** the exit code is 0

### Requirement: Line editing and history
The shell SHALL let the user edit the current line before it is entered
when stdin and stdout are both terminals and the terminal supports it (on
macOS and Linux: `TERM` is set and is not `dumb`):
- Left/Right, Ctrl-B/Ctrl-F move the cursor by one character; Home/End,
  Ctrl-A/Ctrl-E to the start/end of the line;
- printable characters are inserted at the cursor; Backspace and Ctrl-H
  delete the character before the cursor, Delete the character at it;
- Ctrl-K deletes to the end of the line, Ctrl-U to its start, Ctrl-W the word
  before the cursor;
- Ctrl-L clears the screen and redraws the prompt and line;
- Ctrl-D on a non-empty line deletes the character at the cursor;
- Up/Down (and Ctrl-P/Ctrl-N) replace the line with the previous/next entry
  of the history; moving past the newest entry restores the line being typed.

A character is a UTF-8 code point: cursor movement and deletion never split
one. A line longer than the terminal is wide scrolls horizontally so the
cursor stays visible. Every entered line that is not empty and differs from
the newest history entry SHALL be added to the history, including meta
commands and continuation lines. The history SHALL hold the latest 1,000
lines and SHALL last only for the session; nothing is written to disk. Without
line-editing support the shell SHALL still show prompts and read plain lines.

#### Scenario: Insert and delete in the middle of a line
- **WHEN** the keys `SELECT 13 AS x`, Left ×5, Backspace, `2`, Enter, `;`, Enter are typed with `--format csv`
- **THEN** stdout shows `x\n12\n`

#### Scenario: Kill to the start and end of the line
- **WHEN** the keys `SELECT 1 AS a;`, Ctrl-U, `SELECT 2 AS b;`, Ctrl-A, Ctrl-K, `SELECT 3 AS c;`, Enter are typed
- **THEN** only the result for `c` is printed

#### Scenario: Delete a word
- **WHEN** the keys `SELECT 1 AS wrong`, Ctrl-W, `a;`, Enter are typed with `--format csv`
- **THEN** stdout shows `a\n1\n`

#### Scenario: Recall a line from history
- **WHEN** `SELECT 1 AS a;` is entered, then the keys Up, Enter are typed
- **THEN** the result for `a` is printed twice

#### Scenario: Down returns to the line being typed
- **WHEN** `SELECT 1 AS a;` is entered, then the keys `SELECT 2 AS b;`, Up, Down, Enter are typed
- **THEN** the result for `a` is printed, then the result for `b`

#### Scenario: Multi-byte characters
- **WHEN** the keys `SELECT 'hé' AS s;`, Left ×7, Backspace, `e`, Enter are typed with `--format csv`
- **THEN** stdout shows `s\nhe\n`

#### Scenario: No line editing on a dumb terminal
- **WHEN** the shell runs with `TERM=dumb` and `SELECT 1 AS a;` is entered with `--format csv`
- **THEN** the prompt `scratchdb> ` is shown and stdout shows `a\n1\n`

### Requirement: Timestamps with time zone in output
Every output format SHALL write a `TIMESTAMP WITH TIME ZONE` value as its
value text in the time zone the session had when the statement ran (see
the `sql-types` spec, "Timestamps with time zone"): `json` as a JSON
string, as DuckDB 2.0.1 writes it (tested), `csv` as a field, `table`
left-aligned. The binary's sessions start in the operating system's zone
(see the `sql-admin` spec, "Session time zone").

#### Scenario: JSON and CSV output
- **WHEN** `scratchdb --format json -c "SET TimeZone = 'Asia/Tokyo'; SELECT TIMESTAMPTZ '2024-07-01 12:00:00+00' AS t, CAST(NULL AS TIMESTAMPTZ) AS n"` and `scratchdb --format csv -c "SET TimeZone = 'Asia/Kolkata'; SELECT TIMESTAMPTZ '2024-07-01 12:00:00+00' AS t"` are run
- **THEN** the first prints `[{"t":"2024-07-01 21:00:00+09","n":null}]` and the second the lines `t` and `2024-07-01 17:30:00+05:30`

#### Scenario: Table output
- **WHEN** `scratchdb -c "SET TimeZone = 'UTC'; SELECT TIMESTAMPTZ '2024-07-01 12:00:00+00' AS t"` is run
- **THEN** it prints a table whose only cell is `2024-07-01 12:00:00+00`, left-aligned under the header `t`

#### Scenario: The operating system's zone
- **WHEN** `scratchdb --format csv -c "SELECT TIMESTAMPTZ '2024-07-01 12:00:00+00' AS t"` is run with the environment variable `TZ` set to `America/New_York`
- **THEN** it prints the lines `t` and `2024-07-01 08:00:00-04`

### Requirement: Binary strings and lists in output
Every output format SHALL write `BYTEA` and list values as follows (see
the `sql-types` spec, "Binary string text" and "List text"): `table` and
`csv` write their value text, left-aligned in `table` and quoted in `csv`
by the usual rules (a list text with `, ` is quoted); `json` writes a
`BYTEA` as a JSON string of its value text, and a list as a JSON array
whose elements are written as values of the element type are (`null`,
numbers, strings, nested arrays), as DuckDB 2.0.1 writes lists (tested).

#### Scenario: Binary strings and lists in table output
- **WHEN** `scratchdb -c "SELECT X'AB01' AS b, i FROM 'testdata/lists.parquet' WHERE n = 1"` is run
- **THEN** stdout is:
  ```
  +--------+-----------+
  | b      | i         |
  +--------+-----------+
  | \xab01 | [1, 2, 3] |
  +--------+-----------+
  ```

#### Scenario: Binary strings and lists in CSV output
- **WHEN** `scratchdb --format csv -c "SELECT X'AB01' AS b, i, r FROM 'testdata/lists.parquet' WHERE n = 1 OR n = 3 ORDER BY n"` is run
- **THEN** stdout is `b,i,r\n\xab01,"[1, 2, 3]",[1]\n\xab01,,"[2, 3]"\n`

#### Scenario: Binary strings and lists in JSON output
- **WHEN** `scratchdb --format json -c "SELECT i, s, nn, d, bb FROM 'testdata/lists.parquet' WHERE n = 1 OR n = 3 ORDER BY n"` is run
- **THEN** stdout is `[{"i":[1,2,3],"s":["a","b c"],"nn":[[1],[2,3]],"d":["2024-01-15","2024-02-29"],"bb":["\\xab","\\x"]},{"i":null,"s":null,"nn":null,"d":null,"bb":null}]` followed by a line break

### Requirement: Data directory option
`scratchdb --data-dir <dir>` (also `--data-dir=<dir>`) SHALL open the
database with the data directory `<dir>` (see the `persistence` spec) for
`-c`, stdin and the interactive shell alike. Without the option, the
environment variable `SCRATCHDB_DATA_DIR` SHALL name the directory; the
option wins over the variable, and an empty variable SHALL count as unset.
With neither, the database is in memory, as before. A relative path SHALL
be taken relative to the working directory. `--data-dir` without a value
SHALL be a usage error (exit code 2). When the directory cannot be opened,
the binary SHALL write the error to stderr as "Error output" specifies,
execute nothing, and exit with code 1. Closing the database at the end of
the script, stdin or the shell SHALL release the directory.

#### Scenario: Tables persist between runs
- **WHEN** `scratchdb --data-dir <tmp>/db -c "CREATE TABLE t AS SELECT 42 AS a"` is run, and then `scratchdb --data-dir <tmp>/db -c "SELECT a FROM t" --format csv`
- **THEN** both exit with code 0, and the second prints `a\n42\n`

#### Scenario: Environment variable
- **WHEN** after the previous scenario, `scratchdb -c "SELECT a FROM t" --format csv` is run with `SCRATCHDB_DATA_DIR` set to `<tmp>/db`
- **THEN** it prints `a\n42\n` and exits with code 0

#### Scenario: The option wins over the variable
- **WHEN** `scratchdb --data-dir <tmp>/db -c "SELECT a FROM t" --format csv` is run with `SCRATCHDB_DATA_DIR` set to `<tmp>/other`
- **THEN** it prints `a\n42\n`, exits with code 0, and `<tmp>/other` does not exist

#### Scenario: In memory without either
- **WHEN** `scratchdb -c "SELECT current_setting('data_dir') IS NULL AS mem" --format csv` is run with `SCRATCHDB_DATA_DIR` set to the empty string
- **THEN** it prints `mem\ntrue\n` and exits with code 0

#### Scenario: A directory that cannot be opened
- **WHEN** `scratchdb --data-dir <tmp>/f -c "SELECT 1"` is run, where `<tmp>/f` contains only the file `notes.txt`
- **THEN** stderr contains `Error [io]:` and `not a scratchdb data directory`, stdout is empty, and the exit code is 1

#### Scenario: Missing value
- **WHEN** `scratchdb --data-dir` is run
- **THEN** stderr contains `--data-dir` and a usage message, and the exit code is 2

### Requirement: Config file option
`scratchdb --config <path>` (also `--config=<path>`) SHALL read the
config file `<path>` (see the `sql-admin` spec, "Config file") before
the database is opened. Without the option, the environment variable
`SCRATCHDB_CONFIG` SHALL name the file; the option wins over the
variable, and an empty variable SHALL count as unset. A relative path
SHALL be taken relative to the working directory. A named file that does
not exist or cannot be read SHALL fail with category `io` and a message
containing the path. Without either, and with a data directory, the file
`scratchdb.toml` in the data directory SHALL be read if it exists; there
the key `data_dir` SHALL fail with category `binding` and a message
containing `data_dir` and `--data-dir`. A database in memory reads no
file unless one is named. Only one file is read.

When the file sets `data_dir` and neither `--data-dir` nor
`SCRATCHDB_DATA_DIR` gives one, the database SHALL be opened with the
file's data directory. `--config` without a value SHALL be a usage error
(exit code 2). When the file cannot be read or has a problem, the binary
SHALL write the error to stderr as "Error output" specifies, execute
nothing, open no data directory, and exit with code 1.

#### Scenario: A named file
- **WHEN** `scratchdb --config <tmp>/a.toml -c "SELECT current_setting('checkpoint_threshold') AS t" --format csv` is run, where `<tmp>/a.toml` holds `checkpoint_threshold = "64MiB"`
- **THEN** it prints `t\n64.0 MiB\n` and exits with code 0

#### Scenario: The variable, and the option wins
- **WHEN** the same command without `--config` is run with `SCRATCHDB_CONFIG` set to `<tmp>/a.toml`, and then with `--config <tmp>/b.toml`, where `<tmp>/b.toml` holds `checkpoint_threshold = "2MiB"`, and `SCRATCHDB_CONFIG` still set to `<tmp>/a.toml`
- **THEN** the first prints `t\n64.0 MiB\n` and the second `t\n2.0 MiB\n`

#### Scenario: The data directory from the file
- **WHEN** `scratchdb --config <tmp>/c.toml -c "CREATE TABLE t AS SELECT 1 AS a"` is run, where `<tmp>/c.toml` holds `data_dir = "db"`, and then `scratchdb --data-dir <tmp>/db -c "SELECT a FROM t" --format csv`
- **THEN** both exit with code 0, the second prints `a\n1\n`, and `<tmp>/db` is a data directory

#### Scenario: The data directory's file
- **WHEN** `<tmp>/d/scratchdb.toml` holds `TimeZone = "Asia/Tokyo"`, and `scratchdb --data-dir <tmp>/d -c "SELECT current_setting('TimeZone') AS z, current_setting('config_file') LIKE '%/d/scratchdb.toml' AS f" --format csv` is run, where `<tmp>/d` holds nothing else
- **THEN** it prints `z,f\nAsia/Tokyo,true\n`, exits with code 0, and `<tmp>/d` is a data directory that still holds `scratchdb.toml`

#### Scenario: data_dir in the data directory's file
- **WHEN** `<tmp>/e/scratchdb.toml` holds `data_dir = "/elsewhere"` and `scratchdb --data-dir <tmp>/e -c "SELECT 1"` is run
- **THEN** stderr contains `Error [binding]:`, `data_dir` and `--data-dir`, stdout is empty, and the exit code is 1

#### Scenario: A missing file
- **WHEN** `scratchdb --config <tmp>/none.toml --data-dir <tmp>/f -c "SELECT 1"` is run
- **THEN** stderr contains `Error [io]:` and `none.toml`, stdout is empty, the exit code is 1, and `<tmp>/f` does not exist

#### Scenario: Missing value
- **WHEN** `scratchdb --config` is run
- **THEN** stderr contains `--config` and a usage message, and the exit code is 2

