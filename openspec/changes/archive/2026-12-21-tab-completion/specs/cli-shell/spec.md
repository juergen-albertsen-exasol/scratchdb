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

## ADDED Requirements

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
