## ADDED Requirements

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

## MODIFIED Requirements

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

### Requirement: Single binary
The system SHALL ship as one executable named `scratchdb`. `scratchdb
--version` SHALL print `scratchdb <version>` and exit with code 0. `scratchdb
--help` SHALL print a usage message to stdout listing `-c`, `--format` with
its values `table`, `csv` and `json`, `--version` and `--help`, and stating
that without `-c` SQL is read from stdin, or an interactive shell starts when
stdin is a terminal; it SHALL exit with code 0. An unknown option, a missing
option value, or an unknown `--format` value SHALL write a usage message
naming the problem to stderr and exit with code 2.

#### Scenario: Version
- **WHEN** `scratchdb --version` is run
- **THEN** stdout is `scratchdb ` followed by the package version and a line break, and the exit code is 0

#### Scenario: Help
- **WHEN** `scratchdb --help` is run
- **THEN** stdout contains `-c`, `--format`, `table`, `csv`, `json` and `interactive`, and the exit code is 0

#### Scenario: Unknown option
- **WHEN** `scratchdb --no-such-flag` is run
- **THEN** stderr contains `--no-such-flag` and a usage message, and the exit code is 2

#### Scenario: Unknown format
- **WHEN** `scratchdb -c "SELECT 1" --format xml` is run
- **THEN** stderr contains `xml`, nothing is executed, and the exit code is 2
