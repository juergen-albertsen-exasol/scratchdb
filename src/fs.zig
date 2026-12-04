//! File access: positional reads of byte ranges, and glob patterns expanded
//! over directories (design D1 of zig-parquet-file-sets). The boundary that
//! object storage (step 21) and the byte cache (step 14) extend.
//! Imports: `types`.

pub const file = @import("fs/file.zig");
pub const glob = @import("fs/glob.zig");

pub const File = file.File;

test {
    _ = file;
    _ = glob;
}
