## Why

A running `scratchdb serve` holds its data directory's lock, so the CLI
cannot open that directory at the same time: today the only ways to reach
the server's database are ADBC or the Flight SQL JDBC driver. A user who
started a server wants the same shell, `-c` and output formats against
it. This change (step 16.6) gives the CLI a client mode over Flight SQL,
reusing the HTTP/2, gRPC, Flight and Arrow IPC code the server already
has.

## What Changes

- `scratchdb --connect <uri>` runs `-c`, SQL from stdin or the
  interactive shell against a running server instead of a database of
  its own. `<uri>` is `grpc://host:port`, the string `serve` prints in
  its connection hint; a bare `host:port` means `grpc://host:port`, and
  a missing port means 50051, the default listener of `serve` (decided
  2026-12-18).
- The password of the user `scratchdb` comes from `--password <pw>`,
  else `SCRATCHDB_PASSWORD`, else a prompt without echo when stdin is a
  terminal; with none of them the CLI stops with a usage error (decided
  2026-12-18).
- All statements of one run (a script, `-c`, or a whole shell session)
  run in one server session, so `SET`, `BEGIN ... COMMIT` and prepared
  statements carry over from one statement to the next, as they do
  locally. The session is closed when the CLI ends.
- Results print exactly as the local CLI prints them, in every format:
  the client turns the Arrow batches back into SQL values of the types
  the server sent (`TIMESTAMP WITH TIME ZONE` in the zone the server's
  session used). Errors print as the local CLI prints them, with their
  category and hint; failures of the connection itself (refused, lost,
  wrong password) are `io` errors naming the server.
- Exit codes stay as they are: 1 when a statement fails or the server
  cannot be reached or refuses the password, 2 for usage errors.
  `--connect` together with `--data-dir` or `--config` is a usage error,
  `--password` without `--connect` too; `SCRATCHDB_DATA_DIR` and
  `SCRATCHDB_CONFIG` are ignored in client mode (they describe a
  database of the CLI's own).
- The interactive shell's start-up line names the server it is connected
  to.
- The error for a data directory in use gets a hint that names
  `--connect`, since the holder is usually a running `scratchdb serve`.
- `--help` lists `--connect` and `--password`.

SQL surface: none of its own. Client mode is a transport for the SQL the
server runs; every statement means what it means locally. Meta commands
(`.help`, `.quit`) stay client-side.

## Capabilities

### New Capabilities
None.

### Modified Capabilities
- `cli-shell`: new requirements "Client mode" and "Password in client
  mode"; "Single binary" lists `--connect` and `--password` in the help.
- `persistence`: "One process per data directory" adds the hint that
  names `--connect`.

## Non-goals

- TLS (`grpc+tls://`): step 16.7; until then it is a usage error that
  says so.
- Streaming output: a statement's whole result arrives before it is
  printed (the table format needs every row for its widths anyway); CSV
  and JSON printed while rows arrive can come later.
- Cancelling a running statement with Ctrl-C in client mode: Ctrl-C
  discards typed input as before; a running statement runs to its end.
- Users other than `scratchdb` (step 20), and a password file such as
  psql's `~/.pgpass`.
- `LOAD` and anything else the server refuses: the server's error is
  printed as it is.
- Reconnecting after a lost connection: every later statement fails
  with the same `io` error until the CLI is started again.

## Dependencies

None.
