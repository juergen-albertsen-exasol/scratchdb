//! SQL front end: tokenizer (with byte spans), statement splitter, AST and
//! the recursive-descent parser.
//! Imports: std only.

pub const tokenizer = @import("sql/tokenizer.zig");
pub const split = @import("sql/split.zig");
pub const ast = @import("sql/ast.zig");
pub const parser = @import("sql/parser.zig");

test {
    _ = tokenizer;
    _ = split;
    _ = ast;
    _ = parser;
}
