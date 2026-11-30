## MODIFIED Requirements

### Requirement: Password authentication
Clients SHALL authenticate with SCRAM-SHA-256 as the user `scratchdb` and the
server password (see the `server` spec "Server password"). A wrong password
SHALL fail the connection with SQLSTATE `28P01` and a message containing
`password authentication failed`. A user name other than `scratchdb` SHALL
fail the connection with SQLSTATE `28000` and a message containing
`scratchdb`. The database name given by the client SHALL be accepted whatever
it is.

#### Scenario: Wrong password
- **WHEN** a client connects as `scratchdb` with password `wrong`
- **THEN** the connection fails with SQLSTATE `28P01` and a message containing `password authentication failed`

#### Scenario: Unknown user
- **WHEN** a client connects as user `postgres` with the correct password
- **THEN** the connection fails with SQLSTATE `28000` and a message containing `scratchdb`

#### Scenario: Any database name
- **WHEN** a client connects as `scratchdb` with the correct password to the database `analytics`
- **THEN** the connection succeeds and `SELECT 1 AS a` returns the single row `1`

#### Scenario: No TLS
- **WHEN** a client connects with `sslmode=require`
- **THEN** the connection fails because the server does not offer TLS; with `sslmode=prefer` the same client connects without TLS

## REMOVED Requirements

### Requirement: Serve command
**Reason**: `scratchdb serve` now runs several protocols. Starting, stopping
and choosing listeners belongs to all of them, so it moves to the `server`
capability ("Serve command", "Listener selection").
**Migration**: `scratchdb serve --pg-port <p>` becomes `scratchdb serve
--listen pg=<p>`. Plain `scratchdb serve` now also starts Flight SQL on port
50051; `--listen flight=off` starts only the Postgres wire listener.

### Requirement: Listen on localhost only
**Reason**: This applies to every listener, so it moves to the `server`
capability ("Listen on localhost only"). The bind error now names `--listen`.
**Migration**: None needed beyond the `--listen` option. The behavior stays
the same: `127.0.0.1` only, and exit code 1 when the port is taken.
