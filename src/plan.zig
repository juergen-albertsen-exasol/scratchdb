//! Binder: name resolution, type checking and coercion, output column names;
//! bound expressions and plan nodes (set operations among them); join
//! pushdown and join conditions; Hive partition directories; the
//! registry of functions from loaded extensions.
//! Imports: `types`, `sql`, `parquet`, `fs`, `extension`.

pub const bound = @import("plan/bound.zig");
pub const binder = @import("plan/binder.zig");
pub const partition = @import("plan/partition.zig");
pub const functions = @import("plan/functions.zig");
pub const joins = @import("plan/joins.zig");

test {
    _ = bound;
    _ = binder;
    _ = partition;
    _ = functions;
    _ = joins;
    _ = @import("plan/decorrelate.zig");
}
