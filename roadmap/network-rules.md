# Network rules

Work after step 26, outside the numbered roadmap in
[`ROADMAP.md`](../ROADMAP.md) (decided 2026-12-22): steps up to 26 give
scratchdb its first viable state, and a topic gets a step number only
when the owner takes it into that table. Decisions and open questions
of this topic live here; references to steps are to `ROADMAP.md`.

Raised 2026-12-22, after step 18.5 (listening beyond localhost).

## What

Who may sign in to `serve` from where, managed through SQL: rules that
allow or block client addresses, for the whole server or per user or
role, kept in the catalog and visible in `information_schema`. The
listeners themselves stay process bootstrap (see "Decided").

## Depends on

- Nothing after step 26: users and roles (steps 18.1 and 18.2) and listening beyond localhost (step 18.5) are done. Step 19's limits on what a remote client may hold come before it in the numbered roadmap.
- Not to be confused with [extensions](extensions.md)' authentication providers (LDAP, OIDC, Kerberos), which decide who someone is, while network rules decide where they may sign in from; neither needs the other.

## Decided

- Not before the first viable state (decided 2026-12-22): neither network
  rules nor reloading the TLS certificate join the numbered roadmap up to
  step 26. Until this topic is taken in, a server's certificate is replaced
  by restarting `serve`, and a firewall limits which addresses reach it (as
  `README.md` advises).
- Listeners stay bootstrap; network rules come through SQL (decided
  2026-12-22). Where `serve` listens (`--listen`, `SCRATCHDB_LISTEN`,
  `listen` in the config file) and its TLS options (`--tls-cert`,
  `--tls-key`, `--allow-plaintext`) are set only at startup, and SQL only
  reads them (`SHOW listen`, `current_setting('allow_plaintext')`), as
  `AGENTS.md` principle 7 has it for ports. Which clients may sign in from
  which addresses is managed through SQL instead.
  Reasons:
  - The starter of the process owns its ports. systemd units, Docker port
    mappings and Kubernetes services are set up around a fixed port, and a
    port moved through SQL breaks them silently.
  - A remote admin could remove the listener their own session uses.
    Undoing that needs a restart with `--listen`, so the command line
    would have to beat the value saved through SQL. Every other
    `SET GLOBAL` setting works the other way round.
  - Listeners change rarely, and usually together with the deployment.
    Network rules change with the people and networks that use the
    database, which is what SQL serves.

  Compared (from documentation, not tested):
  - PostgreSQL: `listen_addresses` changes only at a restart (`ALTER
    SYSTEM` saves it for the next start). Rules per client are in
    `pg_hba.conf`, a file reloaded by `pg_reload_conf()`, with `hostssl`
    to require TLS.
  - MySQL 8: `bind_address` is read-only at runtime (`SET PERSIST_ONLY`,
    then `RESTART`). Users carry a host part (`'alice'@'10.%'`).
  - ClickHouse: `listen_host` is in `config.xml`. `CREATE USER ... HOST
    IP '10.0.0.0/8'` limits users through SQL.
  - Snowflake: no listeners to choose. `CREATE NETWORK POLICY` with
    allowed and blocked IP lists, set on the account or a user.
  - CockroachDB and SQL Server: listeners from flags or a configuration
    tool. DuckDB and SQLite have no server.

  Rejected:
  - Listeners saved through SQL and applied at the next start.
  - Listeners added and removed live by an admin statement.

## Open questions

| Question | Options | Decide by |
|---|---|---|
| Shape of the rules | named policies with allowed and blocked address lists, set on the server, a role or a user (Snowflake `CREATE NETWORK POLICY`); an address clause on users and roles (ClickHouse `HOST IP`, MySQL `'user'@'host'`); ordered rules of user, address and method (PostgreSQL `pg_hba.conf`, here as SQL) | when the topic is taken into `ROADMAP.md` |
| Requiring TLS per user or address, beyond step 18.5's rule for whole listeners (PostgreSQL `hostssl`, MySQL `REQUIRE SSL`) | part of the rules; a user option; not needed while plaintext beyond localhost needs `--allow-plaintext` | when the topic is taken into `ROADMAP.md` |
| Reloading the TLS certificate and key without a restart (certificates are replaced every few months): not part of this decision | an admin-only statement or function; `SIGHUP`; both; restart only | when the topic is taken into `ROADMAP.md` |
