## 1. Tests first

- [x] 1.1 `tests/slt/users/create_user.slt` (users "Creating users", "Users outside transactions", "Listing users"): create, `WITH`, quoted spelling, exists (any case), `IF NOT EXISTS`, refused passwords and names, `PASSWORD` required (`syntax`), `ROLLBACK` keeps a user, `SHOW USERS` order, no users
- [x] 1.2 `tests/slt/users/alter_drop_user.slt` (users "Changing a password", "Dropping users"): unknown users, `IF EXISTS`, `RENAME TO` is `syntax`, drop and list
- [x] 1.3 `tests/slt/users/current_user.slt` (users "The current user"): NULL locally, a column named `current_user` wins
- [x] 1.4 `tests/slt/users/users_persist.slt` (users "Users in a data directory"): `load`/`restart` with and without `CHECKPOINT`, users of an attached directory; `tests/slt/sql-admin/information_schema_users.slt` (sql-admin "Users are listed in every catalog")
- [x] 1.5 Session unit tests (`src/session/users.zig`): the credential check (right, wrong, unknown user, any spelling, a changed password, a dropped user, `IF NOT EXISTS` keeps the password), the stored hash's PHC prefix, nothing in `information_schema`/`SHOW ALL` holds a password or hash, a crash keeps a user (no checkpoint at close), the catalog file's hash and no file holding the password
- [x] 1.6 Server tests (`src/server/tests.zig`): wrong password and unknown user messages, another user in any spelling with `current_user`, a password with `:`, `DROP USER` of the current user, a dropped user cannot sign in, a session outlives its dropped user, every user may do everything
- [x] 1.7 `serve` tests (`src/cli/serve.zig`, `tests/serve/`): the admin is stored (restart with another `SCRATCHDB_PASSWORD`), a changed admin password lasts, users made in the CLI, a data directory with users (hint, note, no `scratchdb`), a generated password printed once
- [x] 1.8 CLI client tests (`src/cli/run.zig`): `--user`, `SCRATCHDB_USER`, the prompt names the user, `--user` without `--connect` or empty, help lists `--user` and `SCRATCHDB_USER`

## 2. Parser

- [x] 2.1 AST: `ast.CreateUser`, `ast.AlterUser`, `ast.DropUser`, `ShowList.Kind.users`
- [x] 2.2 Parser: `CREATE USER`, `ALTER USER` (only `PASSWORD`), `DROP USER`, `SHOW USERS`; `alter` stays refused otherwise; parser unit tests

## 3. Storage

- [x] 3.1 Change `user` (tag 10) in `changes.zig`, its encoding and replay into `Start.users`
- [x] 3.2 `Directory.users` and `Directory.saveUser`; catalog file key `users` written by checkpoints and read by `restore`; storage unit tests

## 4. Session

- [x] 4.1 `src/session/users.zig`: hashing (`Database.password_params`), name and password checks, `Credentials.check` with the dummy hash
- [x] 4.2 `Database.users()`, `memory_users`, `userHash`, `firstAdmin`, `sessionAs`; `Session.user`
- [x] 4.3 Run `CREATE USER`, `ALTER USER`, `DROP USER` outside transactions; `SHOW USERS`
- [x] 4.4 `information_schema.users`
- [x] 4.5 Binder: `Env.user`, `current_user` and `session_user`

## 5. Server and CLI

- [x] 5.1 `sessions.Registry`: sign-in through `Credentials`, no password held; `Server.init` without a password
- [x] 5.2 `serve`: the first admin, the hints and the note
- [x] 5.3 Client mode: `--user`, `SCRATCHDB_USER`, prompt; help text

## 6. Docs and verification

- [x] 6.1 `AGENTS.md` (engine notes, capability list `users`), `openspec/config.yaml` capability names, `ARCHITECTURE.md` (sign-in, users in storage), `README.md` (users and `--user`)
- [x] 6.2 `zig build fmt`, `zig build check` passes; `openspec validate users-and-sign-in --strict`
