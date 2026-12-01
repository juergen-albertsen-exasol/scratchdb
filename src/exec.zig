//! Execution: vectors and batches, kernels, the expression evaluator, push
//! pipelines and their operators.
//! Imports: `types`, `plan`.

pub const vector = @import("exec/vector.zig");
pub const eval = @import("exec/eval.zig");
pub const pipeline = @import("exec/pipeline.zig");

test {
    _ = vector;
    _ = eval;
    _ = pipeline;
}
