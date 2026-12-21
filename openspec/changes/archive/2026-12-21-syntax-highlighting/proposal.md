## Why

The interactive shell has a multi-line editor (step 17.1), a saved,
searchable history (step 17.2) and Tab completion (step 17.3), but a
statement is still drawn as plain text, so an unclosed string or comment,
a mistyped keyword or a commented-out line is easy to miss. Step 17.4 of
`ROADMAP.md` colors keywords, strings, numbers and comments through the
tokenizer, "if it stays small". The owner decided its three questions on
2026-12-21 (design D1 to D3); the agent decided the rest (D4 to D8).

## What Changes

- With line editing, the statement being edited is drawn with colors
  from the terminal's 16 basic colors (D2): keywords bold, string
  literals (`'...'`, `X'...'`) green, numbers cyan, comments grey
  (bright black). Names, quoted names, operators, punctuation and
  parameters stay plain.
- A keyword is a word from the shell's completion lists (statement
  keywords and the other keywords, type names included), matched ignoring
  ASCII case, wherever it stands (D1): `date` in `SELECT date FROM t` is
  colored too, as in DuckDB's shell and pgcli.
- A string or comment left open is colored to the end of the buffer (D4),
  so an unclosed `'` shows at once.
- Prompts, the continuation prompt, the reverse-search prompt, Tab's
  candidate list and a meta-command buffer stay plain (D5). The text the
  shell runs and keeps in the history never holds a color code.
- A non-empty `NO_COLOR` environment variable turns highlighting off
  (D3, the no-color.org convention). Without line editing (stdin or
  stdout not a terminal, `TERM` `dumb`, `cons25` or `emacs`) nothing is
  colored, as before.

SQL surface: none. Highlighting is presentation in the CLI's interactive
shell (AGENTS.md, "Everything through SQL"); no statement, function,
setting or system table changes. It is turned off through the process
environment (`NO_COLOR`), not a setting, because it concerns only the
terminal of the client, also in client mode (`--connect`), where a
setting would live on the server.

Non-goals:
- Telling keywords from names by position (that needs a parser that
  recovers from half-typed input; D1).
- Colors chosen by the user, 256-color or true-color palettes, and asking
  the terminal for its background color (D2).
- A meta command, CLI option or config key to turn colors off (D3).
- Coloring functions, names, operators or parameters; matching brackets;
  marking errors.
- Coloring results, error messages or `--help`.

No new dependency.

## Capabilities

### New Capabilities

None.

### Modified Capabilities

- `cli-shell`: a new requirement "Syntax highlighting".

## Impact

- `src/sql/tokenizer.zig`: an option that returns comments as tokens
  (kind `comment`); the parser and splitter never set it.
- `src/sql/highlight.zig` (new): the colored spans of a buffer, worked
  out over the tokenizer, carrying on past failures; keyword lookup over
  `complete.zig`'s lists.
- `src/cli/editor.zig`: `Editor.colors`, and `refresh` writing color codes
  at span edges and resetting them before every line break and at the end.
- `src/cli/terminal.zig` and `src/main.zig`: `NO_COLOR` decides
  `Editor.colors`.
- `README.md` (highlighting, `NO_COLOR`), `AGENTS.md` (layout line of
  `src/sql/`), `ARCHITECTURE.md` (SQL module), `ROADMAP.md`.
