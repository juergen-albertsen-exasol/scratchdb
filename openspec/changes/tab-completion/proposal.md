## Why

The interactive shell has a multi-line editor (step 17.1) and a saved,
searchable history (step 17.2), but every keyword, table, column, function
and setting name still has to be typed out in full, and the user has to
remember how each is spelled. Step 17.3 of `ROADMAP.md` adds Tab
completion. Its names are read through SQL from `information_schema`, so
completion also works in client mode (`--connect`). The owner left the
decisions to the agent (2026-12-21); they are recorded in `design.md`
(D1 to D8).

## What Changes

- With line editing, Tab completes the word before the cursor. Which
  candidates it offers depends on where the word is (design D1):
  - the first word of a statement: statement keywords;
  - after `FROM`, `JOIN`, `INTO`, `UPDATE`, `TABLE`, `VIEW`, `DESCRIBE`,
    or after a comma in a `FROM` list: tables, views, schemas, attached
    catalogs and table functions;
  - after `SET`/`RESET` (and `SET GLOBAL`/`SESSION`/`LOCAL`): setting
    names; after `SHOW`: setting names and `ALL`, `TABLES`, `SCHEMAS`,
    `DATABASES`;
  - after `name.`: the tables of schema `name` (or of catalog `name`'s
    `public` schema), the schemas of catalog `name`, and the columns of
    table or alias `name` in the statement;
  - anywhere else in a statement: the columns of the tables the statement
    names (with their aliases), functions and keywords;
  - a meta command (`.he`): `.help`, `.quit`.
  Inside a string literal, quoted name or comment Tab does nothing. Tab
  also does nothing when only blanks come before it on its line, so
  pasted indentation does nothing, as before.
- Names are read when Tab is pressed, by a query over
  `information_schema` in the shell's own session (D3). Completion
  therefore sees the session's open transaction, and in client mode it
  reads the server's names. A query that fails gives no names; keywords
  are still offered.
- Matching ignores ASCII case, as name lookup does. A keyword is inserted
  in lower case when the typed part is all lower case, otherwise in upper
  case (D2). A name keeps its stored spelling, and is double-quoted when
  it is not a plain unquoted name (D5).
- When one candidate matches, it replaces the word. At the end of a line
  it is followed by a space, `(` after a function, or `.` after a schema
  or catalog (D4). When several match, Tab extends the word to their
  common prefix. When it cannot extend it, it lists the candidates below
  the statement in columns, at most 100 of them, and redraws the
  statement (D6).

SQL surface: none. Completion belongs to the CLI's interactive shell, an
interface's presentation (AGENTS.md, "Everything through SQL"). It reads
names through the existing `information_schema` tables `tables`,
`schemata`, `catalogs`, `columns`, `routines` and `settings`. No
statement, function, setting or system table changes.

Non-goals:
- Completing file paths inside string literals (`FROM 'data/<Tab>`),
  names inside a started quoted name (`"My<Tab>`), CTE names and the
  columns of CTEs and derived tables.
- A grammar-driven parser for completion: context comes from the tokens
  before the word (D1), not from parsing the statement.
- Caching names between Tab presses (D3).
- Bracketed paste. A tab character in pasted text in the middle of a line
  triggers completion, as in psql and other readline shells.
- Completion without line editing (`TERM=dumb`, no raw mode).

No new dependency.

## Capabilities

### New Capabilities

None.

### Modified Capabilities

- `cli-shell`: a new requirement "Tab completion". "Line editing and
  history" gets Tab in its list of keys.

## Impact

- `src/sql/complete.zig` (new): the completion context of a buffer and
  cursor, worked out over the tokenizer, and the keyword lists. Exported
  as `session.completion`.
- `src/sql/parser.zig`: `isReserved` made public for quoting.
- `src/cli/complete.zig` (new): the names query over `information_schema`
  through the shell's `Runner`, keyword case, quoting and suffixes.
- `src/cli/editor.zig`: Tab, a `Completer` interface, insertion and
  the candidate list.
- `src/cli/shell.zig`: `LineSource.attach` hands the runner to the line
  source; `src/cli/terminal.zig` gives the editor its completer.
- `README.md` (Tab), `AGENTS.md` (layout lines of `src/sql/` and
  `src/cli/`), `ARCHITECTURE.md` (CLI and SQL modules), `.help` text.
