//! Settings (sql-admin spec, "Setting scopes", "Session time zone",
//! "Checkpoint threshold setting", "Config file"; memory-management spec,
//! "Memory limit", "Memory sizes", "Temporary directory"; design D1, D2 of
//! settings, D4 of config-file, D6 of memory-limit, D2 of sort-spills): the table of named settings with their
//! scopes, the values a session sets for itself over the database-wide
//! values `SET GLOBAL` sets over the config file's over the defaults, and
//! the statements that read and change them (`SET`, `RESET`, `SHOW`,
//! `current_setting`). Saving database-wide values in a data directory is
//! the session's (design D4 of settings), reading the config file
//! `config.zig`'s.
const std = @import("std");
const types = @import("../types.zig");
const sql = @import("../sql.zig");
const ast = sql.ast;
const Zone = types.Zone;
const Zones = types.Zones;
const Diagnostic = types.Diagnostic;
const cancel = @import("../exec.zig").cancel;

pub const Scope = enum {
    /// `SET` for the session, `SET GLOBAL` for every session without its
    /// own value.
    session,
    /// One value per database: `SET GLOBAL` only.
    global,
    /// Set when the process starts; read-only.
    bootstrap,
};

pub const Setting = enum {
    allow_plaintext,
    checkpoint_threshold,
    config_file,
    data_dir,
    file_read_directories,
    file_write_directories,
    flight_port,
    idle_session_timeout,
    listen,
    max_sessions,
    max_temp_directory_size,
    memory_limit,
    statement_timeout,
    stream_timeout,
    temp_directory,
    threads,
    ticket_timeout,
    time_zone,
    tls_cert,
    tls_key,

    /// Every setting, ordered by name ignoring case (`SHOW ALL`).
    pub const all = [_]Setting{ .allow_plaintext, .checkpoint_threshold, .config_file, .data_dir, .file_read_directories, .file_write_directories, .flight_port, .idle_session_timeout, .listen, .max_sessions, .max_temp_directory_size, .memory_limit, .statement_timeout, .stream_timeout, .temp_directory, .threads, .ticket_timeout, .time_zone, .tls_cert, .tls_key };

    /// The name `SHOW` and messages use.
    pub fn name(s: Setting) []const u8 {
        return switch (s) {
            .time_zone => "TimeZone",
            .allow_plaintext => "allow_plaintext",
            .data_dir => "data_dir",
            .config_file => "config_file",
            .file_read_directories => "file_read_directories",
            .file_write_directories => "file_write_directories",
            .flight_port => "flight_port",
            .listen => "listen",
            .checkpoint_threshold => "checkpoint_threshold",
            .max_temp_directory_size => "max_temp_directory_size",
            .memory_limit => "memory_limit",
            .statement_timeout => "statement_timeout",
            .ticket_timeout => "ticket_timeout",
            .stream_timeout => "stream_timeout",
            .idle_session_timeout => "idle_session_timeout",
            .max_sessions => "max_sessions",
            .temp_directory => "temp_directory",
            .threads => "threads",
            .tls_cert => "tls_cert",
            .tls_key => "tls_key",
        };
    }

    /// Whether its value is a size (`parseSize`).
    pub fn isSize(s: Setting) bool {
        return s == .checkpoint_threshold or s == .memory_limit or s == .max_temp_directory_size;
    }

    /// Whether `SET` takes an integer literal for it.
    pub fn takesInteger(s: Setting) bool {
        return s.isSize() or s == .threads or s == .max_sessions or s.isTimeout();
    }

    /// Whether its value is a time in milliseconds (`parseTimeout`).
    pub fn isTimeout(s: Setting) bool {
        return switch (s) {
            .statement_timeout, .ticket_timeout, .stream_timeout, .idle_session_timeout => true,
            else => false,
        };
    }

    /// Whether its value is a list of directories (design D10 of
    /// file-access).
    pub fn isList(s: Setting) bool {
        return s == .file_read_directories or s == .file_write_directories;
    }

    /// The type `current_setting` returns it in (design D1 of
    /// typed-current-setting).
    pub fn sqlKind(s: Setting) SqlKind {
        return switch (s) {
            .checkpoint_threshold, .memory_limit, .threads, .flight_port, .statement_timeout, .ticket_timeout, .stream_timeout, .idle_session_timeout, .max_sessions => .bigint,
            .file_read_directories, .file_write_directories => .list,
            .allow_plaintext => .boolean,
            .time_zone, .data_dir, .config_file, .listen, .max_temp_directory_size, .temp_directory, .tls_cert, .tls_key => .text,
        };
    }

    pub fn scope(s: Setting) Scope {
        return switch (s) {
            .time_zone, .threads, .statement_timeout => .session,
            .data_dir, .config_file, .flight_port, .listen, .tls_cert, .tls_key, .allow_plaintext => .bootstrap,
            .checkpoint_threshold, .memory_limit, .temp_directory, .max_temp_directory_size, .file_read_directories, .file_write_directories, .ticket_timeout, .stream_timeout, .idle_session_timeout, .max_sessions => .global,
        };
    }

    pub fn description(s: Setting) []const u8 {
        return switch (s) {
            .time_zone => "The time zone TIMESTAMP WITH TIME ZONE values are read, shown, cast and taken apart in",
            .data_dir => "The data directory of the database, or NULL for a database held in memory (--data-dir)",
            .config_file => "The config file read when the database was opened, or NULL (--config)",
            .file_read_directories => "The directories users who are not admins may read files from (FROM '<file>', read_parquet)",
            .file_write_directories => "The directories users who are not admins may write files into (COPY TO)",
            .flight_port => "The port the first Arrow Flight SQL listener of scratchdb serve is bound to, or NULL without a server (--listen)",
            .listen => "The listeners of scratchdb serve, one entry per listener with its address and port, or NULL without a server (--listen)",
            .allow_plaintext => "Whether scratchdb serve may listen beyond localhost without TLS, or NULL without a server (--allow-plaintext)",
            .checkpoint_threshold => "The size of the write-ahead log at which a commit is followed by a checkpoint",
            .memory_limit => "The most memory the database holds for tables, statements and results",
            .temp_directory => "The directory of temporary files, written when a query spills; '' turns spilling off",
            .max_temp_directory_size => "The most bytes the temporary files of all statements hold together: a size, or a percentage of the disk space available to them",
            .threads => "The most threads one query uses (parallel execution)",
            .statement_timeout => "The longest time a statement may run before it is cancelled; 0 means no limit",
            .ticket_timeout => "How long a Flight SQL ticket waits for its DoGet before it is dropped; 0 means no limit",
            .stream_timeout => "How long a Flight SQL response waits for a client that reads nothing before it ends; 0 means no limit",
            .idle_session_timeout => "How long a Flight SQL session lives without a call; 0 means no limit",
            .max_sessions => "The most Flight SQL sessions the server holds at once",
            .tls_cert => "The certificate file scratchdb serve speaks TLS with, or NULL without TLS or without a server (--tls-cert)",
            .tls_key => "The private key file scratchdb serve speaks TLS with, or NULL without TLS or without a server (--tls-key)",
        };
    }

    /// How the read-only message names its origin.
    fn bootstrapOption(s: Setting) []const u8 {
        return switch (s) {
            .data_dir => "--data-dir",
            .config_file => "--config",
            .flight_port, .listen => "--listen",
            .tls_cert => "--tls-cert",
            .tls_key => "--tls-key",
            .allow_plaintext => "--allow-plaintext",
            else => "",
        };
    }
};

/// The setting of a name, ASCII case-insensitive.
pub fn find(text: []const u8) ?Setting {
    for (Setting.all) |s| {
        if (std.ascii.eqlIgnoreCase(text, s.name())) return s;
    }
    return null;
}

/// The setting `text` names, or a `binding` failure naming it.
pub fn findOrFail(text: []const u8, d: *Diagnostic) error{ Sql, OutOfMemory }!Setting {
    return find(text) orelse d.fail(.binding, "setting \"{s}\" does not exist", .{text});
}

/// A value of a setting that can be set.
/// The type of a setting's `current_setting`: `VARCHAR`, `BIGINT`,
/// `VARCHAR[]` (design D1 of typed-current-setting) or `BOOLEAN` (design
/// D8 of listen-beyond-localhost).
pub const SqlKind = enum { text, bigint, list, boolean };

/// A setting's value as `current_setting` returns it (design D2 of
/// typed-current-setting); null is SQL NULL.
pub const Typed = union(SqlKind) {
    /// As `View.value` shows it.
    text: ?[]const u8,
    bigint: ?i64,
    /// The paths in order; never NULL.
    list: []const []const u8,
    boolean: ?bool,
};

pub const Value = union(enum) {
    zone: Zone,
    size: u64,
    /// `max_temp_directory_size` (design D1 of temp-file-cap).
    cap: TempCap,
    /// An absolute path, or `''`; allocated by whoever parsed it (the
    /// database keeps its own copy).
    path: []const u8,
    /// `threads` (design D2 of parallel-scans).
    threads: u32,
    /// A list setting's absolute paths (design D10 of file-access);
    /// allocated by whoever parsed it, as `path`.
    paths: []const []const u8,
    /// `statement_timeout` (design D4 of statement-cancellation) and the
    /// server's timeouts (design D5 of flight-sql-limits).
    millis: u64,
    /// `max_sessions`.
    count: u32,
};

/// `max_temp_directory_size`: bytes, or a percentage of the disk space
/// available to temporary files (design D1 of temp-file-cap).
pub const TempCap = union(enum) {
    bytes: u64,
    percent: f64,
};

/// The default `max_temp_directory_size`, as DuckDB's.
pub const default_temp_cap: TempCap = .{ .percent = 90 };

/// The values a session set for itself (`SET`); null: none.
pub const Settings = struct {
    time_zone: ?Zone = null,
    threads: ?u32 = null,
    statement_timeout: ?u64 = null,
};

/// The database-wide values (`SET GLOBAL`), also those of the config file;
/// null: none.
pub const Globals = struct {
    time_zone: ?Zone = null,
    checkpoint_threshold: ?u64 = null,
    memory_limit: ?u64 = null,
    /// Not owned: the database keeps the copy it points to.
    temp_directory: ?[]const u8 = null,
    max_temp_directory_size: ?TempCap = null,
    threads: ?u32 = null,
    statement_timeout: ?u64 = null,
    ticket_timeout: ?u64 = null,
    stream_timeout: ?u64 = null,
    idle_session_timeout: ?u64 = null,
    max_sessions: ?u32 = null,
    /// Not owned, as `temp_directory`.
    file_read_directories: ?[]const []const u8 = null,
    file_write_directories: ?[]const []const u8 = null,

    /// Sets (or, for null, drops) the value of a session or global setting.
    /// A path is not copied.
    pub fn put(g: *Globals, s: Setting, v: ?Value) void {
        switch (s) {
            .time_zone => g.time_zone = if (v) |x| x.zone else null,
            .checkpoint_threshold => g.checkpoint_threshold = if (v) |x| x.size else null,
            .memory_limit => g.memory_limit = if (v) |x| x.size else null,
            .temp_directory => g.temp_directory = if (v) |x| x.path else null,
            .max_temp_directory_size => g.max_temp_directory_size = if (v) |x| x.cap else null,
            .threads => g.threads = if (v) |x| x.threads else null,
            .statement_timeout => g.statement_timeout = if (v) |x| x.millis else null,
            .ticket_timeout => g.ticket_timeout = if (v) |x| x.millis else null,
            .stream_timeout => g.stream_timeout = if (v) |x| x.millis else null,
            .idle_session_timeout => g.idle_session_timeout = if (v) |x| x.millis else null,
            .max_sessions => g.max_sessions = if (v) |x| x.count else null,
            .file_read_directories => g.file_read_directories = if (v) |x| x.paths else null,
            .file_write_directories => g.file_write_directories = if (v) |x| x.paths else null,
            .data_dir, .config_file, .flight_port, .listen, .tls_cert, .tls_key, .allow_plaintext => {},
        }
    }

    fn has(g: *const Globals, s: Setting) bool {
        return switch (s) {
            .time_zone => g.time_zone != null,
            .checkpoint_threshold => g.checkpoint_threshold != null,
            .memory_limit => g.memory_limit != null,
            .temp_directory => g.temp_directory != null,
            .max_temp_directory_size => g.max_temp_directory_size != null,
            .threads => g.threads != null,
            .statement_timeout => g.statement_timeout != null,
            .ticket_timeout => g.ticket_timeout != null,
            .stream_timeout => g.stream_timeout != null,
            .idle_session_timeout => g.idle_session_timeout != null,
            .max_sessions => g.max_sessions != null,
            .file_read_directories => g.file_read_directories != null,
            .file_write_directories => g.file_write_directories != null,
            .data_dir, .config_file, .flight_port, .listen, .tls_cert, .tls_key, .allow_plaintext => false,
        };
    }
};

/// The built-in defaults of a database.
pub const Defaults = struct {
    time_zone: Zone,
    checkpoint_threshold: u64 = 16 << 20,
    /// 80% of `total_memory` (design D5 of memory-limit); null: no limit.
    memory_limit: ?u64 = null,
    /// The memory available to the process, if known: what a percentage
    /// of `memory_limit` is of.
    total_memory: ?u64 = null,
    /// The operating system's temporary directory (design D2 of
    /// sort-spills): the default `temp_directory` in memory.
    temp_directory: []const u8 = "/tmp",
    /// The cores the process may use (design D2 of parallel-scans).
    threads: u32 = 1,
};

/// The most `threads`.
pub const max_threads: u32 = 1024;

/// The default of `threads`: the cores the process may use, 1 if unknown.
pub fn cpuCount() u32 {
    const n = std.Thread.getCpuCount() catch return 1;
    return @intCast(std.math.clamp(n, 1, max_threads));
}

/// The largest value `memory_limit` shows: no limit.
pub const no_memory_limit: u64 = std.math.maxInt(i64);

/// What reading a setting's text needs besides the text.
pub const Parsing = struct {
    zones: *Zones,
    /// The memory available to the process (percentages of
    /// `memory_limit`); null: unknown.
    total_memory: ?u64 = null,
    /// For the process's working directory, which relative paths are
    /// taken against.
    io: ?std.Io = null,
    /// The directory relative paths are taken against instead (the config
    /// file's).
    base_dir: ?[]const u8 = null,
};

/// Where a value comes from (design D3).
pub const Source = enum {
    default,
    set,
    set_global,
    command_line,
    environment,
    config_file,

    pub fn text(s: Source) []const u8 {
        return switch (s) {
            .default => "default",
            .set => "SET",
            .set_global => "SET GLOBAL",
            .command_line => "command line",
            .environment => "environment",
            .config_file => "config file",
        };
    }
};

/// What `scratchdb serve` started with (server spec; design D10 of
/// flight-sql-server).
pub const Serving = struct {
    /// The listener list in normal form (`listen.normal`).
    listen: []const u8,
    /// The port the Flight SQL listener is bound to.
    flight_port: ?u16,
    /// Where the list came from (`default` without one).
    source: Source,
    /// The absolute paths of the certificate and key of TLS, and where
    /// each came from; null without TLS (change tls-serve).
    tls_cert: ?[]const u8 = null,
    tls_cert_source: Source = .default,
    tls_key: ?[]const u8 = null,
    tls_key_source: Source = .default,
    /// Whether plaintext beyond localhost was allowed, and where that
    /// came from (design D1 of listen-beyond-localhost).
    allow_plaintext: bool = false,
    allow_plaintext_source: Source = .default,
};

/// Everything a setting's value depends on, for one session.
pub const View = struct {
    own: *const Settings,
    globals: *const Globals,
    /// The config file's values (design D4 of config-file).
    file: *const Globals,
    defaults: *const Defaults,
    data_dir: ?[]const u8,
    data_dir_source: Source,
    /// The absolute path of the config file read, if any.
    config_file: ?[]const u8,
    config_source: Source,
    /// Null when the process runs no server.
    serving: ?Serving = null,

    /// The zone the session uses: its own, else the database's, else the
    /// config file's.
    pub fn timeZone(v: View) Zone {
        return v.own.time_zone orelse v.globals.time_zone orelse v.file.time_zone orelse v.defaults.time_zone;
    }

    /// The most threads a query of the session uses.
    pub fn threads(v: View) u32 {
        return v.own.threads orelse v.globals.threads orelse v.file.threads orelse v.defaults.threads;
    }

    /// The statement timeout in milliseconds; 0: none.
    pub fn statementTimeout(v: View) u64 {
        return v.own.statement_timeout orelse v.globals.statement_timeout orelse v.file.statement_timeout orelse 0;
    }

    /// How long a ticket waits for its `DoGet`, in milliseconds; 0: no
    /// limit (design D5 of flight-sql-limits).
    pub fn ticketTimeout(v: View) u64 {
        return v.globals.ticket_timeout orelse v.file.ticket_timeout orelse default_ticket_timeout;
    }

    pub fn streamTimeout(v: View) u64 {
        return v.globals.stream_timeout orelse v.file.stream_timeout orelse default_stream_timeout;
    }

    pub fn idleSessionTimeout(v: View) u64 {
        return v.globals.idle_session_timeout orelse v.file.idle_session_timeout orelse default_idle_session_timeout;
    }

    pub fn maxSessions(v: View) u32 {
        return v.globals.max_sessions orelse v.file.max_sessions orelse default_max_sessions;
    }

    pub fn checkpointThreshold(v: View) u64 {
        return v.globals.checkpoint_threshold orelse v.file.checkpoint_threshold orelse v.defaults.checkpoint_threshold;
    }

    /// The memory limit in bytes; `no_memory_limit` without one.
    pub fn memoryLimit(v: View) u64 {
        return v.globals.memory_limit orelse v.file.memory_limit orelse v.defaults.memory_limit orelse no_memory_limit;
    }

    pub fn maxTempDirectorySize(v: View) TempCap {
        return v.globals.max_temp_directory_size orelse v.file.max_temp_directory_size orelse default_temp_cap;
    }

    /// The directories users who are not admins may read files from
    /// (design D10 of file-access); empty by default.
    pub fn fileReadDirectories(v: View) []const []const u8 {
        return v.globals.file_read_directories orelse v.file.file_read_directories orelse &.{};
    }

    /// The directories they may write files into.
    pub fn fileWriteDirectories(v: View) []const []const u8 {
        return v.globals.file_write_directories orelse v.file.file_write_directories orelse &.{};
    }

    /// The temporary directory, in `a` when it is the data directory's
    /// `tmp`; `''`: spilling is off.
    pub fn tempDirectory(v: View, a: std.mem.Allocator) error{OutOfMemory}![]const u8 {
        if (v.globals.temp_directory orelse v.file.temp_directory) |p| return p;
        if (v.data_dir) |dir| return std.fs.path.join(a, &.{ dir, "tmp" });
        return v.defaults.temp_directory;
    }

    /// A setting's value as text, allocated in `a`; null is SQL NULL.
    pub fn value(v: View, a: std.mem.Allocator, s: Setting) error{OutOfMemory}!?[]const u8 {
        return switch (s) {
            .time_zone => try zoneText(a, v.timeZone()),
            .data_dir => if (v.data_dir) |path| try a.dupe(u8, path) else null,
            .config_file => if (v.config_file) |path| try a.dupe(u8, path) else null,
            .flight_port => if (v.serving) |sv| (if (sv.flight_port) |port| try std.fmt.allocPrint(a, "{d}", .{port}) else null) else null,
            .listen => if (v.serving) |sv| try a.dupe(u8, sv.listen) else null,
            .tls_cert => if (v.serving) |sv| (if (sv.tls_cert) |p| try a.dupe(u8, p) else null) else null,
            .tls_key => if (v.serving) |sv| (if (sv.tls_key) |p| try a.dupe(u8, p) else null) else null,
            .allow_plaintext => if (v.serving) |sv| try a.dupe(u8, if (sv.allow_plaintext) "true" else "false") else null,
            .checkpoint_threshold => try formatSize(a, v.checkpointThreshold()),
            .memory_limit => try formatSize(a, v.memoryLimit()),
            .temp_directory => try a.dupe(u8, try v.tempDirectory(a)),
            .threads => try std.fmt.allocPrint(a, "{d}", .{v.threads()}),
            .statement_timeout, .ticket_timeout, .stream_timeout, .idle_session_timeout => blk: {
                var buf: [32]u8 = undefined;
                break :blk try a.dupe(u8, cancel.formatMillis(&buf, v.millis(s)));
            },
            .max_sessions => try std.fmt.allocPrint(a, "{d}", .{v.maxSessions()}),
            .file_read_directories => try listText(a, v.fileReadDirectories()),
            .file_write_directories => try listText(a, v.fileWriteDirectories()),
            .max_temp_directory_size => switch (v.maxTempDirectorySize()) {
                .bytes => |n| try formatSize(a, n),
                .percent => |p| try std.fmt.allocPrint(a, "{d}% of available disk space", .{p}),
            },
        };
    }

    /// A setting's value in its type (`current_setting`), text allocated
    /// in `a`.
    pub fn typed(v: View, a: std.mem.Allocator, s: Setting) error{OutOfMemory}!Typed {
        return switch (s.sqlKind()) {
            .text => .{ .text = try v.value(a, s) },
            .list => .{ .list = switch (s) {
                .file_read_directories => v.fileReadDirectories(),
                .file_write_directories => v.fileWriteDirectories(),
                else => &.{},
            } },
            .bigint => .{ .bigint = switch (s) {
                .checkpoint_threshold => bigint(v.checkpointThreshold()),
                .memory_limit => bigint(v.memoryLimit()),
                .threads => v.threads(),
                .statement_timeout, .ticket_timeout, .stream_timeout, .idle_session_timeout => bigint(v.millis(s)),
                .max_sessions => v.maxSessions(),
                .flight_port => if (v.serving) |sv| (if (sv.flight_port) |port| port else null) else null,
                else => null,
            } },
            .boolean => .{ .boolean = switch (s) {
                .allow_plaintext => if (v.serving) |sv| sv.allow_plaintext else null,
                else => null,
            } },
        };
    }

    /// The value of a timeout setting, in milliseconds.
    fn millis(v: View, s: Setting) u64 {
        return switch (s) {
            .statement_timeout => v.statementTimeout(),
            .ticket_timeout => v.ticketTimeout(),
            .stream_timeout => v.streamTimeout(),
            .idle_session_timeout => v.idleSessionTimeout(),
            else => 0,
        };
    }

    /// The file a value came from (`source_file`): the config file's path
    /// when it gave the value.
    pub fn sourceFile(v: View, s: Setting) ?[]const u8 {
        return if (v.source(s) == .config_file) v.config_file else null;
    }

    pub fn source(v: View, s: Setting) Source {
        return switch (s) {
            .data_dir => if (v.data_dir == null) .default else v.data_dir_source,
            .config_file => if (v.config_file == null) .default else v.config_source,
            .flight_port, .listen => if (v.serving) |sv| sv.source else .default,
            .tls_cert => if (v.serving) |sv| (if (sv.tls_cert != null) sv.tls_cert_source else .default) else .default,
            .tls_key => if (v.serving) |sv| (if (sv.tls_key != null) sv.tls_key_source else .default) else .default,
            .allow_plaintext => if (v.serving) |sv| sv.allow_plaintext_source else .default,
            .time_zone => if (v.own.time_zone != null) .set else v.globalSource(s),
            .threads => if (v.own.threads != null) .set else v.globalSource(s),
            .statement_timeout => if (v.own.statement_timeout != null) .set else v.globalSource(s),
            .checkpoint_threshold, .memory_limit, .temp_directory, .max_temp_directory_size, .file_read_directories, .file_write_directories, .ticket_timeout, .stream_timeout, .idle_session_timeout, .max_sessions => v.globalSource(s),
        };
    }

    fn globalSource(v: View, s: Setting) Source {
        return if (v.globals.has(s)) .set_global else if (v.file.has(s)) .config_file else .default;
    }
};

/// A size as `BIGINT`: sizes beyond its range are refused when set, so
/// the bound is only a guard.
fn bigint(n: u64) i64 {
    return std.math.cast(i64, n) orelse std.math.maxInt(i64);
}

fn zoneText(a: std.mem.Allocator, z: Zone) error{OutOfMemory}![]const u8 {
    var buf: [64]u8 = undefined;
    return a.dupe(u8, z.name(&buf));
}

/// A database-wide change that `SET GLOBAL` or `RESET GLOBAL` asks for:
/// the session saves it (with a data directory) and then applies it.
pub const GlobalChange = struct {
    setting: Setting,
    /// Null: back to the default.
    value: ?Value,
    /// The value as text that `parseText` reads back (null with `value`).
    text: ?[]const u8,
};

/// The failure of changing a read-only setting.
fn readOnly(s: Setting, d: *Diagnostic) error{ Sql, OutOfMemory } {
    return d.fail(.binding, "{s} is read-only: it is set when scratchdb starts ({s})", .{ s.name(), s.bootstrapOption() });
}

/// Runs `SET`: a session setting changes at once; a global one, and any
/// `SET GLOBAL`, is returned for the session to save and apply. On any
/// failure nothing changes.
pub fn set(a: std.mem.Allocator, p: Parsing, own: *Settings, statement: ast.Set, d: *Diagnostic) error{ Sql, OutOfMemory }!?GlobalChange {
    const s = try findOrFail(statement.name, d);
    switch (s.scope()) {
        .bootstrap => return readOnly(s, d),
        .global => if (!statement.global) return d.failHint(.binding, "{s} is a global setting: use SET GLOBAL", .{s.name()}, "SET GLOBAL {s} = ...", .{s.name()}),
        .session => {},
    }
    const v: ?Value = switch (statement.value) {
        .default, .local => null,
        .expr => |e| try parseExpr(a, p, s, e, d),
    };
    if (statement.global) return .{ .setting = s, .value = v, .text = if (v) |x| try canonical(a, x) else null };
    switch (s) {
        .time_zone => own.time_zone = if (v) |x| x.zone else null,
        .threads => own.threads = if (v) |x| x.threads else null,
        .statement_timeout => own.statement_timeout = if (v) |x| x.millis else null,
        .data_dir, .config_file, .flight_port, .listen, .tls_cert, .tls_key, .allow_plaintext, .checkpoint_threshold, .memory_limit, .temp_directory, .max_temp_directory_size, .file_read_directories, .file_write_directories, .ticket_timeout, .stream_timeout, .idle_session_timeout, .max_sessions => return d.fail(.internal, "{s} is not a session setting", .{s.name()}),
    }
    return null;
}

/// Runs `RESET [GLOBAL]`: as `set` with `DEFAULT`.
pub fn reset(own: *Settings, statement: ast.SettingName, d: *Diagnostic) error{ Sql, OutOfMemory }!?GlobalChange {
    const s = try findOrFail(statement.name, d);
    switch (s.scope()) {
        .bootstrap => return readOnly(s, d),
        .global => if (!statement.global) return d.failHint(.binding, "{s} is a global setting: use RESET GLOBAL", .{s.name()}, "RESET GLOBAL {s}", .{s.name()}),
        .session => {},
    }
    if (statement.global) return .{ .setting = s, .value = null, .text = null };
    switch (s) {
        .time_zone => own.time_zone = null,
        .threads => own.threads = null,
        .statement_timeout => own.statement_timeout = null,
        .data_dir, .config_file, .flight_port, .listen, .tls_cert, .tls_key, .allow_plaintext, .checkpoint_threshold, .memory_limit, .temp_directory, .max_temp_directory_size, .file_read_directories, .file_write_directories, .ticket_timeout, .stream_timeout, .idle_session_timeout, .max_sessions => return d.fail(.internal, "{s} is not a session setting", .{s.name()}),
    }
    return null;
}

/// The value an expression of `SET` gives: a string literal, or for sizes
/// an integer literal (bytes); `-n` is read as text, and fails.
fn parseExpr(a: std.mem.Allocator, p: Parsing, s: Setting, e: *const ast.Expr, d: *Diagnostic) error{ Sql, OutOfMemory }!Value {
    if (s.isList()) return parseListExpr(a, p, s, e, d);
    const text: []const u8 = switch (e.kind) {
        .string => |t| t,
        .integer => |t| if (s.takesInteger()) t else return notString(s, d),
        .unary => |u| if (s.takesInteger() and u.op == .neg and u.operand.kind == .integer) try std.fmt.allocPrint(a, "-{s}", .{u.operand.kind.integer}) else return notString(s, d),
        else => return notString(s, d),
    };
    return parseText(p, s, text, d);
}

fn notString(s: Setting, d: *Diagnostic) error{ Sql, OutOfMemory } {
    return switch (s) {
        .time_zone => d.failHint(.binding, "SET {s} takes a string literal", .{s.name()}, "e.g. SET {s} = 'Europe/Berlin'", .{s.name()}),
        .temp_directory => d.failHint(.binding, "SET {s} takes a string literal", .{s.name()}, "e.g. SET GLOBAL {s} = '/var/tmp/scratchdb', or '' to turn spilling off", .{s.name()}),
        .threads => d.failHint(.type, "invalid value for threads: {s} is no integer", .{s.name()}, "a number of threads from 1 to {d}", .{max_threads}),
        .statement_timeout, .ticket_timeout, .stream_timeout, .idle_session_timeout => invalidTimeout(s, "", d),
        .max_sessions => invalidCount(s, "", d),
        else => d.failHint(.binding, "SET {s} takes a string literal", .{s.name()}, "e.g. SET GLOBAL {s} = '64MiB'", .{s.name()}),
    };
}

/// A list setting's value from `SET` (design D10 of file-access): a
/// string literal (one path) or a list literal of string literals.
fn parseListExpr(a: std.mem.Allocator, p: Parsing, s: Setting, e: *const ast.Expr, d: *Diagnostic) error{ Sql, OutOfMemory }!Value {
    switch (e.kind) {
        .string => |t| return parseList(p, s, &.{t}, d),
        .call => |c| {
            if (!std.ascii.eqlIgnoreCase(c.name.value, "list_value") or c.star) return notList(s, d);
            const items = try a.alloc([]const u8, c.args.len);
            for (items, c.args) |*o, arg| o.* = switch (arg.kind) {
                .string => |t| t,
                else => return notList(s, d),
            };
            return parseList(p, s, items, d);
        },
        else => return notList(s, d),
    }
}

fn notList(s: Setting, d: *Diagnostic) error{ Sql, OutOfMemory } {
    return d.failHint(.binding, "SET GLOBAL {s} takes a list of paths", .{s.name()}, "e.g. SET GLOBAL {s} = ['/data', '/exports'], or [] for none", .{s.name()});
}

/// A list setting's value from its paths (`SET`, the config file): each
/// made absolute as `parsePath` does, none empty; in `d.arena`.
pub fn parseList(p: Parsing, s: Setting, items: []const []const u8, d: *Diagnostic) error{ Sql, OutOfMemory }!Value {
    const paths = try d.arena.alloc([]const u8, items.len);
    for (paths, items) |*o, item| {
        if (item.len == 0) return d.failHint(.type, "invalid value for {s}: an empty path", .{s.name()}, "name each directory, e.g. ['/data']", .{});
        o.* = try parsePath(p, item, d);
    }
    return .{ .paths = paths };
}

/// A list as `SELECT` prints a `VARCHAR[]`: `['/a', 'it''s']`.
pub fn listText(a: std.mem.Allocator, items: []const []const u8) error{OutOfMemory}![]const u8 {
    var out: std.Io.Writer.Allocating = .init(a);
    const w = &out.writer;
    w.writeByte('[') catch return error.OutOfMemory;
    for (items, 0..) |item, i| {
        if (i > 0) w.writeAll(", ") catch return error.OutOfMemory;
        w.writeByte('\'') catch return error.OutOfMemory;
        for (item) |c| {
            if (c == '\'') w.writeByte('\'') catch return error.OutOfMemory;
            w.writeByte(c) catch return error.OutOfMemory;
        }
        w.writeByte('\'') catch return error.OutOfMemory;
    }
    w.writeByte(']') catch return error.OutOfMemory;
    return out.toOwnedSlice() catch error.OutOfMemory;
}

/// The paths of list text `listText` wrote (a saved value), in `d.arena`.
fn readListText(s: Setting, text: []const u8, d: *Diagnostic) error{ Sql, OutOfMemory }![]const []const u8 {
    const elements = types.text.splitList(d.arena, text) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidText => return d.fail(.type, "invalid value for {s}: \"{s}\"", .{ s.name(), text }),
    };
    const paths = try d.arena.alloc([]const u8, elements.len);
    for (paths, elements) |*o, e| o.* = switch (e) {
        .text => |t| t,
        .null => return d.fail(.type, "invalid value for {s}: \"{s}\"", .{ s.name(), text }),
    };
    return paths;
}

/// A setting's value from its text (a `SET` literal or a saved value).
pub fn parseText(p: Parsing, s: Setting, text: []const u8, d: *Diagnostic) error{ Sql, OutOfMemory }!Value {
    return switch (s) {
        .time_zone => .{ .zone = p.zones.lookup(text) catch |err| return p.zones.fail(d, .binding, err, text) },
        .checkpoint_threshold => .{ .size = parseSize(text) orelse return invalidSize(s, text, d) },
        .memory_limit => .{ .size = try parseMemoryLimit(p.total_memory, text, d) },
        .temp_directory => .{ .path = try parsePath(p, text, d) },
        .max_temp_directory_size => .{ .cap = try parseTempCap(text, d) },
        .threads => .{ .threads = try parseThreads(text, d) },
        .statement_timeout => .{ .millis = try parseTimeout(text, d) },
        .ticket_timeout, .stream_timeout, .idle_session_timeout => .{ .millis = try parseTimeoutOf(s, text, d) },
        .max_sessions => .{ .count = try parseCount(s, text, d) },
        .file_read_directories, .file_write_directories => .{ .paths = try readListText(s, text, d) },
        .data_dir, .config_file, .flight_port, .listen, .tls_cert, .tls_key, .allow_plaintext => readOnly(s, d),
    };
}

/// A directory (design D2 of sort-spills): `''`, or the path made
/// absolute against `p.base_dir` or the working directory, in `d.arena`.
fn parsePath(p: Parsing, text: []const u8, d: *Diagnostic) error{ Sql, OutOfMemory }![]const u8 {
    if (text.len == 0) return "";
    if (std.fs.path.isAbsolute(text)) return std.fs.path.resolve(d.arena, &.{text});
    const base = p.base_dir orelse blk: {
        const io = p.io orelse return d.fail(.internal, "no working directory to resolve \"{s}\" against", .{text});
        break :blk std.process.currentPathAlloc(io, d.arena) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return d.fail(.io, "cannot resolve \"{s}\": the working directory is unknown ({s})", .{ text, @errorName(err) }),
        };
    };
    return std.fs.path.resolve(d.arena, &.{ base, text });
}

fn invalidSize(s: Setting, text: []const u8, d: *Diagnostic) error{ Sql, OutOfMemory } {
    return d.failHint(.type, "invalid value for {s}: \"{s}\"", .{ s.name(), text }, "a size such as '64MiB', '1GB' or a number of bytes", .{});
}

/// The smallest memory limit.
pub const min_memory_limit: u64 = 1 << 20;

/// A memory limit (design D6 of memory-limit): a size, or a percentage
/// of `total` greater than 0 and at most 100; at least 1 MiB.
fn parseMemoryLimit(total: ?u64, text: []const u8, d: *Diagnostic) error{ Sql, OutOfMemory }!u64 {
    const s: Setting = .memory_limit;
    const t = std.mem.trim(u8, text, " ");
    const bytes = if (std.mem.endsWith(u8, t, "%")) blk: {
        const number = std.mem.trim(u8, t[0 .. t.len - 1], " ");
        if (number.len == 0 or !std.ascii.isDigit(number[0])) return invalidSize(s, text, d);
        const percent = std.fmt.parseFloat(f64, number) catch return invalidSize(s, text, d);
        if (!(percent > 0 and percent <= 100)) return d.failHint(.type, "invalid value for {s}: \"{s}\"", .{ s.name(), text }, "a percentage greater than 0 and at most 100", .{});
        const all = total orelse return d.fail(.type, "invalid value for {s}: \"{s}\": the total memory is unknown", .{ s.name(), text });
        break :blk @as(u64, @intFromFloat(@floor(@as(f64, @floatFromInt(all)) * percent / 100)));
    } else parseSize(t) orelse return invalidSize(s, text, d);
    if (bytes < min_memory_limit) return d.failHint(.type, "invalid value for {s}: \"{s}\"", .{ s.name(), text }, "the memory limit is at least 1 MiB", .{});
    return bytes;
}

/// A cap on temporary files (design D1 of temp-file-cap): a size, `0`
/// included, or a percentage greater than 0 and at most 100.
fn parseTempCap(text: []const u8, d: *Diagnostic) error{ Sql, OutOfMemory }!TempCap {
    const s: Setting = .max_temp_directory_size;
    const t = std.mem.trim(u8, text, " ");
    if (std.mem.endsWith(u8, t, "%")) {
        const number = std.mem.trim(u8, t[0 .. t.len - 1], " ");
        if (number.len == 0 or !std.ascii.isDigit(number[0])) return invalidSize(s, text, d);
        const percent = std.fmt.parseFloat(f64, number) catch return invalidSize(s, text, d);
        if (!(percent > 0 and percent <= 100)) return d.failHint(.type, "invalid value for {s}: \"{s}\"", .{ s.name(), text }, "a percentage greater than 0 and at most 100", .{});
        return .{ .percent = percent };
    }
    return .{ .bytes = parseSize(t) orelse return invalidSize(s, text, d) };
}

/// A number of threads (design D2 of parallel-scans): an integer from 1
/// to `max_threads`, spaces around it allowed.
fn parseThreads(text: []const u8, d: *Diagnostic) error{ Sql, OutOfMemory }!u32 {
    const t = std.mem.trim(u8, text, " ");
    const n = std.fmt.parseInt(u32, t, 10) catch 0;
    if (n < 1 or n > max_threads or !std.ascii.isDigit(if (t.len > 0) t[0] else ' ')) {
        return d.failHint(.type, "invalid value for threads: \"{s}\"", .{text}, "a number of threads from 1 to {d}", .{max_threads});
    }
    return n;
}

/// The longest `statement_timeout`: PostgreSQL's (`INT_MAX`
/// milliseconds, about 24.8 days).
pub const max_timeout_ms: u64 = std.math.maxInt(i32);

fn invalidTimeout(s: Setting, text: []const u8, d: *Diagnostic) error{ Sql, OutOfMemory } {
    return d.failHint(.type, "invalid value for {s}: \"{s}\"", .{ s.name(), text }, "a time such as '30s', '5min', '2h' or a number of milliseconds, at most 24 days; 0 turns it off", .{});
}

/// The defaults of the server's limits (design D5 of flight-sql-limits).
pub const default_ticket_timeout: u64 = 5 * std.time.ms_per_min;
pub const default_stream_timeout: u64 = 5 * std.time.ms_per_min;
pub const default_idle_session_timeout: u64 = std.time.ms_per_hour;
pub const default_max_sessions: u32 = 100;
/// The most `max_sessions`.
pub const max_max_sessions: u32 = 1_000_000;

fn invalidCount(s: Setting, text: []const u8, d: *Diagnostic) error{ Sql, OutOfMemory } {
    return d.failHint(.type, "invalid value for {s}: \"{s}\"", .{ s.name(), text }, "a number of sessions from 1 to {d}", .{max_max_sessions});
}

/// `max_sessions`: an integer from 1 to `max_max_sessions`, spaces
/// around it allowed.
fn parseCount(s: Setting, text: []const u8, d: *Diagnostic) error{ Sql, OutOfMemory }!u32 {
    const t = std.mem.trim(u8, text, " ");
    if (t.len == 0 or !std.ascii.isDigit(t[0])) return invalidCount(s, text, d);
    const n = std.fmt.parseInt(u32, t, 10) catch return invalidCount(s, text, d);
    if (n < 1 or n > max_max_sessions) return invalidCount(s, text, d);
    return n;
}

/// A timeout setting's value, failing with its own name.
fn parseTimeoutOf(s: Setting, text: []const u8, d: *Diagnostic) error{ Sql, OutOfMemory }!u64 {
    return parseTimeout(text, d) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.Sql => invalidTimeout(s, text, d),
    };
}

/// A statement timeout (design D4 of statement-cancellation): a number
/// (fractions allowed) with an optional unit `ms`, `s`, `min`, `h`, `d`,
/// case-insensitive, an optional space between; milliseconds without one;
/// rounded to whole milliseconds, at most `max_timeout_ms`.
pub fn parseTimeout(text: []const u8, d: *Diagnostic) error{ Sql, OutOfMemory }!u64 {
    const t = std.mem.trim(u8, text, " ");
    var end: usize = 0;
    while (end < t.len and (std.ascii.isDigit(t[end]) or t[end] == '.')) end += 1;
    const number = t[0..end];
    if (std.mem.indexOfAny(u8, number, "0123456789") == null) return invalidTimeout(.statement_timeout, text, d);
    const unit = std.mem.trim(u8, t[end..], " ");
    const units = [_]struct { []const u8, u64 }{
        .{ "", 1 },                     .{ "ms", 1 },
        .{ "s", std.time.ms_per_s },    .{ "min", std.time.ms_per_min },
        .{ "h", std.time.ms_per_hour }, .{ "d", std.time.ms_per_day },
    };
    const factor = for (units) |u| {
        if (std.ascii.eqlIgnoreCase(unit, u[0])) break u[1];
    } else return invalidTimeout(.statement_timeout, text, d);
    const ms: u64 = if (std.mem.indexOfScalar(u8, number, '.') == null) blk: {
        const n = std.fmt.parseInt(u64, number, 10) catch return invalidTimeout(.statement_timeout, text, d);
        break :blk std.math.mul(u64, n, factor) catch return invalidTimeout(.statement_timeout, text, d);
    } else blk: {
        const x = std.fmt.parseFloat(f64, number) catch return invalidTimeout(.statement_timeout, text, d);
        const r = @round(x * @as(f64, @floatFromInt(factor)));
        if (!(r >= 0) or r > @as(f64, @floatFromInt(max_timeout_ms))) return invalidTimeout(.statement_timeout, text, d);
        break :blk @intFromFloat(r);
    };
    if (ms > max_timeout_ms) return invalidTimeout(.statement_timeout, text, d);
    return ms;
}

/// The text `parseText` reads back as `v`.
fn canonical(a: std.mem.Allocator, v: Value) error{OutOfMemory}![]const u8 {
    return switch (v) {
        .zone => |z| zoneText(a, z),
        .size => |n| std.fmt.allocPrint(a, "{d}", .{n}),
        .cap => |c| switch (c) {
            .bytes => |n| std.fmt.allocPrint(a, "{d}", .{n}),
            .percent => |p| std.fmt.allocPrint(a, "{d}%", .{p}),
        },
        .path => |t| a.dupe(u8, t),
        .threads => |n| std.fmt.allocPrint(a, "{d}", .{n}),
        .paths => |list| listText(a, list),
        .millis => |n| std.fmt.allocPrint(a, "{d}", .{n}),
        .count => |n| std.fmt.allocPrint(a, "{d}", .{n}),
    };
}

/// A size: a number (fractions allowed) with an optional unit, `B`, `KB`
/// ... `TB` (powers of 1000) or `KiB` ... `TiB` (powers of 1024), case
/// insensitive, an optional space between; fractions of a byte dropped.
/// Null when it is none, negative, or beyond `BIGINT`.
pub fn parseSize(text: []const u8) ?u64 {
    const t = std.mem.trim(u8, text, " ");
    var end: usize = 0;
    while (end < t.len and (std.ascii.isDigit(t[end]) or t[end] == '.')) end += 1;
    if (end == 0) return null;
    const number = t[0..end];
    const unit = std.mem.trim(u8, t[end..], " ");
    const units = [_]struct { []const u8, f64 }{
        .{ "", 1 },          .{ "b", 1 },
        .{ "kb", 1e3 },      .{ "mb", 1e6 },
        .{ "gb", 1e9 },      .{ "tb", 1e12 },
        .{ "kib", 1 << 10 }, .{ "mib", 1 << 20 },
        .{ "gib", 1 << 30 }, .{ "tib", 1 << 40 },
    };
    const factor = for (units) |u| {
        if (std.ascii.eqlIgnoreCase(unit, u[0])) break u[1];
    } else return null;
    // Whole numbers stay exact.
    if (std.mem.indexOfScalar(u8, number, '.') == null) {
        const n = std.fmt.parseInt(u64, number, 10) catch return null;
        const f: u64 = @intFromFloat(factor);
        const bytes = std.math.mul(u64, n, f) catch return null;
        return if (bytes > std.math.maxInt(i64)) null else bytes;
    }
    const x = std.fmt.parseFloat(f64, number) catch return null;
    const bytes = @floor(x * factor);
    if (!(bytes >= 0) or bytes > @as(f64, @floatFromInt(std.math.maxInt(i64)))) return null;
    return @intFromFloat(bytes);
}

/// A size as DuckDB shows it: below 1 KiB `<n> bytes`, otherwise one
/// decimal, truncated, in the largest binary unit that keeps it at least 1.
pub fn formatSize(a: std.mem.Allocator, bytes: u64) error{OutOfMemory}![]const u8 {
    if (bytes < 1024) return std.fmt.allocPrint(a, "{d} bytes", .{bytes});
    const names = [_][]const u8{ "KiB", "MiB", "GiB", "TiB", "PiB", "EiB" };
    var unit: usize = 0;
    var div: u64 = 1024;
    while (unit + 1 < names.len and bytes / div >= 1024) {
        div *= 1024;
        unit += 1;
    }
    // Tenths, truncated, in integers: exact for every u64. A value less
    // than a byte below the next tenth (what reading `953.6 MiB` gives,
    // rounded down to whole bytes) shows as that tenth, so the text reads
    // back to the same text (design D6 of memory-limit).
    const tenths = (@as(u128, bytes) * 10 + 9) / div;
    return std.fmt.allocPrint(a, "{d}.{d} {s}", .{ tenths / 10, tenths % 10, names[unit] });
}

const testing = std.testing;

test "names match case-insensitively" {
    try testing.expectEqual(Setting.time_zone, find("TimeZone").?);
    try testing.expectEqual(Setting.time_zone, find("TIMEZONE").?);
    try testing.expect(find("time_zone") == null);
    try testing.expectEqualStrings("TimeZone", Setting.time_zone.name());
    try testing.expectEqual(Setting.data_dir, find("DATA_DIR").?);
    try testing.expectEqual(Setting.checkpoint_threshold, find("Checkpoint_Threshold").?);
}

test "the setting list is ordered by name ignoring case" {
    for (Setting.all[1..], 0..) |s, i| {
        try testing.expect(std.ascii.lessThanIgnoreCase(Setting.all[i].name(), s.name()));
    }
}

test "memory limits" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var d: Diagnostic = .{ .arena = arena.allocator() };
    try testing.expectEqual(4 << 30, try parseMemoryLimit(null, "4GiB", &d));
    try testing.expectEqual(1_000_000_000, try parseMemoryLimit(null, "1gb", &d));
    try testing.expectEqual(1 << 20, try parseMemoryLimit(null, "1MiB", &d));
    try testing.expectEqual(500 << 20, try parseMemoryLimit(1000 << 20, "50%", &d));
    try testing.expectEqual(125 << 20, try parseMemoryLimit(1000 << 20, " 12.5 % ", &d));
    try testing.expectEqual(1000 << 20, try parseMemoryLimit(1000 << 20, "100%", &d));
    for ([_][]const u8{ "0", "512KiB", "lots", "-1GB", "4XB", "0%", "101%", "-5%", "%", "x%", "1048575" }) |bad| {
        try testing.expectError(error.Sql, parseMemoryLimit(1000 << 20, bad, &d));
        try testing.expectEqual(types.Category.type, d.category);
        try testing.expect(std.mem.indexOf(u8, d.message, bad) != null);
    }
    try testing.expectError(error.Sql, parseMemoryLimit(null, "50%", &d));
    try testing.expect(std.mem.indexOf(u8, d.message, "unknown") != null);
    // What SHOW prints reads back to a value that prints the same.
    const shown = try formatSize(arena.allocator(), 1_000_000_000);
    try testing.expectEqualStrings("953.6 MiB", shown);
    try testing.expectEqualStrings(shown, try formatSize(arena.allocator(), try parseMemoryLimit(null, shown, &d)));
}

test "sizes" {
    try testing.expectEqual(64 << 20, parseSize("64MiB").?);
    try testing.expectEqual(3 << 29, parseSize("1.5 gib").?);
    try testing.expectEqual(10_000, parseSize("10KB").?);
    try testing.expectEqual(512, parseSize("512").?);
    try testing.expectEqual(1, parseSize("1.9").?);
    try testing.expectEqual(0, parseSize("0B").?);
    try testing.expect(parseSize("-1MiB") == null);
    try testing.expect(parseSize("1 parsec") == null);
    try testing.expect(parseSize("lots") == null);
    try testing.expect(parseSize("") == null);
    try testing.expect(parseSize("99999999 TiB") == null);
    try testing.expect(parseSize("99999999999999999999") == null);

    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqualStrings("16.0 MiB", try formatSize(a, 16 << 20));
    try testing.expectEqualStrings("953.6 MiB", try formatSize(a, 1_000_000_000));
    try testing.expectEqualStrings("9.7 KiB", try formatSize(a, 10_000));
    try testing.expectEqualStrings("512 bytes", try formatSize(a, 512));
    try testing.expectEqualStrings("1023 bytes", try formatSize(a, 1023));
    try testing.expectEqualStrings("1.0 KiB", try formatSize(a, 1024));
    try testing.expectEqualStrings("7.9 EiB", try formatSize(a, std.math.maxInt(i64)));
}

test "max_temp_directory_size: sizes, zero and percentages; shown as DuckDB does" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var d: Diagnostic = .{ .arena = a };
    try testing.expectEqual(TempCap{ .bytes = 1 << 20 }, try parseTempCap("1MiB", &d));
    try testing.expectEqual(TempCap{ .bytes = 0 }, try parseTempCap("0", &d));
    try testing.expectEqual(TempCap{ .percent = 12.5 }, try parseTempCap(" 12.5 % ", &d));
    for ([_][]const u8{ "lots", "0%", "101%", "-1", "%", "-5%" }) |bad| {
        try testing.expectError(error.Sql, parseTempCap(bad, &d));
        try testing.expectEqual(types.Category.type, d.category);
        try testing.expect(std.mem.indexOf(u8, d.message, "max_temp_directory_size") != null);
    }
    try testing.expectEqualStrings("50%", try canonical(a, .{ .cap = .{ .percent = 50 } }));
    try testing.expectEqualStrings("12.5%", try canonical(a, .{ .cap = .{ .percent = 12.5 } }));
    try testing.expectEqualStrings("1048576", try canonical(a, .{ .cap = .{ .bytes = 1 << 20 } }));
}

test "typed values: each kind, NULL without a server, the empty list" {
    // sql-admin spec, "Typed setting values".
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const own: Settings = .{ .threads = 3 };
    const paths = [_][]const u8{ "/data", "/it's, b" };
    const globals: Globals = .{ .checkpoint_threshold = 64 << 20, .file_read_directories = &paths };
    const file: Globals = .{};
    const defaults: Defaults = .{ .time_zone = .utc };
    var v: View = .{ .own = &own, .globals = &globals, .file = &file, .defaults = &defaults, .data_dir = null, .data_dir_source = .default, .config_file = null, .config_source = .default };
    try testing.expectEqual(@as(?i64, 64 << 20), (try v.typed(a, .checkpoint_threshold)).bigint);
    try testing.expectEqual(@as(?i64, std.math.maxInt(i64)), (try v.typed(a, .memory_limit)).bigint);
    try testing.expectEqual(@as(?i64, 3), (try v.typed(a, .threads)).bigint);
    try testing.expectEqual(@as(?i64, null), (try v.typed(a, .flight_port)).bigint);
    try testing.expectEqualStrings("UTC", (try v.typed(a, .time_zone)).text.?);
    try testing.expectEqualStrings("90% of available disk space", (try v.typed(a, .max_temp_directory_size)).text.?);
    try testing.expectEqual(@as(?[]const u8, null), (try v.typed(a, .data_dir)).text);
    const list = (try v.typed(a, .file_read_directories)).list;
    try testing.expectEqual(2, list.len);
    try testing.expectEqualStrings("/it's, b", list[1]);
    try testing.expectEqual(0, (try v.typed(a, .file_write_directories)).list.len);
    v.serving = .{ .listen = "flight=127.0.0.1:0", .flight_port = 6000, .source = .default };
    try testing.expectEqual(@as(?i64, 6000), (try v.typed(a, .flight_port)).bigint);
    for (Setting.all) |s| try testing.expectEqual(s.sqlKind(), std.meta.activeTag(try v.typed(a, s)));
}

test "statement timeouts: units, rounding, limits (design D4 of statement-cancellation)" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var d: Diagnostic = .{ .arena = arena.allocator() };
    const ok = [_]struct { []const u8, u64 }{
        .{ "0", 0 },          .{ "250", 250 },           .{ "250ms", 250 },
        .{ "30s", 30_000 },   .{ " 1.5 S ", 1500 },      .{ "5min", 300_000 },
        .{ "2h", 7_200_000 }, .{ "1d", 86_400_000 },     .{ "0.4ms", 0 },
        .{ "0.5ms", 1 },      .{ "24d", 2_073_600_000 }, .{ "2147483647", 2147483647 },
    };
    for (ok) |c| try testing.expectEqual(c[1], try parseTimeout(c[0], &d));
    for ([_][]const u8{ "", "-1", "-5s", "lots", "5 parsecs", "25d", "2147483648", ".", "1.2.3s", "s", "99999999999999999999" }) |bad| {
        try testing.expectError(error.Sql, parseTimeout(bad, &d));
        try testing.expectEqual(types.Category.type, d.category);
        try testing.expect(std.mem.indexOf(u8, d.message, "statement_timeout") != null);
    }
    // What SHOW prints reads back.
    var buf: [32]u8 = undefined;
    for ([_]u64{ 1, 1500, 90_000, 60_000, 7_200_000, 86_400_000, 2147483647 }) |ms| {
        try testing.expectEqual(ms, try parseTimeout(cancel.formatMillis(&buf, ms), &d));
    }
}
