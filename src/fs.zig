//! File access: positional reads of byte ranges, glob patterns expanded
//! over directories (design D1 of zig-parquet-file-sets), and files
//! written atomically (design D3 of copy-to), and the free disk space
//! of a file system (design D3 of temp-file-cap). The boundary that
//! object storage (`roadmap/object-storage.md`) and the byte cache (step 14) extend.
//! Imports: `types`.

pub const file = @import("fs/file.zig");
pub const glob = @import("fs/glob.zig");
pub const output = @import("fs/output.zig");
pub const disk_space = @import("fs/disk_space.zig");

pub const File = file.File;
pub const Output = output.Output;

test {
    _ = file;
    _ = glob;
    _ = output;
    _ = disk_space;
}
