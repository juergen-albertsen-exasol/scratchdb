# Encryption at rest

Work after step 26, outside the numbered roadmap in
[`ROADMAP.md`](../ROADMAP.md) (decided 2026-12-22): steps up to 26 give
scratchdb its first viable state, and a topic gets a step number only
when the owner takes it into that table. Decisions and open questions
of this topic live here; references to steps are to `ROADMAP.md`.

## What

Encrypting table files, data directories and exported Parquet files;
keys through secrets ([object storage](object-storage.md) brings
`CREATE SECRET`) or a key-management extension.

## Depends on

- Depends on the option chosen. With keys through secrets, it needs `CREATE SECRET`, which comes with [object storage](object-storage.md) and could be brought forward on its own. With a key-management extension, it needs [extensions](extensions.md). Encrypting files with a key given directly (as DuckDB's `ENCRYPTION_KEY`) needs neither.

## Open questions

Its decide-by step (8) passed without a decision; it now waits for this topic.

| Question | Options | Decide by |
|---|---|---|
| Encryption at rest (raised 2026-12-05): neither in-memory tables (step 8) nor writing Parquet (step 9) mentions it. The primitives are in std (`std.crypto.aead.aes_gcm`); Parquet modular encryption (encrypted footer and columns, AES-GCM / AES-GCM-CTR) is format code and so ours to write, keys being the hard part (`CREATE SECRET`, the object storage topic, or a key-management extension). DuckDB 2.0.1 (tested): `ATTACH 'f.db' (ENCRYPTION_KEY 'k')` encrypts the database file (opening it without the key fails), and `COPY ... (ENCRYPTION_CONFIG {footer_key: 'k1'})` with `PRAGMA add_parquet_key` writes and reads encrypted Parquet. PostgreSQL has no built-in encryption at rest (file system or forks); ClickHouse has encrypted disks (AES-CTR); SQLite only through SEE or SQLCipher (all from documentation) | reading and writing encrypted Parquet in core, keys through secrets; table-format encryption later; none (left to the file system or object store) | 8 |
