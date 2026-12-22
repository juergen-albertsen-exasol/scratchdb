## 1. Tests first

- [ ] 1.1 SLT runner: `session @<user>` signs the session in as `<user>` (`src/slt.zig`), with a runner unit test; `AGENTS.md` describes it
- [ ] 1.2 `tests/slt/privileges/grant.slt` (privileges "Who is checked", "Granting privileges", "Revoking privileges"): local CLI may do everything, a new user nothing, queries without tables, table/schema/catalog grants, `PUBLIC` and lists, `ALL PRIVILEGES`, refused grants, only owners and admins grant, revoke, schema grant outlives a table revoke
- [ ] 1.3 `tests/slt/privileges/checks.slt` (privileges "Checks of reads and writes"): `UPDATE` with and without `WHERE`, `DELETE` with and without `WHERE`, upserts, `MERGE`, reading another table in a write (also through `EXISTS`), prepared statements checked at `EXECUTE`
- [ ] 1.4 `tests/slt/privileges/owners.slt` (privileges "Owners", "Creating objects"): creator owns, only the owner drops or replaces, a schema's owner, own transaction, objects without owner, `CREATE SCHEMA` needs `CREATE` on the catalog, `DROP SCHEMA CASCADE` by its owner
- [ ] 1.5 `tests/slt/privileges/admins.slt` (privileges "Admins", "Files until file access"; users "Creating users", "Changing a password"): admin may do everything, admin-only statements, own password, making and unmaking admins, conflicting options, files need an admin, a view over a file; `tests/slt/users/create_user.slt` and `alter_drop_user.slt` extended (options in any order, `public`, role names, `ALTER USER alice` alone, `SUPERUSER`)
- [ ] 1.6 `tests/slt/privileges/roles.slt` (privileges "Roles", "Views read with their owner's privileges", "What a user sees", "Grants and roles outside transactions", "Listing grants and roles"; sql-admin "SHOW ROLES", "Owners are listed"; users "Dropping users"): role grants and revokes, nested roles, shared names, refused memberships, dropping a role, views exposing a table, the owner's privileges, listings filtered, admins see everything, `ROLLBACK` keeps a grant, another session's next statement, `SHOW GRANTS [FOR]`, `SHOW ROLES`, `role_members`, `table_privileges`, grants go with a dropped user, an owner is not dropped
- [ ] 1.7 `tests/slt/privileges/persist.slt` (privileges "Grants and owners last as long as their objects"; users "The first admin" for step 18.1 directories): restart with and without `CHECKPOINT`, dropped table takes its grants, `CREATE OR REPLACE` keeps them, a rolled back drop keeps them, grants of an attached directory under another name
- [ ] 1.8 Session unit tests: a step 18.1 data directory (users, no `access`) opens with its users as admins, twice; a role cannot sign in; `query-execution` "Permission" scenario
- [ ] 1.9 Server tests (`src/server/tests.zig`): `PERMISSION_DENIED` with `Error [permission]:` and the session going on; the first admin is an admin and a new user is refused; `GetTables` with `include_schema` for a table granted `INSERT` only; `serve` test of users made in the CLI with `ADMIN`

## 2. Errors, parser and AST

- [ ] 2.1 Category `permission` (`types/diagnostic.zig`), `PERMISSION_DENIED` in `flight_sql.statusOf`, the CLI client's `parseFailure` and every exhaustive switch over categories
- [ ] 2.2 AST: `CreateUser`/`AlterUser` options (password optional on `ALTER`, `admin: ?bool`), `CreateRole`, `DropRole`, `Grant`/`Revoke` (privileges or roles, objects, grantees), `ShowList.Kind.roles`, `ShowGrants`
- [ ] 2.3 Parser: user options in any order, `CREATE ROLE`, `DROP ROLE`, `GRANT`, `REVOKE` (statement's first word only), `SHOW ROLES`, `SHOW GRANTS [FOR name]`; parser unit tests (syntax errors of the spec)

## 3. Storage

- [ ] 3.1 Change `access` (tag 11) in `changes.zig` with encoding and replay into `Start.access`; `Directory.access`, `Directory.saveAccess` (several pairs, one record); `Directory.commit` takes extra access changes in its record
- [ ] 3.2 Catalog file key `access` written by checkpoints and read by `restore`; storage unit tests (round trip, replay, checkpoint)

## 4. Session: the access module

- [ ] 4.1 `src/session/access.zig`: keys (D14), stores per catalog (`Catalog.memory_access` or the directory's), role closure, `allowed` (admin, owner, grants up the hierarchy), the format migration (D7); unit tests of keys and closure
- [ ] 4.2 Users: `CREATE USER`/`ALTER USER` options and the admin key, own password rule, shared namespace and `public`; `DROP USER` refuses owners and drops keys in every catalog; `firstAdmin` makes an admin
- [ ] 4.3 `CREATE ROLE`, `DROP ROLE`, role grants and revokes with the cycle check; `GRANT`/`REVOKE` of privileges (names resolved in a transaction of their own; D4's permission)
- [ ] 4.4 Owners at commit (D15): `Database.commit` with the user, created and dropped names, the commit record's extra changes; own-transaction objects

## 5. Checks

- [ ] 5.1 Binder: `Env.access`, `Binder.acting`, `ViewInfo.owner`; checks in `tableRef`, `insert`, `dml`, `merge`, Parquet paths and `read_parquet` (D16)
- [ ] 5.2 Session: admin-only statements in `runParsed`; `CREATE TABLE`/`VIEW`/`SCHEMA`, `DROP TABLE`/`VIEW`/`SCHEMA`, `COPY TO` (D17); `Held` implements `Access`
- [ ] 5.3 Visibility (D18): `introspection.Source.visible`; owner columns `schemata.schema_owner`, `tables.table_owner`; `users.is_admin`; tables `roles`, `role_members`, `grants`, `table_privileges`; `SHOW ROLES`, `SHOW GRANTS`; Flight SQL `include_schema` binds without checks

## 6. Docs and verification

- [ ] 6.1 `AGENTS.md` (engine notes: privileges; capability list `privileges`; SLT `session @user`), `openspec/config.yaml` capability names, `ARCHITECTURE.md` (checks, the access store), `README.md` (privileges and roles), `ROADMAP.md` (step 18.2 in progress, then done; decisions moved out of "Decided")
- [ ] 6.2 `zig build fmt`, `zig build check` passes; `openspec validate privileges-and-roles --strict`
