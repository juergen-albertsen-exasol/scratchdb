## 1. Display width

- [x] 1.1 `scripts/unicode.py`: also download `EastAsianWidth.txt` 17.0.0 (SHA-256 checked) and write `src/types/unicode_width.zig` (`zero` and `wide` range tables, design D5); `zig build unicode` passes both target paths; regenerate both files
- [x] 1.2 Tests first: unit tests of `types.width` (ASCII, `漢`, `é` precomposed, U+0301, U+200D, U+00AD, U+1160, an emoji, invalid bytes, `of` over mixed text)
- [x] 1.3 `src/types/width.zig` (`codepoint`, `of`), exported from `src/types.zig`
- [x] 1.4 Test for scenario "Table output aligned by display width" (CLI check in `src/cli/run.zig`'s or `output.zig`'s tests, exact table text); then `output.zig`'s `displayWidth` through `types.width.of`

## 2. Multi-line editor: tests first

- [x] 2.1 Shell test (`shell.zig`, plain `Script` lines) for "Text after the last semicolon starts the next statement" without line editing (kept), and an editor test (`editor.zig`, `shellOutput`) for "With line editing, a buffer runs when it is finished"
- [x] 2.2 Editor tests (`shellOutput`) for "Edit an earlier line of the statement", "Enter runs a finished statement wherever the cursor is", "Line breaks on request" (Ctrl-J and Alt-Enter), "A statement is one history entry", "Up moves between lines before reaching the history", "Joining lines", "Ctrl-C discards the whole buffer"; the existing tests for "Insert and delete in the middle of a line", "Kill to the start and end of the line", "Delete a word", "Recall a statement from history", "Down returns to the buffer being typed", "Multi-byte characters" kept
- [x] 2.3 Redraw tests (`expectRedraw` over several rows) for "Long lines wrap", "Wide characters take two columns", "A wide character that does not fit starts the next row", a row filled exactly with the cursor at its end, a statement of two lines with the cursor on the first, and a combining mark kept with its letter by Left and Backspace
- [x] 2.4 Key tests (`expectLines`) adapted: lines become buffers (`\n` inside entries), Ctrl-D on an empty last line, Ctrl-K/Ctrl-U at line ends joining lines, pasted `CR`-separated statements returned one by one, a meta command finished at Enter, an empty buffer finished at Enter

## 3. Multi-line editor: implementation

- [x] 3.1 `shell.finished` (design D1), used by `runWith` to clear `pending` and by the editor
- [x] 3.2 `editor.zig`: Enter/Alt-Enter/Ctrl-J, line-aware Home/End/Ctrl-K/Ctrl-U/Ctrl-W/Backspace/Delete/Ctrl-D, Ctrl-C on the whole buffer, history per buffer (design D4)
- [x] 3.3 `Layout` (design D2) with display widths and zero-width units (design D5); Up/Down by screen row, then history
- [x] 3.4 Multi-row redraw (design D3), cursor to the last row before Enter's and Ctrl-C's line break; Ctrl-L
- [x] 3.5 Fuzz test of the editor kept (valid buffer, cursor on a unit boundary), seed inputs with line breaks, Alt-Enter, Ctrl-J and wide characters
- [x] 3.6 Try the shell by hand on a pseudo-terminal with `script` (AGENTS.md "The interactive shell on a real terminal"): a two-line statement, Up into its first line, a wrapped line

## 4. Docs

- [x] 4.1 `README.md`: shell keys (Enter, Alt-Enter/Ctrl-J, Up/Down over lines and history)
- [x] 4.2 `AGENTS.md`: layout (`scripts/unicode.py`, `src/types/` with display width), `zig build unicode` line, an engine or pitfall note if implementation reveals one; `ARCHITECTURE.md` types module and the cli line editor

## 5. Verification

- [x] 5.1 `zig build check` passes
- [x] 5.2 `openspec validate multi-line-editor --strict` passes
