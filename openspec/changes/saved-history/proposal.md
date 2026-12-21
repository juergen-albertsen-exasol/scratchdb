## Why

The interactive shell's history lasts for the session only: after `.quit`
every statement typed is gone, and finding an older one means pressing Up
through all that came after it. Step 17.2 of `ROADMAP.md` keeps the history
in a file across sessions and adds reverse search (Ctrl-R), on top of the
multi-line editor of step 17.1. The owner's eight decisions (2026-12-21)
are in the "Decided" table of `ROADMAP.md` and in `design.md`.

## What Changes

- With line editing, the shell loads the history from `~/.scratchdb/history`
  at its first prompt (the newest 1,000 entries) and appends every entry
  added to it to the file at once, one line per entry (`\n` and `\\`
  escaped). `SCRATCHDB_HISTORY` names another file; an empty value turns
  saving and loading off. The file is created `0600`, `~/.scratchdb/` `0700`.
  A file of more than 2,000 entries, or one whose last line is cut off, is
  rewritten atomically with its newest 1,000 entries at load.
- An entry typed with a leading space is not added to the history; a
  repeat of the newest entry was already not added. A statement that
  carries a secret (`CREATE`/`ALTER USER ... PASSWORD`, `CREATE SECRET`;
  statements of steps 18 and 30, recognized by their words already) stays
  in the session's history but is never written to the file.
- Ctrl-R starts reverse incremental search: the prompt shows
  `(search)'<text>': ` and the newest entry containing the text; typing
  narrows it, Ctrl-R again steps to older matches, Backspace shortens the
  text. Matching is a substring with smart case (case-insensitive while the
  text has no upper-case letter). Enter runs the match; Esc, the arrow keys,
  Ctrl-A, Ctrl-E end the search with the match in the buffer; Ctrl-G and
  Ctrl-C cancel and restore the buffer.
- A history file that cannot be read or written gives one warning on
  stderr; the shell goes on with the history of the session.

SQL surface: none. The history file and reverse search belong to the CLI's
interactive shell, which is presentation of an interface (AGENTS.md,
"Everything through SQL": interfaces add presentation only); no statement,
function, setting or system table changes. `SCRATCHDB_HISTORY` is a variable
of the CLI process like `TERM`, not a database setting, so it is not in the
config file (decided 2026-12-21).

Non-goals:
- Forward search (Ctrl-S, which terminals often take for flow control), a
  `.history` meta command, history in plain line input (`TERM=dumb`, no
  raw mode), timestamps per entry, a configurable size.
- Sharing new entries between shells that are open at the same time (each
  shell sees what it loaded plus its own entries).
- Locking against a concurrent trim: an entry appended by another shell
  while one shell rewrites the file can be lost (design D4).

No new dependency.

## Capabilities

### New Capabilities

None.

### Modified Capabilities

- `cli-shell`: "Line editing and history" (the history is loaded from and
  saved to a file, leading-space entries are not added, entries with
  secrets are not saved), and a new requirement "Reverse search".

## Impact

- `src/cli/history.zig` (new): the file's path, loading, escaping, trimming
  and appending.
- `src/cli/editor.zig`: leading-space rule, a store for added entries,
  Ctrl-R search mode with its own redraw.
- `src/cli/terminal.zig`: `Interactive` owns the history file, loads it at
  the first edited line, passes warnings to stderr.
- `src/main.zig`: passes `HOME`, `SCRATCHDB_HISTORY` and stderr.
- `src/sql/split.zig`, `src/session.zig`: `carriesSecret` over the
  tokenizer.
- `README.md` (history file, Ctrl-R), `AGENTS.md` (layout line of
  `src/cli/`), `ARCHITECTURE.md` (CLI module).
