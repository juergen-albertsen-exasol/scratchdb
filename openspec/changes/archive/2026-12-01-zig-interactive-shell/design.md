## Context

After Z1, `cli.run` (`src/cli/run.zig`) reads stdin to its end and runs it as
a script when no `-c` is given, whether or not stdin is a terminal.
`src/main.zig` wraps stdin, stdout and stderr in streaming readers and
writers and passes them to `cli.run`. Statements are split by
`sql/split.zig`, which uses the tokenizer, so `;` inside strings, quoted
names and comments does not end a statement.

The owner decided that line editing is our own Zig code, with no library
(`ROADMAP.md`, "Decided"; comparison there: psql links readline/libedit,
DuckDB keeps its own linenoise fork, sqlite3 uses readline/editline or
linenoise, ClickHouse uses replxx). Zig 0.17.1's standard library has what
the terminal layer needs on POSIX (`std.posix.tcgetattr`/`tcsetattr`,
`posix.T.IOCGWINSZ`, `std.Io.File.isTty`); for Windows it has the console
types, and `GetConsoleMode`/`SetConsoleMode` are declared by us as `extern
"kernel32"` where std does not export them.

## Goals / Non-Goals

**Goals:**
- An interactive shell that behaves like psql and sqlite3 for the common
  things: prompts, multi-line input, editing keys, history, Ctrl-C/Ctrl-D.
- Everything except raw terminal I/O testable in-process, without a
  terminal: the shell loop and the line editor are pure state machines over
  bytes in and bytes out.
- One code path for every release target; platform code limited to entering
  and leaving raw mode and reading the terminal width.

**Non-Goals:** see the proposal (history file, completion, highlighting,
multi-line editing, query cancellation, wide-character widths).

## Decisions

### D1. Modules

| File | Contents |
|---|---|
| `src/cli/shell.zig` | The shell loop: start-up line, prompts, collecting input, meta commands, running statements, Ctrl-C/Ctrl-D outcomes. Reads lines from a `LineSource`. |
| `src/cli/editor.zig` | The line editor: line buffer, cursor, history, key decoding (escape sequences), redraw. No system calls: it reads from a `std.Io.Reader` and writes to a `std.Io.Writer`. |
| `src/cli/terminal.zig` | Raw mode on/off, terminal width, "is this a terminal", `TERM` check. The only file with platform code (POSIX and Windows branches). |

`cli.run` decides the mode: `-c` → script; no `-c` and stdin not a terminal
→ script from stdin (as today); otherwise the shell. `cli.Io` gains an
optional `lines: ?LineSource` that `main.zig` fills when stdin is a terminal
(through `terminal.Interactive`, which picks the editor or the plain reader);
tests leave it `null`, or set a scripted `LineSource`, which keeps `run`'s
existing tests unchanged.

No new source directory: these files belong to `src/cli/`, whose `//!` doc
comment is extended.

### D2. Line source

```zig
pub const Line = union(enum) { line: []const u8, interrupt, eof };
pub const LineSource = struct {
    ctx: *anyopaque,
    readLineFn: *const fn (ctx: *anyopaque, prompt: []const u8) anyerror!Line,
};
```

Three implementations: the editor (raw mode), a plain reader (prompt
written, then a line read up to `\n` from the streaming stdin reader; used
when line editing is unavailable), and in tests a scripted list of `Line`s.
The returned slice is valid until the next call (owned by the source).
`interrupt` is Ctrl-C (in raw mode a `0x03` byte; with the plain reader
Ctrl-C keeps its default signal behavior and ends the process, which is
acceptable on a terminal that cannot edit lines anyway).

### D3. Collecting input and finding complete statements

The shell keeps a `pending` buffer. Each line is appended (with `\n` between
lines). A new function `sql.split.complete(text) -> usize` returns the byte
offset just past the last `;` token that ends a statement, or 0 when there is
none; it runs the same tokenizer as `split`. `cli` reaches it as
`session.completeScript`, next to `session.splitScript`, so `cli` keeps
importing only `session` and `types`. A tokenizer failure caused by
unterminated input at the end of the text (an open string, quoted name or
block comment) means "incomplete, keep reading"; the tokenizer's `Failure`
gains a flag `incomplete` set for exactly these three failures (today they
differ only by message text), and `complete` stops at the last `;` before
the failure position. Other tokenizer errors (an
invalid character) still split at the `;` tokens before them, so the error is
reported when that statement runs.

After each line: `n = complete(pending)`; when `n > 0`, `split`
`pending[0..n]` and run the statements in order, stopping at the first
failure; then `pending` keeps `pending[n..]`, trimmed of leading
whitespace. If what remains has no tokens, the next prompt is `scratchdb> `,
otherwise `     -> `. Cost: each line re-tokenizes the pending text, which
is O(length) per line and only matters for statements thousands of lines
long; acceptable for typed input.

Meta commands are recognized only when `pending` is empty (the primary
prompt), so `SELECT` followed by `.5 AS x;` is SQL.

### D4. Output in the shell

Results use `output.write` with the `--format` of the command line, and the
shell writes an empty line after each result so prompts stand apart, as
DuckDB does. Errors go to stderr through the same `Failure` formatting as
scripts. stdout and stderr are flushed before each prompt, because both are
buffered (`main.zig`) and the prompt must appear after the output it
follows.

### D5. Editor: keys and state

State: `buf: std.ArrayList(u8)` (UTF-8 bytes of the line), `cursor` (byte
offset, always on a code-point boundary), `history` (ring of at most 1,000
owned lines, newest last), `history_index`, and `saved` (the line being
typed when the user first pressed Up, restored when Down passes the newest
entry). Movement steps over a whole code point by skipping UTF-8
continuation bytes (`10xxxxxx`). Input that is not valid UTF-8 (a stray
continuation byte, a cut-off or overlong sequence) is inserted as U+FFFD, so
the buffer is always valid UTF-8 and every cursor position is a code-point
boundary. (Found by the fuzz test while implementing: keeping invalid bytes
as one character each let a character typed before a stray continuation
byte merge with it, leaving the cursor inside a character.) A terminal in a
non-UTF-8 encoding therefore sends `�` instead of failing with "invalid
UTF-8 in SQL text"; such terminals are rare and the query fails either way.

Key decoding reads bytes from stdin: control bytes (`0x01`–`0x1f`, `0x7f`),
`ESC [` / `ESC O` sequences for arrows, Home/End (`ESC [H`, `ESC [F`, `ESC
[1~`, `ESC [4~`, `ESC OH`, `ESC OF`) and Delete (`ESC [3~`); unknown
sequences are consumed and ignored. Enter is `\r` or `\n`. Ctrl-W deletes
back over spaces, then over non-spaces (as readline's `unix-word-rubout`).
Pasting several lines delivers each line as its own `line` result, because
the editor returns at each `\r`/`\n` and the remaining bytes stay in the
reader's buffer for the next call.

### D6. Editor: redraw

After every key the editor redraws the whole line, as linenoise's
single-line mode does: `\r`, the prompt, the visible slice of the buffer,
`ESC [0K` (clear to end of line), then `\r` and `ESC [<n>C` to put the
cursor in its column. When prompt plus line exceed the terminal width, the
visible slice is shifted so the cursor stays on screen (horizontal
scrolling). Widths count code points (proposal non-goal: wide characters).
The width is read once per line (`TIOCGWINSZ`, or the console screen
buffer on Windows; 80 when unknown), so a resize applies from the next line
on without a `SIGWINCH` handler. Ctrl-L writes `ESC [H ESC [2J` and redraws.

Redrawing everything is O(line length) per key; lines are short, and the
output goes through one buffered writer flushed once per key.

### D7. Terminal layer

POSIX: `tcgetattr` saves the mode; raw mode clears `ICANON`, `ECHO`,
`ISIG`, `IEXTEN`, `IXON`, `ICRNL`, `OPOST` and sets `VMIN=1`, `VTIME=0`
(linenoise's settings). Raw mode is on only while a line is being read and
is restored before the statement runs, so output processing (`\n` →
`\r\n`) is normal while results print, and a crash during a query leaves
the terminal usable. A `defer` restores the saved mode on every exit path.

Windows: `GetConsoleMode` saves both modes; input switches to
`ENABLE_VIRTUAL_TERMINAL_INPUT` without line input, echo and processed
input, output to `ENABLE_VIRTUAL_TERMINAL_PROCESSING`. The console then
delivers the same escape sequences as a POSIX terminal, so the editor has no
Windows branch. Bytes are read with `ReadFile` on the console handle in
this mode (UTF-8 requires the console input code page to be 65001, set with
`SetConsoleCP` while editing and restored after).

Line editing is used when stdin and stdout are terminals, raw mode can be
entered, and on POSIX `TERM` is set and not `dumb` (or `cons25`/`emacs`,
which linenoise also excludes). Otherwise the plain reader of D2 is used.

### D8. Exit codes and ending

`.quit` and `eof` return 0, also after failed statements (as psql and
sqlite3 do interactively); a statement failure only sets the exit code in
script mode. `eof` with pending input discards it (psql does the same).
Before exiting, the editor writes a line break so the shell's own prompt
starts on a new line.

### D9. Alternatives considered

- **Per-statement history entries** (psql keeps the whole multi-line query
  as one entry): needs a multi-line editor to show and edit it. Per-line
  entries (sqlite3) fit the single-line editor; revisit with multi-line
  editing.
- **Run the statement when Enter is pressed and the input is complete, with
  multi-line editing in place** (DuckDB): larger editor (cursor across rows,
  reflow on resize). Deferred; the `LineSource` boundary allows replacing
  the editor later.
- **Blocking `SIGWINCH` handling**: a signal handler and interrupted reads
  for little benefit; the width is re-read per line instead.
- **Ctrl-C ends the shell on an empty line** (sqlite3 exits on a second
  Ctrl-C): psql and DuckDB never exit on Ctrl-C; we follow them.

## Risks / Trade-offs

- [Raw-mode code cannot be tested in `zig build test`] → the editor is
  tested through its reader/writer interface with byte sequences for every
  key; the terminal layer is small, and a manual check on a real terminal is
  a task. Windows is compiled (`zig build -Dtarget=x86_64-windows`) but not
  run here.
- [Terminal left in raw mode after an unexpected error] → raw mode is held
  only while reading a line and restored by `defer`; panics are bugs by
  project rule.
- [Pending text re-tokenized per line] → O(n) per line, fine for typed input
  (D3).
- [Wide characters misalign the cursor] → documented non-goal; affects only
  display, never the SQL entered.
