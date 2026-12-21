## Context

Step 17.1 (change `multi-line-editor`) left the editor
(`src/cli/editor.zig`) with a history of whole statements for the session:
`Editor.history` (owned copies, oldest first, at most `max_history` =
1,000), `addHistory` skipping empty buffers and repeats of the newest
entry. The editor makes no system calls; `src/cli/terminal.zig`'s
`Interactive` owns it, puts the terminal into raw mode per statement and is
built by `src/main.zig` whenever stdin is a terminal (also for `-c` and
scripts, where no line is ever read).

The owner decided eight points on 2026-12-21 (the "Decided" table of
`ROADMAP.md`, row "Saved history and reverse search", which this design
takes over):

1. **Location** `~/.scratchdb/history`, one file per user, shared by every
   database and by `--connect`. psql `~/.psql_history`, DuckDB
   `~/.duckdb_history` (checked locally), SQLite `~/.sqlite_history`,
   MySQL `~/.mysql_history` (documentation), newer ClickHouse clients
   `~/.local/state/clickhouse/client-query-history` (checked locally).
   Rejected: a home-directory dotfile, the XDG state directory, a file per
   data directory.
2. **Override** `SCRATCHDB_HISTORY`: a path, or empty to turn saving off
   (psql `PSQL_HISTORY`, SQLite `SQLITE_HISTORY`, MySQL `MYSQL_HISTFILE`;
   documentation). Not a config file key. Rejected: command-line options,
   no override.
3. **Size** 1,000 entries, fixed (psql 500, ClickHouse 1,000,000, MySQL
   unlimited; documentation).
4. **Format** one entry per line, `\n` and `\\` escaped.
5. **Writing** each entry appended at once; a file of more than 2,000
   entries trimmed to 1,000 at start by an atomic rewrite (bash
   `histappend`, zsh `INC_APPEND_HISTORY`, ClickHouse; psql, SQLite and
   DuckDB save at exit, documentation).
6. **Ctrl-R keys** as GNU readline: Enter runs the match; Esc, arrows,
   Ctrl-A, Ctrl-E keep it for editing; Ctrl-G, Ctrl-C cancel.
7. **Matching** substring with smart case (fzf, ripgrep, vim `smartcase`).
8. **Privacy** `0600` file, `0700` directory; leading-space entries and
   repeats are not added (bash/psql `HISTCONTROL=ignoreboth`); statements
   with secrets stay in the session but are never written (MySQL's
   `*IDENTIFIED*:*PASSWORD*`; documentation).

## Goals / Non-Goals

**Goals:**
- The history survives the session, is shared by shells without one
  overwriting another, and never loses more than a cut-off last line.
- Ctrl-R finds any of the loaded or typed entries, over multi-line
  statements, drawn with the editor's own layout.
- The editor stays free of system calls and testable from byte streams.

**Non-Goals:** see the proposal (forward search, `.history`, history for
plain input, timestamps, sharing new entries between open shells).

## Decisions

### D1: `history.zig` owns the file; the editor gets a store

A new file `src/cli/history.zig` holds everything that touches the file:
`pathOf(gpa, home, variable)` (D2), `load` (D3), `append` (D4), and the
line codec `encode`/`decode`. Its `File` keeps the path, whether the
default directory may be created, whether it is still in use, and the
writer for warnings.

The editor gains `store: ?Store` (`ctx` plus `addFn(ctx, text)`), called by
`addHistory` after an entry was added to the session's history unless
`session.carriesSecret(text)` (D6); and `Editor.adopt(entries)`, which takes
loaded entries (owned, oldest first) as the start of its history, keeping
the newest `max_history`. The editor still makes no system calls: tests
give it a store that records entries, and `history.zig`'s tests run its
file functions on a temporary directory.

`Interactive` owns a `history.File` and loads it at the first line it
edits (not at `init`), so `scratchdb -c ...` on a terminal, scripts piped
in and plain input never touch the file or create `~/.scratchdb`.
`main.zig` passes `HOME`, `SCRATCHDB_HISTORY` and stderr to `Interactive.init`.

Alternative rejected: file I/O inside the editor (it would need `std.Io`
and a file system in every key test).

### D2: The path

`SCRATCHDB_HISTORY` set and not empty: that path as given (relative to the
working directory); the shell creates no directory for it. Set and empty:
no file. Unset: `$HOME/.scratchdb/history`, and `$HOME/.scratchdb` is
created (`0700`) at the first append when missing; `HOME` unset or empty:
no file. `~` in the variable is not expanded (the user's shell does that).

### D3: Loading

`load` opens the file read-only with an exclusive advisory lock
(`OpenFileOptions.lock`, `flock`), so no shell appends while it reads and,
if needed, rewrites. It reads the whole file (at most 64 MiB, else a
warning and no history file) and splits it at `\n`. A last piece without a
line break is a cut-off write: dropped, and the file is rewritten. Each
line is decoded (`\n` → line break, `\\` → `\`, other `\x` kept), and
skipped when empty or not valid UTF-8 (the editor's buffer must stay valid
UTF-8). With more than 2,000 lines, or a cut-off tail, the newest 1,000
entries are encoded again and written through
`Dir.createFileAtomic(path, .{ .replace = true, .permissions = 0600 })` and
`Atomic.replace` (the pattern of `storage/checkpoint.zig`), then the lock
is released. The newest 1,000 decoded entries go to `Editor.adopt`.
Memory: the file's bytes in a temporary buffer of the shell's allocator,
freed after decoding; entries owned by the editor.

Alternative rejected: trimming at every append (a rewrite per statement),
or at exit (lost on a crash, and racing other shells).

### D4: Appending

Zig 0.17's `std.Io` has no `O_APPEND`. `append` therefore opens the file
with `createFile(.{ .truncate = false, .lock = .exclusive, .permissions =
0600 })`, takes its length and writes the encoded entry and its line break
with one `writePositionalAll` at that length, then closes (releasing the
lock). The lock makes appends of shells running at the same time whole
lines in some order; opening per entry costs a few system calls per
statement typed by a human. A failed append (any error, including a full
disk) prints the warning and turns the file off for the session (D7).

Known limit: a shell that trims (D3) replaces the file's inode; another
shell blocked on the old file's lock appends to the old inode after the
rename, and that entry is lost. Trimming happens only at a shell's start
on a file over 2,000 lines, so this needs two shells starting and typing
within the same moment; accepted (proposal non-goal).

Permissions: `File.Permissions.fromMode(0o600)` and `0o700` for the
directory where the type has `fromMode` (POSIX: both release targets);
the default permissions elsewhere, so the module still compiles for a
later Windows target (AGENTS.md: no platform-specific code outside a module
that handles every target).

### D5: Leading space, repeats, secrets

`addHistory` returns without adding when the buffer is empty, starts with
a space (bash's `ignorespace`: only a space, the byte typed first), or
equals the newest entry. An added entry goes to the store unless it
carries a secret. Entries loaded from the file are adopted as they are.

### D6: `carriesSecret` over the tokenizer

`sql.split.carriesSecret(text)` (exported as `session.carriesSecret`, since
`cli` imports `session`, not `sql`) tokenizes the buffer and looks at each
statement's identifier tokens: `CREATE USER`/`ALTER USER` with a later
`PASSWORD` identifier before the statement's `;`, or `CREATE [OR REPLACE]
[PERSISTENT | TEMPORARY | TEMP] SECRET`. Words are compared ASCII
case-insensitively, strings and comments are not words (so `SELECT
'password'` is no secret). If the text cannot be tokenized (an unclosed
string), the tokens before the failure count and the rest of the
statement is treated as containing `PASSWORD`, so `CREATE USER x PASSWORD
'unclosed` is not saved. The statements of steps 18 and 30 do not exist
yet; recognizing their forms now means those steps need nothing here, and
`ROADMAP.md`'s privacy decision says so.

### D7: Warnings

Any failure to read, replace or write the file prints `warning: history
file <path>: <reason>` (`<reason>` from the Zig error name in words, e.g.
`FileNotFound` → `file not found`, via a small table; others as the error
name) to stderr, once, and sets the file unused. The shell's statements and
the session's history are unaffected. The warning goes to stderr after
raw mode is left for the statement (the editor returns first), so it is
printed with normal output processing.

### D8: Reverse search in the editor

A `Search` state in `Editor` (`active`, `text` as bytes, `match: ?usize`
index into `history`, `failed`, the saved buffer and cursor). Ctrl-R
(0x12) in normal mode enters it with an empty text; keys are read by
`searchKey`:

- printable characters (as `insert` reads them, U+FFFD for invalid bytes)
  append to `text` and `find(from = match orelse newest, inclusive)`;
- Backspace removes the last character of `text` and `find(newest)`;
- Ctrl-R `find(match - 1)` when there is a match and text;
- Ctrl-G, Ctrl-C restore saved buffer and cursor and leave;
- Esc: when the reader has more bytes buffered and the next is `[` or `O`,
  it is a key sequence (terminals send one in a single write); otherwise
  it is Esc alone. Esc alone leaves with the match; a sequence leaves with
  the match and is then handled as in normal mode;
- Enter and every other control byte leave with the match and are then
  handled as in normal mode (Enter runs a finished buffer).

Leaving with the match loads it into the buffer (cursor at its end) and
sets `index` to its position, so Up/Down continue from it as readline
does. `find` walks `history` from `from` down to 0 and returns the first
entry containing `text`: with no upper-case letter in `text` (a code point
whose `types.case.lower` differs from itself), both sides are compared
code point by code point through `types.case.lower`; otherwise bytes are
compared (`std.mem.indexOf`). No match: `failed`, the old match kept. Cost:
O(entries × entry length × text length) per key in the worst case, at most
1,000 entries; fine for typing speed.

The redraw reuses `refresh` with a `View` whose prompt is `(search)'<text>':
` or `(failed search)'<text>': `. `refresh` draws `e.buf`, so search mode
loads the shown text (the match, else the typed buffer, which is kept in
`saved`) into `buf` with the cursor at its end, like a recalled entry.

Alternative rejected: readline's search within an entry's text
(highlighting the match position); entries are statements, and moving to
the matching entry is what users look for.

## Risks / Trade-offs

- [A trim racing an append loses one entry] → only at a shell's start
  with a file over 2,000 lines; documented (D4).
- [`flock` on network file systems may not lock] → appends are still one
  `pwrite` of a short line; at worst two lines interleave at the same
  offset and one is overwritten.
- [Esc alone is told from a sequence by buffered bytes] → a terminal that
  splits a sequence across reads (slow serial lines) makes an arrow key end
  the search as Esc and type `[A`; ordinary terminals and multiplexers send
  sequences whole.
- [The secret filter is word-based] → a secret in another statement (an
  extension's function argument) is saved; the leading-space rule covers
  such cases by hand.

## Migration Plan

None: a new file is created on first use; nothing existing changes.

## Open Questions

None.
