//! scratchdb library: the engine and the session layer that every interface
//! (CLI, Postgres wire, Flight SQL, MCP) drives. Empty until the walking
//! skeleton change adds the SQL core.
const std = @import("std");

/// Version reported by `scratchdb --version` and, later, `version()`.
pub const version = "0.0.0";

test "version is a semantic version" {
    var parts = std.mem.splitScalar(u8, version, '.');
    var count: usize = 0;
    while (parts.next()) |part| : (count += 1) {
        _ = try std.fmt.parseInt(u32, part, 10);
    }
    try std.testing.expectEqual(@as(usize, 3), count);
}
