## MODIFIED Requirements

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
search (see "Reverse search"). Without line-editing support the shell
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

## ADDED Requirements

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
