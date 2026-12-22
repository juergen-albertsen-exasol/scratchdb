## 1. Tests first

- [ ] 1.1 `src/session/listen.zig` unit tests (server "Listener selection", "Listen addresses"): entries `flight`, `flight=0`, `flight=6000`, `flight=127.0.0.1:0`, `flight=LOCALHOST:0`, `flight=0.0.0.0`, `flight=[::1]`, `flight=[::]:6000`, `flight=[0:0:0:0:0:0:0:1]:0` (normal form `[::1]:0`), several entries in order; faults: empty list and entry, unknown name, `off` next to an entry, an entry twice (`flight=6000,flight=127.0.0.1:6000`, `flight=localhost:6001,flight=6001`), two `0` ports allowed, 17 entries, bad ports, a host name (`db.example.com`, message `IP address`), IPv6 without brackets (hint shows `[`), a zone (`zone`), every protocol off; `isLocal` for `127.0.0.1`, `127.1.2.3`, `::1`, `::ffff:127.0.0.1` (true) and `0.0.0.0`, `::`, `10.0.0.5`, `fd00::5` (false); `normal` of several entries
- [ ] 1.2 `src/cli/run.zig` "serve" usage tests: replace the two "other host rejected" cases by a host name and an unbracketed IPv6 entry; add `flight=0,flight=off`, an entry twice, `--allow-plaintext` without `serve` (server "Server options without serve"), `SCRATCHDB_ALLOW_PLAINTEXT=yes`, the refusal without TLS for `flight=0.0.0.0:0` and `flight=0,flight=[::]:6000` (server "Refused without TLS"); usage text names `--allow-plaintext`
- [ ] 1.3 `src/cli/serve.zig` in-process tests: several listeners (`flight=0,flight=[::1]:0`: both lines in order, clients on both, stop) (server "Several listeners", "Stop with several listeners"); `flight=0,flight=0` two ports; `flight=[::1]` default port when free (skip when taken); wildcard `0.0.0.0` and `[::]` with `--allow-plaintext`, reached through loopback (server "Every address of the machine", "Every IPv6 address of the machine"); the warning (exactly one line, before `listening on`) and none for local listeners or with TLS (server "Plaintext allowed, with a warning", "Local listeners need no permission", "With TLS"); variable and config file allow, `SCRATCHDB_ALLOW_PLAINTEXT=0` beats the file's `true`, a bad config value (`s.toml:1:`) (server "Plaintext allowed by the variable and the config file", "The variable wins over the config file", "A bad variable or key"); the hint names the first listener, wildcard as loopback (server "The hint names the first listener"); settings `listen`, `flight_port`, `allow_plaintext` (value, `typeof`, source) over a client (sql-admin "Several listeners and plaintext", "Plaintext not allowed"); `flight=LOCALHOST:0` starts; a taken second port fails with `127.0.0.1:<p>` and no `listening on` (server "The second listener cannot be bound", "Port already taken")
- [ ] 1.4 `tests/serve/check.zig`: the binary with `--listen flight=0,flight=[::1]:0` serves a client on each and stops on SIGTERM; with `flight=0.0.0.0:0 --allow-plaintext` a client through `127.0.0.1`; with `flight=0.0.0.0:0` and TLS the CLI connects with `grpc+tls://localhost`; `Proc.start` reads the port of the first `listening on` line whatever its address; the existing "Not reachable on other addresses" check stays (server "The default binds localhost only")
- [ ] 1.5 `tests/slt/sql-admin/bootstrap_settings.slt` and `settings.slt`: `allow_plaintext` in `SHOW`, the name list, read-only (`--allow-plaintext`), `SHOW ALL` and the sources/scopes rows (sql-admin "Bootstrap settings", "Listing settings"); `tests/slt/sql-admin/typed_settings.slt`: "A boolean setting"
- [ ] 1.6 `src/session/session.zig` config tests: `allow_plaintext = true` read, `allow_plaintext = "yes"` fails with `allow_plaintext`; `listen = "flight=0.0.0.0:1"` now parses; a host name fails with the file's line

## 2. Listener list

- [ ] 2.1 `src/session/listen.zig`: `Entry` (protocol, `IpAddress`), `Listen` as up to 16 entries, `parse` (D2, D4), `isLocal` (D3), `normal`, `formatAddress`; update the module's doc comment
- [ ] 2.2 `src/session/config.zig`: key `allow_plaintext` (TOML boolean) into `Loaded`; `Database.config_allow_plaintext`
- [ ] 2.3 `zig build focus`

## 3. Settings

- [ ] 3.1 `src/session/settings.zig`: setting `allow_plaintext` (bootstrap, `--allow-plaintext`, description), `SqlKind.boolean` and `Typed.boolean`, `Serving.allow_plaintext` and its source; `listen` and `flight_port` descriptions for several listeners (D8)
- [ ] 3.2 `src/plan/binder.zig`: `Env.SettingValue.boolean` folds to a `BOOLEAN` constant; `src/session/session.zig`: `settingValue`, `startServing` takes the plaintext permission
- [ ] 3.3 `zig build slt -- sql-admin`

## 4. Server and serve

- [ ] 4.1 `src/server.zig`: one `Io.net.Server` per entry, bound in order, earlier ones closed on failure with the failing address reported; accept tasks for every listener after the first; `stop` wakes each (wildcards through loopback) (D5)
- [ ] 4.2 `src/cli/serve.zig`: `--allow-plaintext`, the variable and the config key (D1); the TLS rule after the configuration is known (D3); warning lines; one `listening on` line per listener; the hint (D7); bind errors naming the address; `src/main.zig` and `src/cli/run.zig` (`Io.allow_plaintext`, usage text, the option without `serve`)
- [ ] 4.3 `zig build focus`, the serve process checks (`zig build unit`)

## 5. Docs and gate

- [ ] 5.1 `README.md`: `--listen` with addresses and several listeners, TLS beyond localhost and `--allow-plaintext`, the setting; that step 19's limits are not there yet (D9)
- [ ] 5.2 `AGENTS.md` Engine notes item 36 (several listeners, accept tasks, the TLS rule); Client protocol notes if a pitfall turns up
- [ ] 5.3 `ROADMAP.md`: step 18.5 links the change (in progress while applying)
- [ ] 5.4 `zig build fmt`, then `zig build check` once
