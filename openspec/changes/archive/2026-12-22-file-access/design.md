## Context

Step 18.2 (change `privileges-and-roles`, design D11) made every file a
statement touches admin-only: `Binder.checkFiles` asks `Env.Access.files`,
which `Held.accessFiles` answers with "admins only", and `COPY TO` calls
`access.requireAdmin` in `session.zig` before binding. `Env.access` is
null for admins and for sessions signed in as no one, so they are never
checked. A view binds with `Binder.acting = .owner` (its owner's rights).

Settings (`session/settings.zig`) hold scalar values only (`Value`: zone,
size, cap, path, threads); `SET` takes a string or integer literal
(`parseExpr`); saved values and config values go through `parseText` as
text. The TOML parser (`types/toml.zig`) works line by line and refuses
arrays.

The nine decisions are the "File access" row under "Decided" in
`ROADMAP.md` (2026-12-22), D1 to D9 below keep its numbers; D10 onwards
are implementation decisions of this change.

## Goals / Non-Goals

**Goals:** the two settings with list values in `SET`, the config file
and the data directory; the path check for reads, globs and `COPY TO`;
protected database directories; unchanged rights for admins and views of
admins.

**Non-Goals:** per-role directory grants, typed `current_setting` (step
18.4), `ATTACH`/`LOAD` for users who are not admins, locking the settings,
closing the check-to-open race (see Risks).

## Decisions

**D1 to D9 (owner, 2026-12-22).** Two global settings listing directories
for everyone who is not an admin (D1); one for reading, one for writing
(D2); both empty by default (D3); `ATTACH` and `LOAD` stay admin-only (D4);
data and temporary directories are refused under an allowed directory too
(D5); real-path, whole-component matching, globs checked file by file,
`COPY` targets by their directory, the check before any file access (D6);
list literals in `SET`, a plain string as a list of one, TOML arrays,
list text for display (D7); ordinary global settings without a lock (D8);
admins, the local CLI and admins' views unrestricted (D9). Comparisons
with DuckDB (tested), PostgreSQL and Oracle (documentation) are in the
roadmap row and the spec texts.

D7 was first proposed as a comma-separated string because `SET` and the
TOML parser had no lists; the owner rejected that: a limitation elsewhere
is no reason for a poorer surface. So this change grows both (D10, D11).

**D10. List values in settings.** `settings.Value` gains `paths: []const
[]const u8` (absolute, lexically normalized). `Globals` gains
`file_read_directories` and `file_write_directories` (`?[]const []const
u8`); like `temp_directory`, the database keeps its own copy
(`putOwned` grows to copy a list into `Database`'s allocator, freeing the
previous one). `parseExpr` accepts, for a list setting, a `.string` (one
path) or a call of `list_value` (what the parser makes of `[...]` and
`ARRAY[...]`) whose arguments are all `.string`; anything else is the
`binding` failure "SET GLOBAL file_read_directories takes a list of
paths" with the hint `e.g. SET GLOBAL file_read_directories = ['/data',
'/exports']`. Each path goes through `parsePath` (relative against the
working directory or `Parsing.base_dir`, `std.fs.path.resolve`); an empty
one is a `type` error. `canonical` writes list text with
`types.value`'s list writer over the strings (so it is exactly what
`SELECT ['/data']` prints and what `::VARCHAR[]` reads); `parseText` for a
list setting reads that text back through `types.text.splitList` and
unquotes each element (saved values only). `View.value` gives the list
text, `[]` for none. Alternative rejected: a general `VARCHAR[]` value
type for every setting; not needed until step 18.4 types
`current_setting`, which can build on `paths`.

**D11. Arrays in the TOML parser.** `toml.Value` gains `array: []const
Value`. The parser stops being strictly line by line: after `=` it reads
a value from a cursor over the whole text; `[` starts an array whose
values may be separated by commas, whitespace, newlines and comments,
with an optional trailing comma; the entry keeps the line of its key, and
an error reports the line where it happens. Nested arrays and inline
tables stay "not supported in a config file" (`syntax`); end of text
before `]` is `syntax` ("array is not closed"). `config.zig`: a list
setting takes an array of strings or a string (relative paths against the
file's directory, `Parsing.base_dir`); an array of anything else, or an
array for a setting that takes no list, is `binding` naming the setting.

**D12. Where the check runs.** In the binder, for every path it opens,
with the acting rights (so views get their owner's): `Env.Access.files`
becomes `files(ctx, who, path, mode) !Verdict` with `mode` `read` or
`write` and `Verdict` `allowed`, `outside` or `protected`; the binder
turns the last two into the `permission` failures (path as written,
`outside the directories users may read`/`write` with the hint `an admin
can open its directory: SET GLOBAL file_read_directories = [...]`, or
`belongs to the database`). `parquetFiles` checks each pattern's fixed
directory before `fs.glob.expand` (so a refused glob lists no directory)
and each expanded file after; `bindCopy` checks the target. `session.zig`
drops the `requireAdmin` of `COPY TO`. `Env.access` stays null for admins
and the local CLI, so they skip every check (D9). Alternative rejected:
checking in `fs`/`exec` when files are opened: those layers do not know
the acting user, and the binder already opens footers.

**D13. The policy object.** `Held` builds, once per statement and only on
the first file check, a `session/files.zig` `Policy`: per setting the
allowed directories in two forms, lexical (as stored) and real (each
resolved with `realPathFileAlloc`; a directory that does not exist has no
real form), and the protected directories: every open catalog's
`Directory.path` (already real) and `temp_directory` (lexical and real).
All in the statement arena.

`Policy.check(path, mode)`:
1. Make `path` absolute against the working directory and normalize it
   lexically (`std.fs.path.resolve`).
2. If it is under a protected directory (lexical): `protected`. If it is
   under no allowed directory (lexical or real form): `outside`, without
   touching the path itself.
3. Resolve its real form (`files.realOf`): `realPathFileAlloc` on the
   path; if it does not exist, on the longest existing ancestor with the
   remaining components appended (so a missing file inside resolves, a
   `COPY` target is checked by its directory, and a missing file behind a
   link out is still `outside`). A dangling symbolic link on the way
   (`realpath` fails, `readlink` succeeds) is followed to its target, at
   most 40 links: found in implementation, a `COPY` target that is a
   dangling link out would otherwise resolve to its own directory and be
   allowed, and the write would create the file outside.
4. Under a protected directory (real): `protected`; under an allowed
   directory's real form: `allowed`; else `outside`.

"Under" compares components: `dir` is a prefix of `path` and `path` is
equal to it or continues with `/`. For an existing `COPY` target step 3
follows its link, so a link out is `outside` (D6).

Cost: one `realpath` per file a statement opens (plus one per allowed
directory per statement); a glob over 10,000 files adds 10,000 calls, small
next to reading their footers.

**D14. Fixed directory of a glob.** `fs.glob.parse` already gives it
(`Pattern.dir`: the segments before the first one with a wildcard), so
nothing new is needed in `fs`; the path helpers stay in
`session/files.zig`, the one place that uses them.
`'testdata/writers/../*.parquet'` has the fixed directory
`testdata/writers/..`, which normalizes to `testdata` and is refused. A
pattern whose fixed directory is a parent of an allowed directory
(`/data*/x.parquet` with `/data1` allowed) is refused as a whole, as
DuckDB does.

## Risks / Trade-offs

- [A symbolic link inside an allowed directory changed between the check
  and the open] → A user who can create links inside an allowed directory
  (outside the database, through the operating system) could race the
  check. Accepted for now, as DuckDB does; closing it means opening by
  descriptor (`openat` component by component with `O_NOFOLLOW`, or
  checking the opened descriptor's path), recorded for step 19 (server
  limits) if it is wanted.
- [Every file check calls `realpath`] → bounded by the files a statement
  opens anyway (D13).
- [A data directory under an allowed directory] → covered by D5; a
  directory attached later is protected from its `ATTACH` on, since the
  policy is built per statement.
- [`SHOW ALL` and `information_schema.settings` gain two rows] → existing
  tests that list every setting change with this change (tasks).
- [The TOML parser leaves its line-by-line shape] → error positions keep
  their line numbers (unit tests per form).

## Migration Plan

Nothing to migrate: both settings default to the empty list, which
refuses users who are not admins as before (with the new message).
Data directories written before this change hold no such setting.
