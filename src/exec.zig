//! Execution: vectors and batches, kernels, the expression evaluator, push
//! pipelines and their operators (sort, distinct, hash aggregation, window
//! functions, hash and nested-loop joins, `INTERSECT`/`EXCEPT`, limit), the statement's subqueries and CTE buffers,
//! the cancellation token every pipeline of a statement checks,
//! hashing, the Parquet scan and its pruning, parallel regions (morsels
//! read by several threads, their order kept by a gate), work spread over
//! threads (tasks and a parallel sort), calls of functions from
//! loaded extensions, tables held in memory (versions, segments) or stored
//! in their data files (with the byte cache of their column chunks), the
//! catalog of schemas, tables and views, the insert sink, the sink of
//! `DELETE`, `UPDATE`, upserts and `MERGE`, the sink of `COPY ... TO` with its CSV, JSON and Parquet rows,
//! and `EXPLAIN`: a bound plan as operator rows, and the counters of
//! `EXPLAIN ANALYZE`.
//! Imports: `types`, `parquet`, `fs`, `plan`, `extension`.

pub const vector = @import("exec/vector.zig");
pub const eval = @import("exec/eval.zig");
pub const pipeline = @import("exec/pipeline.zig");
pub const scan = @import("exec/scan.zig");
pub const prune = @import("exec/prune.zig");
pub const external = @import("exec/external.zig");
pub const hash = @import("exec/hash.zig");
pub const sort = @import("exec/sort.zig");
pub const distinct = @import("exec/distinct.zig");
pub const aggregate = @import("exec/aggregate.zig");
pub const join = @import("exec/join.zig");
pub const setop = @import("exec/setop.zig");
pub const window = @import("exec/window.zig");
pub const subquery = @import("exec/subquery.zig");
pub const table = @import("exec/table.zig");
pub const stored = @import("exec/stored.zig");
pub const catalog = @import("exec/catalog.zig");
pub const insert = @import("exec/insert.zig");
pub const keycheck = @import("exec/keycheck.zig");
pub const dml = @import("exec/dml.zig");
pub const copy = @import("exec/copy.zig");
pub const writes = @import("exec/writes.zig");
pub const encoding = @import("exec/encoding.zig");
pub const spill = @import("exec/spill.zig");
pub const cache = @import("exec/cache.zig");
pub const parallel = @import("exec/parallel.zig");
pub const workers = @import("exec/workers.zig");
pub const cancel = @import("exec/cancel.zig");
pub const profile = @import("exec/profile.zig");
pub const explain = @import("exec/explain.zig");

test {
    _ = vector;
    _ = eval;
    _ = pipeline;
    _ = scan;
    _ = prune;
    _ = external;
    _ = hash;
    _ = sort;
    _ = distinct;
    _ = aggregate;
    _ = join;
    _ = setop;
    _ = window;
    _ = table;
    _ = catalog;
    _ = insert;
    _ = keycheck;
    _ = stored;
    _ = subquery;
    _ = dml;
    _ = copy;
    _ = encoding;
    _ = spill;
    _ = cache;
    _ = parallel;
    _ = writes;
    _ = workers;
    _ = cancel;
    _ = profile;
    _ = explain;
}
