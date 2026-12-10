//! Storage of a database in a data directory (design D1 of
//! data-directory): the directory and its lock, the write-ahead log
//! (writer and reader), the encoding of catalog changes (rows through
//! `exec.encoding`), and the
//! replay of the log at startup; checkpoints into Iceberg tables and the
//! catalog file, and loading them back (step 10.2.2.2); load files of
//! large inserts (step 14.4).
//! Imports: `types`, `exec`, `plan` (bound Parquet sources for loading),
//! `parquet`, `fs`, `iceberg`.

pub const changes = @import("storage/changes.zig");
pub const log = @import("storage/log.zig");
pub const replay = @import("storage/replay.zig");
pub const directory = @import("storage/directory.zig");
pub const catalog_file = @import("storage/catalog_file.zig");
pub const tables = @import("storage/tables.zig");
pub const checkpoint = @import("storage/checkpoint.zig");
pub const saved = @import("storage/saved.zig");
pub const loads = @import("storage/loads.zig");

pub const Directory = directory.Directory;
pub const Log = log.Log;

test {
    _ = changes;
    _ = log;
    _ = replay;
    _ = directory;
    _ = catalog_file;
    _ = tables;
    _ = checkpoint;
    _ = saved;
    _ = loads;
    _ = @import("storage/tests.zig");
}
