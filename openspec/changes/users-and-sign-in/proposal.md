## Why

`scratchdb serve` knows one user, `scratchdb`, whose password comes from
the environment at every start and is never stored. Step 18 (users and
permissions) has to come before the server may listen beyond localhost;
its first part, step 18.1, gives a database users of its own: created,
changed and dropped through SQL, kept in the data directory, and checked
when a client signs in. Privileges (18.2), file access (18.3) and
listening beyond localhost (18.4) build on it.

## What Changes

- New statements: `CREATE USER [IF NOT EXISTS] name [WITH] PASSWORD
  '<password>'`, `ALTER USER name [WITH] PASSWORD '<password>'`, `DROP
  USER [IF EXISTS] name`. They take effect at once and are not part of
  transactions (as `SET GLOBAL` and `ATTACH`). User names are matched
  case-insensitively, their spelling kept.
- Passwords are stored as Argon2id hashes (Zig's std, OWASP's parameters:
  19 MiB, 2 passes), in PHC strings; with a data directory they are logged
  and written into the catalog file by checkpoints, so users survive
  restarts. No SQL statement shows a password or a hash.
- The first admin: when `serve` starts on a database without users (a new
  data directory, or one held in memory, so every `--memory` start), it
  creates the user `scratchdb` with the password from `SCRATCHDB_PASSWORD`,
  or a generated one, printed once. A data directory that has users keeps
  them: `SCRATCHDB_PASSWORD` is then ignored, with a note on stderr.
  **BREAKING** for scripts that restart a server on a data directory with
  a new password in `SCRATCHDB_PASSWORD`, or read a newly printed password
  at each start: the stored password stays.
- Sign-in: the Flight SQL `Handshake` checks the Basic credentials of any
  user against the stored hash; an unknown user and a wrong password get
  the same answer, `password authentication failed for user "<name>"`.
  **BREAKING**: the message for an unknown user no longer names
  `scratchdb`.
- Every user who signs in may do everything until step 18.2 brings
  privileges (decided 2026-12-22).
- `current_user` and `session_user`: the signed-in user's name, NULL in
  the local CLI, which signs in as no one.
- `information_schema.users` (`user_name`) and `SHOW USERS`.
- The CLI's client mode signs in as `--user <name>` (else
  `SCRATCHDB_USER`, else `scratchdb`); the password prompt names the user.

## Capabilities

### New Capabilities
- `users`: users of a database: `CREATE USER`, `ALTER USER`, `DROP USER`,
  stored password hashes, the first admin, `current_user`/`session_user`,
  `SHOW USERS`, and users kept in a data directory.

### Modified Capabilities
- `server`: "Server password" becomes the first admin of a database
  without users; the hint and the note about `SCRATCHDB_PASSWORD` when the
  data directory has users.
- `flight-sql`: "Handshake and bearer tokens" checks any stored user; the
  unknown-user message.
- `cli-shell`: "Password in client mode" gains `--user` and
  `SCRATCHDB_USER`.
- `sql-admin`: "information_schema" gains the table `users`.

## Non-goals

- Roles, `GRANT`, `REVOKE`, the admin attribute and any check of what a
  user may do (step 18.2); file access (18.3); addresses beyond localhost
  (18.4).
- `ALTER USER ... RENAME TO`, password expiry (`VALID UNTIL`), password
  policies, users without a password.
- Ending the sessions of a user who is dropped or whose password changes:
  they keep running, as in PostgreSQL (step 19 brings session listing and
  ending).
- Limiting sign-in attempts (step 19), and authentication providers (step
  29 opens credential checking to extensions; this change only gives it one
  place).
- Users of attached data directories: only the main database's users sign
  in; an attached directory's users are kept as they are but not used.

## SQL surface

Statements `CREATE USER`, `ALTER USER`, `DROP USER`, `SHOW USERS`; the
words `current_user` and `session_user`; the system table
`information_schema.users`. CLI: `--user`, `SCRATCHDB_USER`.

## Dependencies

None: Argon2id comes from Zig's standard library
(`std.crypto.pwhash.argon2`).

## Impact

`src/sql` (parser, AST), `src/plan/binder.zig` (`current_user`),
`src/storage` (a `user` log change, the catalog file's `users`, the
directory's users), `src/session` (users of the database, the statements,
`information_schema.users`, the session's user), `src/server`
(`sessions.zig`: sign-in against stored users), `src/cli` (`serve`'s first
admin and hints, `--user`).
