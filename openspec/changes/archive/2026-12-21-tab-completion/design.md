## Context

The editor (`src/cli/editor.zig`, steps 17.1 and 17.2) makes no system
calls: keys come from a `std.Io.Reader`, the screen is a `std.Io.Writer`,
and `src/cli/terminal.zig`'s `Interactive` owns it. Tab (0x09) is ignored
today. The shell (`shell.runWith`) runs statements through a `Runner`:
a local `Session`, or the Flight SQL client of `--connect`. The line
source and the runner are separate values, joined only in `runWith`.

`information_schema` already lists everything completion needs:
`tables` (tables and views, every catalog), `schemata`, `catalogs`,
`columns`, `routines` (`function_type` `scalar`, `aggregate`, `window`,
`table`) and `settings`.

The owner left the decisions of step 17.3 to the agent (2026-12-21).
They are D1 to D8 below, each compared with other shells.

## Goals / Non-Goals

**Goals:** Tab completion of keywords, tables, views, schemas, catalogs,
columns, functions and settings, aware of where the word is; the same
behavior locally and over `--connect`; nothing new in the engine.

**Non-Goals:** see `proposal.md` (file paths, partly quoted names, CTE
columns, a completion parser, caching, bracketed paste).

## Decisions

### D1. Context from the tokens before the word

Candidates depend on where the word is: after `FROM` a table, after
`SET` a setting, after `t.` a column of `t`. The context is worked out by
the tokenizer (`src/sql/complete.zig`, `context(arena, text, cursor)`),
not by the parser: a statement being typed is usually incomplete, and the
parser stops at its first error.

- The **word** is the run of name characters (`[A-Za-z0-9_]`, bytes
  ≥ 0x80, as the tokenizer reads names) before the cursor. A word that
  starts with a digit is a number: no completion.
- The text before the cursor is tokenized. A tokenizer failure for text
  that is incomplete (an open string, quoted name or block comment) means
  the cursor is inside one: no completion. Otherwise the last token must
  be the word itself, or, when the word is empty, followed by blanks
  only. Anything else means a line comment, a string or a number: no
  completion.
- The **statement** starts after the last `;` before the word.
- A **qualifier** is one or two names (unquoted or quoted) each followed
  by `.` right before the word (`s.`, `c.s.`).
- The **kind**:
  - `statement`: the word is the statement's first token.
  - `setting`: the statement starts with `SET` or `RESET` and only
    `GLOBAL`, `SESSION` or `LOCAL` lie between it and the word. `show`:
    the statement is `SHOW` and the word is its second token.
  - `relation`: the token before the word (or before its qualifier) is
    `FROM`, `JOIN`, `INTO`, `UPDATE`, `TABLE`, `VIEW` or `DESCRIBE`. It
    is also a `relation` when that token is a comma and the nearest of
    `FROM`, `WHERE`, `GROUP`, `HAVING`, `ORDER`, `SELECT`, `ON`, `USING`,
    `SET`, `VALUES`, `LIMIT` before it at the same depth of parentheses
    is `FROM`.
  - `names`: anything else.
- **Relations of the statement**, for column candidates: the whole
  statement (after the cursor too, up to its `;`), so `SELECT cu|
  FROM orders` completes `customer`. After `FROM`, `JOIN`, `UPDATE` or
  `INTO`, and after a comma while the last such clause is `FROM`, a name
  of one to three parts that is not followed by `(` is a relation. A
  following `AS name`, or a name that is no clause word, is its alias.

A meta command (the buffer's first non-blank character is `.`, with
nothing but the word after it) is kind `meta`.

Other shells: psql decides by the words before the cursor too
(`tab-complete.c`, hundreds of hand-written rules; documentation). DuckDB's
`sql_auto_complete` walks a grammar (tested locally:
`sql_auto_complete('SELECT * FROM my')` offers the table `MyTable` and
keywords that may follow). SQLite's `completion()` offers keywords and
every name wherever the cursor is (tested locally). ClickHouse's client
offers one list of keywords, functions, tables and columns (documentation).
Rejected: a grammar walk like DuckDB's, which would need a second grammar
next to the recursive-descent parser. Rejected: no context, like SQLite's,
where a word after `FROM` gets more than a hundred function names.

### D2. Keywords compiled into the CLI, in the case typed

The keyword lists (`statement_keywords`, `keywords`, `show_words`,
`set_words`) are in `src/sql/complete.zig`, next to the tokenizer. In
client mode they are the CLI's own, as psql's and DuckDB's shells' are.
A keyword is inserted in lower case when the typed word has a letter and
all its letters are lower case, otherwise in upper case. This is psql's
`COMP_KEYWORD_CASE=preserve-upper` default (documentation); DuckDB
always gives lower case (`sel` gives `select `, tested).

Rejected: a system table of keywords (DuckDB's `duckdb_keywords()`).
Completion is presentation, and it would add SQL surface for one client.

### D3. Names read per Tab, in the shell's session

Each Tab that needs names runs one query, a `UNION ALL` of
`information_schema` selections filtered by the word
(`starts_with(lower(name), lower('<word>'))`), through the shell's
`Runner`. It returns `(kind, name)` rows. So:
- the names are current, with no cache to invalidate after DDL;
- the session's open transaction is seen (a table created in it
  completes before `COMMIT`);
- in client mode the server's names are read, in one round trip per Tab.

The query is never added to the history, and its failure is silent: no
names, keywords only. `Runner.execute` of a query changes nothing in the
session. scratchdb rolls back only the failed statement, so a failing
query leaves an open transaction usable.

The main catalog is `scratchdb`. An unqualified name resolves in its
`public` schema; `x.n` resolves in its schema `x` or in catalog `x`'s
`public` schema (`session.zig`, `resolveName`). The query follows those
rules (in SQL, `lower()` on both sides):

| Kind | Names |
|---|---|
| `relation` | tables and views of `scratchdb.public`, schemas of `scratchdb`, catalogs other than `scratchdb`, table functions |
| `relation` with qualifier `q` | tables and views of schema `q` of `scratchdb` and of `q.public`, schemas of catalog `q` |
| `relation` with qualifier `c.s` | tables and views of `c.s` |
| `names` | columns of the statement's relations, functions (not table functions) |
| `names` with qualifier `q` | columns of the relation aliased `q`, else of relation `q`; tables and views as for `relation` with `q` |
| `names` with qualifier `c.s` | columns of relation `c.s`; tables and views of `c.s` |
| `setting`, `show` | setting names |

psql also queries the catalog on each Tab (documentation), and so does
DuckDB's `sql_auto_complete` (tested: a table created just before is
offered). ClickHouse's client loads every name at start and refreshes
them on a timer (documentation). Rejected: a cache. It would show
dropped tables until refreshed, and a local query takes microseconds.

### D4. One candidate: replace the word, then a suffix at line end

A single candidate replaces the word (its stored spelling, so `ord` may
become `Orders`). When the cursor is then at the end of its line, a
suffix follows: `(` after a function or table function, `.` after a
schema or catalog, nothing after a meta command, and a space otherwise.
When one text has several kinds (a table `upper` and the function), the
suffix is a space. psql and DuckDB append a space after keywords and
names (DuckDB `select `, tested; psql documentation). Rejected: suffixes
in the middle of a line, which would double the space or wedge a space
before `)`.

### D5. Quoting

A name is inserted in double quotes (inner `"` doubled) unless it is a
plain unquoted name: not empty, not starting with a digit, only name
characters, and not a reserved word (`parser.isReserved`). Matching
compares the unquoted name with the word, ignoring ASCII case, as name
lookup does. So `my` matches `My Table` and inserts `"My Table"`. psql
quotes names that need it (documentation). DuckDB does not quote in
`sql_auto_complete` (tested: `MyTable` is offered as is, which still
resolves because DuckDB folds case). scratchdb folds case too, so only
names that are not plain names need quotes.

### D6. Several candidates: common prefix, then a list

When several candidates match, Tab extends the word to their longest
common prefix (ASCII case folded; the extra characters are taken from the
first candidate), provided that prefix is still a plain name. When
nothing can be added, the same Tab lists the candidates. The cursor moves
below the statement, and the candidates follow sorted case-insensitively
in columns (column-major, as `ls` writes them). Each column is as wide as
its longest name plus two spaces, within the terminal width. At most 100
are listed, then `(<n> more)`. The prompt and statement are then drawn
again below the list. This is zsh's `AUTO_LIST`: a Tab that cannot add
anything lists. GNU readline (psql) needs a second Tab and rings the bell
on the first (documentation). Rejected: cycling through candidates, which
hides how many there are.

### D7. The editor's `Completer` interface

`editor.Completer` (`ctx`, `completeFn(ctx, arena, text, cursor)`)
returns a `Completion`: the byte offset where the word starts and the
candidates (`name` for matching, prefix and list; `text` to insert;
`suffix`), already filtered, sorted and without duplicates. The editor
owns an arena that is reset on each Tab, and it does the insertion and
the list. `src/cli/complete.zig`'s `Names` implements it over a `Runner`
and `session.completion.context`. `shell.LineSource` gets an optional
`attachFn`, and `runWith` calls it with its runner before the first
prompt. Through it, `terminal.Interactive` and the tests' `editor.Source`
set the editor's completer. Without one, Tab is ignored, as before.

### D8. Where the paste rule lives

`context` returns kind `none` when the word is empty and only blanks come
before the cursor on its line. Tab at the start of a line, or after
indentation, then does nothing, and indentation pasted with tabs stays
ignored, as before this change.

## Risks / Trade-offs

- A tab character in pasted text in the middle of a line runs a
  completion query and may insert a candidate. readline shells without
  bracketed paste behave the same.
- Column candidates come from the statement's relations as the token scan
  finds them. A name that is really a CTE or a derived table's alias
  finds no columns, which is harmless.
- Each Tab in client mode costs a round trip. On a slow link this adds
  latency per Tab, which is acceptable for an interactive key.
- Listing at most 100 candidates keeps an empty word after `SELECT `
  (about 200 functions and keywords) from scrolling a screen away.
