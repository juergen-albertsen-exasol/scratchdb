## 1. Complete-statement detection (`src/sql/`, design D3)

- [x] 1.1 Unit tests for `split.complete`: no `;` → 0; `SELECT 1;` → past the `;`; `SELECT 1; SELECT 2` → past the first `;`; `;` inside a string, quoted name, line comment and block comment does not count; unterminated string / quoted name / block comment after a `;` → offset of that `;`; an invalid character before a `;` still counts the `;`
- [x] 1.2 Tokenizer `Failure.incomplete` flag set for unterminated string, quoted name and block comment (unit test), then implement `split.complete`

## 2. Shell loop (`src/cli/shell.zig`, design D1, D2, D3, D4, D8)

- [x] 2.1 In-process tests driving the shell through a scripted `LineSource`, one per "Interactive shell" scenario: start-up line, single-line statement, multi-line statement, semicolon inside a string, several statements on one line, text after the last semicolon, empty line, error does not end the session, error skips the rest of its input, help and quit, unknown meta command, a dot inside a statement, end of input, Ctrl-C discards the input, exit code after errors; each checks the exact prompts written
- [x] 2.2 Implement `shell.zig`: `Line`, `LineSource`, the plain line reader, pending buffer, meta commands, running statements, flushing before prompts
- [x] 2.3 `cli.run`: choose script or shell (D1); `cli.Io.terminal` optional; `--help` text mentions the interactive shell. Tests for "Help" (contains `interactive`) and "-c with a terminal on stdin" (a terminal flag set in `cli.Io` with `-c` runs no shell)

## 3. Line editor (`src/cli/editor.zig`, design D5, D6)

- [x] 3.1 Unit tests feeding key byte sequences through a fixed `std.Io.Reader` and checking the returned line, one per "Line editing and history" scenario (insert and delete in the middle, kill to start/end, delete a word, recall from history, Down returns to the typed line, multi-byte characters), plus: every key of the requirement list (both escape forms of Home/End, Delete, Ctrl-B/F/P/N/H/D/L), unknown escape sequences ignored, Ctrl-C → `interrupt`, Ctrl-D on empty line → `eof`, invalid UTF-8 never splits or panics, history limit of 1,000 and no consecutive duplicates or empty entries, two pasted lines returned by two calls
- [x] 3.2 Unit tests for redraw output: prompt and line, cursor column escape, horizontal scrolling when prompt + line exceed the width, Ctrl-L clear sequence
- [x] 3.3 Implement the editor
- [x] 3.4 Fuzz test: arbitrary bytes into the editor never panic, and the cursor stays on a code-point boundary within the buffer

## 4. Terminal layer and wiring (`src/cli/terminal.zig`, `src/main.zig`, design D7)

- [x] 4.1 Unit test for the line-editing decision (`TERM` unset, `dumb`, `cons25`, `emacs` → plain reader; `xterm-256color` → editor) as a pure function of the environment value and terminal flags
- [x] 4.2 Implement raw mode enter/restore and terminal width for POSIX (termios, `TIOCGWINSZ`) and Windows (console modes with virtual-terminal input/processing, code page 65001, screen buffer width), restored by `defer`
- [x] 4.3 `main.zig` fills `cli.Io.terminal`; the editor and plain reader are hooked up as `LineSource`s
- [x] 4.4 Compile check for the other targets: `zig build -Dtarget=x86_64-windows` and `zig build -Dtarget=x86_64-linux-musl` (compile only; no sizes measured, no `zig build dist`)
- [x] 4.5 Manual check on a real terminal (macOS): every "Line editing and history" scenario, the "No line editing on a dumb terminal" scenario (`TERM=dumb scratchdb`), a long line scrolling, terminal state normal after `.quit`, Ctrl-D and Ctrl-C; note the result here
  - Done on a pseudo-terminal (`script -q /dev/null`, macOS, `TERM=xterm`): insert/delete in the middle, multi-byte characters, history recall, Ctrl-C (shows `^C`, discards, new prompt), `.nope`, `.help`, `.quit` behave as specified; with `TERM=dumb` the prompt and plain lines work; at 40 columns a long line scrolls and stays within 39 columns; `stty -a` is identical before and after the shell (after Ctrl-D and after `.quit`). Not checked: Windows (compiled only, never run).

## 5. Docs and roadmap

- [x] 5.1 `src/cli.zig` `//!` doc comment and `AGENTS.md` (repository layout line for `src/cli/`, "Engine notes" pitfalls found while building the terminal layer)
- [x] 5.2 `README.md`: the interactive shell (prompts, keys, `.help`, `.quit`)
- [x] 5.3 `ROADMAP.md`: Z1b in progress with a link to this change; when archiving, done with the archive link, Z2 next, and the line-editing row removed from "Decided" (captured in this design)

## 6. Verification

- [x] 6.1 `openspec validate zig-interactive-shell --strict` passes
- [x] 6.2 `zig build check` passes
