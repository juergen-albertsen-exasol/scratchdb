//! Storage of a database in a data directory (design D1 of
//! data-directory): the directory and its lock, the write-ahead log
//! (writer and reader), the encoding of catalog changes and rows, and the
//! replay of the log at startup. Step 10.2.2.2's checkpoints join it.
//! Imports: `types`, `exec`.

pub const encoding = @import("storage/encoding.zig");
pub const changes = @import("storage/changes.zig");
pub const log = @import("storage/log.zig");
pub const replay = @import("storage/replay.zig");
pub const directory = @import("storage/directory.zig");

pub const Directory = directory.Directory;
pub const Log = log.Log;

test {
    _ = encoding;
    _ = changes;
    _ = log;
    _ = replay;
    _ = directory;
    _ = @import("storage/tests.zig");
}
