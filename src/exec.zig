//! Execution: vectors and batches, kernels, the expression evaluator, push
//! pipelines and their operators, the Parquet scan and its pruning, calls
//! of functions from loaded extensions.
//! Imports: `types`, `parquet`, `fs`, `plan`, `extension`.

pub const vector = @import("exec/vector.zig");
pub const eval = @import("exec/eval.zig");
pub const pipeline = @import("exec/pipeline.zig");
pub const scan = @import("exec/scan.zig");
pub const prune = @import("exec/prune.zig");
pub const external = @import("exec/external.zig");

test {
    _ = vector;
    _ = eval;
    _ = pipeline;
    _ = scan;
    _ = prune;
    _ = external;
}
