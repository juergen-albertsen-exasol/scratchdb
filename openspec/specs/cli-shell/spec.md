# cli-shell Specification

## Purpose
The `scratchdb` binary as a command-line interface for humans and scripts:
an interactive shell when stdin is a terminal, whose line editor holds a
whole statement over its lines (wrapped rows, display widths of wide and
combining characters), a history per statement kept across sessions in a
history file (`~/.scratchdb/history`, `SCRATCHDB_HISTORY`) and reverse search
(Ctrl-R), Tab completion of keywords and names read from
`information_schema` (step 17.3), and syntax highlighting of keywords,
type names, strings, numbers and comments in the 16 basic terminal colors, off with
`NO_COLOR` (step 17.4), non-interactive execution from
`-c` or stdin otherwise, output as table, CSV or JSON, the data directory (`--data-dir`) and the config
file (`--config`) it opens the database with, client mode (`--connect`,
`--password`), in which the same shell, `-c` and stdin run on a running
`scratchdb serve` over Flight SQL, and consistent error output and exit
codes. Like
every interface, it only transports SQL; meta commands (`.help`, `.quit`)
are client-side conveniences.
## Requirements
### Requirement: Single binary
The system SHALL ship as one executable named `scratchdb`. `scratchdb
--version` SHALL print `scratchdb <version>` and exit with code 0. `scratchdb
--help` SHALL print a usage message to stdout listing `-c`, `--format` with
its values `table`, `csv` and `json`, `--data-dir`, `--connect`,
`--password`, `--user`, `--version` and `--help`, the subcommand `serve` with its
options `--listen` and `--memory` (see the `server` spec), and stating that
without `-c` SQL is read from stdin, or an interactive shell starts when
stdin is a terminal; it SHALL exit with code 0. `scratchdb serve --help`
SHALL print the same message. An unknown option, a missing option value, or
an unknown `--format` value SHALL write a usage message naming the problem
to stderr and exit with code 2.

#### Scenario: Version
- **WHEN** `scratchdb --version` is run
- **THEN** stdout is `scratchdb ` followed by the package version and a line break, and the exit code is 0

#### Scenario: Help
- **WHEN** `scratchdb --help` is run
- **THEN** stdout contains `-c`, `--format`, `table`, `csv`, `json`, `--data-dir`, `SCRATCHDB_DATA_DIR`, `interactive`, `serve`, `--listen`, `--memory`, `SCRATCHDB_PASSWORD`, `--connect`, `--password`, `--user` and `SCRATCHDB_USER`, and the exit code is 0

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
  left-aligned; widths count display columns: a character of East Asian
  Width `W` or `F` (CJK ideographs, fullwidth forms, most emoji) counts 2,
  a combining mark (general category `Mn` or `Me`), a format character
  (`Cf`, except U+00AD) and a Hangul medial or final jamo (U+1160 to
  U+11FF) count 0, every other character, and every byte that is not valid
  UTF-8, counts 1 (Unicode 17.0.0).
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

#### Scenario: Table output aligned by display width
- **WHEN** `scratchdb -c "SELECT '漢字' AS a, 'e' || chr(769) AS b, 'x' AS c UNION ALL SELECT 'ab', 'e', 'y'"` is run
- **THEN** stdout is (the cell in column `b` of the first row is `e` followed by the combining acute accent):
  ```
  +------+---+---+
  | a    | b | c |
  +------+---+---+
  | 漢字 | é | x |
  | ab   | e | y |
  +------+---+---+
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

With line editing (see "Line editing and history"), lines are collected in
the editor's buffer, which the shell receives only once it is finished, so
the statements of a buffer run together when it is finished, and none of
them runs before.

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
- **WHEN** the lines `SELECT 1 AS a; SELECT 2` and `AS b;` are entered without line editing
- **THEN** the result for `a` is printed after the first line, followed by the continuation prompt, and the result for `b` after the second

#### Scenario: With line editing, a buffer runs when it is finished
- **WHEN** the keys `SELECT 1 AS a; SELECT 2`, Enter, `AS b;`, Enter are typed with line editing and `--format csv`
- **THEN** nothing is printed after the first Enter but the continuation prompt `     -> `, and after the second Enter the result for `a` is printed, then the result for `b`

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
The shell SHALL let the user edit the statement being typed before it runs
when stdin and stdout are both terminals and the terminal supports it (on
macOS and Linux: `TERM` is set and is not `dumb`). The editor SHALL hold
the whole statement, over as many lines as it has, in one buffer: the first
line after the prompt `scratchdb> `, every further line after the
continuation prompt `     -> `.

The buffer is finished when, after its last `;` outside string literals,
quoted names and comments, nothing but blanks and comments follows (an
empty buffer and one of only blanks and comments are finished), or when
its first non-blank character is `.` (a meta command). Keys:
- Enter SHALL hand a finished buffer to the shell, wherever the cursor is;
  in an unfinished buffer it SHALL insert a line break at the cursor.
- Alt-Enter (Esc followed by Enter) and Ctrl-J SHALL always insert a line
  break at the cursor.
- Left/Right, Ctrl-B/Ctrl-F move the cursor by one character, across line
  breaks; Home/End, Ctrl-A/Ctrl-E to the start/end of the cursor's line;
- printable characters are inserted at the cursor; Backspace and Ctrl-H
  delete the character before the cursor, Delete the character at it; at
  the start or end of a line they delete the line break, joining the lines;
- Ctrl-K deletes to the end of the cursor's line, or the line break when
  the cursor is at its end; Ctrl-U deletes to the start of the cursor's
  line, or the line break before it when the cursor is at its start; Ctrl-W
  deletes the word before the cursor (blanks and line breaks before it
  first);
- Ctrl-L clears the screen and redraws the prompt and buffer;
- Ctrl-D deletes the character at the cursor; on an empty buffer, or with
  the cursor on an empty last line, it SHALL end input, discarding the
  buffer;
- Ctrl-C SHALL discard the buffer;
- Up/Down (and Ctrl-P/Ctrl-N) move the cursor to the screen row above or
  below, to the column nearest the one it was in; on the buffer's first row,
  Up replaces the buffer with the previous entry of the history, and on its
  last row Down with the next one; moving past the newest entry restores the
  buffer being typed. A recalled entry shows with the cursor at its end.

A character is a UTF-8 code point: cursor movement and deletion never split
one. Characters take display columns as in the table format (see "Output
formats": 2 for wide characters, 0 for combining marks, which stay with
the character before them for cursor movement and deletion). A line longer
than the terminal is wide SHALL continue on the next screen row; a
character that does not fit at the end of a row starts the next one.

Every buffer handed to the shell that is not empty, does not start with a
space and differs from the newest history entry SHALL be added to the
history as one entry, line breaks included; this includes meta commands.
The history SHALL hold the latest 1,000 entries; it is loaded from and
saved to the history file (see "History file"). Ctrl-R starts reverse
search (see "Reverse search"), and Tab completes the word before the
cursor (see "Tab completion"). Without line-editing support the shell
SHALL still show prompts and read plain lines, each handed to the shell
when it is entered; it then neither keeps a history nor reads or writes
the history file.

#### Scenario: Insert and delete in the middle of a line
- **WHEN** the keys `SELECT 13 AS x`, Left ×5, Backspace, `2`, End, `;`, Enter are typed with `--format csv`
- **THEN** stdout shows `x\n12\n`

#### Scenario: Kill to the start and end of the line
- **WHEN** the keys `SELECT 1 AS a;`, Ctrl-U, `SELECT 2 AS b;`, Ctrl-A, Ctrl-K, `SELECT 3 AS c;`, Enter are typed
- **THEN** only the result for `c` is printed

#### Scenario: Delete a word
- **WHEN** the keys `SELECT 1 AS wrong`, Ctrl-W, `a;`, Enter are typed with `--format csv`
- **THEN** stdout shows `a\n1\n`

#### Scenario: Recall a statement from history
- **WHEN** `SELECT 1 AS a;` is entered, then the keys Up, Enter are typed
- **THEN** the result for `a` is printed twice

#### Scenario: Down returns to the buffer being typed
- **WHEN** `SELECT 1 AS a;` is entered, then the keys `SELECT 2 AS b;`, Up, Down, Enter are typed
- **THEN** the result for `a` is printed, then the result for `b`

#### Scenario: Multi-byte characters
- **WHEN** the keys `SELECT 'hé' AS s;`, Left ×7, Backspace, `e`, Enter are typed with `--format csv`
- **THEN** stdout shows `s\nhe\n`

#### Scenario: Edit an earlier line of the statement
- **WHEN** the keys `SELECT 1 AS a,`, Enter, `2 AS b;`, Up, End, Backspace ×2, `x,`, Enter are typed with `--format csv`
- **THEN** the continuation prompt `     -> ` is shown after the first Enter, and stdout shows `x,b\n1,2\n`

#### Scenario: Enter runs a finished statement wherever the cursor is
- **WHEN** the keys `SELECT 1`, Alt-Enter, `AS a;`, Ctrl-A, Up, Enter are typed with `--format csv`
- **THEN** stdout shows `a\n1\n`

#### Scenario: Line breaks on request
- **WHEN** the keys `SELECT 'x`, Ctrl-J, `y' AS s;`, Enter are typed with `--format csv`
- **THEN** stdout shows `s\n"x\ny"\n`

#### Scenario: A statement is one history entry
- **WHEN** the keys `SELECT 1`, Enter, `AS a;`, Enter are typed, then `SELECT 2 AS b;`, Enter, then Up, Up, Enter
- **THEN** the result for `a` is printed twice and the result for `b` once

#### Scenario: A statement typed with a leading space is not added
- **WHEN** the keys ` SELECT 1 AS a;`, Enter, then `SELECT 2 AS b;`, Enter, then Up, Up, Enter are typed with `--format csv`
- **THEN** stdout shows `a\n1\n` once and `b\n2\n` twice

#### Scenario: Up moves between lines before reaching the history
- **WHEN** `SELECT 7 AS a;` is entered, then the keys `SELECT 1`, Enter, `AS b;`, Up, Up, Enter are typed with `--format csv`
- **THEN** stdout shows `a\n7\n` twice, and `b` is not printed

#### Scenario: Joining lines
- **WHEN** the keys `SELECT 1`, Enter, `AS a;`, Home, Backspace, ` `, Enter are typed with `--format csv`
- **THEN** stdout shows `a\n1\n`

#### Scenario: Ctrl-C discards the whole buffer
- **WHEN** the keys `SELECT 1`, Enter, `AS a`, Ctrl-C, then `SELECT 2 AS b;`, Enter are typed
- **THEN** only the result for `b` is printed

#### Scenario: Long lines wrap
- **WHEN** the keys `SELECT 123456789 AS x` are typed on a terminal 20 columns wide
- **THEN** the screen shows `scratchdb> SELECT 12` on the first row and `3456789 AS x` on the second, with the cursor after `x`

#### Scenario: Wide characters take two columns
- **WHEN** the keys `漢字` are typed, then Left
- **THEN** the cursor is 2 columns after the prompt (between `漢` and `字`)

#### Scenario: A wide character that does not fit starts the next row
- **WHEN** the keys `abcdefgh漢` are typed on a terminal 20 columns wide
- **THEN** the first row shows `scratchdb> abcdefgh` and `漢` starts the second row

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

The data directory `:memory:` (exactly that text) SHALL mean a database
held in memory wherever a data directory is named: `--data-dir :memory:`,
`SCRATCHDB_DATA_DIR=:memory:` and the key `data_dir = ":memory:"` of a
config file (see "Config file option"), with the same precedence as any
other directory (option, variable, file). No directory and no file SHALL
be created or read for it, also no `scratchdb.toml`, and
`current_setting('data_dir')` SHALL be NULL. A directory named `:memory:`
SHALL be reachable with another spelling of its path, such as
`./:memory:` or `<dir>/:memory:`.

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

#### Scenario: In memory by the option and the variable
- **WHEN** `scratchdb --data-dir :memory: -c "SELECT current_setting('data_dir') IS NULL AS mem" --format csv` is run, and then the same command without `--data-dir` and with `SCRATCHDB_DATA_DIR` set to `:memory:`
- **THEN** both print `mem\ntrue\n` and exit with code 0, and the working directory holds no entry `:memory:`

#### Scenario: In memory by the config file
- **WHEN** `scratchdb --config <tmp>/m.toml -c "CREATE TABLE t AS SELECT 1 AS a; SELECT current_setting('data_dir') IS NULL AS mem, count(*) AS n FROM t" --format csv` is run, where `<tmp>/m.toml` holds `data_dir = ":memory:"`
- **THEN** it prints `count\n1\n\nmem,n\ntrue,1\n`, exits with code 0, and `<tmp>` holds only `m.toml`

#### Scenario: The variable wins over the file's memory, the option over the variable's
- **WHEN** `scratchdb --config <tmp>/m.toml -c "SELECT current_setting('data_dir') LIKE '%/db2' AS d" --format csv` is run with `SCRATCHDB_DATA_DIR` set to `<tmp>/db2`, and then `scratchdb --data-dir <tmp>/db3 -c "SELECT current_setting('data_dir') LIKE '%/db3' AS d" --format csv` with `SCRATCHDB_DATA_DIR` set to `:memory:`
- **THEN** both print `d\ntrue\n`, and `<tmp>/db2` and `<tmp>/db3` are data directories

#### Scenario: A directory named :memory:
- **WHEN** `scratchdb --data-dir <tmp>/:memory: -c "SELECT current_setting('data_dir') LIKE '%/:memory:' AS d" --format csv` is run
- **THEN** it prints `d\ntrue\n`, and `<tmp>/:memory:` is a data directory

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

### Requirement: Client mode
`scratchdb --connect <uri>` (also `--connect=<uri>`) SHALL run SQL against
a running `scratchdb serve` over Arrow Flight SQL instead of opening a
database of its own: SQL from `-c`, from stdin, or the interactive shell,
with the same `--format` values, as "Non-interactive execution" and
"Interactive shell" specify. `<uri>` SHALL be `grpc://<host>:<port>` or
`grpc+tls://<host>:<port>`, the forms the server prints in its connection
hint; `<host>:<port>` without a
scheme SHALL mean `grpc://<host>:<port>`, and a missing port SHALL mean
50051 (the default listener of `serve`). The host SHALL be an IPv4 or IPv6
address (an IPv6 address in brackets) or a host name. Any other scheme, an empty host, a port outside 1 to 65535, and anything
after the port (a path, a query) SHALL be usage errors naming the URI.
`--connect` together with `--data-dir` or `--config` SHALL be a usage
error; `SCRATCHDB_DATA_DIR` and `SCRATCHDB_CONFIG` SHALL be ignored in
client mode.

With `grpc+tls://` the CLI SHALL connect over TLS (1.2 or 1.3), offer the
ALPN protocol `h2`, send a host name (not an address) as the server name,
and verify the server's certificate before sending anything else: its
chain SHALL lead to a trusted root, it SHALL be valid at the current time,
and it SHALL name the host of the URI (a DNS name, or an IP address for an
address). The trusted roots SHALL be the PEM certificates of the file
named by `--tls-ca <path>` (also `--tls-ca=<path>`), else by the
environment variable `SCRATCHDB_TLS_CA` (an empty variable counts as
unset), else the operating system's trusted roots. There SHALL be no way
to skip verification. A failed verification SHALL be an `io` error whose
message names the URI and contains `certificate`; nothing SHALL run and
the exit code SHALL be 1. A `--tls-ca` file that cannot be read or holds
no PEM certificate SHALL be an `io` error naming the path (exit code 1,
nothing connects). `--tls-ca` without `--connect`, or with a `grpc://`
URI, SHALL be a usage error naming `--tls-ca`; `SCRATCHDB_TLS_CA` SHALL be
ignored for `grpc://`. A `grpc://` URI of a server speaking TLS, and a
`grpc+tls://` URI of a plaintext server, SHALL fail as a connection that
cannot be made (`io`, naming the URI).

The CLI SHALL authenticate as the user and with the password of "Password
in client mode" before running anything. All statements of one run (a script, `-c`,
or a whole shell session) SHALL run in one server session, so session
settings, an open transaction and prepared statements carry over from one
statement to the next; the session SHALL be closed when the CLI ends,
which rolls back a transaction left open.

Results SHALL be printed exactly as the local CLI prints the same result:
the same column names, value text, alignment, NULL and empty-string
rendering, in every format, for every type the server sends, nested types
included; `TIMESTAMP WITH TIME ZONE` values SHALL be shown in the time zone
of the server session that computed them. A statement without result
columns prints nothing, as locally. A failing statement SHALL print the
server's error as "Error output" specifies, with its category and hint.

Failures of the connection itself SHALL be `io` errors whose message names
the URI: a server that cannot be reached, a refused password, and a
connection lost during a statement. When the server cannot be reached or
refuses the password, nothing SHALL run and the exit code SHALL be 1. A
connection lost while a script runs SHALL fail that statement (exit code
1); in the interactive shell, it and every later statement SHALL fail with
the same error, and the shell SHALL continue.

The interactive shell in client mode SHALL print `scratchdb <version>
(connected to <uri>)` as its first line, `<uri>` in its `grpc://` or `grpc+tls://` form,
followed by the second line and prompt "Interactive shell" specifies.

#### Scenario: A query through the server
- **WHEN** a server runs on port `<p>` with the password `pw` (`SCRATCHDB_PASSWORD=pw scratchdb serve --memory --listen flight=0`), and `scratchdb --connect grpc://127.0.0.1:<p> --password pw -c "SELECT 10 AS a, 'x' AS name, NULL AS b"` is run
- **THEN** stdout is the same bordered table the local CLI prints for that query (`|  a | name | b    |` and `| 10 | x    | NULL |`), and the exit code is 0

#### Scenario: A bare host and port
- **WHEN** `scratchdb --connect 127.0.0.1:<p> --password pw -c "SELECT 1 AS a" --format csv` is run against that server
- **THEN** stdout is `a\n1\n` and the exit code is 0

#### Scenario: Statements share one server session
- **WHEN** `scratchdb --connect grpc://127.0.0.1:<p> --password pw --format csv -c "SET TimeZone = 'Asia/Tokyo'; CREATE TABLE t (x INTEGER); BEGIN; INSERT INTO t VALUES (1), (NULL); SELECT current_setting('TimeZone') AS z, count(*) AS n, count(x) AS nx FROM t; COMMIT"` is run
- **THEN** stdout is `count\n2\n\nz,n,nx\nAsia/Tokyo,2,1\n` and the exit code is 0

#### Scenario: Changes are the server's
- **WHEN** after the previous scenario `scratchdb --connect grpc://127.0.0.1:<p> --password pw -c "SELECT count(*) AS n FROM t" --format csv` is run
- **THEN** stdout is `n\n2\n`: the table and its rows live in the server's database

#### Scenario: A transaction left open is rolled back
- **WHEN** `scratchdb --connect grpc://127.0.0.1:<p> --password pw -c "BEGIN; INSERT INTO t VALUES (3)"` ends, and then `scratchdb --connect grpc://127.0.0.1:<p> --password pw -c "SELECT count(*) AS n FROM t" --format csv` is run
- **THEN** the second prints `n\n2\n`

#### Scenario: Every format and nested types
- **WHEN** `SELECT [1, NULL, 3] AS l, {'a': 1, 'b': 'x'} AS s, MAP {'k': 2} AS m, X'AB01' AS b, '' AS e, CAST('1.50' AS DECIMAL(5,2)) AS d, DATE '2024-01-05' AS dt, INTERVAL '1 day' AS i, CAST('a0eebc99-9c0b-4ef8-bb6d-6bb9bd380a11' AS UUID) AS u, CAST(1.5 AS REAL) AS r, true AS t, TIMESTAMPTZ '2024-07-01 12:00:00+00' AS tz, [] AS el, NULL AS n` is run through the server with `--format table`, `--format csv` and `--format json`
- **THEN** each output equals what `scratchdb -c` prints for the same query and format locally

#### Scenario: Time zones of the server session
- **WHEN** `scratchdb --connect grpc://127.0.0.1:<p> --password pw --format csv -c "SET TimeZone = 'Asia/Kolkata'; SELECT TIMESTAMPTZ '2024-07-01 12:00:00+00' AS t"` is run
- **THEN** stdout is `t\n2024-07-01 17:30:00+05:30\n`

#### Scenario: An empty result and a statement without columns
- **WHEN** `scratchdb --connect grpc://127.0.0.1:<p> --password pw --format json -c "SET TimeZone = 'UTC'; SELECT 1 AS x WHERE false"` is run
- **THEN** stdout is `[]\n` and the exit code is 0

#### Scenario: A failing statement
- **WHEN** `scratchdb --connect grpc://127.0.0.1:<p> --password pw --format csv -c "SELECT 1 AS a; SELECT 1 / 0; SELECT 3 AS c"` is run
- **THEN** stdout is `a\n1\n`, stderr contains `Error [execution]:`, `division by zero` and a line starting with `Hint:`, and the exit code is 1

#### Scenario: Statements from stdin
- **WHEN** `scratchdb --connect grpc://127.0.0.1:<p> --password pw --format csv` is run with `SELECT 1 AS a; SELECT 2 AS b;` on stdin (not a terminal)
- **THEN** stdout is `a\n1\n\nb\n2\n` and the exit code is 0

#### Scenario: The interactive shell
- **WHEN** the CLI is started with `--connect grpc://127.0.0.1:<p> --password pw --format csv` on a terminal, and the lines `SET TimeZone = 'UTC';`, `SELECT 1`, `AS a;`, `SELEC 2;` and `.quit` are entered
- **THEN** stdout begins with `scratchdb <version> (connected to grpc://127.0.0.1:<p>)`, then the line with `.help`; the second statement prints `a\n1\n` after a continuation prompt, the third prints an error containing `Error [syntax]:` to stderr, and the exit code is 0

#### Scenario: No server
- **WHEN** `scratchdb --connect grpc://127.0.0.1:<q> --password pw -c "SELECT 1"` is run, where nothing listens on port `<q>`
- **THEN** stderr contains `Error [io]:` and `grpc://127.0.0.1:<q>`, stdout is empty, and the exit code is 1

#### Scenario: A lost connection in the shell
- **WHEN** a shell connected to a server enters `SELECT 1 AS a;`, the server is stopped, and the shell enters `SELECT 2 AS b;` and `SELECT 3 AS c;`
- **THEN** the first prints `a` and `1`, each later statement prints an error containing `Error [io]:` and `grpc://127.0.0.1:<p>` to stderr, and the shell exits with code 0 at `.quit`

#### Scenario: Usage errors
- **WHEN** each of `scratchdb --connect`, `scratchdb --tls-ca ca.pem -c "SELECT 1"`, `scratchdb --connect grpc://127.0.0.1:50051 --tls-ca ca.pem -c "SELECT 1"`, `scratchdb --connect http://127.0.0.1:50051 -c "SELECT 1"`, `scratchdb --connect grpc://127.0.0.1:70000 -c "SELECT 1"`, `scratchdb --connect grpc:// -c "SELECT 1"`, `scratchdb --connect grpc://127.0.0.1:50051/db -c "SELECT 1"`, `scratchdb --connect 127.0.0.1:50051 --data-dir d -c "SELECT 1"` and `scratchdb --connect 127.0.0.1:50051 --config c.toml -c "SELECT 1"` is run
- **THEN** each writes a usage message to stderr naming the problem (`--connect`, `--tls-ca`, `--tls-ca`, `http://`, `70000`, the URI, `--data-dir`, `--config`), connects to nothing, creates no file, and exits with code 2

#### Scenario: The data directory variable is ignored
- **WHEN** `scratchdb --connect grpc://127.0.0.1:<p> --password pw -c "SELECT current_setting('data_dir') IS NULL AS mem" --format csv` is run with `SCRATCHDB_DATA_DIR` set to `<tmp>/other`, against a server started with `--memory`
- **THEN** stdout is `mem\ntrue\n` and `<tmp>/other` does not exist

#### Scenario: A query over TLS
- **WHEN** a server speaks TLS on port `<p>` with the password `pw` and the test certificate (`server` spec, "A TLS server"; issued for `127.0.0.1` and `localhost` by `testdata/tls/ca.pem`), and `scratchdb --connect grpc+tls://127.0.0.1:<p> --tls-ca testdata/tls/ca.pem --password pw -c "SELECT 1 AS a" --format csv` is run, and then the same with `grpc+tls://localhost:<p>`
- **THEN** both print `a\n1\n` and exit with code 0

#### Scenario: Trusted roots from the variable
- **WHEN** `scratchdb --connect grpc+tls://127.0.0.1:<p> --password pw -c "SELECT 1 AS a" --format csv` is run against that server with `SCRATCHDB_TLS_CA=testdata/tls/ca.pem`
- **THEN** stdout is `a\n1\n` and the exit code is 0

#### Scenario: A certificate the system does not trust
- **WHEN** `scratchdb --connect grpc+tls://127.0.0.1:<p> --password pw -c "SELECT 1"` is run against that server without `--tls-ca` and without `SCRATCHDB_TLS_CA` (the operating system's roots do not include the test authority)
- **THEN** stderr contains `Error [io]:`, `grpc+tls://127.0.0.1:<p>` and `certificate`, stdout is empty, and the exit code is 1

#### Scenario: A certificate for another host
- **WHEN** the server speaks TLS with `testdata/tls/wronghost.pem` and `wronghost.key` (issued by `ca.pem` for `db.example` only), and `scratchdb --connect grpc+tls://127.0.0.1:<p> --tls-ca testdata/tls/ca.pem --password pw -c "SELECT 1"` is run
- **THEN** stderr contains `Error [io]:` and `certificate`, and the exit code is 1

#### Scenario: An expired certificate
- **WHEN** the server speaks TLS with `testdata/tls/expired.pem` and `expired.key`, and `scratchdb --connect grpc+tls://127.0.0.1:<p> --tls-ca testdata/tls/ca.pem --password pw -c "SELECT 1"` is run
- **THEN** stderr contains `Error [io]:` and `certificate`, and the exit code is 1

#### Scenario: Scheme and server disagree
- **WHEN** `scratchdb --connect grpc://127.0.0.1:<p> --password pw -c "SELECT 1"` is run against the TLS server, and `scratchdb --connect grpc+tls://127.0.0.1:<q> --tls-ca testdata/tls/ca.pem --password pw -c "SELECT 1"` against a plaintext server on port `<q>`
- **THEN** both write `Error [io]:` and their URI to stderr, print nothing to stdout, and exit with code 1

#### Scenario: A file of trusted roots that is no certificate
- **WHEN** `scratchdb --connect grpc+tls://127.0.0.1:<p> --tls-ca <tmp>/none.pem --password pw -c "SELECT 1"` is run, and then with `--tls-ca testdata/tls/server-ec.key`
- **THEN** both write `Error [io]:` and the path given to stderr, and exit with code 1

#### Scenario: The shell over TLS
- **WHEN** the CLI is started with `--connect grpc+tls://127.0.0.1:<p> --tls-ca testdata/tls/ca.pem --password pw` on a terminal and `.quit` is entered
- **THEN** stdout begins with `scratchdb <version> (connected to grpc+tls://127.0.0.1:<p>)`

### Requirement: Password in client mode
In client mode the CLI SHALL sign in as the user named by `--user <name>`
(also `--user=<name>`), else by the environment variable `SCRATCHDB_USER`
(empty counts as unset), else as `scratchdb`. It SHALL take the password
from `--password <pw>` (also `--password=<pw>`), else from the environment
variable `SCRATCHDB_PASSWORD` (the variable `serve` reads; empty counts as
unset), else, when stdin is a terminal, from a prompt `Password for
<user> at <uri>: ` on stdout that reads one line without echoing it.
Without any of them the CLI SHALL write a usage message that names
`--password` and `SCRATCHDB_PASSWORD` and exit with code 2. `--password`
or `--user` without `--connect`, and either with an empty value, SHALL be
usage errors naming the option. A user or password the server refuses
SHALL be an `io` error naming the URI and the server's reason, and the exit
code SHALL be 1.

#### Scenario: Password from the option
- **WHEN** `scratchdb --connect grpc://127.0.0.1:<p> --password pw -c "SELECT 1 AS a" --format csv` is run against a server with the password `pw`, with `SCRATCHDB_PASSWORD` set to `wrong`
- **THEN** stdout is `a\n1\n` and the exit code is 0

#### Scenario: Password from the environment
- **WHEN** `scratchdb --connect grpc://127.0.0.1:<p> -c "SELECT 1 AS a" --format csv` is run with `SCRATCHDB_PASSWORD=pw`
- **THEN** stdout is `a\n1\n` and the exit code is 0

#### Scenario: Password from a prompt
- **WHEN** `scratchdb --connect grpc://127.0.0.1:<p> -c "SELECT 1 AS a" --format csv` is run on a terminal without `SCRATCHDB_PASSWORD`, and `pw` is typed at the prompt
- **THEN** stdout shows `Password for scratchdb at grpc://127.0.0.1:<p>: `, does not show `pw`, then `a\n1\n`, and the exit code is 0

#### Scenario: No password
- **WHEN** `scratchdb --connect grpc://127.0.0.1:<p> -c "SELECT 1"` is run with stdin not a terminal and without `SCRATCHDB_PASSWORD`
- **THEN** stderr contains `--password` and `SCRATCHDB_PASSWORD`, nothing is executed, and the exit code is 2

#### Scenario: A wrong password
- **WHEN** `scratchdb --connect grpc://127.0.0.1:<p> --password wrong -c "SELECT 1"` is run against a server with the password `pw`
- **THEN** stderr contains `Error [io]:`, `grpc://127.0.0.1:<p>` and `password authentication failed`, stdout is empty, and the exit code is 1

#### Scenario: --password without --connect
- **WHEN** `scratchdb --password pw -c "SELECT 1"` is run
- **THEN** stderr contains `--password`, `--connect` and a usage message, and the exit code is 2

#### Scenario: Another user
- **WHEN** the server has the user `alice` with the password `apw`, and `scratchdb --connect grpc://127.0.0.1:<p> --user alice --password apw -c "SELECT current_user AS u" --format csv` is run, and then the same with `SCRATCHDB_USER=alice` instead of `--user alice`
- **THEN** stdout is `u\nalice\n` both times and the exit code is 0

#### Scenario: The prompt names the user
- **WHEN** `scratchdb --connect grpc://127.0.0.1:<p> --user alice -c "SELECT 1"` is run on a terminal without `SCRATCHDB_PASSWORD`
- **THEN** stdout shows `Password for alice at grpc://127.0.0.1:<p>: `

#### Scenario: --user without --connect, or empty
- **WHEN** `scratchdb --user alice -c "SELECT 1"` and `scratchdb --connect grpc://127.0.0.1:<p> --user= --password pw -c "SELECT 1"` are run
- **THEN** both write a usage message containing `--user` to stderr, nothing is executed, and the exit code is 2

### Requirement: History file
With line editing, the shell SHALL keep its history in a history file
across sessions. The file is `$SCRATCHDB_HISTORY` when that variable is
set and not empty; otherwise `<home>/.scratchdb/history`, where `<home>` is
`$HOME`. When `SCRATCHDB_HISTORY` is set to the empty string, or it is
unset and `HOME` is unset or empty, no history file is read or written and
the history lasts for the session only.

At its first prompt with line editing, the shell SHALL load the newest
1,000 entries of the file into the history, oldest first; a missing file is
an empty history. The file is UTF-8 text with one entry per line, each line
ended by a line break; in an entry a line break is written as `\n` and a
backslash as `\\`, and on loading a backslash followed by any other
character is kept as written. Empty lines and lines that are not valid
UTF-8 are skipped. When the file holds more than 2,000 lines, or its last
line has no line break (a write cut off), the shell SHALL replace it
atomically by a file of its newest 1,000 entries, without the cut-off line.

Every entry added to the history SHALL be appended to the file at once as
one line, unless it carries a secret: a statement whose first words are
`CREATE USER` or `ALTER USER` and that contains the word `PASSWORD`, or whose
first words are `CREATE`, optionally `OR REPLACE`, optionally `PERSISTENT`,
`TEMPORARY` or `TEMP`, then `SECRET` (words matched case-insensitively, as
the tokenizer reads them, outside strings and comments; for a buffer of
several statements, any of them). Such an entry stays in the session's
history. Appends from shells running at the same time SHALL each be one
whole line; each shell's history holds what it loaded and its own entries.
The shell SHALL create the directory `<home>/.scratchdb` with permissions
`0700` and the file with `0600` when they are missing; it creates no other
directory.

When the file cannot be read, replaced or written, the shell SHALL print one
line to stderr, `warning: history file <path>: <reason>`, and use no history
file for the rest of the session; statements run as before.

#### Scenario: Statements survive the session
- **WHEN** a shell with `HOME=<dir>` runs `SELECT 1 AS a;` and ends, then a second shell with the same `HOME` gets the keys Up, Enter with `--format csv`
- **THEN** the second shell prints `a\n1\n`, and `<dir>/.scratchdb/history` holds the line `SELECT 1 AS a;`

#### Scenario: Where the file is created
- **WHEN** a shell with `HOME=<dir>` (no `.scratchdb` directory yet) runs `SELECT 1;`
- **THEN** `<dir>/.scratchdb` exists with permissions `0700` and `<dir>/.scratchdb/history` with `0600`

#### Scenario: A multi-line statement is one line of the file
- **WHEN** the keys `SELECT 'a\b`, Ctrl-J, `c' AS s;`, Enter are typed, then a second shell gets the keys Up, Enter with `--format csv`
- **THEN** the file holds the line `SELECT 'a\\b\nc' AS s;` and the second shell prints `s\n"a\\b\nc"\n` (the value `a\b`, a line break, `c`)

#### Scenario: SCRATCHDB_HISTORY names the file or turns it off
- **WHEN** a shell with `SCRATCHDB_HISTORY=<dir>/h.txt` runs `SELECT 1;`, and a shell with `SCRATCHDB_HISTORY=` (empty) and `HOME=<dir2>` runs `SELECT 2;`
- **THEN** `<dir>/h.txt` holds the line `SELECT 1;`, and nothing is created under `<dir2>`

#### Scenario: The newest 1,000 entries are loaded
- **WHEN** the file holds 1,500 lines `SELECT <n>;` for n = 1 to 1,500 and a shell starts
- **THEN** its history holds `SELECT 501;` to `SELECT 1500;`, and the file still has 1,500 lines

#### Scenario: A long file is trimmed when loaded
- **WHEN** the file holds 2,500 lines `SELECT <n>;` for n = 1 to 2,500 and a shell starts and gets the keys Up, Enter
- **THEN** the file holds the 1,000 lines `SELECT 1501;` to `SELECT 2500;` and then the run statement, and its permissions are `0600`

#### Scenario: A cut-off last line is dropped
- **WHEN** the file holds `SELECT 1;\nSELECT 2;\nSELEC` (no line break at the end) and a shell starts and runs `SELECT 3;`
- **THEN** the file holds the lines `SELECT 1;`, `SELECT 2;`, `SELECT 3;`

#### Scenario: Invalid lines are skipped
- **WHEN** the file holds the lines `SELECT 1;`, an empty line, the bytes `0xff 0xfe`, `SELECT 2;` and a shell gets the keys Up, Up, Enter
- **THEN** the shell runs `SELECT 1;`

#### Scenario: Statements with secrets are not saved
- **WHEN** the keys `create user bob with password 'x';`, Enter, `CREATE OR REPLACE SECRET s (TYPE s3);`, Enter, `SELECT 'password' AS p;`, Enter are typed, then Up, Up, Enter
- **THEN** the file holds only the line `SELECT 'password' AS p;`, and Up, Up recalls `CREATE OR REPLACE SECRET s (TYPE s3);` in the session

#### Scenario: Two shells append to one file
- **WHEN** two shells share a history file and enter, in turn, `SELECT 1;` (first shell), `SELECT 2;` (second), `SELECT 3;` (first)
- **THEN** the file holds the three lines in that order, and Up in the first shell recalls `SELECT 3;`, then `SELECT 1;`

#### Scenario: A file that cannot be written
- **WHEN** `SCRATCHDB_HISTORY` names a file in a directory that does not exist and `SELECT 1 AS a;`, then `SELECT 2 AS b;` are entered with `--format csv`
- **THEN** stderr shows one line starting `warning: history file ` and naming the path, and stdout shows `a\n1\n` and `b\n2\n`

### Requirement: Reverse search
With line editing, Ctrl-R SHALL start reverse search. While searching, the
prompt `scratchdb> ` is replaced by `(search)'<text>': ` (by `(failed
search)'<text>': ` when nothing matches), followed by the match drawn as a
buffer (further lines after the continuation prompt), or by the buffer that
was being typed while there is no match yet. An entry matches when it
contains the search text; the comparison ignores case (Unicode simple case
mapping) while the text has no upper-case letter, and is exact otherwise.

Keys while searching:
- a printable character extends the text and searches from the shown match
  (from the newest entry when there is none) towards older entries;
  Backspace shortens the text and searches again from the newest entry;
- Ctrl-R moves to the next older match; when there is none the prompt says
  `failed search` and the match stays;
- Enter ends the search with the match (or the typed buffer) in the buffer,
  cursor at its end, and then acts as Enter does: a finished buffer runs;
- Esc (alone), Ctrl-A, Ctrl-E and the arrow keys end the search with the
  match in the buffer, cursor at its end, and then act as they do;
- Ctrl-G and Ctrl-C end the search and restore the buffer that was being
  typed and its cursor;
- any other control key ends the search with the match in the buffer and
  then acts as it does.

#### Scenario: Find and run an older statement
- **WHEN** `SELECT 1 AS a;`, `SELECT 2 AS b;` and `SELECT 3 AS c;` are entered, then the keys Ctrl-R, `as b`, Enter are typed with `--format csv`
- **THEN** stdout shows `b\n2\n` twice and `a\n1\n` and `c\n3\n` once each

#### Scenario: Ctrl-R steps to older matches
- **WHEN** `SELECT 1 AS x;`, `SELECT 2 AS x;` are entered, then the keys Ctrl-R, `x;`, Ctrl-R, Enter are typed with `--format csv`
- **THEN** the statement `SELECT 1 AS x;` runs a second time

#### Scenario: Smart case
- **WHEN** `SELECT 1 AS up;` and `select 2 as low;` are entered, then the keys Ctrl-R, `AS`, Enter, then Ctrl-R, `as`, Ctrl-R, Enter are typed with `--format csv`
- **THEN** `AS` matches exactly and finds `SELECT 1 AS up;` (not the newer `select 2 as low;`); `as` ignores case, finds `SELECT 1 AS up;` (now the newest) and with Ctrl-R `select 2 as low;`; stdout shows `up\n1\n` twice and `low\n2\n` twice

#### Scenario: Esc keeps the match for editing
- **WHEN** `SELECT 1 AS a;` is entered, then the keys Ctrl-R, `1 AS`, Esc, Backspace, `b;`, Enter are typed with `--format csv`
- **THEN** stdout shows `a\n1\n` once and `ab\n1\n` once

#### Scenario: Ctrl-G restores the typed buffer
- **WHEN** `SELECT 1 AS a;` is entered, then the keys `SELECT 2 AS b;`, Ctrl-R, `AS a`, Ctrl-G, Enter are typed with `--format csv`
- **THEN** stdout shows `a\n1\n` once and `b\n2\n` once

#### Scenario: The search prompt
- **WHEN** `SELECT 1 AS a;` is entered, then the keys Ctrl-R, `a;` are typed, then `z`
- **THEN** the screen shows `(search)'a;': SELECT 1 AS a;`, then `(failed search)'a;z': SELECT 1 AS a;`

#### Scenario: A multi-line match
- **WHEN** the keys `SELECT 1`, Enter, `AS a;`, Enter are typed, then Ctrl-R, `as a`
- **THEN** the screen shows `(search)'as a': SELECT 1` and, on the next row, the continuation prompt and `AS a;`

#### Scenario: No match
- **WHEN** no statement was entered and the keys `SELECT 1 AS a;`, Ctrl-R, `zz`, Enter are typed with `--format csv`
- **THEN** the screen shows `(failed search)'zz': SELECT 1 AS a;` and stdout shows `a\n1\n`

### Requirement: Tab completion
With line editing, Tab SHALL complete the word before the cursor: the
characters of an unquoted name (letters, digits, `_`, and every non-ASCII
character) directly before it, possibly none. Which candidates are
offered depends on where the word is in its statement (the text after the
last `;` before it):
- the statement's first word: statement keywords;
- a word after `FROM`, `JOIN`, `INTO`, `UPDATE`, `TABLE`, `VIEW` or
  `DESCRIBE`, or after a comma in a `FROM` list: the tables and views of
  the schema `public`, the schemas of the main catalog, the attached
  catalogs and the table functions;
- a word after `SET` or `RESET` (also after `SET GLOBAL`, `SESSION` or
  `LOCAL`): setting names; the second word of `SHOW`: setting names and
  `ALL`, `TABLES`, `SCHEMAS`, `DATABASES`;
- a word after `q.` or `c.s.`: the tables and views that name would
  qualify (schema `q`, or catalog `q`'s schema `public`; `c.s`), the
  schemas of catalog `q`, and, outside `FROM` positions, the columns of
  the table, view or alias `q` (`c.s`) that the statement names;
- any other word: the columns of the tables and views the statement
  names, before or after the cursor, functions and keywords;
- a buffer that is a meta command: `.help`, `.quit`.

Names SHALL be read through SQL from `information_schema` when Tab is
pressed, in the shell's session: they include objects created in the
session's open transaction, and in client mode they are the server's.
Reading them SHALL NOT add to the history or print anything; when it
fails, only keywords are offered.

A candidate matches when it starts with the word, ignoring ASCII case. A
keyword is inserted in lower case when the word has a letter and all its
letters are lower case, otherwise in upper case. A name is inserted in its
stored spelling, in double quotes when it is not an unquoted name (it is
empty, starts with a digit, holds another character than letters, digits
and `_`, or is a reserved word).

When exactly one candidate matches, it SHALL replace the word; if the
cursor is then at the end of its line, a space follows it, `(` after a
function, `.` after a schema or catalog, nothing after a meta command.
When several match, Tab SHALL extend the word to their longest common
prefix (ignoring ASCII case) if that adds characters and is an unquoted
name; otherwise it SHALL list the candidates below the statement, sorted
ignoring case, in columns fitting the terminal width, at most 100 of them
followed by `(<n> more)`, and draw the prompt and statement again below
the list. When none matches, Tab changes nothing.

Tab SHALL change nothing inside a string literal, quoted name or comment,
in a number, and when the word is empty and only blanks come before the
cursor on its line.

#### Scenario: Complete a keyword in the case typed
- **WHEN** the keys `sel`, Tab, `1 AS a;`, Enter are typed, then `SEL`, Tab, `2 AS b;`, Enter, with `--format csv`
- **THEN** the history holds `select 1 AS a;` and `SELECT 2 AS b;`, and stdout shows `a\n1\n` and `b\n2\n`

#### Scenario: Complete a table after FROM
- **WHEN** `CREATE TABLE orders (customer VARCHAR, amount INTEGER);` is entered, then the keys `SELECT count(*) AS n FROM ord`, Tab, `;`, Enter are typed with `--format csv`
- **THEN** the statement run is `SELECT count(*) AS n FROM orders ;` and stdout shows `n\n0\n`

#### Scenario: Complete a column of a table named later in the statement
- **WHEN** `CREATE TABLE orders (customer VARCHAR, amount INTEGER);` is entered, then the keys `SELECT cus FROM orders;`, Left ×13, Tab, Enter are typed
- **THEN** the statement run is `SELECT customer FROM orders;`

#### Scenario: Complete a column through an alias
- **WHEN** `CREATE TABLE orders (customer VARCHAR, amount INTEGER);` is entered, then the keys `SELECT o.am FROM orders o;`, Left ×15, Tab, Enter are typed
- **THEN** the statement run is `SELECT o.amount FROM orders o;`

#### Scenario: Complete a table of a schema
- **WHEN** `CREATE SCHEMA sales; CREATE TABLE sales.items (a INTEGER);` is entered, then the keys `SELECT * FROM sal`, Tab, `it`, Tab are typed
- **THEN** the buffer is `SELECT * FROM sales.items ` (the schema followed by `.`)

#### Scenario: Complete a function
- **WHEN** the keys `SELECT upp`, Tab, `'a') AS u;`, Enter are typed with `--format csv`
- **THEN** the statement run is `SELECT upper('a') AS u;` and stdout shows `u\nA\n`

#### Scenario: Complete a setting
- **WHEN** the keys `SET time`, Tab are typed, and in a second buffer `SHOW tab`, Tab
- **THEN** the buffers are `SET TimeZone ` and `SHOW tables `

#### Scenario: Several candidates: common prefix, then a list
- **WHEN** `CREATE TABLE orders (a INTEGER); CREATE TABLE order_lines (a INTEGER);` is entered, then the keys `SELECT * FROM or`, Tab, Tab are typed on a terminal 80 columns wide
- **THEN** the first Tab makes the buffer `SELECT * FROM order`; the second leaves it unchanged and shows `order_lines  orders` on the row below the statement, followed by the prompt and the statement drawn again

#### Scenario: Only the first 100 candidates are listed
- **WHEN** 105 tables `t000` to `t104` exist and the keys `SELECT * FROM t`, Tab are typed
- **THEN** `t000` to `t099` are listed, then `(5 more)`, and the buffer is unchanged

#### Scenario: A name that needs quotes
- **WHEN** `CREATE TABLE "My Table" (a INTEGER);` is entered, then the keys `SELECT a FROM my`, Tab, `;`, Enter are typed with `--format csv`
- **THEN** the statement run is `SELECT a FROM "My Table" ;`

#### Scenario: No match, inside a string, at the start of a line
- **WHEN** the keys `SELECT zzq`, Tab are typed; and in other buffers `SELECT 'sel`, Tab; `SELECT 1 -- sel`, Tab; `SELECT`, Alt-Enter, Tab
- **THEN** each buffer stays as typed

#### Scenario: Completion sees the open transaction
- **WHEN** `BEGIN; CREATE TABLE fresh (a INTEGER);` is entered, then the keys `SELECT * FROM fr`, Tab are typed
- **THEN** the buffer is `SELECT * FROM fresh `

#### Scenario: A meta command
- **WHEN** the keys `.he`, Tab, Enter are typed
- **THEN** the help text is printed

#### Scenario: Completion in client mode
- **WHEN** a server holds the table `remote_items`, and the shell connected to it with `--connect` gets the keys `SELECT count(*) AS n FROM remote_`, Tab, `;`, Enter with `--format csv`
- **THEN** stdout shows `n\n0\n`

#### Scenario: Completion queries are not in the history
- **WHEN** the keys `SELECT * FROM o`, Tab, Ctrl-C are typed, then Up
- **THEN** the buffer stays empty: no history entry was added

### Requirement: Syntax highlighting
With line editing, the shell SHALL draw the buffer being edited with
colors, using the terminal's basic SGR codes (written here with `ESC` for
the escape character):
- a keyword: blue, `ESC[34m`;
- a type name: dim cyan, `ESC[2;36m`;
- a string literal (`'...'`, `X'...'`): red, `ESC[31m`;
- a number (`42`, `1.5`, `.5`, `1e3`): green, `ESC[32m`;
- a comment (`-- ...` to the end of its line, `/* ... */`): green,
  `ESC[32m`;
each followed by `ESC[0m` where it ends. Everything else (names, quoted
names, operators, punctuation, parameters, blanks) SHALL be drawn without
a color code.

A keyword is a word (an unquoted name) that equals, ignoring ASCII case,
one of the keywords Tab completion offers: the statement keywords (`ABORT`
... `WITH`) and the other keywords, type names included (`ALL` ...
`ZONE`). A type name is one of these keywords that names a built-in type:
`BIGINT`, `BOOLEAN`, `BYTEA`, `DATE`, `DECIMAL`, `DOUBLE`, `INTEGER`,
`INTERVAL`, `REAL`, `SMALLINT`, `TIME`, `TIMESTAMP`, `TINYINT`, `UUID`,
`VARCHAR`. Both are colored wherever they stand, also where they serve as
a name (`date` in `SELECT date FROM t`). Function names that are not
keywords (`upper`, `count`) stay plain.

A string literal, quoted name or block comment that is not closed SHALL be
drawn as what it started (a string or comment colored, a quoted name
plain) to the end of the buffer. A character the tokenizer cannot read
(`#`) is drawn plain, and the rest of the buffer is still highlighted.

No color SHALL be active while a prompt is drawn: before every row break
the editor draws inside a colored token (a line break of the buffer or a
wrapped row) it SHALL write `ESC[0m`, and it SHALL write the token's code
again where the token continues. The prompt `scratchdb> `, the
continuation prompt, the reverse-search prompt and Tab's candidate list
SHALL be drawn plain; the match shown while searching is highlighted like
any buffer. A buffer whose first non-blank character is `.` (a meta
command) SHALL be drawn plain. The text handed to the shell and kept in
the history SHALL be the typed text, without color codes.

Highlighting SHALL be off when the environment variable `NO_COLOR` is set
to a non-empty value. Without line editing (stdin or stdout not a
terminal, `TERM` unset, empty, `dumb`, `cons25` or `emacs`) the shell
SHALL write no color codes.

#### Scenario: Keywords, strings, numbers and comments
- **WHEN** the keys `SELECT 'a' AS s, 42 -- note` are typed
- **THEN** the screen shows `ESC[34mSELECTESC[0m ESC[31m'a'ESC[0m ESC[34mASESC[0m s, ESC[32m42ESC[0m ESC[32m-- noteESC[0m`

#### Scenario: Type names
- **WHEN** the keys `SELECT CAST(x AS integer), INTERVAL 3 DAY` are typed
- **THEN** the screen shows `ESC[34mSELECTESC[0m ESC[34mCASTESC[0m(x ESC[34mASESC[0m ESC[2;36mintegerESC[0m), ESC[2;36mINTERVALESC[0m ESC[32m3ESC[0m DAY`

#### Scenario: Keywords in any case and in place of names
- **WHEN** the keys `select date, upper(x) from t` are typed
- **THEN** the screen shows `ESC[34mselectESC[0m ESC[2;36mdateESC[0m, upper(x) ESC[34mfromESC[0m t`

#### Scenario: Binary strings, decimals, block comments and quoted names
- **WHEN** the keys `SELECT X'0a', 1.5e3 /* c */ AS "Select"` are typed
- **THEN** the screen shows `ESC[34mSELECTESC[0m ESC[31mX'0a'ESC[0m, ESC[32m1.5e3ESC[0m ESC[32m/* c */ESC[0m ESC[34mASESC[0m "Select"`

#### Scenario: An unclosed string is colored to the end
- **WHEN** the keys `SELECT 'ab` are typed
- **THEN** the screen shows `ESC[34mSELECTESC[0m ESC[31m'abESC[0m`

#### Scenario: A string over two lines
- **WHEN** the keys `SELECT 'a`, Enter, `b';` are typed
- **THEN** the screen shows `ESC[31m'aESC[0m`, a line break, the continuation prompt `     -> ` without a color code before it, and `ESC[31mb'ESC[0m;`

#### Scenario: An unreadable character
- **WHEN** the keys `SELECT # 1` are typed
- **THEN** the screen shows `ESC[34mSELECTESC[0m # ESC[32m1ESC[0m`

#### Scenario: Prompts and meta commands stay plain
- **WHEN** the keys `.help` are typed, and in another buffer `SELECT 1 AS a;`, Enter, Ctrl-R, `as`
- **THEN** `.help` is drawn without color codes after the prompt `scratchdb> `; the search shows `(search)'as': ESC[34mSELECTESC[0m ESC[32m1ESC[0m ESC[34mASESC[0m a;`, its prompt plain

#### Scenario: What runs is the typed text
- **WHEN** the keys `SELECT 'x' AS a;`, Enter are typed with `--format csv`
- **THEN** stdout shows `a\nx\n` and the history holds `SELECT 'x' AS a;`

#### Scenario: NO_COLOR turns highlighting off
- **WHEN** the shell runs on a terminal with `NO_COLOR=1` and the keys `SELECT 1` are typed
- **THEN** the screen shows `scratchdb> SELECT 1` with no `ESC[` code but the editor's cursor movements; with `NO_COLOR` set to the empty string, `SELECT` is drawn as `ESC[34mSELECTESC[0m`

#### Scenario: No colors without line editing
- **WHEN** `SELECT 'a' AS s;` is piped into `scratchdb --format csv`
- **THEN** stdout is `s\na\n`, without any escape character

