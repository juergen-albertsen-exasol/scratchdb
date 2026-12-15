//! scratchdb library: the engine and the session layer that every interface
//! (CLI, Flight SQL, MCP) drives. The public API is `Database`, `Session` and
//! `Result` (from `session`).
const std = @import("std");

pub const types = @import("types.zig");
pub const sql = @import("sql.zig");
pub const parquet = @import("parquet.zig");
pub const fs = @import("fs.zig");
pub const iceberg = @import("iceberg.zig");
pub const plan = @import("plan.zig");
pub const exec = @import("exec.zig");
pub const storage = @import("storage.zig");
pub const wire = @import("wire.zig");
pub const session = @import("session.zig");
pub const server = @import("server.zig");
pub const cli = @import("cli.zig");

pub const Database = session.Database;
pub const Session = session.Session;
pub const Result = session.Result;
pub const Failure = session.Failure;
pub const Outcome = session.Outcome;

/// Version reported by `scratchdb --version` and, later, `version()`; set in
/// `build.zig.zon`.
pub const version: []const u8 = @import("build_options").version;

/// The build id an extension must have been built for to load (extensions
/// spec, "Build-id check"): the version for release builds, otherwise the
/// version, `-dev-`, the git commit and `-dirty` for uncommitted changes.
pub const build_id: []const u8 = @import("build_options").build_id;

test {
    _ = types;
    _ = sql;
    _ = parquet;
    _ = fs;
    _ = iceberg;
    _ = plan;
    _ = exec;
    _ = storage;
    _ = wire;
    _ = server;
    _ = session;
    _ = cli;
}

test "version is a semantic version" {
    var parts = std.mem.splitScalar(u8, version, '.');
    var count: usize = 0;
    while (parts.next()) |part| : (count += 1) {
        _ = try std.fmt.parseInt(u32, part, 10);
    }
    try std.testing.expectEqual(@as(usize, 3), count);
}

test "build id starts with the version" {
    try std.testing.expect(std.mem.startsWith(u8, build_id, version));
    try std.testing.expect(build_id.len <= @import("scratchdb-extension").abi.max_build_id_len);
}
