# Flight SQL request streaming

Work after step 26, outside the numbered roadmap in
[`ROADMAP.md`](../ROADMAP.md) (decided 2026-12-22): steps up to 26 give
scratchdb its first viable state, and a topic gets a step number only
when the owner takes it into that table. Decisions and open questions
of this topic live here; references to steps are to `ROADMAP.md`.

## What

Receiving large `DoPut` requests (bulk ingest) batch by batch instead
of whole.

## Depends on

- Nothing after step 26.

## Open questions

| Question | Options | Decide by |
|---|---|---|
| Streamed `DoPut` bodies (raised 2026-12-18 in step 16.5, design D7 of `bulk-ingest`): the server receives a `DoPut` whole (at most 256 MiB) before answering, so an ingest holds the request body, a copy of the stream as a table version and, without a data directory, the new rows. Reading batches as they arrive and inserting them one by one needs the HTTP/2 layer to hand a call its data while the stream is open, and an insert sink fed across messages | keep whole bodies; stream batches into the insert sink; raise the limit only | before a client needs ingests beyond 256 MiB |
