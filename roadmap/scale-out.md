# Scale-out

Work after step 26, outside the numbered roadmap in
[`ROADMAP.md`](../ROADMAP.md) (decided 2026-12-22): steps up to 26 give
scratchdb its first viable state, and a topic gets a step number only
when the owner takes it into that table. Decisions and open questions
of this topic live here; references to steps are to `ROADMAP.md`.
Until 2026-12-22 this was step 32.

## What

Several nodes over shared storage running distributed plans; system tables for nodes, `ALTER SYSTEM` for cluster membership

## Depends on

- [Object storage](object-storage.md), required: nodes share data through object storage, and its cache tiers are each node's hot tier. Through it, scale-out also depends on [extensions](extensions.md), unless object storage decides that table storage on S3 gets a file system in core.
- A distributed catalog and commits on shared storage (conditional puts on the catalog, see object storage's "Catalog" decision).

## Related

- Hot and cold data through caching ([object storage](object-storage.md)):
  shared storage is the cold tier, each node's cache its hot tier.
- "Parallel execution as step 15" in `ROADMAP.md`: nodes use their cores.
