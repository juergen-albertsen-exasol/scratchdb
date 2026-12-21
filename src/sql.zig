//! SQL front end: tokenizer (with byte spans), statement splitter, AST, the
//! recursive-descent parser, and the completion context of the shell's Tab.
//! Imports: std only.

pub const tokenizer = @import("sql/tokenizer.zig");
pub const split = @import("sql/split.zig");
pub const ast = @import("sql/ast.zig");
pub const parser = @import("sql/parser.zig");
pub const complete = @import("sql/complete.zig");

test {
    _ = tokenizer;
    _ = split;
    _ = ast;
    _ = parser;
    _ = complete;
}
