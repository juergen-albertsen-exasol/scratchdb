## Why

`scratchdb serve` binds `127.0.0.1` only: `--listen` refuses every other
host, "reserved until users and permissions exist (step 18)". Steps 18.1
to 18.4 brought users, privileges, file access and TLS (16.7), so a
server can now be reached from other machines safely, provided
passwords do not travel in clear text. Step 18.5 opens `--listen` to
other addresses under the rule decided on 2026-12-18 ("TLS beyond
localhost" in `ROADMAP.md`): beyond localhost only with TLS, unless an
explicit flag allows plaintext.

## What Changes

- An entry of the listener list (`--listen`, `SCRATCHDB_LISTEN`, the
  config key `listen`) may name any IP address: IPv4 literals, IPv6
  literals in brackets (`flight=[::1]:6000`), the wildcards `0.0.0.0`
  and `[::]`, and `localhost` (meaning `127.0.0.1`); a host without a
  port takes the default port (`flight=0.0.0.0`). Other host names are
  refused (decided 2026-12-22).
- A protocol may be named several times, one listener per entry
  (`flight=0.0.0.0:50051,flight=[::]:50052`); an entry repeated (same
  address and port, port not 0) is an error, and `off` cannot stand next
  to other entries of its protocol (decided 2026-12-22).
- Localhost means the loopback addresses `127.0.0.0/8` and `::1`
  (decided 2026-12-22); wildcards are not local.
- `serve` refuses to start (exit code 2) when a listener is not local
  and it has no certificate and key, unless plaintext is allowed by
  `--allow-plaintext`, `SCRATCHDB_ALLOW_PLAINTEXT` or the config key
  `allow_plaintext` (decided 2026-12-22). When the permission takes
  effect, `serve` writes a warning that passwords travel in clear text.
- Startup: one `listening on <address>:<port> (Arrow Flight SQL[ over
  TLS])` line per listener, in list order; the `connect:` hint names the
  first listener's address, `127.0.0.1` for `0.0.0.0` and `::1` for
  `[::]`.
- The bootstrap setting `listen` shows every entry with its address
  (`flight=0.0.0.0:50051,flight=[::1]:0`); `flight_port` is the port
  of the first Flight SQL listener. A new bootstrap setting
  `allow_plaintext` (`BOOLEAN` in `current_setting`, the first boolean
  setting) says whether plaintext beyond localhost was allowed.
- **BREAKING** (small): the message for a refused host changes, since
  most hosts are now accepted; `flight=localhost:0` now starts a server.

How other databases do it (from documentation): PostgreSQL listens on
the addresses of `listen_addresses` (`*` for all) in plaintext and
requires TLS per client with `hostssl` in `pg_hba.conf`; MySQL binds
`bind_address` (`*`, names) and requires TLS only with
`require_secure_transport = ON`; ClickHouse opens plaintext ports on
every `listen_host`; CockroachDB refuses to start without certificates
unless `--insecure`, which also turns authentication off. DuckDB and
SQLite have no server.

## Capabilities

### New Capabilities

None.

### Modified Capabilities

- `server`: "Listen on localhost only" becomes "Listen addresses" (hosts,
  several listeners, loopback); a new requirement "TLS beyond localhost"
  (the refusal, `--allow-plaintext`, the warning); "Serve command",
  "Listener selection" and "Server password" describe one startup line
  per listener and the hint's address.
- `sql-admin`: "Bootstrap settings" gains `allow_plaintext` and the new
  form of `listen`; "Typed setting values" gains the type `BOOLEAN`;
  scenarios that list every setting gain its row.

## SQL surface

One new read-only bootstrap setting, `allow_plaintext` (`SHOW`,
`current_setting` as `BOOLEAN`, `information_schema.settings`). No
statement or function changes.

## Non-goals

- Host names other than `localhost` (no name resolution at startup).
- IPv6 addresses with a scope id (`fe80::1%en0`).
- Turning `IPV6_V6ONLY` on or off: `[::]` behaves as the operating
  system does (on Linux and macOS it accepts IPv4 too, so `0.0.0.0` and
  `[::]` on one port conflict).
- Client certificates (mutual TLS), and limits on sessions, streams and
  sign-in attempts (step 19).
- Listeners added or removed while the server runs.

## Impact

- `src/session/listen.zig` (the list: entries, hosts, loopback),
  `src/session/config.zig` (key `allow_plaintext`),
  `src/session/settings.zig` (`allow_plaintext`, a `boolean` kind),
  `src/session/session.zig` (`startServing`, `settingValue`),
  `src/plan/binder.zig` (`current_setting` folds a `BOOLEAN`),
  `src/server.zig` (several listeners, each accepting on its own task;
  `stop` wakes each), `src/cli/serve.zig` (option, variable, the rule,
  the startup lines), `src/cli/run.zig` (usage text), `src/main.zig`
  (the variable).
- Tests: `src/session/listen.zig` unit tests, `src/cli/run.zig` and
  `src/cli/serve.zig` in-process tests, `tests/serve/check.zig` process
  checks (binding `0.0.0.0` and `[::]`), `.slt` files listing settings.
- Docs: `README.md`, `AGENTS.md` (Engine notes item 36), `ROADMAP.md`.
- No dependency.
