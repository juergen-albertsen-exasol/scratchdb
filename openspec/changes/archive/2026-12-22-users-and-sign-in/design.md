## Context

Step 18.1 of `ROADMAP.md`. Before it, `scratchdb serve` has one user,
`scratchdb`, whose password `server.sessions.Registry` holds as a SHA-256
digest for the life of the process (`SCRATCHDB_PASSWORD` or generated at
each start); the database itself knows nothing of users. Four decisions
of 2026-12-22 (the "Decided" table of `ROADMAP.md`) fix the frame:
passwords as Argon2id hashes with OWASP's parameters, checked from Flight
SQL basic credentials; the first admin `scratchdb` created at the first
start and stored; users and roles as two kinds (roles come in 18.2); every
user has every right until 18.2. The owner left the remaining choices to
the agent ("propose and apply using your recommendations"); they are D1
to D10 below, each with the comparison that led to it.

## Goals / Non-Goals

**Goals:** users created, changed and dropped through SQL; kept in the
data directory; checked at sign-in; the signed-in user visible through
SQL; the CLI's client mode signs in as any user; credential checking in
one place that step 29 can open.

**Non-Goals:** see the proposal (roles and privileges, renames, expiry,
ending sessions, sign-in limits, users of attached directories).

## Decisions

### D1. Statements

`CREATE USER [IF NOT EXISTS] name [WITH] PASSWORD 'pw'`, `ALTER USER
name [WITH] PASSWORD 'pw'`, `DROP USER [IF EXISTS] name`; `USER` is read
only after `CREATE`/`ALTER`/`DROP` and `SHOW` (`SHOW USERS`), so `user`
stays a name everywhere else. A password is a string literal only (no
expression, no parameter: `PREPARE` takes queries and DML only), 1 to 256
bytes; a user without a password is refused by the parser (`PASSWORD` is
required), since it could not sign in until authentication providers
exist. One user per statement.

Compared (from documentation): PostgreSQL `CREATE USER name [WITH]
PASSWORD 'pw'` (also `ENCRYPTED PASSWORD`, `VALID UNTIL`, `CREATE ROLE`
attributes), `ALTER USER name [WITH] PASSWORD`, `DROP USER [IF EXISTS]
name [, ...]`, `CREATE USER` without a password allowed; MySQL `CREATE
USER [IF NOT EXISTS] 'u'@'host' IDENTIFIED BY 'pw'`; ClickHouse `CREATE
USER [IF NOT EXISTS] u IDENTIFIED WITH ... BY 'pw'`; Snowflake `CREATE
USER u PASSWORD = 'pw'`. DuckDB and SQLite have none (DuckDB 2.0.1
tested: `CREATE USER a` is a syntax error). PostgreSQL's form is the one
taken, plus `IF NOT EXISTS` (MySQL, ClickHouse). Rejected: MySQL's
`IDENTIFIED BY` (adds a second spelling for one thing), several users per
`DROP USER` (a partial failure would need rules).

### D2. Names

User names are SQL names: compared ASCII case-insensitively, spelling
kept, as tables and schemas are in scratchdb (the catalog's rule); sign-in
uses the same rule, so `ALICE` signs in as `alice`. A name may not be
empty, longer than 256 bytes, or contain `:`, since Basic credentials end
the user at the first `:` (RFC 7617; the password may contain `:`).
PostgreSQL folds unquoted names to lower case and compares exactly, so
`"Alice"` and `alice` are two roles there; MySQL compares user names
exactly; ClickHouse exactly. Our rule avoids two users differing in case
only, which clients' sign-in fields would make confusing.

### D3. Not transactional

User statements run outside the transaction (as `SET GLOBAL`, `ATTACH`,
`CHECKPOINT` in `runParsed`), effective and durable at once, also inside
`BEGIN`. Users live outside catalog snapshots, so `catalog.merge`,
`changes.compute` and checkpoints of tables need nothing new.
PostgreSQL's `CREATE ROLE` is transactional; MySQL's `CREATE USER`
commits implicitly; ClickHouse's access entities are not transactional
(all from documentation). Rejected: users in the snapshot (merge,
conflicts and snapshot diffs for a list that changes rarely).

### D4. Storage

Users are a name → PHC string map, `storage.saved.Saved` (the type that
keeps saved settings), held by the main `storage.Directory` as `users`, or
by `Database.memory_users` without a directory (`Database.users()` picks).
A change is one log record of the new change `user` (tag 10: name, a flag,
the PHC string when the user exists after the change), written through
`Directory.saveUser` as `saveSetting` writes settings: prepared, appended
and synced, then applied, so a failure changes nothing. Replay puts each
record into `Start.users`; checkpoints write the map into the catalog
file's new key `users` (an object of name → hash, left out when empty;
`restore` reads it back), still format 2: a file without the key has no
users, and an older binary ignores the key. An attached directory has its
own `users` map, read and written back by its own checkpoints, never
consulted (D9).

### D5. Hashing

`std.crypto.pwhash.argon2.strHash` with `.argon2id`, `t = 2`, `m = 19456`
KiB, `p = 1` (OWASP's first Argon2id line; RFC 9106's second recommended
setting is 64 MiB, `t = 3`), a 32-byte salt (std's default) and a 32-byte
hash: about 25 ms in a release build on an M-series Mac, 130 ms in debug.
`strVerify` checks with the parameters the string carries, so they can be
raised later without breaking stored users. Memory comes from the
database's allocator (counted against `memory_limit`), freed when the
call returns. `Database.password_params` holds the parameters for new
hashes; the server's and CLI tests lower it (`m = 64`, `t = 1`) to keep
hundreds of sign-ins fast in debug builds, and the SLT runner keeps the
defaults (its files create few users).

Hashing runs while the session holds the database lock (statements run
under it); 25 ms is accepted for a statement that is rare. Verification
at sign-in runs outside the lock: `Database.userHash` copies the PHC
string under the lock, the check runs after.

### D6. Sign-in and the credential check

`session.users.Credentials` is the one place sign-in asks (step 29 adds
providers behind it): `check(db, name, password) → ?signed-in name`.
The built-in check copies the stored hash and runs `strVerify`; for an
unknown user it verifies against a dummy hash made once with the same
parameters, so both failures take the same time, and both get the same
message, `password authentication failed for user "<name>"` (PostgreSQL's
message for both; it also does not tell whether a role exists).
`Registry.handshake` calls it and starts the session with
`Database.sessionAs(name)`; the registry no longer holds a password.
A memory failure while verifying is `RESOURCE_EXHAUSTED`.

### D7. The session's user

`Session.user` (owned copy of the stored spelling, null for the local CLI
and the SLT runner) is set by `sessionAs`. The binder gets it as
`Env.user`; `current_user` and `session_user` fold to a `VARCHAR`
constant (NULL without a user) where the clock words fold: a name that is
no column, checked last in `columnRef`. PostgreSQL and the SQL standard
have both words (they differ there only under `SET ROLE`, which 18.2 may
bring); DuckDB 2.0.1 (tested) returns `duckdb` for both; SQLite has none.
NULL for no user instead of DuckDB's fixed name says that no one signed
in. `DROP USER` of `Session.user` is refused (PostgreSQL: "current user
cannot be dropped"); other sessions of a dropped user keep running, as in
PostgreSQL, until step 19 can list and end sessions.

### D8. The first admin in `serve`

After the database is open and the listener is bound (`Server.init`
first, so a port already taken fails before any user is stored, and the
credential check's dummy hash is made there), `serve` calls
`Database.firstAdmin(password)` when `hasUsers()` is false: it hashes
and saves `scratchdb` (through the log with a data directory). The
password is the one `serve` takes today (variable or generated); with
users, no password is taken or generated, the hint reads `(users of the
data directory)`, and a set `SCRATCHDB_PASSWORD` gets the note
`note: SCRATCHDB_PASSWORD is ignored: the data directory has users; they
sign in with their own passwords`. A data directory whose users were all
dropped in the local CLI gets a new `scratchdb` at the next start: the
way back for a forgotten password, besides `ALTER USER` in the local CLI
(which needs the files, so it grants nothing new).

Decided 2026-12-22 (from `ROADMAP.md`'s "Decided" table): a database in
memory does this at every start; the local CLI signs in as no one (the
process holds the files and acts as the admin). Compared (from
documentation): the official PostgreSQL Docker image uses
`POSTGRES_PASSWORD` only when it initializes the directory; MySQL's
`--initialize` prints a random root password once; ClickHouse's `default`
user is defined in its config files; PostgreSQL's local connections
default to `trust`, and DuckDB has no users. Rejected: a built-in admin
whose password comes from the environment at every start and cannot be
changed through SQL.

### D9. Users of attached directories

Only the main database's users sign in and are listed. Merging users of
several directories would need rules for equal names with different
passwords, and a directory attached for its tables should not let its
users into the database. Its users stay in its catalog file untouched,
and count again when it is opened as the main directory.

### D10. Listing and client mode

`information_schema.users (user_name)`, ordered by name, the same in every
catalog's `information_schema` (as `settings`); `SHOW USERS` runs `SELECT
user_name FROM information_schema.users ORDER BY user_name` as `SHOW
TABLES` runs its query. Compared: PostgreSQL `pg_user`/`pg_roles` and
`\du`; MySQL `mysql.user`; ClickHouse `system.users` and `SHOW USERS`;
Snowflake `SHOW USERS` (all from documentation). The CLI's client mode
takes `--user`, else `SCRATCHDB_USER`, else `scratchdb`, as PostgreSQL's
`psql -U`/`PGUSER` (from documentation); the prompt names the user.

## Risks / Trade-offs

- [Sign-in costs 19 MiB and ~25 ms each; many at once could use memory
  and threads] → sign-ins are once per session; limiting attempts is step
  19, and the memory is counted against `memory_limit`, so a flood fails
  with `RESOURCE_EXHAUSTED` instead of exhausting the machine.
- [Hashing under the database lock stalls other statements for one hash]
  → user statements are rare; accepted.
- [Scripts that relied on a new password per start of a data directory]
  → BREAKING, in the proposal; the stderr note says the variable is
  ignored.
- [A session of a dropped user keeps full rights] → no rights differ in
  18.1; 18.2 checks privileges per statement, which a dropped user's
  session will lack.

## Migration Plan

Data directories without the catalog key `users` and logs without `user`
records have no users; the first `serve` start creates `scratchdb` as
before, with the same password rules, so existing setups keep working on
first start.

## Open Questions

None.
