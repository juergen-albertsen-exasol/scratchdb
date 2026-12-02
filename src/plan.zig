//! Binder: name resolution, type checking and coercion, output column names;
//! bound expressions and plan nodes; Hive partition directories.
//! Imports: `types`, `sql`.

pub const bound = @import("plan/bound.zig");
pub const binder = @import("plan/binder.zig");
pub const partition = @import("plan/partition.zig");

test {
    _ = bound;
    _ = binder;
    _ = partition;
}
