# Listeners through SQL

Work after step 26, outside the numbered roadmap in
[`ROADMAP.md`](../ROADMAP.md) (decided 2026-12-22): steps up to 26 give
scratchdb its first viable state, and a topic gets a step number only
when the owner takes it into that table. Decisions and open questions
of this topic live here; references to steps are to `ROADMAP.md`.

Raised 2026-12-22, after step 18.5 (listening beyond localhost); explored,
nothing decided.

## What

Today the listeners of `serve` are process bootstrap: `--listen`,
`SCRATCHDB_LISTEN` or `listen` in the config file, plus `--tls-cert`,
`--tls-key` and `--allow-plaintext`. SQL reads them (`SHOW listen`,
`current_setting('allow_plaintext')`) but cannot change them; `AGENTS.md`
principle 7 ("Everything through SQL") names ports as the one exception.
The question is whether SQL should manage the network side of a server,
and which parts of it.

## How other databases do it (from documentation, not tested)

- PostgreSQL: `listen_addresses` has postmaster context; `ALTER SYSTEM
  SET listen_addresses = '*'` writes `postgresql.auto.conf`, applied at
  the next restart. Who may connect from where is `pg_hba.conf` (a file,
  reloaded by `pg_reload_conf()`), including `hostssl` to require TLS.
- MySQL 8: `bind_address` is read-only at runtime; `SET PERSIST_ONLY
  bind_address = ...` saves it and the SQL statement `RESTART` applies it.
- ClickHouse: `listen_host` in `config.xml`; network restrictions per
  user (`HOST IP '10.0.0.0/8'` in `CREATE USER`) through SQL.
- CockroachDB: `--listen-addr` and related flags only.
- SQL Server: protocols and ports in its configuration manager, not SQL.
- Snowflake: no listeners to choose; `CREATE NETWORK POLICY` with allowed
  and blocked IP lists, attached to the account or a user, all SQL.
- DuckDB and SQLite: no server.

No major database changes its listening sockets live from SQL; at most
SQL saves a value that the next start applies.

## Why listeners stay bootstrap for now

1. The process's starter owns its ports: systemd units, Docker port
   mappings and Kubernetes services are set up around a fixed port, and a
   port moved through SQL breaks them silently.
2. Lockout: a remote admin can remove the listener its own session uses.
   Recovery is a restart with `--listen`, which only works if the command
   line beats the value saved through SQL, the reverse of every other
   `SET GLOBAL` setting (`SET GLOBAL` beats the config file today).
3. Listeners change rarely, and usually together with the deployment.

## Options

| Option | What it means |
|---|---|
| A: keep bootstrap only (today) | Listeners and TLS from options, variables and the config file; SQL reads them |
| B: save through SQL, apply at restart | `SET GLOBAL listen = ...` persisted in the data directory as PostgreSQL's `ALTER SYSTEM` and MySQL's `SET PERSIST_ONLY`; the command line and variables still win, so a lockout is undone by a restart |
| C: live listeners | An admin-only statement adds or removes a listener at runtime (the server has an accept task per listener since step 18.5); the TLS rule still applies, a bind error fails the statement, removing the listener of one's own connection is refused, nothing is saved, so the next start follows the bootstrap values again |
| D: network rules in SQL, listeners bootstrap | Who may sign in from where through SQL, as Snowflake's network policies and ClickHouse's `HOST` clauses: e.g. `CREATE NETWORK POLICY office ALLOW '10.0.0.0/8'`, `ALTER USER alice SET NETWORK POLICY office`, a rule that a user signs in only over TLS; kept in the catalog, visible in `information_schema` |
| E: certificate reload | An admin-only statement or function (and perhaps `SIGHUP`) that loads `tls_cert`/`tls_key` again without a restart, since certificates are replaced every few months |

The agent's leaning when the topic was raised: D and E, which fit
"everything through SQL" and secure what listening beyond localhost
opened (D also sits next to step 19's limits on what a remote client can
hold); A for the listeners themselves; C only if a need appears.

## Open questions

| Question | Options | Decide by |
|---|---|---|
| Should SQL manage the network side of `serve`, and which part? | A; B; C; D; E; a combination (see "Options") | when the topic is taken into `ROADMAP.md` |
