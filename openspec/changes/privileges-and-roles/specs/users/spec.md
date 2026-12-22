## MODIFIED Requirements

### Requirement: Creating users
`CREATE USER [IF NOT EXISTS] <name> [WITH] <options>` SHALL create a user
of the database, who can sign in with the password (see the `flight-sql`
spec, "Handshake and bearer tokens"). The options are, in any order,
`PASSWORD '<password>'` (required) and at most one of `ADMIN`, `NOADMIN`,
`SUPERUSER` and `NOSUPERUSER` (see the `privileges` spec, "Admins"); a new
user is no admin unless `ADMIN` or `SUPERUSER` is given, and has no
privileges. The name is a SQL name (quoted or not); users SHALL be matched
ASCII case-insensitively and keep the spelling they were created with.
Users and roles share one namespace. The password SHALL be a string
literal of 1 to 256 bytes. The statement SHALL return no rows.

It SHALL fail with category `binding`:
- when a user of that name exists (`user "<name>" already exists`),
  unless `IF NOT EXISTS` is given, which then changes nothing, also not
  the password; when a role of that name exists (`role "<name>" already
  exists`); for the name `public` (`"public" is reserved`);
- for an empty password (message containing `password`) or one longer
  than 256 bytes;
- for a name longer than 256 bytes, or a name containing `:` (message
  containing `:`), which Basic credentials cannot carry (an empty quoted
  name `""` is a `syntax` error, as everywhere).

A statement without `PASSWORD`, with anything but a string literal after
it, or with an option twice or two admin options SHALL be a `syntax`
error. No failure message SHALL contain the password.

#### Scenario: Create a user
- **WHEN** `CREATE USER alice PASSWORD 'correct horse'` and `SELECT user_name FROM information_schema.users ORDER BY 1` are executed on a database without users
- **THEN** the query returns the single row `alice`

#### Scenario: WITH and quoted names keep their spelling
- **WHEN** `CREATE USER "Bob" WITH PASSWORD 'pw'` and `SELECT user_name FROM information_schema.users` are executed
- **THEN** the query returns `Bob`

#### Scenario: An admin, options in any order
- **WHEN** `CREATE USER root WITH ADMIN PASSWORD 'pw'`, `CREATE USER plain PASSWORD 'pw' NOSUPERUSER` and `SELECT user_name, is_admin FROM information_schema.users ORDER BY 1` are executed
- **THEN** the rows are `('plain', 'NO')`, `('root', 'YES')`

#### Scenario: A user exists already
- **WHEN** `CREATE USER alice PASSWORD 'a'` and then `CREATE USER ALICE PASSWORD 'b'` are executed
- **THEN** the second fails with category `binding` and a message containing `user "alice" already exists`

#### Scenario: IF NOT EXISTS
- **WHEN** `CREATE USER alice PASSWORD 'a'` and then `CREATE USER IF NOT EXISTS alice PASSWORD 'b'` are executed
- **THEN** the second succeeds, and `alice` still signs in with `a`, not with `b`

#### Scenario: Passwords that are refused
- **WHEN** `CREATE USER alice PASSWORD ''` is executed, and then `CREATE USER alice PASSWORD '<257 times x>'`
- **THEN** both fail with category `binding` and a message containing `password`, and `information_schema.users` has no rows

#### Scenario: Names that are refused
- **WHEN** `CREATE USER "a:b" PASSWORD 'pw'`, `CREATE USER "" PASSWORD 'pw'`, `CREATE USER public PASSWORD 'pw'` and, after `CREATE ROLE r`, `CREATE USER r PASSWORD 'pw'` are executed
- **THEN** the first fails with category `binding` and a message containing `:`, the second with category `syntax`, the third with category `binding` and a message containing `"public" is reserved`, the last with category `binding` and a message containing `role "r" already exists`

#### Scenario: PASSWORD is required
- **WHEN** `CREATE USER alice`, `CREATE USER alice PASSWORD pw`, `CREATE USER alice PASSWORD NULL`, `CREATE USER alice ADMIN` and `CREATE USER alice PASSWORD 'a' PASSWORD 'b'` are executed
- **THEN** each fails with category `syntax`

### Requirement: Changing a password
`ALTER USER <name> [WITH] <options>` SHALL take the options of `CREATE
USER`, at least one: `PASSWORD '<password>'` SHALL replace the user's
password, from then on the user signs in with the new one only (the
password rules are those of `CREATE USER`); `ADMIN`/`SUPERUSER` and
`NOADMIN`/`NOSUPERUSER` SHALL set or clear the admin attribute. A user who
is not an admin may only change their own password (see the `privileges`
spec, "Admins"). Sessions already signed in SHALL keep running. An unknown
user SHALL be a `binding` error (`user "<name>" does not exist`), a role
too. Other `ALTER USER` forms SHALL be `syntax` errors.

#### Scenario: A new password
- **WHEN** `CREATE USER alice PASSWORD 'old'` and `ALTER USER Alice WITH PASSWORD 'new'` are executed
- **THEN** `alice` signs in with `new`, and signing in with `old` fails with `password authentication failed`

#### Scenario: The admin attribute alone
- **WHEN** `CREATE USER alice PASSWORD 'pw'`, `ALTER USER alice SUPERUSER` and `SELECT is_admin FROM information_schema.users` are executed
- **THEN** the row is `YES`, and `alice` still signs in with `pw`

#### Scenario: An unknown user
- **WHEN** `ALTER USER nobody PASSWORD 'pw'` is executed
- **THEN** it fails with category `binding` and a message containing `user "nobody" does not exist`

#### Scenario: Other forms
- **WHEN** `ALTER USER alice RENAME TO bob` and `ALTER USER alice` are executed
- **THEN** both fail with category `syntax`

### Requirement: Dropping users
`DROP USER [IF EXISTS] <name>` SHALL remove the user, who can no longer
sign in, together with every grant to the user, the user's memberships in
roles and the admin attribute; sessions already signed in as the user
SHALL keep running. It SHALL fail with category `binding` for an unknown
user (`user "<name>" does not exist`) unless `IF EXISTS` is given, for
the user the statement's own session signed in as (`cannot drop the
current user`), and for a user who owns a schema, table or view of the main or an
attached catalog (`user "<name>" owns`, naming one of the objects, with a
hint to drop them first). Any user may be dropped in the local CLI, which
signs in as no one; the last user too (see "The first admin").

#### Scenario: Drop a user
- **WHEN** `CREATE USER alice PASSWORD 'pw'`, `DROP USER ALICE` and `SELECT count(*) FROM information_schema.users` are executed
- **THEN** the count is `0`

#### Scenario: Unknown users
- **WHEN** `DROP USER nobody` and then `DROP USER IF EXISTS nobody` are executed
- **THEN** the first fails with category `binding` and a message containing `user "nobody" does not exist`, the second succeeds

#### Scenario: Not the user one is signed in as
- **WHEN** a Flight SQL client signed in as the admin `alice` executes `DROP USER alice`
- **THEN** it fails with category `binding` and a message containing `cannot drop the current user`, and `alice` still exists

#### Scenario: A dropped user cannot sign in
- **WHEN** a Flight SQL client signed in as `scratchdb` executes `CREATE USER bob PASSWORD 'pw'` and `DROP USER bob`, and a client then signs in as `bob` with `pw`
- **THEN** the handshake fails with `UNAUTHENTICATED` and `password authentication failed`

#### Scenario: Grants go with the user
- **WHEN** `CREATE USER alice PASSWORD 'pw'`, `CREATE ROLE r`, `CREATE TABLE t (a INTEGER)`, `GRANT SELECT ON t TO alice`, `GRANT r TO alice`, `DROP USER alice`, `SELECT count(*) FROM information_schema.grants` and `SELECT count(*) FROM information_schema.role_members` are executed
- **THEN** both counts are `0`

#### Scenario: An owner is not dropped
- **WHEN** the local CLI executes `CREATE USER alice PASSWORD 'pw'` and `GRANT CREATE ON SCHEMA public TO alice`, a session signed in as `alice` executes `CREATE TABLE mine (a INTEGER)`, and the local CLI executes `DROP USER alice`
- **THEN** the drop fails with category `binding` and a message containing `user "alice" owns` and `mine`; after `DROP TABLE mine` the drop succeeds

### Requirement: Listing users
`information_schema.users` SHALL have the columns `user_name` and
`is_admin` (`'YES'` or `'NO'`), both `VARCHAR`, and one row per user of
the database, ordered by name; it is the same in every catalog's
`information_schema` and lists every user to everyone. `SHOW USERS` SHALL
return the same rows with the column `user_name`.

#### Scenario: SHOW USERS
- **WHEN** `CREATE USER carol PASSWORD 'c'`, `CREATE USER alice PASSWORD 'a'` and `SHOW USERS` are executed on a database without users
- **THEN** the rows are `alice`, `carol`

#### Scenario: No users
- **WHEN** `SHOW USERS` is executed in the local CLI on a new database
- **THEN** it returns no rows

### Requirement: The first admin
`scratchdb serve` SHALL create the user `scratchdb`, an admin, with the
password of the `server` spec's "Server password", when it starts on a
database without users (a new data directory, one whose users were all
dropped, or a database in memory), before it accepts connections, and
store it as any user. When the database has users, `serve` SHALL create
none and SHALL NOT read a password from `SCRATCHDB_PASSWORD`. When a data
directory whose users were created before privileges existed (scratchdb
of step 18.1) is opened, each of those users SHALL become an admin, so
that nothing they did before is refused; this happens once, durably.

#### Scenario: The admin is stored
- **WHEN** `scratchdb serve --data-dir d --listen flight=0` is started with `SCRATCHDB_PASSWORD=first`, stopped, and started again with `SCRATCHDB_PASSWORD=second`
- **THEN** in the second run `scratchdb` signs in with `first` and not with `second`

#### Scenario: A changed admin password lasts
- **WHEN** a server on a data directory created `scratchdb`, a client signed in as `scratchdb` executes `ALTER USER scratchdb PASSWORD 'changed'`, and the server is restarted
- **THEN** `scratchdb` signs in with `changed`

#### Scenario: Users made in the CLI
- **WHEN** `scratchdb --data-dir d -c "CREATE USER alice PASSWORD 'pw' ADMIN"` is run and then `scratchdb serve --data-dir d --listen flight=0`
- **THEN** `alice` signs in with `pw`, and `SHOW USERS` returns only `alice`

#### Scenario: The first admin may do everything
- **WHEN** a client signed in as `scratchdb` executes `CREATE USER alice PASSWORD 'pw'`, `CREATE TABLE t (a INTEGER)`, `INSERT INTO t VALUES (1)` and `SELECT is_admin FROM information_schema.users WHERE user_name = 'scratchdb'`, and a client signed in as `alice` executes `SELECT * FROM t`
- **THEN** every statement of `scratchdb` succeeds and returns `YES` for the query, and `alice`'s query fails with category `permission`

#### Scenario: Users of step 18.1 become admins
- **WHEN** a data directory written by step 18.1 holds the users `alice` and `bob` (its catalog file and log have no privileges), and it is opened, closed and opened again
- **THEN** `SELECT user_name, is_admin FROM information_schema.users ORDER BY 1` returns `('alice', 'YES')`, `('bob', 'YES')` both times
