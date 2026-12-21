## MODIFIED Requirements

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

Every buffer handed to the shell that is not empty and differs from the
newest history entry SHALL be added to the history as one entry, line
breaks included; this includes meta commands. The history SHALL hold the
latest 1,000 entries and SHALL last only for the session; nothing is
written to disk. Without line-editing support the shell SHALL still show
prompts and read plain lines, each handed to the shell when it is entered.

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
