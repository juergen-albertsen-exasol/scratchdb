## 1. Tests

- [ ] 1.1 Unit tests in `src/session/stream.zig`: chunks and the failure come out in order, the failure after the chunks; the producer waits for room and goes on when a chunk is taken; draining lets it go on without room; cancellation wakes it and makes pushes stop (design D3, D4)
- [ ] 1.2 Zig tests in `src/session/session.zig`: `Session.open` of a query (columns, rows through the stream), of a statement that is no query (a collected result), of a binding error; the query reads the data as of `open` while another session inserts; a query bound in a transaction that is rolled back before it runs; a failure after rows; `CHECKPOINT` of another session while the stream's consumer reads nothing (design D2, D4)
- [ ] 1.3 Test client in `src/wire/http2.zig` and `src/server/tests.zig`: a request and its response read in two steps, a stream window chosen by the test, messages decoded also when the call fails (design D6)
- [ ] 1.4 Tests in `src/server/tests.zig` for the flight-sql scenarios: "Query", "Empty result", "Insert through a statement query" (`total_records`), "A query that does not bind", "A query reads the data as of GetFlightInfo", "A query bound in a transaction that ended", "SHOW TABLES at DoGet", "Error while the query runs" and "Error after the first rows", "Large result", "An interval too long for nanoseconds", "A client that stops reading holds up only its own query", "A client that goes away"
- [ ] 1.5 Test in `src/server/tests.zig` over a data directory for the persistence scenario "CHECKPOINT while a Flight SQL client stops reading"

## 2. Implementation

- [ ] 2.1 `src/session/stream.zig`: `Buffer` (chunks with arenas, `queued`, `limit`, waiting for room, `draining`, `cancel`, `next`) (design D3)
- [ ] 2.2 `Session.open`, `Opened`, `Query` (`stream`, `deinit`): `runStatement` and `runInTransaction` stop before a query's pipeline and hand the statement arena, `Held`, the own transaction and the pipeline environment to the `Query` (design D2)
- [ ] 2.3 `Database.draining`, `streams`, `streams_lock`, `test_stream_full`; `waitForQueries` wakes the registered buffers (design D4)
- [ ] 2.4 Server: `Entry` holds results and queries; `GetFlightInfo` opens queries (`total_records` -1); `DoGet` streams them, checks intervals per chunk, cancels on a failed send; `results.Sender` and `checkIntervals` over columns and batches (design D5)

## 3. Docs and verification

- [ ] 3.1 AGENTS.md: engine note 36 (the server) and 37 (queries outside the lock: streams, draining), the session module's `//!` comment; ARCHITECTURE.md (the server's calls, the "Where the planned parts attach" row of 16.2.2); ROADMAP.md: step 16.2.2 done at archive, the next step marked
- [ ] 3.2 `zig build check` passes and `openspec validate streamed-results --strict` passes
