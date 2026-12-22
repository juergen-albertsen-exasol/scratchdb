## Why

Since step 18.2, every file a statement reads or writes needs an admin: a
user who is not one cannot query a Parquet file or export a result, and
an admin has to wrap each file in a view and grant it. Before the server
listens beyond localhost (step 18.5), an admin needs a way to open chosen
directories to everyone else without opening the whole machine. Step 18.3
of `ROADMAP.md`; the nine decisions are the "File access" row under
"Decided" (2026-12-22).

## What Changes

- Two new global settings, `file_read_directories` and
  `file_write_directories`: lists of directories that users who are not
  admins may read files from (`FROM '<file>'`, `read_parquet(...)`,
  globs) and write files into (`COPY ... TO`). Both default to the empty
  list, so nothing changes until an admin opens a directory.
- **List values for settings.** `SET GLOBAL file_read_directories =
  ['/data', '/exports']`, `= []` for none, and a plain string as a list of
  one; `SHOW`, `information_schema.settings` and `current_setting` show
  list text (`['/data', '/exports']`, as `SELECT ['/data', '/exports']`
  prints it); saved in a data directory and read back.
- **Arrays in the config file.** The TOML parser reads arrays (one line or
  several, trailing comma), so `file_read_directories = ["/data"]` works
  there; a relative path is taken against the file's directory.
- **Path checks.** A path is compared after resolving symbolic links and
  `..`, by whole components; a glob is checked by its fixed directory
  first and then file by file; a `COPY` target that does not exist yet by
  its directory. Files of any open data directory (main or attached) and
  of the temporary directory are refused to users who are not admins even
  under an allowed directory. The error names the path, the hint names
  the setting.
- Admins and the local CLI stay unrestricted. A view reads files with its
  owner's rights, so an admin's view over a file can still be granted,
  while a view of a user who is not an admin reaches only the allowed
  directories.
- `ATTACH` and `LOAD` stay admin-only (unchanged).
- **BREAKING** (small): the config file's `x = [1]` is no longer a
  `syntax` error ("not supported in a config file") but parsed, and a
  setting that takes no list refuses it with `binding`.

SQL surface: the settings `file_read_directories` and
`file_write_directories` (global scope); list literals as `SET` values;
TOML arrays in config files. No new statements, functions or system
tables.

## Non-goals

- Per-user or per-role directory grants (`GRANT READ ON DIRECTORY`,
  Oracle's model): possible later, not asked for.
- Typed `current_setting` (a list as `VARCHAR[]`): step 18.4.
- `ATTACH` and `LOAD` for users who are not admins.
- Restricting admins, or locking the settings (DuckDB's
  `enable_external_access`): only admins can change them, and admins
  have file access anyway.
- Protecting against a symbolic link swapped between the check and the
  open (a race inside an allowed directory): see design, Risks.
- Other TOML forms still refused: multi-line strings, inline tables,
  arrays of tables, date-time values, nested arrays.

## Capabilities

### New Capabilities

None.

### Modified Capabilities

- `privileges`: "Files until file access" is replaced by the file-access
  policy: the two settings, which statements they govern, path
  resolution, protected directories, views and admins.
- `sql-admin`: list values for settings (`SET` with a list literal,
  display, saving); "Config file" reads arrays; "Listing settings" gains
  the two rows.

## Impact

- `src/session/settings.zig`: two settings, a `paths` value, list literals
  in `SET`, list text for display and saving.
- `src/types/toml.zig`: arrays, also across lines; `src/session/config.zig`
  passes arrays to list settings.
- `src/plan/binder.zig`: `checkFiles` takes the path and the mode (read or
  write); `parquetFiles` checks patterns and files; `bindCopy` checks the
  target. `binder.Env.Access.files` changes signature.
- `src/session/access.zig`, `session.zig` (`Held`): the policy check
  (resolved directories, protected directories); `COPY TO` no longer
  calls `requireAdmin`.
- `src/session/files.zig` (new): the policy and the real-path helper (a
  missing file resolved through its directory, dangling links followed).
- Tests: `tests/slt/privileges/`, `tests/slt/sql-admin/` (settings lists,
  config file), unit tests of the TOML parser and path checks.
- No new dependency.
