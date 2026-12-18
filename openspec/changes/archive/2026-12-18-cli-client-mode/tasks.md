## 1. Tests first

- [x] 1.1 `src/cli/run.zig`: a test fixture that starts `server.Server` on a free port of a database in memory with the password `pw`, and runs `cli.run` with `--connect`
- [x] 1.2 Tests for "Client mode": "A query through the server", "A bare host and port", "Statements share one server session", "Changes are the server's", "A transaction left open is rolled back", "Every format and nested types" (local and remote output compared), "Time zones of the server session", "An empty result and a statement without columns", "A failing statement", "Statements from stdin", "The interactive shell", "No server", "A lost connection in the shell" (a line source that stops the server between lines), "Usage errors", "The data directory variable is ignored"
- [x] 1.3 Tests for "Password in client mode": "Password from the option", "Password from the environment", "Password from a prompt" (a fake secret source), "No password", "A wrong password", "--password without --connect"
- [x] 1.4 "Single binary": the help test checks `--connect` and `--password`
- [x] 1.5 `src/storage/directory.zig`: the in-use test checks the hint names `scratchdb --connect` (persistence, "A second open fails")
- [x] 1.6 `src/server/client.zig` unit tests: `Address.parse` (schemes, IPv6 in brackets, missing port, port range, trailing path, empty host) and the parsing of a status message into category, message and hint (with and without hint, a message of another form)
- [x] 1.7 `src/server/ingest.zig`: a unit test that the `Null` type maps to SQL `NULL` only when asked for, and reads as NULL

## 2. Arrow to results

- [x] 2.1 `server/ingest.zig`: `columns` takes options with `null_type`; `check` accepts a `Null` array for a `NULL` column
- [x] 2.2 `session/ingest.zig`: `resultOf` builds a `session.Result` from columns, reader batches and a zone (names copied, vectors of at most `batch_size` rows)

## 3. The client

- [x] 3.1 `src/server/client.zig`: `Address` (parse, `grpc://` text), `Client.connect` (TCP by IP or host name, HTTP/2 start, handshake with Basic credentials), `execute` (`GetFlightInfo` of `CommandStatementQuery`, `DoGet`, schema and batches through `ingest`, zone through `types.Zones`, failures as in design D4, broken after a lost connection), `close` (`CloseSession`, socket closed)
- [x] 3.2 Export `Client` and `Address` from `src/server.zig`; file comment

## 4. The CLI

- [x] 4.1 `cli/shell.zig` and `run.zig`: a `Runner` used by `runScript` and the shell; the shell's first line from the caller
- [x] 4.2 `cli/run.zig`: options `--connect` and `--password` (and `=` forms), their usage errors, the password order with `Io.secret`, client mode running `-c`, stdin and the shell; help text
- [x] 4.3 `cli/terminal.zig`: `Interactive.readSecret` (echo off, canonical mode); `main.zig` passes it as `secret`
- [x] 4.4 `storage/directory.zig`: the in-use hint names `scratchdb --connect`

## 5. Documentation

- [x] 5.1 `README.md`: client mode, `--connect`, `--password`
- [x] 5.2 `AGENTS.md`: repository layout (`server/client.zig`), Engine notes item on client mode; `ARCHITECTURE.md`: the client in the modules and interfaces part
- [x] 5.3 `ROADMAP.md`: step 16.6 in progress with the change link; the "Decided" row for 16.6 removed once captured here (design Context)

## 6. Verification

- [x] 6.1 Try it by hand: `scratchdb serve --memory` in one terminal, `scratchdb --connect grpc://127.0.0.1:50051` with a prompt in another
- [x] 6.2 `zig build check` passes
- [x] 6.3 `openspec validate cli-client-mode --strict` passes
