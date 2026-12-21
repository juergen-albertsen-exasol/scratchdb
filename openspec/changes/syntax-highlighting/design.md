## Context

The editor (`src/cli/editor.zig`) redraws the whole statement on every
key (`Editor.refresh`, design D3 of multi-line-editor): it moves to the
statement's first row, clears to the end of the screen, writes the prompt,
then the buffer character by character, `\r\n` and the continuation
prompt at a line break and `\r\n` where a row wraps (`Layout.settle`),
and finally moves the cursor into place. It writes no colors today, and
nothing in the CLI reads `NO_COLOR`. `src/cli/terminal.zig` turns line
editing off when stdin or stdout is not a terminal or `TERM` is unset,
empty, `dumb`, `cons25` or `emacs`.

The tokenizer (`src/sql/tokenizer.zig`) gives tokens with byte spans,
skips blanks and comments, has no keyword kind (keywords are identifiers;
the parser reserves only about 55 words), and fails on an unclosed
string, binary string, quoted name or block comment with
`Failure.incomplete` set and `position` at the token's start. Tab
completion (`src/sql/complete.zig`) keeps the keyword lists
`statement_keywords` (26 words) and `keywords` (about 125, type names
included).

The owner decided D1 to D3 on 2026-12-21, after a comparison with other
shells; the agent decided D4 to D8.

## Goals / Non-Goals

**Goals:** keywords, strings, numbers and comments colored while a
statement is typed, at little code; unclosed strings and comments visible
at once; off by `NO_COLOR`; nothing changes for scripts, pipes and the
text that runs.

**Non-Goals:** see `proposal.md`.

## Decisions

### D1. Keywords: the completion lists, wherever the word stands (owner, 2026-12-21)

In `SELECT date, count(*) FROM t WHERE key LIKE 'a%'`, `date` and `key`
are columns, but `DATE` is a type name and `KEY` belongs to `PRIMARY KEY`.
The parser reserves almost nothing, so the word alone cannot tell.

Options:
- **The completion word list, anywhere (chosen).** The words Tab offers
  as keywords (`statement_keywords` and `keywords`), colored wherever
  they appear: `date` and `key` are colored as columns too. DuckDB's shell
  colors the words of its keyword list through its tokenizer, without
  the parser (from documentation); pgcli colors through Pygments' SQL
  word lists (from documentation). One list serves completion and
  highlighting, so the two never disagree.
- Only the reserved words (about 55): `date` stays plain, but so do
  `DESC`, `ASC`, `INTERVAL`, `PRIMARY` and every type name, which looks
  uneven. No shell found that does this.
- By position, through the parser: correct (`date` plain as a column,
  colored in `CAST(x AS date)`), but it needs a parser that recovers from
  half-typed input, far beyond "if it stays small". ClickHouse's client
  highlights through its parser (from documentation).

PostgreSQL's psql, sqlite3 and MySQL's client do not highlight at all.

Lookup is a linear, ASCII case-insensitive scan over the two lists
(`highlight.isKeyword`): about 150 comparisons per word, a few
microseconds per redraw for a typical statement, and no second table in
the binary. The `SET`/`SHOW` words (`GLOBAL`, `TABLES`, ...) are not in
the lists and stay plain.

### D2. The 16 basic colors, fixed (owner, 2026-12-21)

Keywords bold (`ESC[1m`), strings green (`ESC[32m`), numbers cyan
(`ESC[36m`), comments bright black (`ESC[90m`), each ended by `ESC[0m`.
These are colors of the terminal's own theme, so they read on dark and
light backgrounds without asking the terminal anything.

Options:
- **16 basic colors (chosen).** ClickHouse's client uses basic colors and
  pgcli's default styles stay within ANSI colors (both from
  documentation).
- Colors chosen by background, as DuckDB's shell does: tested locally
  (DuckDB 2.0.1 on a pseudo-terminal), it asks for the background color
  (`ESC]11;?`), the device attributes and the cursor position before its
  first prompt and draws with 256-color codes (`ESC[38;5;208m`); a
  scripted pseudo-terminal that did not answer stalled it. A startup
  query with a timeout is code and risk we do not need.
- Basic colors that users can change (DuckDB's `.keyword`, `.constant`,
  `.comment`, from documentation): more surface to specify and test; it
  can come later without breaking anything.

Bold rather than a color for keywords keeps the most frequent tokens
readable in any theme; quoted names stay plain because they are names.

### D3. Off by `NO_COLOR` only (owner, 2026-12-21)

A non-empty `NO_COLOR` turns highlighting off (the no-color.org
convention: set and not empty). Pipes, scripts, `-c` and terminals
without line editing never get colors, since highlighting lives in the
editor.

Options:
- **`NO_COLOR` only (chosen):** no option, meta command or setting of
  our own; works the same in client mode.
- Plus a meta command `.highlight on|off`, as DuckDB's shell has (from
  documentation).
- Plus a CLI flag (ClickHouse's client has `--highlight`, from
  documentation) or a config key; the config file holds only database
  settings today.

Not a SQL setting: colors are the client terminal's presentation, and in
client mode a setting would live on the server (AGENTS.md, "Interfaces
add presentation only").

`main.zig` passes `NO_COLOR` to `terminal.Interactive.init`, which sets
`Editor.colors = terminal.colorsWanted(no_color)`. `Editor.colors`
defaults to false, so editors built elsewhere (unit tests, `Source`) draw
plain unless a test asks for colors.

### D4. Tokens and unfinished input

`Tokenizer` gets a field `comments: bool = false`; when set, `next`
returns each comment as a token of the new kind `comment` (a line
comment without its line break, a block comment with `/*` and `*/`)
instead of skipping it. The parser, splitter and completion never set it,
so they see the same tokens as before; switches over `Kind` that list
kinds exhaustively get the new kind where the compiler asks.

`src/sql/highlight.zig`'s `spans(gpa, text, out)` appends
`Span{ start, end, class }` (class `keyword`, `string`, `number`,
`comment`) in text order over a tokenizer with `comments` on:
- `identifier` that `isKeyword`: keyword; `string`, `binary_string`:
  string; `integer`, `decimal`, `float`: number; `comment`: comment;
  every other kind: no span.
- An incomplete failure (`Failure.incomplete`) at `position`: the rest of
  the text is the started token; it is a string when the byte there is
  `'` or `x`/`X` (binary string), a comment when it is `/`, and plain for
  `"` (a quoted name). Then the walk ends.
- Any other failure (an unexpected character, an empty quoted name):
  the walk goes on after it, at the larger of the tokenizer's position
  and the failure's position plus one character (the buffer is valid
  UTF-8, `insert` guarantees it).

A second scanner for highlighting was rejected: it would repeat the
tokenizer's rules for numbers, strings and comments and drift from them.
Scanning the gaps between tokens for comments was rejected for the same
reason, at a smaller scale.

### D5. Drawing

`Editor.refresh` takes the spans of the buffer when `colors` is on and the
buffer is not a meta command (first non-blank byte `.`), into
`Editor.spans` (an `ArrayList` in the editor's `gpa`, cleared per redraw,
freed by `deinit`). While writing characters it keeps an index into the
spans: at a span's start it writes the class's code, at its end `ESC[0m`.
Before writing a row break inside a span (`\r\n` of a wrap, or `\r\n` and
the continuation prompt of a line break) it writes `ESC[0m`, and writes
the code again before the next character of the span; a span that
reaches the end of the buffer is reset before the cursor moves. So no
color is active while a prompt, the cleared rest of the screen or a
cursor movement is written. Codes take no columns: `Layout` counts only
the buffer's characters, as before.

The search view goes through the same `refresh`, so the match is
highlighted under a plain search prompt. Tab's list (`Editor.list`) and
`leave` write plain text. History entries and the returned line are the
buffer itself, which never holds codes.

Cost: tokenizing a statement of a few hundred bytes per key is far below
a millisecond; redraws already write the whole statement.

### D6. Tests

Editor unit tests draw with `colors` on through a variant of `screenOf`
and compare screens (`ESC` written as `\x1b`), one per scenario of the
spec; `highlight.zig` has unit tests for the spans of each token class,
unfinished input and failures; the tokenizer has tests of comment tokens
(and that the default still skips them); `terminal.colorsWanted` has a
test for unset, empty and set `NO_COLOR`; the scenario "No colors without
line editing" is a shell test over the plain line source that checks the
output for the escape character.

## Risks / Trade-offs

- [A column named like a keyword is colored] → accepted with D1; the
  same in DuckDB's shell and pgcli.
- [Terminals whose theme makes bright black hard to read] → `NO_COLOR`;
  user colors can come later (D2).
- [A new token kind could reach the parser] → only callers that set
  `comments` get it; the parser's tokenizer never does, and the parser
  tests run unchanged.
- [Size] → one small file and a branch in `refresh`; no new table, no
  dependency. The owner spot-checks sizes; the step's row allows dropping
  it if it does not stay small.

## Open Questions

None.
