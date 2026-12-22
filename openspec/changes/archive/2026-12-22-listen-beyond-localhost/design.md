## Context

`scratchdb serve` binds one Flight SQL listener on `127.0.0.1`
(`src/server.zig`, `Server.init` with `Ip4Address.loopback(port)`), and
`src/session/listen.zig` refuses every host but `127.0.0.1` ("reserved
until users and permissions exist"). Step 18 brought users (18.1),
privileges (18.2) and file access (18.3); step 16.7 brought TLS. The
decision of 2026-12-18 ("TLS beyond localhost" in `ROADMAP.md`) says
that once `--listen` may name other addresses, `serve` refuses to start
on one without TLS unless an explicit flag allows plaintext. The seven
open points were decided on 2026-12-22, all as recommended: the flag's
name, which hosts, what is local, several listeners per protocol, the
warning, the startup lines, and building this before step 19.

## Goals / Non-Goals

**Goals:** any IP address in the listener list; several listeners;
plaintext beyond localhost only when allowed, with a warning; the
settings show what the server listens on.

**Non-Goals:** host names other than `localhost`, IPv6 zones,
`IPV6_V6ONLY`, mutual TLS, the limits of step 19, changing listeners at
run time.

## Decisions

### D1. The flag is `--allow-plaintext`

Options: `--insecure` (CockroachDB, where it also turns authentication
off), `--allow-plaintext`, `--no-tls`. `--allow-plaintext` names exactly
what it waives: passwords are still checked, users and privileges still
apply. As every bootstrap value, it has a variable
(`SCRATCHDB_ALLOW_PLAINTEXT`), a config key (`allow_plaintext`, a TOML
boolean) and a read-only setting. The variable takes `true`/`false`/
`1`/`0` in any case, so `SCRATCHDB_ALLOW_PLAINTEXT=0` can turn off a
config file's `true` (option > variable > file, as for every bootstrap
value). Anything else is a usage error rather than "false", so a typo
(`yes`) does not silently refuse to start for another reason.

### D2. Hosts: IP literals, wildcards and `localhost`

PostgreSQL's `listen_addresses` and MySQL's `bind_address` take host
names and resolve them; a name may resolve to several addresses or to
different ones over time, and resolution at startup needs the network.
We take IP literals only (IPv6 in brackets, as RFC 3986 and our own
`--connect` write them), plus `localhost` as `127.0.0.1` because users
type it. A host without a port takes the default port: `flight=0.0.0.0`
is unambiguous, since a port has no dots or brackets. Parsing uses
`std.Io.net.IpAddress.parseIp4`/`parseIp6`; `parseIp6` refuses a zone
(`UnresolvedScope`), which we report as such.

### D3. Local means loopback

`127.0.0.0/8`, `::1` and IPv4-mapped loopback (`::ffff:127.x.y.z`) are
local: traffic to them never leaves the machine. Wildcards are not local
although they include loopback, since they also accept remote clients.
The rule is checked per listener after the whole configuration is known
(TLS may come from the config file), before anything is bound.

### D4. The listener list holds entries, not one port per protocol

`listen.Listen` becomes a fixed array of up to 16 `Entry`s (protocol,
`IpAddress` with the port as given) and a count, so it stays a value
that `Database.config_listen` and the config file loader copy without an
allocator. A protocol may appear several times; `off` must stand alone
for its protocol (it means "this protocol does not start", which
contradicts another entry). An entry equal to an earlier one (same
address and port, port not 0) is refused since its bind would fail
anyway; two `0` ports on one address are two free ports and allowed.
`localhost:6000` and `127.0.0.1:6000` compare equal (normalized at
parse time). 16 bounds the startup work and the list's size; nothing
needs more.

`listen.normal` writes every entry as `flight=<address>:<port>` through
`IpAddress.format` (IPv4 dotted, IPv6 bracketed in RFC 5952 form).

### D5. One `Io.net.Server` per listener, each accepting on its own task

`Server.init` takes the entries' addresses, binds them in order and
closes the ones bound when a later one fails (`Error [io]` naming the
address). `Server.run` accepts on the caller's task for the first
listener and on a task of `Server.acceptors` (an `Io.Group`) for each
other; every accepted connection still goes to `connections`. `stop`
wakes each listener's `accept` by connecting to it: to its own address,
or to `127.0.0.1`/`::1` for a wildcard (on macOS `shutdown` does not
wake `accept`, AGENTS.md "Client protocol notes"). If no task can be had
for a further listener, `init` fails before announcing anything, so the
startup lines never name a listener that does not accept.

`Server.port` stays, as the first listener's port (`flight_port`, the
hint, in-process tests); `Server.ports()` gives all.

### D6. `[::]` is whatever the operating system makes it

Zig 0.17's `IpAddress.ListenOptions` has no `IPV6_V6ONLY`; Linux and
macOS default to dual-stack sockets, so `[::]` also accepts IPv4.
Listeners are bound with `reuse_address`, which sets `SO_REUSEPORT` too,
so on macOS `flight=0.0.0.0:6123,flight=[::]:6123` binds both (found
while implementing) and the system picks which accepts an IPv4 client;
on Linux the second bind may fail as a taken port. The spec leaves this
to the operating system. Setting the option ourselves would mean
platform code for sockets outside `std.Io`; PostgreSQL sets it so that
`*` can bind both. Not needed now: `[::]` alone serves both families.

### D7. Startup lines and the hint

One `listening on <address>:<bound port> (Arrow Flight SQL[ over TLS])`
line per listener, in list order, after any `warning:` lines (the
certificate's validity, then one per non-local plaintext listener). The
`connect:` hint names the first listener; a wildcard is shown as the
loopback address of its family, since that is what works from the
machine that reads stderr. `tests/serve/check.zig` reads the first
`listening on` line's port for any address.

### D8. `allow_plaintext` is the first boolean setting

`settings.SqlKind` gains `boolean`, `Typed` a `boolean: ?bool`, and the
binder's `Env.SettingValue` a `boolean` that folds to a `BOOLEAN`
constant (DuckDB returns its boolean settings as `BOOLEAN`). `SHOW` gives
`true`/`false`; without a server NULL, like the other bootstrap
settings. It shows whether plaintext was allowed, also when no listener
needed it, so a configuration can be checked before it is moved to
another address. `settings.Serving` gains `allow_plaintext` and its
source.

### D9. Order with step 19

Step 19 (idle sessions, stalled streams, timeouts, sign-in limits) was
described as needed "before it listens beyond localhost". Built first
as the roadmap orders it (decided 2026-12-22); until step 19 a remote
client can hold sessions and tickets without end, which README's
`serve` section says next to `--listen`.

## Risks / Trade-offs

- A firewall may keep remote clients out; that is the operator's
  setting, not ours. Tests bind wildcards but connect through loopback
  only, so they need no inbound traffic from other machines.
- macOS may ask whether the (unsigned) binary may accept incoming
  connections when it binds a wildcard; local connections work either
  way.
- Every test of a non-local address uses `0.0.0.0` or `[::]` connected
  through loopback; binding a specific non-loopback address of the
  machine is not tested (CI machines' addresses are unknown), but takes
  the same path through `IpAddress.listen`.

## Testing

- `src/session/listen.zig` unit tests: every form of entry, normal form,
  every fault, `isLocal`, 16/17 entries.
- `src/cli/run.zig` and `src/cli/serve.zig` in-process tests: usage
  errors, the TLS rule (refused, allowed, variable, config, precedence),
  warnings, startup lines, settings over a client.
- `tests/serve/check.zig` (the built binary): several listeners with
  clients on each, `0.0.0.0` and `[::]` reached through loopback, the
  default still bound to `127.0.0.1` only, a taken second port.
- `.slt`: the settings lists gain `allow_plaintext`; a boolean
  `current_setting` without a server.
