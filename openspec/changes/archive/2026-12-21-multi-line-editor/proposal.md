## Why

The interactive shell of step 1.2 edits one line at a time: a line of a
statement that has been entered can no longer be changed, Up recalls single
lines rather than statements, long lines scroll sideways and hide their
start, and wide characters (`漢字`, emoji) and combining marks put the
cursor and the columns of `--format table` out of place. Step 17.1 of
`ROADMAP.md` makes a whole statement one unit of editing, the base that
saved history (17.2), completion (17.3) and highlighting (17.4) build on.
The five decisions behind it (2026-12-21) are in the "Decided" table of
`ROADMAP.md` and in `design.md`.

## What Changes

- With line editing, the editor holds the whole statement in one buffer:
  Enter on an unfinished buffer inserts a line break and shows the next line
  after the continuation prompt; Enter on a finished buffer (its last
  statement ends with `;`, or it is a meta command, or only blanks and
  comments) runs it, wherever the cursor is.
- Alt-Enter (Esc, Enter) and Ctrl-J always insert a line break.
- Up/Down (Ctrl-P/Ctrl-N) move between the buffer's screen rows and reach
  the history only from its first or last row; a history entry is a whole
  statement (1,000 kept, for the session).
- Home/End, Ctrl-A/Ctrl-E, Ctrl-K and Ctrl-U act on the cursor's line;
  Backspace at a line's start and Delete at its end join lines; Ctrl-D on
  an empty last line ends input.
- Long lines wrap onto the next screen row instead of scrolling sideways.
- **BREAKING** (interactive shell only): with line editing, statements
  finished before an unfinished one in the same buffer (`SELECT 1 AS a;
  SELECT 2`, Enter) no longer run at Enter; they run with the rest once the
  buffer is finished. Plain line input (`TERM=dumb`, no terminal) keeps
  running each finished statement as its line is entered.
- Display width: the editor and `--format table` count East Asian Wide and
  Fullwidth characters (most emoji among them) as two columns and
  combining marks and other zero-width characters as none, so tables with
  such text stay aligned. The width table is generated from the Unicode
  Character Database by `zig build unicode`, next to the case table.

SQL surface: none. The change concerns the shell's editing and the table
output format, which are presentation of the CLI interface; no statement,
function, setting or system table changes.

Non-goals:
- History saved across sessions and reverse search (step 17.2), tab
  completion (17.3), syntax highlighting (17.4).
- Bracketed paste, vertical scrolling of statements taller than the
  terminal, grapheme clusters beyond combining marks (emoji ZWJ sequences
  count per code point), Windows consoles.
- Display width in CSV and JSON output (they are not aligned).

No new dependency.

## Capabilities

### New Capabilities

None.

### Modified Capabilities

- `cli-shell`: "Interactive shell" (statements with line editing run when
  the buffer is finished; the scenario on text after the last semicolon
  changes), "Line editing and history" (one buffer per statement, line
  breaks, movement between lines, wrapping, history per statement, display
  width), "Output formats" (table columns aligned by display width).

## Impact

- `src/cli/editor.zig`: rewritten around a multi-line buffer, a screen
  layout with wrapping and display widths, and a redraw over several rows.
- `src/cli/shell.zig`: unchanged loop; the editor hands it finished buffers.
- `src/cli/output.zig`: `displayWidth` through the new width function.
- `src/types/width.zig` (new) and `src/types/unicode_width.zig`
  (generated); `scripts/unicode.py` and the `zig build unicode` step write
  both Unicode tables.
- `README.md` (shell keys), `AGENTS.md` (layout, `zig build unicode`),
  `ARCHITECTURE.md` (types module).
