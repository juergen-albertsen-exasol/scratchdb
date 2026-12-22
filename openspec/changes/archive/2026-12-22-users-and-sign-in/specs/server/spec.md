## MODIFIED Requirements

### Requirement: Server password
`serve` SHALL create the user `scratchdb` when it starts on a database
without users (see the `users` spec, "The first admin"), with a password:
the value of the environment variable `SCRATCHDB_PASSWORD` when it is set
and not empty, otherwise a random password of 24 characters from
`[A-Za-z0-9]`, generated from the operating system's secure random source.
A database held in memory has no users at startup, so every `--memory`
start creates `scratchdb` anew.

On startup `serve` SHALL write to stderr a connection hint:
- after creating `scratchdb` with a generated password,
  `grpc://127.0.0.1:<port> (user scratchdb, password <password>)`;
- after creating it with the password from the environment,
  `grpc://127.0.0.1:<port> (user scratchdb, password from
  SCRATCHDB_PASSWORD)`, and stderr SHALL NOT contain the password;
- when the database has users already, `grpc://127.0.0.1:<port> (users of
  the data directory)`; when `SCRATCHDB_PASSWORD` is then set and not
  empty, also a line containing `SCRATCHDB_PASSWORD is ignored`, and
  stderr SHALL NOT contain its value.

When the server speaks TLS (see "TLS"), every hint SHALL begin with
`grpc+tls://127.0.0.1:<port>` instead. No password SHALL be readable
through any SQL statement, and no setting SHALL hold one.

#### Scenario: Generated password
- **WHEN** `scratchdb serve --memory --listen flight=0` is started without `SCRATCHDB_PASSWORD`
- **THEN** stderr contains `grpc://127.0.0.1:<f> (user scratchdb, password <pw>)` with `<pw>` of 24 characters from `[A-Za-z0-9]`, and a Flight SQL client authenticates as `scratchdb` with `<pw>`

#### Scenario: A new password per start
- **WHEN** `scratchdb serve --memory --listen flight=0` is started twice without `SCRATCHDB_PASSWORD`
- **THEN** the two printed passwords differ

#### Scenario: Password from the environment
- **WHEN** `scratchdb serve --memory --listen flight=0` is started with `SCRATCHDB_PASSWORD=s3cret-pw`
- **THEN** a Flight SQL client authenticates as `scratchdb` with `s3cret-pw`, stderr contains `grpc://127.0.0.1:<f> (user scratchdb, password from SCRATCHDB_PASSWORD)`, and stderr does not contain `s3cret-pw`

#### Scenario: Empty password variable
- **WHEN** `scratchdb serve --memory --listen flight=0` is started with `SCRATCHDB_PASSWORD` set to the empty string
- **THEN** a password is generated and printed as in "Generated password"

#### Scenario: A data directory with users
- **WHEN** `scratchdb serve --data-dir d --listen flight=0` is started on a data directory that has the user `alice`, with `SCRATCHDB_PASSWORD=s3cret-pw`
- **THEN** stderr contains `grpc://127.0.0.1:<f> (users of the data directory)` and `SCRATCHDB_PASSWORD is ignored`, does not contain `s3cret-pw`, and no user `scratchdb` is created

#### Scenario: A generated password is printed once
- **WHEN** `scratchdb serve --data-dir d --listen flight=0` is started on a new data directory without `SCRATCHDB_PASSWORD`, stopped and started again
- **THEN** the first run prints `(user scratchdb, password <pw>)`, the second `(users of the data directory)`, and `scratchdb` signs in with `<pw>` in the second run

#### Scenario: Password not in settings
- **WHEN** the server was started with `SCRATCHDB_PASSWORD=s3cret-pw` and a client executes `SHOW ALL`
- **THEN** no row's `name` or `value` contains `password` or `s3cret-pw`
