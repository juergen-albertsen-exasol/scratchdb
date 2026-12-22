//! The single scratchdb binary: hands the command line, and the terminal
//! when stdin is one, to `cli.run`.
const std = @import("std");
const scratchdb = @import("scratchdb");

pub fn main(init: std.process.Init) !u8 {
    const io = init.io;
    const argv = try init.minimal.args.toSlice(init.arena.allocator());

    var in_buffer: [64 * 1024]u8 = undefined;
    var out_buffer: [64 * 1024]u8 = undefined;
    var err_buffer: [4096]u8 = undefined;
    var stdin = std.Io.File.stdin().readerStreaming(io, &in_buffer);
    var stdout = std.Io.File.stdout().writerStreaming(io, &out_buffer);
    var stderr = std.Io.File.stderr().writerStreaming(io, &err_buffer);

    const args = try init.arena.allocator().alloc([]const u8, argv.len - 1);
    for (args, argv[1..]) |*a, arg| a.* = arg;

    // With stdin a terminal, the shell reads lines through the editor,
    // with the history file (cli-shell spec, "History file") and syntax
    // highlighting unless NO_COLOR is set ("Syntax highlighting").
    var interactive = try scratchdb.cli.terminal.Interactive.init(
        init.gpa,
        io,
        &stdin.interface,
        &stdout.interface,
        init.environ_map.get("TERM"),
        init.environ_map.get("NO_COLOR"),
        .{
            .home = init.environ_map.get("HOME"),
            .variable = init.environ_map.get("SCRATCHDB_HISTORY"),
            .warn = &stderr.interface,
        },
    );
    defer if (interactive) |*i| i.deinit();

    // The operating system's zone and zoneinfo directory (sql-admin spec,
    // "Session time zone").
    var zone_buf: [256]u8 = undefined;
    var database = scratchdb.session.local_zone.databaseOptions(init.gpa, io, init.environ_map.get("TZ"), init.environ_map.get("TZDIR"), &zone_buf);
    // The default temporary directory (memory-management spec, "Temporary
    // directory").
    database.temp_dir = init.environ_map.get("TMPDIR");

    const code = try scratchdb.cli.run(init.gpa, args, .{
        .system = io,
        .stdin = &stdin.interface,
        .stdout = &stdout.interface,
        .stderr = &stderr.interface,
        .lines = if (interactive) |*i| i.source() else null,
        .secret = if (interactive) |*i| i.secretSource() else null,
        .database = database,
        .data_dir = init.environ_map.get("SCRATCHDB_DATA_DIR"),
        .config = init.environ_map.get("SCRATCHDB_CONFIG"),
        .password = init.environ_map.get("SCRATCHDB_PASSWORD"),
        .listen = init.environ_map.get("SCRATCHDB_LISTEN"),
        .user = init.environ_map.get("SCRATCHDB_USER"),
        .tls_cert = init.environ_map.get("SCRATCHDB_TLS_CERT"),
        .tls_key = init.environ_map.get("SCRATCHDB_TLS_KEY"),
        .tls_ca = init.environ_map.get("SCRATCHDB_TLS_CA"),
        .allow_plaintext = init.environ_map.get("SCRATCHDB_ALLOW_PLAINTEXT"),
    });
    stdout.interface.flush() catch {};
    stderr.interface.flush() catch {};
    return code;
}
