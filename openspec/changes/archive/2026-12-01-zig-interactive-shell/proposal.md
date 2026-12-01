## Why

Z1 made `scratchdb` usable from scripts (`-c`, stdin), but a person who types
`scratchdb` in a terminal gets no prompt: the binary waits silently for end of
input. Ease of use for humans is a goal, and every SQL feature from Z2 on is
easier to try by hand in a shell. The reference `cli-shell` spec already
defines the interactive shell; this is step Z1b in `ROADMAP.md`.

## What Changes

- `scratchdb` without `-c`, with stdin attached to a terminal, starts an
  interactive shell instead of reading stdin to its end:
  - a start-up line with the version and a pointer to `.help`;
  - prompt `scratchdb> `, continuation prompt `     -> ` until the input
    ends with `;` outside strings, quoted names and comments; several
    statements on one line run in order;
  - line editing written in Zig (decided in `ROADMAP.md`): cursor movement,
    deletion, Ctrl-C to discard the current input, UTF-8 aware;
  - in-session history (↑/↓), not saved to a file;
  - an error is printed and the shell continues;
  - meta commands `.help` and `.quit`; an unknown meta command names itself
    and `.help`; Ctrl-D (end of input) exits with code 0.
- `--format` applies to the shell as well; `--help` mentions the shell.
- Piped or redirected stdin behaves exactly as before.
- **BREAKING** (minor): with a terminal on stdin and no `-c`, `scratchdb` no
  longer reads SQL until Ctrl-D and runs it as a script; it runs each
  statement as it is completed.

No SQL surface is added: the shell is a transport for SQL, and its meta
commands are client-side only (`.help`, `.quit`), as the reference requires
("everything through SQL" — nothing that inspects or changes the database is a
meta command).

## Capabilities

### New Capabilities
- (none)

### Modified Capabilities
- `cli-shell`: adds the requirement "Interactive shell" (from
  `openspec/reference/cli-shell`, with a start-up line, Ctrl-C behavior and the
  editing keys made explicit) and "Line editing and history"; modifies
  "Non-interactive execution" (stdin is read as a script only when it is not a
  terminal) and "Single binary" (`--help` mentions the shell).

## Non-goals

These come with roadmap step Z10 ("Shell comforts"), except query
cancellation and further meta commands.

- History saved across sessions (a history file), reverse search (Ctrl-R),
  tab completion, syntax highlighting.
- Editing a multi-line statement as one unit; each line is edited on its own
  (as in psql and sqlite3).
- Cancelling a running query with Ctrl-C (queries run synchronously; comes
  with query cancellation in step 9).
- Display width of East Asian wide characters and combining marks: every code
  point counts as one column.
- Further meta commands (`.mode`, `.timer`, `.read`, ...).

## Impact

- Code: `src/cli/` gains the shell loop, a line editor and a small terminal
  layer (raw mode via termios on macOS/Linux, the console API on Windows);
  `src/main.zig` passes the terminal handles. `src/sql/split.zig` gains a check
  whether input ends with a complete statement.
- Dependencies: none (the owner decided on our own line editing; recorded in
  `ROADMAP.md`).
- Docs: `README.md` usage, `AGENTS.md` repository layout if `src/cli/` gains
  files worth listing, `ROADMAP.md` status.
