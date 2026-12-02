//! Execution: vectors and batches, kernels, the expression evaluator, push
//! pipelines and their operators, the Parquet scan and its pruning.
//! Imports: `types`, `parquet`, `fs`, `plan`.

pub const vector = @import("exec/vector.zig");
pub const eval = @import("exec/eval.zig");
pub const pipeline = @import("exec/pipeline.zig");
pub const scan = @import("exec/scan.zig");
pub const prune = @import("exec/prune.zig");

test {
    _ = vector;
    _ = eval;
    _ = pipeline;
    _ = scan;
    _ = prune;
}
