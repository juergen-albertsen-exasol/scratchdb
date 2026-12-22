## Why

Since step 18.1 a database has users, but every user who signs in may do
everything. Before the server may listen beyond localhost (step 18.4),
what a user may do has to be limited: which tables they read and write,
where they create objects, and who manages users, settings, extensions
and files. Step 18.2 brings privileges, roles, owners and the admin
attribute (13 decisions of 2026-12-22, recorded in `ROADMAP.md` and in
`design.md`).

## What Changes

- **Privileges**: `SELECT`, `INSERT`, `UPDATE`, `DELETE` on tables (only
  `SELECT` on views), `CREATE` on schemas and catalogs, and `ALL
  [PRIVILEGES]`. `GRANT <privileges> ON [TABLE] <name> | SCHEMA <name> |
  CATALOG <name> | DATABASE <name> TO <grantees>` and `REVOKE ... FROM`.
  A grant on a catalog or schema covers everything in it, also what is
  created later (a deviation from PostgreSQL, as MySQL, ClickHouse and
  Snowflake do). No column privileges, no `WITH GRANT OPTION`.
- **Checks**: privileges are checked when a statement is bound; a missing
  one fails with the new error category `permission` (Flight SQL status
  `PERMISSION_DENIED`), naming the object. `UPDATE` also needs `SELECT`,
  `DELETE` with `WHERE` or `USING` too, `MERGE` and `ON CONFLICT DO
  UPDATE` the privileges of their actions and `SELECT`.
- **Owners**: whoever creates a schema, table or view owns it, may drop or
  replace it and grant on it, and has every privilege on it (a schema's
  owner on everything in it). Creating needs `CREATE` on the schema (a
  schema: on the catalog).
- **Admins**: `CREATE USER ... ADMIN`, `ALTER USER name ADMIN | NOADMIN`
  (`SUPERUSER`/`NOSUPERUSER` as aliases). Admins may do everything. Only
  admins manage users and roles (a user may change their own password),
  run `SET GLOBAL`/`RESET GLOBAL`, `LOAD`, `ATTACH`, `DETACH`,
  `CHECKPOINT`, and, until step 18.3, read and write files (`FROM
  '<file>'`, `read_parquet`, `COPY TO`). The local CLI signs in as no one
  and may do everything, as before. `serve`'s first admin `scratchdb` is
  an admin. **BREAKING**: users created from now on have no privileges;
  users that exist when a data directory is first opened by this version
  become admins, so nothing they did before is refused.
- **Roles**: `CREATE ROLE [IF NOT EXISTS]`, `DROP ROLE [IF EXISTS]`,
  `GRANT <roles> TO <users or roles>`, `REVOKE <roles> FROM ...`. Granted
  roles always apply (no `SET ROLE`); cycles are refused. `PUBLIC` stands
  for everyone.
- **Views** read their tables with their owner's privileges: a reader
  needs `SELECT` on the view only.
- **Visibility**: `information_schema` and `SHOW TABLES`/`SHOW SCHEMAS`
  list only the objects a user has a privilege on (Tab completion and the
  Flight SQL metadata calls follow).
- **Lifetime**: grants and owners are kept with the catalog their object
  is in, logged and checkpointed; dropping an object drops its grants;
  `CREATE OR REPLACE` keeps them. `GRANT`, `REVOKE` and the role
  statements run outside transactions, as the user statements do. `DROP
  USER` of a user who owns objects is refused; its grants and memberships
  go with it.
- **Listing**: `information_schema.roles`, `role_members`,
  `table_privileges` (SQL standard) and `grants` (every level);
  `information_schema.users` gains `is_admin`, `schemata` gains
  `schema_owner`, `tables` gains `table_owner`; `SHOW ROLES`, `SHOW
  GRANTS [FOR <name>]`.
- The SLT runner signs a session in as a user when its name starts with
  `@` (`session @alice`), so privileges are tested as SQL logic tests.

## Capabilities

### New Capabilities
- `privileges`: privileges, owners, roles, `GRANT`/`REVOKE`, the checks
  and what only admins may do, views' rights, visibility, and their
  listing.

### Modified Capabilities
- `users`: "Creating users" and "Changing a password" gain the admin
  attribute; "Dropping users" refuses owners and drops grants and
  memberships; "Listing users" gains `is_admin`; "The first admin" is an
  admin, and users of older data directories become admins.
- `query-execution`: "Categorized errors" gains `permission`.
- `flight-sql`: "Errors as gRPC status" maps `permission` to
  `PERMISSION_DENIED`.
- `sql-admin`: "information_schema" gains `roles`, `role_members`,
  `table_privileges`, `grants`, and the owner columns; "Listing
  statements" gains `SHOW ROLES` and `SHOW GRANTS`.

## Non-goals

- Column privileges, `WITH GRANT OPTION`, `SET ROLE`, `ALTER ... OWNER TO`,
  `REASSIGN OWNED`, `ALTER DEFAULT PRIVILEGES`, row-level security.
- A file-access policy for non-admins (step 18.3), listening beyond
  localhost (18.4), ending sessions of dropped users (19).
- Privileges on functions, settings or prepared statements.

## SQL surface

Statements `GRANT`, `REVOKE`, `CREATE ROLE`, `DROP ROLE`, `SHOW ROLES`,
`SHOW GRANTS [FOR name]`; the options `ADMIN`, `NOADMIN`, `SUPERUSER`,
`NOSUPERUSER` of `CREATE USER` and `ALTER USER`; the error category
`permission`; the system tables `information_schema.roles`,
`role_members`, `table_privileges`, `grants`, and the columns
`users.is_admin`, `schemata.schema_owner`, `tables.table_owner`.

## Dependencies

None.

## Impact

`src/types` (category `permission`), `src/sql` (parser, AST), `src/plan`
(binder: checks through a callback of `Env`, views bound with their
owner's rights), `src/storage` (an `access` store per data directory: a
log change, the catalog file's `access`), `src/session` (the access
module: roles, owners, grants, checks; statement checks; visibility in
`information_schema`; owners recorded at commit), `src/server`
(`PERMISSION_DENIED`), `src/slt` (`session @user`).
