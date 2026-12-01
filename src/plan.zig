//! Binder: name resolution, type checking and coercion, output column names;
//! bound expressions and plan nodes.
//! Imports: `types`, `sql`.

pub const bound = @import("plan/bound.zig");
pub const binder = @import("plan/binder.zig");

test {
    _ = bound;
    _ = binder;
}
