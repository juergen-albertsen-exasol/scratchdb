//! The session layer every interface goes through (design D2, D5).
//!
//! A `Database` is opened once per process and owns the accounting
//! allocator; `Session`s execute SQL against it. `execute` runs one
//! statement and returns either a `Result` (named, typed columns and the
//! rows, in batches) or a `Failure` (category, message, hint). Scripts are
//! split with `splitScript`, so every interface splits statements the same
//! way. Sessions of one database may run on several threads: `execute`
//! holds the database's lock, so statements that write run one at a time;
//! queries and `COPY ... TO` bind under it and run their pipelines outside
//! it, on the tables they bound (design D1, D2 of concurrent-queries).
//! `open` binds a query and returns it as a `Query` that runs later and
//! puts its batches into a bounded buffer for a consumer (design D2, D3
//! of streamed-results).
//! Each statement runs in the session's open transaction or in one of its
//! own (design D2, D6 of transactions).
const std = @import("std");
const types = @import("../types.zig");
const sql = @import("../sql.zig");
const plan = @import("../plan.zig");
const exec = @import("../exec.zig");
const parquet_mod = @import("../parquet.zig");
const fs = @import("../fs.zig");
const storage = @import("../storage.zig");
const AccountingAllocator = @import("accounting.zig").AccountingAllocator;
const Extensions = @import("extensions.zig").Extensions;
pub const settings = @import("settings.zig");
pub const config = @import("config.zig");
pub const listen = @import("listen.zig");
const transaction_mod = @import("transaction.zig");
const Transaction = transaction_mod.Transaction;
const Part = transaction_mod.Part;
const catalogs = @import("catalogs.zig");
const introspection = @import("introspection.zig");
const stream_mod = @import("stream.zig");
const ingest_mod = @import("ingest.zig");
const users_mod = @import("users.zig");
const access_mod = @import("access.zig");
const files_mod = @import("files.zig");
const activity_mod = @import("activity.zig");
const alter_mod = @import("alter.zig");
const system_memory = @import("system_memory.zig");
const build_options = @import("build_options");
const Catalog = catalogs.Catalog;
const catalog = exec.catalog;

const Vector = exec.vector.Vector;
pub const Batch = exec.vector.Batch;
pub const Column = plan.bound.Column;
const SqlType = types.SqlType;
pub const Value = types.Value;
pub const Category = types.Category;
pub const Zone = types.Zone;

/// See `Database.limits`.
pub const ServerLimits = struct {
    ticket_ms: std.atomic.Value(u64) = .init(settings.default_ticket_timeout),
    stream_ms: std.atomic.Value(u64) = .init(settings.default_stream_timeout),
    idle_ms: std.atomic.Value(u64) = .init(settings.default_idle_session_timeout),
    max_sessions: std.atomic.Value(u32) = .init(settings.default_max_sessions),
};

pub const Database = struct {
    accounting: AccountingAllocator,
    /// File access (Parquet files in `FROM`).
    io: std.Io,
    /// Loaded extensions and the functions they registered (`LOAD`).
    extensions: Extensions = .{},
    /// Type names and the types added at runtime (design D3 of
    /// numeric-types).
    types: types.TypeRegistry = .{},
    /// The zoneinfo directory and the zones loaded from it (design D3 of
    /// time-zones).
    zones: types.Zones,
    /// List types, interned (design D5 of binary-lists-lz4).
    lists: types.ListTypes,
    /// RFC 7932's dictionary for Brotli pages, unpacked on first use
    /// (design D2 of parquet-writers).
    brotli: parquet_mod.brotli.Dictionary,
    /// The built-in defaults of the settings (the zone is given at
    /// `init`; tests lower `checkpoint_threshold`).
    defaults: settings.Defaults,
    /// The database-wide values `SET GLOBAL` set (design D1 of settings),
    /// restored from the data directory at opening.
    globals: settings.Globals = .{},
    /// Where `data_dir` came from (the CLI says when from the
    /// environment or the config file).
    data_dir_source: settings.Source = .command_line,
    /// The config file's values (design D4 of config-file), set by
    /// `loadConfig`.
    file: settings.Globals = .{},
    /// The absolute path of the config file read, owned.
    config_path: ?[]u8 = null,
    config_source: settings.Source = .default,
    /// The data directory the config file names (absolute), owned.
    config_data_dir: ?[]u8 = null,
    /// The listener list the config file names (key `listen`).
    config_listen: ?listen.Listen = null,
    /// The config file's `tls_cert` and `tls_key`, absolute (change
    /// tls-serve).
    config_tls_cert: ?[]const u8 = null,
    config_tls_key: ?[]const u8 = null,
    /// The config file's `allow_plaintext` (change listen-beyond-localhost).
    config_allow_plaintext: ?bool = null,
    /// Set by `scratchdb serve` once it listens (design D10 of
    /// flight-sql-server); its `listen` text is owned. Read by the
    /// settings `flight_port` and `listen`, and `LOAD` refuses to run.
    serving: ?settings.Serving = null,
    /// The copies the paths of `globals` and `file` point to.
    globals_owned: OwnedValues = .{},
    file_owned: OwnedValues = .{},
    /// The bytes the temporary files of every statement hold (design D2
    /// of temp-file-cap).
    temp_bytes: std.atomic.Value(u64) = .init(0),
    /// The main catalog `scratchdb` (design D5 of attach): its last
    /// committed snapshot (design D1 of transactions; schemas with their
    /// tables and views, through the accounting allocator; shared by all
    /// sessions; made on first use), its identities and its data
    /// directory, if the database has one (design D4 of data-directory).
    main: Catalog = .{ .name = catalog.catalog_name },
    /// The catalogs `ATTACH` added, in that order (design D2 of attach).
    attached: std.ArrayList(*Catalog) = .empty,
    /// Held for every statement (design D6 of transactions), except while
    /// a query runs its pipeline (design D2 of concurrent-queries):
    /// statements that write run one at a time.
    lock: std.Io.Mutex = .init,
    /// Queries running outside the lock (design D2 of
    /// concurrent-queries). Under the lock.
    running: usize = 0,
    /// Checkpoints waiting for the running queries to end (design D3 of
    /// concurrent-queries); no query leaves the lock meanwhile. Under the
    /// lock.
    waiting: usize = 0,
    /// Broadcast when `running` or `waiting` changes.
    changed: std.Io.Condition = .init,
    /// Runs right after a query has left the lock (tests hold queries
    /// running with it; design D6 of concurrent-queries).
    test_running: ?Hook = null,
    /// Above 0 while a checkpoint waits for running queries: streamed
    /// queries then do not wait for their consumers (design D4 of
    /// streamed-results).
    draining: std.atomic.Value(u32) = .init(0),
    /// The buffers of streamed queries running now, under `streams_lock`
    /// (taken after `lock`, before a buffer's own mutex).
    streams: std.ArrayList(*stream_mod.Buffer) = .empty,
    streams_lock: std.Io.Mutex = .init,
    /// Runs when a streamed query first waits for its consumer (tests).
    test_stream_full: ?Hook = null,
    /// The Flight SQL server's limits as the settings give them, for
    /// tasks that must not wait for the lock (design D5 of
    /// flight-sql-limits); 0 milliseconds: no limit.
    limits: ServerLimits = .{},
    /// Column chunks of tables' data files (change table-byte-cache);
    /// installed by the first statement that reads under a memory limit.
    cache: exec.cache.Cache = .{},
    /// Sessions not yet ended; `deinit` requires none.
    sessions: std.atomic.Value(usize) = .init(0),
    /// The sessions and their running statements (design D1 of
    /// sessions-and-kill).
    activity: activity_mod.Activity = .{},
    /// Whether `deinit` writes a checkpoint; tests turn it off to stand
    /// for a process that stops.
    checkpoint_at_close: bool = true,
    /// The rows of held segments a morsel of a parallel scan takes
    /// (design D3 of parallel-scans); tests lower it.
    morsel_rows: u32 = exec.pipeline.default_morsel_rows,
    /// The users of a database without a data directory (design D4 of
    /// users-and-sign-in); with one, its `Directory.users`. Under the
    /// lock.
    memory_users: storage.saved.Saved = .{},
    /// The Argon2id parameters of new password hashes (design D5 of
    /// users-and-sign-in); tests lower them.
    password_params: std.crypto.pwhash.argon2.Params = users_mod.default_params,

    /// How a database is opened (design D4 of time-zones).
    pub const Options = struct {
        /// The operating system's time zone database; must outlive the
        /// database.
        zoneinfo_dir: []const u8 = "/usr/share/zoneinfo",
        /// The time zone new sessions start in; a name that is no zone
        /// falls back to `UTC`.
        time_zone: []const u8 = "UTC",
        /// The operating system's temporary directory (`TMPDIR`), the
        /// default `temp_directory` in memory; null or empty: `/tmp`. Must
        /// outlive the database.
        temp_dir: ?[]const u8 = null,
    };

    /// `backing` provides all memory; the database counts what it uses.
    /// It must be thread-safe if sessions run on several threads
    /// (`std.heap.smp_allocator`, or a `DebugAllocator` with its default
    /// `thread_safe`). `io` is used to read files, the clock and the lock.
    /// The result must not be copied once sessions use it.
    pub fn init(backing: std.mem.Allocator, io: std.Io, options: Options) Database {
        var db: Database = .{
            .accounting = .init(backing),
            .io = io,
            .zones = undefined,
            .lists = undefined,
            // Through `backing`, like the zones: a fixed part of the engine,
            // not counted against `memory_limit`.
            .brotli = .init(backing),
            .defaults = .{ .time_zone = .utc },
        };
        // The zones' arena allocates through `backing`: the accounting
        // allocator would point into this function's copy of the database.
        db.zones = .init(backing, io, options.zoneinfo_dir);
        // Through `backing` too: list types live as long as the database.
        db.lists = .init(backing, io);
        db.defaults.time_zone = db.zones.lookup(options.time_zone) catch .utc;
        db.defaults.threads = settings.cpuCount();
        // The default limit (design D5 of memory-limit).
        db.defaults.total_memory = system_memory.total(io);
        db.defaults.memory_limit = if (db.defaults.total_memory) |t| system_memory.defaultLimit(t) else null;
        db.applyMemoryLimit();
        // Without trailing slashes (design D2 of sort-spills).
        if (options.temp_dir) |dir| if (dir.len > 0) {
            const trimmed = std.mem.trimEnd(u8, dir, "/");
            db.defaults.temp_directory = if (trimmed.len == 0) "/" else trimmed;
        };
        return db;
    }

    /// What reading a setting's text needs.
    fn parsing(db: *Database) settings.Parsing {
        return .{ .zones = &db.zones, .total_memory = db.defaults.total_memory, .io = db.io };
    }

    /// The copies of path values a `Globals` points to.
    const OwnedValues = struct {
        temp_directory: ?[]u8 = null,
        file_read_directories: ?[]const []const u8 = null,
        file_write_directories: ?[]const []const u8 = null,

        fn deinit(o: *OwnedValues, gpa: std.mem.Allocator) void {
            if (o.temp_directory) |p| gpa.free(p);
            if (o.file_read_directories) |l| freeList(gpa, l);
            if (o.file_write_directories) |l| freeList(gpa, l);
        }
    };

    fn dupeList(gpa: std.mem.Allocator, list: []const []const u8) error{OutOfMemory}![]const []const u8 {
        const out = try gpa.alloc([]const u8, list.len);
        var done: usize = 0;
        errdefer {
            for (out[0..done]) |x| gpa.free(x);
            gpa.free(out);
        }
        for (out, list) |*o, x| {
            o.* = try gpa.dupe(u8, x);
            done += 1;
        }
        return out;
    }

    fn freeList(gpa: std.mem.Allocator, list: []const []const u8) void {
        for (list) |x| gpa.free(x);
        gpa.free(list);
    }

    /// Puts `v` into `g`, a path or a list of paths as a copy that
    /// `owned` keeps.
    fn putOwned(db: *Database, g: *settings.Globals, owned: *OwnedValues, s: settings.Setting, v: ?settings.Value) error{OutOfMemory}!void {
        const gpa = db.allocator();
        switch (s) {
            .temp_directory => {
                const copy: ?[]u8 = if (v) |x| try gpa.dupe(u8, x.path) else null;
                if (owned.temp_directory) |old| gpa.free(old);
                owned.temp_directory = copy;
                g.temp_directory = copy;
            },
            .file_read_directories, .file_write_directories => {
                const copy: ?[]const []const u8 = if (v) |x| try dupeList(gpa, x.paths) else null;
                const slot = if (s == .file_read_directories) &owned.file_read_directories else &owned.file_write_directories;
                if (slot.*) |old| freeList(gpa, old);
                slot.* = copy;
                g.put(s, if (copy) |c| .{ .paths = c } else null);
            },
            else => g.put(s, v),
        }
    }

    /// The memory the limit leaves (design D7 of sort-spills), with the
    /// cached chunks that could be freed (design D1 of table-byte-cache).
    fn available(ctx: *anyopaque) usize {
        const db: *Database = @ptrCast(@alignCast(ctx));
        return db.accounting.limit.load(.monotonic) -| (db.accounting.bytesUsed() -| db.cache.evictable());
    }

    /// The memory the limit leaves beside everything allocated.
    fn room(ctx: *anyopaque) usize {
        const db: *Database = @ptrCast(@alignCast(ctx));
        return db.accounting.limit.load(.monotonic) -| db.accounting.bytesUsed();
    }

    fn reclaimCache(ctx: *anyopaque, need: usize) usize {
        const c: *exec.cache.Cache = @ptrCast(@alignCast(ctx));
        return c.reclaim(need);
    }

    /// The byte cache for a statement: none without a memory limit
    /// (design D1 of table-byte-cache). Installs it and the accounting
    /// allocator's reclaimer at the database's final address.
    fn cacheFor(db: *Database) ?*exec.cache.Cache {
        if (db.accounting.limit.load(.monotonic) == AccountingAllocator.no_limit) return null;
        if (db.cache.gpa == null) {
            db.cache.install(db.allocator(), db.io, .{ .ctx = db, .available = room });
            db.accounting.reclaimer = .{ .ctx = &db.cache, .reclaim = reclaimCache };
        }
        return &db.cache;
    }

    /// The memory limit's gauge; null without a limit.
    fn gauge(db: *Database) ?exec.spill.Gauge {
        if (db.accounting.limit.load(.monotonic) == AccountingAllocator.no_limit) return null;
        return .{ .ctx = db, .available = available, .refused = refused };
    }

    /// How checkpoints write (design D4 of parallel-writes): the
    /// database-wide `threads`, and the gauge.
    fn writing(db: *Database) exec.writes.Writing {
        const none: settings.Settings = .{};
        return .{ .threads = db.view(&none).threads(), .gauge = db.gauge() };
    }

    /// Whether the limit refused an allocation; clears it.
    fn refused(ctx: *anyopaque) bool {
        const db: *Database = @ptrCast(@alignCast(ctx));
        return db.accounting.exceeded.swap(false, .monotonic);
    }

    /// The memory limit as the settings give it, without the value of
    /// `SET GLOBAL` when `globals` is null.
    fn memoryLimit(db: *const Database) u64 {
        return db.globals.memory_limit orelse db.file.memory_limit orelse db.defaults.memory_limit orelse settings.no_memory_limit;
    }

    /// Makes the accounting allocator enforce the memory limit the
    /// settings give (design D2 of memory-limit).
    fn applyMemoryLimit(db: *Database) void {
        const limit = db.memoryLimit();
        db.accounting.setLimit(if (limit >= settings.no_memory_limit) AccountingAllocator.no_limit else @intCast(limit));
        // A lowered limit trims the cache (design D1 of table-byte-cache).
        db.accounting.trim();
        // Wherever global values change (design D5 of flight-sql-limits).
        db.applyServerLimits();
    }

    /// Copies the server's limits into `limits`.
    fn applyServerLimits(db: *Database) void {
        const v = db.view(&.{});
        db.limits.ticket_ms.store(v.ticketTimeout(), .monotonic);
        db.limits.stream_ms.store(v.streamTimeout(), .monotonic);
        db.limits.idle_ms.store(v.idleSessionTimeout(), .monotonic);
        db.limits.max_sessions.store(v.maxSessions(), .monotonic);
    }

    /// The bytes committed table data holds in every catalog (design D4
    /// of memory-limit). Under the lock.
    fn tableBytes(db: *const Database) u64 {
        var n: u64 = 0;
        if (db.main.current) |c| n += snapshotBytes(c);
        for (db.attached.items) |cat| if (cat.current) |c| {
            n += snapshotBytes(c);
        };
        return n;
    }

    fn snapshotBytes(snap: *const catalog.Snapshot) u64 {
        var n: u64 = 0;
        for (snap.schemas) |schema| for (schema.entries) |e| switch (e) {
            .table => |t| n += t.table.bytesHeld(t.version),
            .view => {},
        };
        return n;
    }

    /// What `scratchdb_memory()` returns. Under the lock.
    pub fn memoryUsage(db: *Database) plan.binder.Env.MemoryUsage {
        return .{ .limit = db.memoryLimit(), .used = db.bytesUsed(), .used_by_tables = db.tableBytes(), .used_by_cache = db.cache.stats().bytes };
    }

    fn readMemory(ctx: *anyopaque) plan.binder.Env.MemoryUsage {
        const db: *Database = @ptrCast(@alignCast(ctx));
        return db.memoryUsage();
    }

    fn cacheStats(ctx: *anyopaque) plan.binder.Env.CacheStats {
        const db: *Database = @ptrCast(@alignCast(ctx));
        const st = db.cache.stats();
        return .{ .entries = st.entries, .bytes = st.bytes, .hits = st.hits, .misses = st.misses, .evictions = st.evictions };
    }

    /// The rows of `scratchdb_cache()` (design D5 of table-byte-cache):
    /// names from the tables of every catalog's current snapshot whose
    /// rows are stored in the entry's file. Under the lock.
    fn cacheRows(ctx: *anyopaque, a: std.mem.Allocator) error{OutOfMemory}![]const plan.binder.Env.CacheRow {
        const db: *Database = @ptrCast(@alignCast(ctx));
        const listed = try db.cache.listing(a);
        if (listed.len == 0) return &.{};
        const Owner = struct { catalog: []const u8, schema: []const u8, table: *const exec.table.Table, file: *const exec.stored.File };
        var owners: std.AutoHashMapUnmanaged(u64, Owner) = .empty;
        var cats: std.ArrayList(*const Catalog) = .empty;
        try cats.append(a, &db.main);
        for (db.attached.items) |c| try cats.append(a, c);
        for (cats.items) |cat| {
            const snap = cat.current orelse continue;
            for (snap.schemas) |schema| for (schema.entries) |e| switch (e) {
                .table => |t| for (t.version.segments) |seg| if (seg.stored) |place| {
                    try owners.put(a, place.file.id, .{ .catalog = cat.name, .schema = schema.name, .table = t.table, .file = place.file });
                },
                .view => {},
            };
        }
        const rows = try a.alloc(plan.binder.Env.CacheRow, listed.len);
        for (listed, rows) |l, *r| {
            r.* = .{ .file = l.path, .row_group = l.key.group, .bytes = l.bytes, .hits = l.hits, .protected = l.segment == .protected };
            const o = owners.get(l.key.file) orelse continue;
            r.catalog = o.catalog;
            r.schema = o.schema;
            r.table = o.table.name;
            for (o.file.fills, 0..) |fill, i| {
                if (fill == .file and fill.file == l.key.column) r.column = o.table.columns[i].name;
            }
        }
        return rows;
    }

    /// Opens the data directory `path` (design D4 of data-directory):
    /// creates or sets it up, takes its lock, and replays its log into the
    /// catalog. Call it on the database at its final address, before any
    /// session exists. On failure the database stays in memory and empty.
    pub fn openDirectory(db: *Database, path: []const u8, d: *types.Diagnostic) error{ Sql, OutOfMemory }!void {
        std.debug.assert(db.main.directory == null and db.sessions.load(.monotonic) == 0);
        const gpa = db.allocator();
        // Tables are loaded beyond the limit (design D7 of memory-limit).
        _ = db.accounting.suspendLimit();
        defer db.applyMemoryLimit();
        const opened = try storage.Directory.open(gpa, db.io, path, &db.lists, d);
        if (db.main.current) |c| c.release(gpa);
        db.main.current = opened.snapshot;
        db.main.next_id = @max(db.main.next_id, opened.next_id);
        db.main.directory = opened.directory;
        // Saved settings that no longer parse keep their defaults (design
        // D4 of settings).
        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        var ignored: types.Diagnostic = .{ .arena = arena.allocator() };
        var it = opened.directory.saved.map.iterator();
        while (it.next()) |e| {
            const s = settings.find(e.key_ptr.*) orelse continue;
            if (s.scope() == .bootstrap) continue;
            const v = settings.parseText(db.parsing(), s, e.value_ptr.*, &ignored) catch continue;
            try db.putOwned(&db.globals, &db.globals_owned, s, v);
        }
        try db.migrateAccess(d);
    }

    /// The users of a data directory written before privileges become
    /// admins (design D7 of privileges-and-roles): once, when users exist
    /// and the access store has no `format`.
    fn migrateAccess(db: *Database, d: *types.Diagnostic) error{ Sql, OutOfMemory }!void {
        const dir = db.main.directory orelse return;
        if (dir.access.map.contains("format") or dir.users.map.count() == 0) return;
        var arena = std.heap.ArenaAllocator.init(db.allocator());
        defer arena.deinit();
        const a = arena.allocator();
        var pairs: std.ArrayList(storage.directory.AccessPair) = .empty;
        try pairs.append(a, .{ .key = "format", .value = "1" });
        for (dir.users.map.keys()) |u| try pairs.append(a, .{ .key = try access_mod.key(a, "admin", &.{u}), .value = "" });
        try dir.saveAccess(db.allocator(), pairs.items, d);
    }

    /// Marks the main access store as written by this version (design
    /// D7), before the first user is stored, so that opening it again
    /// does not take its users for those of an older version.
    pub fn markAccess(db: *Database, d: *types.Diagnostic) error{ Sql, OutOfMemory }!void {
        if (access_mod.mainStore(db).map.contains("format")) return;
        try access_mod.save(db, &db.main, &.{.{ .key = "format", .value = "1" }}, d);
    }

    /// Reads the config file `path` (design D3 and D6 of config-file):
    /// before `openDirectory` and any session. Its values become the
    /// defaults' overrides, its `data_dir` `config_data_dir`; a missing
    /// file of `origin` `data_dir` is none.
    pub fn loadConfig(db: *Database, path: []const u8, origin: config.Origin, d: *types.Diagnostic) error{ Sql, OutOfMemory }!void {
        std.debug.assert(db.config_path == null and db.main.directory == null and db.sessions.load(.monotonic) == 0);
        const gpa = db.allocator();
        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        const loaded = try config.read(arena.allocator(), db.io, db.parsing(), path, origin, d) orelse return;
        const owned_path = try gpa.dupe(u8, loaded.path);
        errdefer gpa.free(owned_path);
        db.config_data_dir = if (loaded.data_dir) |dir| try gpa.dupe(u8, dir) else null;
        db.config_listen = loaded.listen;
        db.config_tls_cert = if (loaded.tls_cert) |p| try gpa.dupe(u8, p) else null;
        db.config_tls_key = if (loaded.tls_key) |p| try gpa.dupe(u8, p) else null;
        db.config_allow_plaintext = loaded.allow_plaintext;
        db.config_path = owned_path;
        db.config_source = origin.source();
        var values = loaded.values;
        values.temp_directory = null;
        values.file_read_directories = null;
        values.file_write_directories = null;
        db.file = values;
        if (loaded.values.temp_directory) |dir| try db.putOwned(&db.file, &db.file_owned, .temp_directory, .{ .path = dir });
        if (loaded.values.file_read_directories) |l| try db.putOwned(&db.file, &db.file_owned, .file_read_directories, .{ .paths = l });
        if (loaded.values.file_write_directories) |l| try db.putOwned(&db.file, &db.file_owned, .file_write_directories, .{ .paths = l });
        db.applyMemoryLimit();
    }

    /// The certificate and key `scratchdb serve` speaks TLS with, for
    /// `startServing` (change tls-serve).
    pub const ServingTls = struct {
        cert: []const u8,
        cert_source: settings.Source,
        key: []const u8,
        key_source: settings.Source,
    };

    /// Whether plaintext beyond localhost was allowed, and by what
    /// (change listen-beyond-localhost).
    pub const Plaintext = struct {
        allowed: bool = false,
        source: settings.Source = .default,
    };

    /// Marks the database as held by `scratchdb serve`, listening as `l`
    /// with the first Flight SQL listener bound to `flight_port` (design
    /// D10 of flight-sql-server), speaking TLS with `tls` when given.
    pub fn startServing(db: *Database, l: listen.Listen, source: settings.Source, flight_port: ?u16, tls: ?ServingTls, plaintext: Plaintext) error{OutOfMemory}!void {
        const gpa = db.allocator();
        const text = try listen.normal(gpa, l);
        errdefer gpa.free(text);
        var next: settings.Serving = .{ .listen = text, .flight_port = flight_port, .source = source, .allow_plaintext = plaintext.allowed, .allow_plaintext_source = plaintext.source };
        if (tls) |t| {
            next.tls_cert = try gpa.dupe(u8, t.cert);
            errdefer gpa.free(next.tls_cert.?);
            next.tls_key = try gpa.dupe(u8, t.key);
            next.tls_cert_source = t.cert_source;
            next.tls_key_source = t.key_source;
        }
        if (db.serving) |old| freeServing(gpa, old);
        db.serving = next;
    }

    fn freeServing(gpa: std.mem.Allocator, sv: settings.Serving) void {
        gpa.free(sv.listen);
        if (sv.tls_cert) |p| gpa.free(p);
        if (sv.tls_key) |p| gpa.free(p);
    }

    /// The settings as a session sees them.
    fn view(db: *const Database, own: *const settings.Settings) settings.View {
        return .{ .own = own, .globals = &db.globals, .file = &db.file, .defaults = &db.defaults, .data_dir = db.dataDir(), .data_dir_source = db.data_dir_source, .config_file = db.config_path, .config_source = db.config_source, .serving = db.serving };
    }

    /// `SET GLOBAL` or `RESET GLOBAL`: saved first with a data directory
    /// (design D4 of settings), then applied. Under the lock.
    fn changeGlobal(db: *Database, change: settings.GlobalChange, d: *types.Diagnostic) error{ Sql, OutOfMemory }!void {
        // Lowering the limit below the table data fails (design D8 of
        // memory-limit); the caller lifts the limit meanwhile (D7).
        if (change.setting == .memory_limit) {
            var next = db.globals;
            next.put(.memory_limit, change.value);
            const limit = next.memory_limit orelse db.file.memory_limit orelse db.defaults.memory_limit orelse settings.no_memory_limit;
            const tables = db.tableBytes();
            if (limit < tables) {
                return d.failHint(.resources, "memory limit {s} is below the {s} that table data holds", .{ try settings.formatSize(d.arena, limit), try settings.formatSize(d.arena, tables) }, "drop tables or choose a larger value", .{});
            }
        }
        if (db.main.directory) |dir| try dir.saveSetting(db.allocator(), change.setting.name(), change.text, d);
        try db.putOwned(&db.globals, &db.globals_owned, change.setting, change.value);
    }

    /// The absolute path of the data directory; null in memory.
    pub fn dataDir(db: *const Database) ?[]const u8 {
        return if (db.main.directory) |dir| dir.path else null;
    }

    /// Frees the catalog, registries and zones, closes the loaded
    /// extensions' libraries and releases the data directory. Every
    /// session must have ended.
    pub fn deinit(db: *Database) void {
        std.debug.assert(db.sessions.load(.monotonic) == 0);
        // A clean close writes a checkpoint; a failure loses nothing, as
        // the log keeps the commits.
        const gpa = db.allocator();
        if (db.checkpoint_at_close) db.main.checkpointQuietly(gpa, db.writing());
        for (db.attached.items) |c| {
            c.detach(gpa, db.writing(), db.checkpoint_at_close);
            c.release(gpa);
        }
        db.attached.deinit(gpa);
        db.streams.deinit(gpa);
        db.main.deinitMain(gpa);
        db.memory_users.deinit(gpa);
        db.activity.deinit(gpa);
        // After the catalogs, whose data files drop their entries.
        db.accounting.reclaimer = null;
        db.cache.deinit();
        db.extensions.deinit(db.allocator());
        db.types.deinit(db.allocator());
        db.zones.deinit();
        db.lists.deinit();
        db.brotli.deinit();
        if (db.config_path) |p| gpa.free(p);
        if (db.config_data_dir) |p| gpa.free(p);
        if (db.serving) |sv| freeServing(gpa, sv);
        if (db.config_tls_cert) |p| gpa.free(p);
        if (db.config_tls_key) |p| gpa.free(p);
        db.globals_owned.deinit(gpa);
        db.file_owned.deinit(gpa);
        db.* = undefined;
    }

    pub fn allocator(db: *Database) std.mem.Allocator {
        return db.accounting.allocator();
    }

    /// Bytes the database's allocations currently use.
    pub fn bytesUsed(db: *const Database) usize {
        return db.accounting.bytesUsed();
    }

    /// A new session of the local CLI, signed in as no one; end it with
    /// `Session.deinit`. Out of memory, its record is made by its first
    /// statement (design D1 of sessions-and-kill).
    pub fn session(db: *Database) Session {
        _ = db.sessions.fetchAdd(1, .monotonic);
        return .{ .db = db, .settings = .{}, .record = db.openRecord(null, null, .local) catch null };
    }

    /// A new session signed in as `user` (the stored spelling, copied).
    pub fn sessionAs(db: *Database, user: []const u8) error{OutOfMemory}!Session {
        return db.sessionFor(user, null, .local);
    }

    /// A new session signed in as `user` from `client` (an address and
    /// port, copied) over `protocol`, as `information_schema.sessions`
    /// lists it.
    pub fn sessionFor(db: *Database, user: ?[]const u8, client: ?[]const u8, protocol: activity_mod.Protocol) error{OutOfMemory}!Session {
        const gpa = db.allocator();
        const owned = if (user) |u| try gpa.dupe(u8, u) else null;
        errdefer if (owned) |u| gpa.free(u);
        const record = try db.openRecord(user, client, protocol);
        _ = db.sessions.fetchAdd(1, .monotonic);
        return .{ .db = db, .settings = .{}, .user = owned, .record = record };
    }

    /// Takes a statement off the activity list and frees its record.
    fn endStatement(db: *Database, r: *activity_mod.StatementRecord) void {
        db.activity.removeStatement(db.io, r);
        r.destroy(db.accounting.unlimited());
    }

    /// A session's record, made beyond the memory limit (as a statement's
    /// token is).
    fn openRecord(db: *Database, user: ?[]const u8, client: ?[]const u8, protocol: activity_mod.Protocol) error{OutOfMemory}!*activity_mod.SessionRecord {
        return db.activity.openSession(db.accounting.unlimited(), db.io, user, client, protocol, clock(db.io));
    }

    /// The users: the main data directory's, else the database's own
    /// (design D4 of users-and-sign-in). Under the lock.
    pub fn users(db: *Database) *storage.saved.Saved {
        return if (db.main.directory) |dir| &dir.users else &db.memory_users;
    }

    /// Stores `hash` for `name`, or drops the user (null); durable with a
    /// data directory. Under the lock.
    pub fn saveUser(db: *Database, name: []const u8, hash: ?[]const u8, d: *types.Diagnostic) error{ Sql, OutOfMemory }!void {
        if (db.main.directory) |dir| return dir.saveUser(db.allocator(), name, hash, d);
        try db.memory_users.put(db.allocator(), name, hash);
    }

    pub const UserHash = struct { name: []u8, hash: []u8 };

    /// A copy of the user `name`'s stored spelling and hash, allocated
    /// with `gpa`; null for an unknown user. Takes the lock.
    pub fn userHash(db: *Database, gpa: std.mem.Allocator, name: []const u8) error{OutOfMemory}!?UserHash {
        db.lock.lockUncancelable(db.io);
        defer db.lock.unlock(db.io);
        const all = db.users();
        const stored = users_mod.find(all, name) orelse return null;
        const n = try gpa.dupe(u8, stored);
        errdefer gpa.free(n);
        return .{ .name = n, .hash = try gpa.dupe(u8, all.map.get(stored).?) };
    }

    /// Whether the database has users. Takes the lock.
    pub fn hasUsers(db: *Database) bool {
        db.lock.lockUncancelable(db.io);
        defer db.lock.unlock(db.io);
        return db.users().map.count() > 0;
    }

    /// The first admin of `serve` (design D8 of users-and-sign-in): the
    /// user `scratchdb` with `password`, stored as any user. Takes the
    /// lock.
    pub fn firstAdmin(db: *Database, password: []const u8, d: *types.Diagnostic) error{ Sql, OutOfMemory }!void {
        db.lock.lockUncancelable(db.io);
        defer db.lock.unlock(db.io);
        try users_mod.checkPassword(password, d);
        const gpa = db.allocator();
        const phc = users_mod.hash(gpa, db.io, db.password_params, password) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Failed => return d.fail(.internal, "cannot hash the password", .{}),
        };
        defer gpa.free(phc);
        try db.markAccess(d);
        try db.saveUser(users_mod.admin, phc, d);
        // An admin (design D7 of privileges-and-roles).
        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        try access_mod.save(db, &db.main, &.{.{ .key = try access_mod.key(arena.allocator(), "admin", &.{users_mod.admin}), .value = "" }}, d);
    }

    /// `CHECKPOINT [name]` (design D6 of checkpoints, D8 of attach):
    /// every catalog with a data directory, or the one named; nothing in
    /// memory. Under the lock.
    /// A function a test runs at a point of a statement.
    pub const Hook = struct {
        ctx: *anyopaque,
        run: *const fn (ctx: *anyopaque) void,
    };

    /// A query leaves the lock to run its pipeline (design D2 of
    /// concurrent-queries): it waits while a checkpoint waits, then counts
    /// itself running. Under the lock; returns without it.
    fn leave(db: *Database) void {
        while (db.waiting > 0) db.changed.waitUncancelable(db.io, &db.lock);
        db.running += 1;
        db.lock.unlock(db.io);
        if (db.test_running) |h| h.run(h.ctx);
    }

    /// The query is done running: takes the lock again (the caller holds
    /// it afterwards) and counts the query out.
    fn enter(db: *Database) void {
        db.lock.lockUncancelable(db.io);
        db.running -= 1;
        if (db.running == 0) db.changed.broadcast(db.io);
    }

    /// Waits until no query runs outside the lock (design D3 of
    /// concurrent-queries); queries that want to leave the lock meanwhile
    /// wait for the caller. Under the lock, which is released while it
    /// waits.
    fn waitForQueries(db: *Database) void {
        if (db.running == 0) return;
        db.waiting += 1;
        // Streamed queries stop waiting for their consumers (design D4 of
        // streamed-results), so a client that does not read holds nothing
        // up.
        _ = db.draining.fetchAdd(1, .acq_rel);
        db.wakeStreams();
        while (db.running > 0) db.changed.waitUncancelable(db.io, &db.lock);
        _ = db.draining.fetchSub(1, .acq_rel);
        db.waiting -= 1;
        db.changed.broadcast(db.io);
    }

    fn wakeStreams(db: *Database) void {
        db.streams_lock.lockUncancelable(db.io);
        defer db.streams_lock.unlock(db.io);
        for (db.streams.items) |b| b.wake();
    }

    fn addStream(db: *Database, b: *stream_mod.Buffer) error{OutOfMemory}!void {
        db.streams_lock.lockUncancelable(db.io);
        defer db.streams_lock.unlock(db.io);
        try db.streams.append(db.allocator(), b);
    }

    fn removeStream(db: *Database, b: *stream_mod.Buffer) void {
        db.streams_lock.lockUncancelable(db.io);
        defer db.streams_lock.unlock(db.io);
        for (db.streams.items, 0..) |x, i| if (x == b) {
            _ = db.streams.swapRemove(i);
            return;
        };
    }

    fn checkpoint(db: *Database, c: sql.ast.Checkpoint, d: *types.Diagnostic) error{ Sql, OutOfMemory }!void {
        const gpa = db.allocator();
        db.waitForQueries();
        if (c.name) |n| {
            const cat = db.findCatalog(n.value) orelse return noCatalog(d, n.value);
            return cat.checkpoint(gpa, db.writing(), d);
        }
        try db.main.checkpoint(gpa, db.writing(), d);
        for (db.attached.items) |cat| try cat.checkpoint(gpa, db.writing(), d);
    }

    /// The main catalog's current snapshot, made on first use. Under the
    /// lock.
    fn snapshot(db: *Database) error{OutOfMemory}!*catalog.Snapshot {
        return db.main.snapshot(db.allocator());
    }

    /// The catalog `name` (case-insensitive): `scratchdb` or an attached
    /// one.
    fn findCatalog(db: *Database, name: []const u8) ?*Catalog {
        if (std.ascii.eqlIgnoreCase(name, db.main.name)) return &db.main;
        for (db.attached.items) |c| if (std.ascii.eqlIgnoreCase(c.name, name)) return c;
        return null;
    }

    /// `ATTACH` (design D1, D3 of attach): the name checked, the directory
    /// compared with those open already, then opened as a catalog.
    fn attach(db: *Database, at: sql.ast.Attach, d: *types.Diagnostic) error{ Sql, OutOfMemory }!void {
        const gpa = db.allocator();
        const name = if (at.name) |n| n.value else catalogs.defaultName(at.path);
        if (name.len == 0) return d.failHint(.binding, "\"{s}\" gives no catalog name", .{at.path}, "name it: ATTACH '{s}' AS name", .{at.path});
        if (introspection.isSchema(name)) return reserved(d);
        if (db.findCatalog(name)) |existing| {
            if (at.if_not_exists) return;
            return d.fail(.binding, "catalog \"{s}\" already exists", .{existing.name});
        }
        // An existing directory open already: a clearer message than the
        // lock's (which would name our own process).
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        if (std.Io.Dir.cwd().realPathFile(db.io, at.path, &buf)) |len| {
            const real = buf[0..len];
            if (db.main.directory) |dir| if (std.mem.eql(u8, dir.path, real)) {
                return d.failHint(.io, "\"{s}\" is the database's data directory", .{real}, "its tables are in the catalog scratchdb", .{});
            };
            for (db.attached.items) |c| if (c.directory) |dir| if (std.mem.eql(u8, dir.path, real)) {
                return d.fail(.io, "\"{s}\" is already attached as \"{s}\"", .{ real, c.name });
            };
        } else |_| {}
        const opened = try storage.Directory.open(gpa, db.io, at.path, &db.lists, d);
        const c = Catalog.attach(gpa, name, opened) catch |err| {
            opened.directory.close();
            opened.snapshot.release(gpa);
            return err;
        };
        db.attached.append(gpa, c) catch |err| {
            c.detach(gpa, db.writing(), false);
            c.release(gpa);
            return err;
        };
    }

    /// `DETACH` (design D7 of attach): a checkpoint, the directory closed,
    /// the name removed. Transactions holding the catalog keep reading it.
    fn detach(db: *Database, dt: sql.ast.Detach, d: *types.Diagnostic) error{ Sql, OutOfMemory }!void {
        const gpa = db.allocator();
        if (std.ascii.eqlIgnoreCase(dt.name.value, db.main.name)) {
            return d.fail(.binding, "the main catalog scratchdb cannot be detached", .{});
        }
        // The checkpoint must not change what running queries read
        // (design D3 of concurrent-queries); the list may change meanwhile.
        db.waitForQueries();
        for (db.attached.items, 0..) |c, i| {
            if (!std.ascii.eqlIgnoreCase(c.name, dt.name.value)) continue;
            _ = db.attached.orderedRemove(i);
            c.detach(gpa, db.writing(), true);
            c.release(gpa);
            return;
        }
        if (dt.if_exists) return;
        return noCatalog(d, dt.name.value);
    }

    /// Commits `tx` (design D5 of transactions, D7 of data-directory, D6
    /// of attach) into the one catalog it changed: with a data directory,
    /// its changes are written to the log first; then its snapshot becomes
    /// the catalog's current one. Under the lock; the caller frees `tx`
    /// afterwards.
    fn commit(db: *Database, tx: *Transaction, user: ?[]const u8, zone: Zone, d: *types.Diagnostic) error{ Sql, OutOfMemory }!void {
        const gpa = db.allocator();
        const p = tx.changedPart() orelse return;
        const cat = p.catalog;
        if (cat.detached) return d.failHint(.conflict, "catalog \"{s}\" was detached", .{cat.name}, "ATTACH it again and retry the transaction", .{});
        const current = try cat.snapshot(gpa);
        var c = try tx.commit(p, current, zone, d) orelse return;
        // Owners of new objects, entries of dropped ones (design D15 of
        // privileges-and-roles), in the commit's own record.
        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        const pairs = access_mod.commitPairs(arena.allocator(), cat, current, c.next, user) catch |err| {
            c.undo();
            return err;
        };
        if (cat.directory) |dir| {
            dir.commit(gpa, current, c.next, pairs, d) catch |err| {
                c.undo();
                return err;
            };
        } else access_mod.apply(gpa, &cat.memory_access, pairs) catch |err| {
            c.undo();
            return err;
        };
        const next = c.finish();
        current.release(gpa);
        cat.current = next;
        // Keys of the rows a load stored are not kept (design D5 of
        // keys-from-files).
        tx.afterCommit(next);
        const threshold = db.globals.checkpoint_threshold orelse db.defaults.checkpoint_threshold;
        // Put off while queries run (design D3 of concurrent-queries): a
        // later commit checkpoints.
        if (cat.directory) |dir| if (dir.log.end >= threshold and db.running == 0) cat.checkpointQuietly(gpa, db.writing());
    }
};

pub const Result = struct {
    arena: std.heap.ArenaAllocator,
    columns: []const Column,
    batches: []const Batch,
    row_count: usize,
    /// The zone `TIMESTAMP WITH TIME ZONE` values are shown in: the
    /// session's when the statement ran.
    time_zone: Zone = .utc,
    /// The rows a statement reports in its `count` column (`INSERT`,
    /// `CREATE TABLE ... AS`, `COPY`, `DELETE`, `UPDATE`, `MERGE`); null
    /// for every other statement (design D5 of
    /// flight-sql-prepared-statements).
    count: ?u64 = null,

    pub fn deinit(r: *Result) void {
        r.arena.deinit();
    }

    /// Visits rows in order: `next` returns false after the last row.
    pub const Rows = struct {
        result: *const Result,
        batch: usize = 0,
        row: u32 = 0,
        started: bool = false,

        pub fn next(it: *Rows) bool {
            if (it.started) it.row += 1;
            it.started = true;
            while (it.batch < it.result.batches.len and it.row >= it.result.batches[it.batch].len) {
                it.batch += 1;
                it.row = 0;
            }
            return it.batch < it.result.batches.len;
        }

        /// The value of column `c` in the current row.
        pub fn value(it: *const Rows, c: usize) Value {
            return it.result.batches[it.batch].columns[c].get(it.row);
        }
    };

    pub fn rows(r: *const Result) Rows {
        return .{ .result = r };
    }
};

pub const Failure = struct {
    arena: std.heap.ArenaAllocator,
    category: Category,
    message: []const u8,
    hint: ?[]const u8,

    pub fn deinit(f: *Failure) void {
        f.arena.deinit();
    }

    /// `Error [<category>]: <message>`, and the hint on its own line.
    pub fn format(f: *const Failure, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try w.print("Error [{s}]: {s}", .{ @tagName(f.category), f.message });
        if (f.hint) |h| try w.print("\nHint: {s}", .{h});
    }
};

pub const Outcome = union(enum) {
    result: Result,
    failure: Failure,

    pub fn deinit(o: *Outcome) void {
        switch (o.*) {
            .result => |*r| r.deinit(),
            .failure => |*f| f.deinit(),
        }
    }
};

pub const Statement = sql.split.Statement;

/// Splits a script into statements (see `sql.split`). Free with `gpa`.
pub fn splitScript(gpa: std.mem.Allocator, script: []const u8) error{OutOfMemory}![]Statement {
    return sql.split.split(gpa, script);
}

/// For the interactive shell: the offset just past the last complete
/// statement in `text` (see `sql.split.complete`), 0 if there is none.
pub fn completeScript(text: []const u8) usize {
    return sql.split.complete(text);
}

/// For the interactive shell's history file: whether `text` holds a
/// statement that carries a secret (see `sql.split.carriesSecret`).
pub fn carriesSecret(text: []const u8) bool {
    return sql.split.carriesSecret(text);
}

/// For the interactive shell's Tab: the completion context of a buffer
/// (see `sql.complete`).
pub const completion = sql.complete;
/// For the interactive shell's syntax highlighting: the colored spans of a
/// buffer.
pub const highlight = sql.highlight;

pub const Session = struct {
    db: *Database,
    /// The session's own values; `SET` changes them for the session's
    /// later statements.
    settings: settings.Settings,
    /// The open transaction (`BEGIN`), if any.
    transaction: ?*Transaction = null,
    /// The session's prepared statements (design D4 of
    /// statement-parameters), in the order they were prepared.
    prepared: std.ArrayList(*Prepared) = .empty,
    /// The stream an ingest's `INSERT` reads, while it runs (design D4 of
    /// bulk-ingest).
    ingest_stream: ?IngestStream = null,
    /// The user the session signed in as (owned; design D7 of
    /// users-and-sign-in); null for the local CLI.
    user: ?[]u8 = null,
    /// Set while Flight SQL's metadata binds an object only for its
    /// schema, never run: no privilege checks (design D18 of
    /// privileges-and-roles).
    unchecked: bool = false,
    /// The cancellation token of the statement `run` runs, in its arena
    /// (design D1 of statement-cancellation); null between statements.
    cancel: ?*exec.cancel.Cancel = null,
    /// While `EXPLAIN ANALYZE` runs its statement: the profile everything
    /// counts into (design D5 of explain).
    explain_profile: ?*exec.profile.Profile = null,
    /// The deadline of the Flight SQL call that runs the session's
    /// statements, on the awake clock; set by the server around them
    /// (design D1 of flight-sql-limits).
    call_deadline: ?std.Io.Clock.Timestamp = null,
    /// The session's entry in `Database.activity` (owned; design D1 of
    /// sessions-and-kill); null only when memory ran out for it.
    record: ?*activity_mod.SessionRecord = null,

    /// Whether `KILL SESSION` ended the session.
    pub fn killed(s: *const Session) bool {
        const r = s.record orelse return false;
        return r.killed.load(.acquire);
    }

    /// The zone the session uses: its own, else the database's.
    pub fn timeZone(s: *const Session) Zone {
        return s.db.view(&s.settings).timeZone();
    }

    /// Ends the session; an open transaction is rolled back.
    pub fn deinit(s: *Session) void {
        const db = s.db;
        db.lock.lockUncancelable(db.io);
        if (s.transaction) |tx| tx.rollback();
        db.lock.unlock(db.io);
        for (s.prepared.items) |p| p.destroy();
        s.prepared.deinit(db.allocator());
        if (s.user) |u| db.allocator().free(u);
        if (s.record) |r| db.activity.closeSession(db.accounting.unlimited(), db.io, r);
        _ = db.sessions.fetchSub(1, .monotonic);
        s.* = undefined;
    }

    /// Executes one statement. Only running out of memory while reporting a
    /// failure is returned as an error. Statements of one database that
    /// write run one at a time (design D6 of transactions); queries run at
    /// the same time as other statements (design D1 of concurrent-queries).
    pub fn execute(s: *Session, text: []const u8) error{OutOfMemory}!Outcome {
        var statement_arena = std.heap.ArenaAllocator.init(s.db.allocator());
        defer statement_arena.deinit();
        return s.run(text, &statement_arena, null, .statement);
    }

    /// Like `execute`, except that a query (`SELECT`, `VALUES`, `WITH`, a
    /// set operation, the `SHOW` lists) is only bound: it is returned as a
    /// `Query` to run later, reading the data as of now (design D2 of
    /// streamed-results). Every other statement runs as `execute` runs it.
    pub fn open(s: *Session, text: []const u8) error{OutOfMemory}!Opened {
        return s.openMode(text, .statement);
    }

    /// Like `open`, for the prepared statement `p` (one `prepare` made)
    /// with `values`, one per parameter (design D8 of
    /// flight-sql-prepared-statements).
    pub fn openPrepared(s: *Session, p: *const Prepared, values: []const ParameterValue) error{OutOfMemory}!Opened {
        return s.openMode("", .{ .prepared = .{ .p = p, .values = values } });
    }

    /// Runs the prepared statement `p` once per row of `rows` (each one
    /// value per parameter) and sums the rows they report (design D7 of
    /// flight-sql-prepared-statements): several rows run in one
    /// transaction when none is open, so a failing row leaves none of
    /// them.
    pub fn executeRows(s: *Session, p: *const Prepared, rows: []const []const ParameterValue) error{OutOfMemory}!RowsOutcome {
        const batch = rows.len > 1 and s.transaction == null;
        if (batch) {
            var begun = try s.execute("BEGIN");
            if (begun == .failure) return .{ .failure = begun.failure };
            begun.deinit();
        }
        var total: u64 = 0;
        for (rows) |row| {
            var statement_arena = std.heap.ArenaAllocator.init(s.db.allocator());
            defer statement_arena.deinit();
            const outcome = s.run("", &statement_arena, null, .{ .prepared = .{ .p = p, .values = row } }) catch |err| {
                if (batch) s.rollbackQuietly();
                return err;
            };
            switch (outcome) {
                .failure => |f| {
                    if (batch) s.rollbackQuietly();
                    return .{ .failure = f };
                },
                .result => |r| {
                    var result = r;
                    defer result.deinit();
                    total += result.count orelse 0;
                },
            }
        }
        if (batch) {
            var committed = try s.execute("COMMIT");
            if (committed == .failure) return .{ .failure = committed.failure };
            committed.deinit();
        }
        return .{ .count = total };
    }

    /// Loads the rows of `req` into its table (design D4 of bulk-ingest):
    /// one statement that creates, replaces or appends as the options say,
    /// in the open transaction if there is one. Returns the rows loaded.
    pub fn ingest(s: *Session, req: *const ingest_mod.Request) error{OutOfMemory}!RowsOutcome {
        var statement_arena = std.heap.ArenaAllocator.init(s.db.allocator());
        defer statement_arena.deinit();
        switch (try s.run("", &statement_arena, null, .{ .ingest = req })) {
            .failure => |f| return .{ .failure = f },
            .result => |r| {
                var result = r;
                defer result.deinit();
                return .{ .count = result.count orelse 0 };
            },
        }
    }

    /// Ends the open transaction without reporting anything.
    fn rollbackQuietly(s: *Session) void {
        const db = s.db;
        db.lock.lockUncancelable(db.io);
        defer db.lock.unlock(db.io);
        if (s.transaction) |tx| tx.rollback();
        s.transaction = null;
    }

    /// Whether `text` is a statement that returns rows: a query, `SHOW`,
    /// a `SHOW` list, `DESCRIBE`, or `EXECUTE` of a prepared query (design
    /// D6 of flight-sql-prepared-statements). Only parsed; a text that
    /// does not parse is no such statement.
    pub fn returnsRows(s: *const Session, text: []const u8) error{OutOfMemory}!bool {
        var arena = std.heap.ArenaAllocator.init(s.db.allocator());
        defer arena.deinit();
        var failure: sql.parser.Failure = .{};
        const statement = sql.parser.parse(arena.allocator(), text, &failure) catch |err| switch (err) {
            error.SyntaxError => return false,
            error.OutOfMemory => return error.OutOfMemory,
        };
        return switch (statement) {
            .query, .show, .show_list, .describe, .show_create, .explain => true,
            .execute => |ex| if (s.findPrepared(ex.name.value)) |i| s.prepared.items[i].columns != null else false,
            else => false,
        };
    }

    fn openMode(s: *Session, text: []const u8, mode: RunMode) error{OutOfMemory}!Opened {
        const db = s.db;
        const gpa = db.allocator();
        const q = try gpa.create(Query);
        q.* = .{ .db = db, .arena = .init(gpa), .buffer = .init(gpa, db.io, &db.draining) };
        // The plan points into the text (literals, spans for messages), so
        // the query keeps its own copy.
        const own_text = q.arena.allocator().dupe(u8, text) catch |err| {
            q.arena.deinit();
            gpa.destroy(q);
            return err;
        };
        var outcome = s.run(own_text, &q.arena, q, mode) catch |err| {
            q.arena.deinit();
            gpa.destroy(q);
            return err;
        };
        if (q.bound) {
            outcome.deinit();
            return .{ .query = q };
        }
        q.buffer.deinit();
        q.arena.deinit();
        gpa.destroy(q);
        return switch (outcome) {
            .result => |r| .{ .result = r },
            .failure => |f| .{ .failure = f },
        };
    }

    /// Prepares one statement, which may hold parameters, without a name
    /// and without keeping it (design D7 of statement-parameters): its
    /// parameter types and result columns. Free a prepared one with
    /// `Prepared.destroy`.
    pub fn prepare(s: *Session, text: []const u8) error{OutOfMemory}!PrepareOutcome {
        var statement_arena = std.heap.ArenaAllocator.init(s.db.allocator());
        defer statement_arena.deinit();
        switch (try s.run(text, &statement_arena, null, .anonymous)) {
            .failure => |f| return .{ .failure = f },
            .result => |r| {
                var result = r;
                result.deinit();
                // The anonymous one is the last.
                return .{ .prepared = s.prepared.pop().? };
            },
        }
    }

    /// The prepared statement `name`, matched ASCII case-insensitively.
    fn findPrepared(s: *const Session, name: []const u8) ?usize {
        for (s.prepared.items, 0..) |p, i| {
            if (std.ascii.eqlIgnoreCase(p.name, name)) return i;
        }
        return null;
    }

    /// Lists a new statement of the session in `Database.activity` with
    /// its token (design D1 of sessions-and-kill); end it with
    /// `Database.endStatement`.
    fn addStatement(s: *Session, text: []const u8, mode: RunMode, start: std.Io.Clock.Timestamp) error{OutOfMemory}!*activity_mod.StatementRecord {
        const db = s.db;
        const gpa = db.accounting.unlimited();
        if (s.record == null) s.record = try db.openRecord(s.user, null, .local);
        var buf: [256]u8 = undefined;
        const shown = switch (mode) {
            .statement, .anonymous => text,
            .prepared => |pv| pv.p.text,
            .ingest => |req| std.fmt.bufPrint(&buf, "bulk ingest into {s}", .{req.table}) catch "bulk ingest",
        };
        const record = try activity_mod.StatementRecord.create(gpa, s.record.?, shown, clock(db.io), .init(db.io, start, 0));
        db.activity.addStatement(gpa, db.io, record) catch |err| {
            record.destroy(gpa);
            return err;
        };
        return record;
    }

    fn run(s: *Session, text: []const u8, statement_arena: *std.heap.ArenaAllocator, pending: ?*Query, mode: RunMode) error{OutOfMemory}!Outcome {
        const db = s.db;
        const gpa = db.allocator();
        // The statement's time counts from here, waiting for the lock
        // included (design D5 of statement-cancellation).
        const start = exec.cancel.Cancel.now(db.io);
        // A session `KILL SESSION` ended runs nothing more (design D5 of
        // sessions-and-kill).
        if (s.killed()) {
            db.lock.lockUncancelable(db.io);
            defer db.lock.unlock(db.io);
            if (s.transaction) |tx| tx.rollback();
            s.transaction = null;
            return fail(gpa, .cancelled, "the session was ended by KILL", null);
        }
        const a = statement_arena.allocator();
        var d: types.Diagnostic = .{ .arena = a };
        // The statement's record with its token (design D1 of
        // statement-cancellation and of sessions-and-kill), listed before
        // the lock is taken, so a statement waiting for it is listed.
        // Beyond the memory limit, so a statement under a used up limit
        // still fails with the limit's message.
        const record = try s.addStatement(text, mode, start);
        // A bound query takes the record over and ends it with itself.
        defer if (pending == null or !pending.?.bound) db.endStatement(record);
        if (pending) |q| {
            q.record = record;
            record.buffer = &q.buffer;
        }
        const token = &record.token;
        s.cancel = token;
        defer s.cancel = null;
        // What the statement's thread allocates counts as its memory
        // (design D2 of sessions-and-kill).
        const prev = exec.cancel.adopt(token);
        defer exec.cancel.current = prev;
        db.lock.lockUncancelable(db.io);
        defer db.lock.unlock(db.io);
        defer if (s.record) |r| r.in_transaction.store(s.transaction != null, .monotonic);
        token.setTimeout(start, db.view(&s.settings).statementTimeout());
        token.call_deadline = s.call_deadline;

        var result: Result = .{ .arena = .init(gpa), .columns = &.{}, .batches = &.{}, .row_count = 0, .time_zone = s.timeZone() };
        var ok = false;
        defer if (!ok) result.deinit();

        // Refusals of other sessions' statements count too while this one
        // runs; an out-of-memory failure beside them is taken for the
        // limit's (design D4 of concurrent-queries).
        const refusals = db.accounting.refusals.load(.monotonic);
        runStatement(s, a, text, &d, &result, pending, mode) catch |err| switch (err) {
            error.Sql => return fail(gpa, d.category, d.message, d.hint) catch |e| {
                if (limitedSince(&db.accounting, refusals)) return limitFailure(gpa);
                return e;
            },
            // Reporting must not allocate: memory has just run out.
            error.OutOfMemory => {
                if (limitedSince(&db.accounting, refusals)) return limitFailure(gpa);
                return .{ .failure = .{ .arena = .init(gpa), .category = .resources, .message = "out of memory", .hint = null } };
            },
        };
        ok = true;
        return .{ .result = result };
    }
};

/// How `Session.run` reads its text: as a statement, as a statement to
/// prepare without a name (`Session.prepare`), or (no text) a prepared
/// statement with values (`Session.openPrepared`, `executeRows`).
const RunMode = union(enum) {
    statement,
    anonymous,
    prepared: struct { p: *const Prepared, values: []const ParameterValue },
    /// No text: a bulk ingest (`Session.ingest`).
    ingest: *const ingest_mod.Request,
};

/// The stream table of an ingest as `Held.find` returns it.
const IngestStream = struct {
    version: *exec.table.Version,
    columns: []const plan.binder.StoredColumn,
    defaults: []const ?[]const u8,
};

/// A parameter value given as a typed constant (Flight SQL binding,
/// design D2 of flight-sql-prepared-statements); `untyped` text is read
/// like a quoted literal.
pub const ParameterValue = struct {
    type: SqlType,
    value: Value,
    untyped: bool = false,
};

/// What `Session.executeRows` gives.
pub const RowsOutcome = union(enum) {
    count: u64,
    failure: Failure,
};

/// A prepared statement (design D4 of statement-parameters): everything
/// in its own arena.
pub const Prepared = struct {
    arena: std.heap.ArenaAllocator,
    /// As written; empty for one `Session.prepare` made.
    name: []const u8,
    /// The statement's text.
    text: []const u8,
    /// One per parameter.
    types: []const SqlType,
    /// A query's result columns; null for other statements.
    columns: ?[]const Column,

    pub fn destroy(p: *Prepared) void {
        var arena = p.arena;
        arena.deinit();
    }
};

/// What `Session.prepare` gives.
pub const PrepareOutcome = union(enum) {
    prepared: *Prepared,
    failure: Failure,
};

/// What `Session.open` gives.
pub const Opened = union(enum) {
    /// A statement that is no query, run to its end.
    result: Result,
    failure: Failure,
    /// A query bound, to run with `Query.stream`; end it with `deinit`.
    query: *Query,
};

/// A query bound by `Session.open` and run later, its batches pushed into
/// a bounded buffer for a consumer (design D2, D3 of streamed-results). It
/// needs nothing of its session after binding: it owns the statement's
/// arena (with a copy of its text, which the plan points into), the tables
/// it holds and, without an open transaction, the statement's own
/// transaction.
pub const Query = struct {
    db: *Database,
    /// The statement's arena: the plan and what binding made.
    arena: std.heap.ArenaAllocator,
    buffer: stream_mod.Buffer,
    bound: bool = false,
    held: Held = undefined,
    /// The statement's own transaction (autocommit); never committed, as
    /// a query changes nothing.
    own: ?*Transaction = null,
    plan: plan.bound.Plan = undefined,
    exec_env: exec.pipeline.Env = undefined,
    columns: []const Column = &.{},
    time_zone: Zone = .utc,
    future: ?std.Io.Future(void) = null,
    started: bool = false,
    /// The statement's entry in `Database.activity`, with its token;
    /// ended by `deinit` (design D1 of sessions-and-kill).
    record: ?*activity_mod.StatementRecord = null,

    /// Starts the query on a task of its own; `next` takes its batches.
    /// Without a task to be had, it runs here first with no bound on the
    /// buffer.
    pub fn stream(q: *Query) void {
        std.debug.assert(!q.started);
        q.started = true;
        if (q.record) |r| r.unstarted.store(false, .monotonic);
        q.buffer.full_hook = if (q.db.test_stream_full) |h| .{ .ctx = h.ctx, .run = h.run } else null;
        q.future = q.db.io.concurrent(produce, .{q}) catch blk: {
            q.buffer.limit = std.math.maxInt(usize);
            produce(q);
            break :blk null;
        };
    }

    /// Stops the query at `deadline` (a call's, design D1 of
    /// flight-sql-limits); before `stream`.
    pub fn limitTo(q: *Query, deadline: ?std.Io.Clock.Timestamp) void {
        std.debug.assert(!q.started);
        if (q.record) |r| r.token.call_deadline = deadline;
    }

    /// Its client gave it up (`CancelFlightInfo`, design D2 of
    /// flight-sql-limits): it stops at its next check; any thread.
    pub fn cancelByClient(q: *Query) void {
        if (q.record) |r| {
            r.token.request(.client);
            q.buffer.wake();
        }
    }

    /// The next batch, then the end or the failure (after every batch).
    pub fn next(q: *Query) stream_mod.Next {
        return q.buffer.next();
    }

    /// Stops a running query and releases everything; any thread.
    pub fn deinit(q: *Query) void {
        const db = q.db;
        const gpa = db.allocator();
        if (q.started) {
            q.buffer.cancel();
            if (q.future) |*f| f.await(db.io);
        }
        db.lock.lockUncancelable(db.io);
        q.held.release();
        if (q.own) |tx| tx.rollback();
        db.lock.unlock(db.io);
        // Before the buffer it points to.
        if (q.record) |r| db.endStatement(r);
        q.buffer.deinit();
        q.arena.deinit();
        gpa.destroy(q);
    }

    fn produce(q: *Query) void {
        const db = q.db;
        const gpa = db.allocator();
        const prev = exec.cancel.adopt(q.exec_env.cancel);
        defer exec.cancel.current = prev;
        const failure = q.runPipeline() catch |err| switch (err) {
            // Reporting must not allocate: memory has just run out.
            error.OutOfMemory => limitFailure(gpa).failure,
        };
        q.buffer.finish(failure);
    }

    fn runPipeline(q: *Query) error{OutOfMemory}!?Failure {
        const db = q.db;
        const gpa = db.allocator();
        var d: types.Diagnostic = .{ .arena = q.arena.allocator() };
        var sink: ChunkSink = .{ .q = q };
        const refusals = db.accounting.refusals.load(.monotonic);
        db.addStream(&q.buffer) catch {
            if (limitedSince(&db.accounting, refusals)) return limitFailure(gpa).failure;
            return .{ .arena = .init(gpa), .category = .resources, .message = "out of memory", .hint = null };
        };
        defer db.removeStream(&q.buffer);
        db.lock.lockUncancelable(db.io);
        // Outside the lock while the pipeline runs, as `runInTransaction`
        // runs queries (design D2 of concurrent-queries).
        db.leave();
        const ran = exec.pipeline.run(gpa, q.exec_env, &q.plan, &d, sink.asSink());
        db.enter();
        db.lock.unlock(db.io);
        ran catch |err| switch (err) {
            error.Sql => {
                const o = fail(gpa, d.category, d.message, d.hint) catch |e| {
                    if (limitedSince(&db.accounting, refusals)) return limitFailure(gpa).failure;
                    return e;
                };
                return o.failure;
            },
            error.OutOfMemory => {
                if (limitedSince(&db.accounting, refusals)) return limitFailure(gpa).failure;
                return .{ .arena = .init(gpa), .category = .resources, .message = "out of memory", .hint = null };
            },
        };
        return null;
    }
};

/// Copies each pushed batch into a chunk of a query's buffer.
const ChunkSink = struct {
    q: *Query,

    fn asSink(s: *ChunkSink) exec.pipeline.Sink {
        return .{ .ctx = s, .push = push };
    }

    fn push(ctx: *anyopaque, batch: *const Batch) exec.pipeline.Error!exec.pipeline.Flow {
        const s: *ChunkSink = @ptrCast(@alignCast(ctx));
        const gpa = s.q.db.allocator();
        if (s.q.buffer.isCancelled()) return .stop;
        const c = try stream_mod.Chunk.create(gpa);
        c.batch = copyBatch(c.arena.allocator(), s.q.columns, batch) catch |err| {
            c.destroy(gpa);
            return err;
        };
        return if (try s.q.buffer.put(c)) .more else .stop;
    }
};

/// Whether the memory limit refused an allocation since `before`.
fn limitedSince(acc: *const AccountingAllocator, before: u64) bool {
    return acc.refusals.load(.monotonic) != before;
}

/// Spilling (design D7 of sort-spills): with a limit and a temporary
/// directory that is not `''`.
fn spillOf(db: *Database, a: std.mem.Allocator, own: *const settings.Settings) error{OutOfMemory}!?exec.spill.Spill {
    if (db.accounting.limit.load(.monotonic) == AccountingAllocator.no_limit) return null;
    // A copy: `SET GLOBAL temp_directory` frees the database's while the
    // statement may run outside the lock (design D2 of concurrent-queries).
    const dir = try a.dupe(u8, try db.view(own).tempDirectory(a));
    if (dir.len == 0) return null;
    const cap: exec.spill.Cap = switch (db.view(own).maxTempDirectorySize()) {
        .bytes => |n| .{ .bytes = n },
        .percent => |p| .{ .percent = p },
    };
    return .{ .dir = dir, .gauge = .{ .ctx = db, .available = Database.available, .refused = Database.refused }, .usage = &db.temp_bytes, .cap = cap };
}

/// The memory limit refused an allocation (design D2 of memory-limit):
/// static texts, since nothing may be allocated.
fn limitFailure(gpa: std.mem.Allocator) Outcome {
    return .{ .failure = .{
        .arena = .init(gpa),
        .category = .resources,
        .message = "memory limit exceeded",
        .hint = "SET GLOBAL memory_limit raises it; SELECT * FROM scratchdb_memory() shows what uses memory",
    } };
}

fn fail(gpa: std.mem.Allocator, category: Category, message: []const u8, hint: ?[]const u8) error{OutOfMemory}!Outcome {
    var f: Failure = .{ .arena = .init(gpa), .category = category, .message = undefined, .hint = null };
    errdefer f.arena.deinit();
    const a = f.arena.allocator();
    f.message = try a.dupe(u8, message);
    if (hint) |h| f.hint = try a.dupe(u8, h);
    return .{ .failure = f };
}

/// With `pending`, a query is bound into it instead of running (design D2
/// of streamed-results).
fn runStatement(s: *Session, a: std.mem.Allocator, text: []const u8, d: *types.Diagnostic, result: *Result, pending: ?*Query, mode: RunMode) error{ Sql, OutOfMemory }!void {
    const db = s.db;
    var failure: sql.parser.Failure = .{};
    // Parsed beyond the memory limit (its memory is bounded by the text),
    // so that `SET GLOBAL memory_limit` can raise a limit that is used up
    // (design D7 of memory-limit).
    const limit = db.accounting.suspendLimit();
    const parsed: sql.parser.Error!sql.ast.Statement = switch (mode) {
        .statement => sql.parser.parse(a, text, &failure),
        // A statement to prepare under no name (design D7 of
        // statement-parameters).
        .anonymous => if (sql.parser.parsePrepared(a, text, &failure)) |pp| blk: {
            const inner = try a.create(sql.ast.Statement);
            inner.* = pp.statement;
            break :blk .{ .prepare = .{
                .name = .{ .value = "", .quoted = true, .span = .{ .start = 0, .end = 0 } },
                .types = &.{},
                .statement = inner,
                .statement_span = .{ .start = 0, .end = @intCast(text.len) },
                .parameters = pp.parameters,
            } };
        } else |err| err,
        .prepared => |run| {
            db.accounting.resumeLimit(limit);
            return runPreparedValues(s, a, run.p, run.values, d, result, pending);
        },
        .ingest => |req| {
            db.accounting.resumeLimit(limit);
            return runIngest(s, a, req, d, result);
        },
    };
    db.accounting.resumeLimit(limit);
    const statement = parsed catch |err| switch (err) {
        error.SyntaxError => return if (failure.hint) |h|
            d.failHint(.syntax, "{s}", .{failure.message}, "{s}", .{h})
        else
            d.fail(.syntax, "{s}", .{failure.message}),
        error.OutOfMemory => return error.OutOfMemory,
    };
    return runParsed(s, a, text, statement, null, d, result, pending);
}

/// Runs a parsed statement; `params` are the parameters of a prepared
/// statement `EXECUTE` runs (design D6 of statement-parameters).
/// `KILL QUERY id` or `KILL SESSION id` (sql-admin spec, "Stopping
/// statements and sessions"; design D5 of sessions-and-kill): an id the
/// user does not see is unknown.
fn killStatement(s: *Session, rights: access_mod.Rights, k: sql.ast.Kill, d: *types.Diagnostic) error{ Sql, OutOfMemory }!void {
    const db = s.db;
    const viewer: activity_mod.Viewer = .{ .admin = rights.admin, .user = s.user, .own = s.record };
    const target: activity_mod.Target = switch (k.target) {
        .query => .query,
        .session => .session,
    };
    switch (db.activity.kill(db.io, target, k.id, viewer)) {
        .done => {},
        .unknown => return switch (k.target) {
            .query => d.failHint(.execution, "no running statement has id {d}", .{k.id}, "information_schema.queries lists the running statements you may stop", .{}),
            .session => d.failHint(.execution, "no open session has id {d}", .{k.id}, "information_schema.sessions lists the sessions you may end", .{}),
        },
        .own_session => return d.failHint(.execution, "KILL SESSION cannot end the session it runs in", .{}, "close the connection to end it; KILL QUERY stops one of its statements", .{}),
    }
}

fn runParsed(s: *Session, a: std.mem.Allocator, text: []const u8, statement: sql.ast.Statement, params: ?*plan.binder.Env.Parameters, d: *types.Diagnostic, result: *Result, pending: ?*Query) error{ Sql, OutOfMemory }!void {
    const db = s.db;
    const gpa = db.allocator();
    const io = db.io;
    // What the session's user may do (design D6, D17 of
    // privileges-and-roles).
    const rights = try access_mod.rightsOf(db, a, s.user);
    switch (statement) {
        .load => try access_mod.requireAdmin(rights, "LOAD", d),
        .checkpoint => try access_mod.requireAdmin(rights, "CHECKPOINT", d),
        .attach => try access_mod.requireAdmin(rights, "ATTACH", d),
        .detach => try access_mod.requireAdmin(rights, "DETACH", d),
        .set => |set| if (set.global) try access_mod.requireAdmin(rights, "SET GLOBAL", d),
        .reset => |r| if (r.global) try access_mod.requireAdmin(rights, "RESET GLOBAL", d),
        else => {},
    }
    switch (statement) {
        // The session's, not the catalog's (design D4 of
        // statement-parameters).
        .deallocate => |da| return deallocate(s, da, d),
        .execute => |ex| return executePrepared(s, a, text, ex, d, result, pending),
        .transaction => |t| return transactionStatement(s, t, d),
        // Not part of transactions (design D8 of transactions); a result
        // without columns and rows.
        .load => |l| {
            // Before the file is touched (server spec, "Extensions are not
            // loaded by the server"; design D11 of flight-sql-server).
            if (db.serving != null) return d.failHint(.binding, "LOAD is not allowed on the server (scratchdb serve)", .{}, "extensions can be loaded only in the CLI until allow_extension_loading exists", .{});
            return db.extensions.load(gpa, io, l.path, d);
        },
        .checkpoint => |c| return db.checkpoint(c, d),
        // Outside transactions, durable at once (design D3 of
        // users-and-sign-in).
        .create_user => |cu| return users_mod.create(db, rights, cu, d),
        .alter_user => |au| return users_mod.alter(db, rights, au, d),
        .drop_user => |du| return users_mod.drop(db, rights, du, s.user, d),
        // Outside transactions too, seeing the committed catalogs (design
        // D12 of privileges-and-roles).
        .create_role => |cr| return access_mod.createRole(db, a, rights, cr, d),
        .drop_role => |dr| return access_mod.dropRole(db, a, rights, dr, d),
        .grant => |g| return grantStatement(db, a, rights, g, d),
        // Outside transactions, at once (design D5 of sessions-and-kill).
        .kill => |k| return killStatement(s, rights, k, d),
        .attach => |at| return db.attach(at, d),
        .detach => |dt| return db.detach(dt, d),
        // With the limit lifted, so that raising it works with no memory
        // left (design D7 of memory-limit).
        .set => |set| {
            _ = db.accounting.suspendLimit();
            defer db.applyMemoryLimit();
            if (try settings.set(a, db.parsing(), &s.settings, set, d)) |change| return db.changeGlobal(change, d) else return;
        },
        .reset => |r| {
            _ = db.accounting.suspendLimit();
            defer db.applyMemoryLimit();
            if (try settings.reset(&s.settings, r, d)) |change| return db.changeGlobal(change, d) else return;
        },
        .show => |show| return showSetting(s, show.name, d, result),
        else => {},
    }
    // Outside a transaction, the statement is one of its own (autocommit,
    // design D2 of transactions).
    const own = s.transaction == null;
    const tx = s.transaction orelse try Transaction.begin(gpa, &db.main, clock(io));
    // A bound query keeps its own transaction until it ends (it changes
    // nothing, so it is never committed).
    defer if (own and !(pending != null and pending.?.bound)) tx.rollback();
    // A failed statement undoes only itself.
    const mark = try tx.mark();
    runInTransaction(s, tx, a, text, statement, params, d, result, pending) catch |err| {
        tx.restore(mark);
        return err;
    };
    tx.forget(mark);
    if (pending) |q| if (q.bound) {
        if (own) q.own = tx;
        return;
    };
    if (own) try db.commit(tx, s.user, s.timeZone(), d);
}

/// A bulk ingest as one statement (design D4 of bulk-ingest): its own
/// transaction without an open one, else a part of it.
fn runIngest(s: *Session, a: std.mem.Allocator, req: *const ingest_mod.Request, d: *types.Diagnostic, result: *Result) error{ Sql, OutOfMemory }!void {
    const db = s.db;
    const gpa = db.allocator();
    if (req.table.len == 0) return d.fail(.binding, "the table name is empty", .{});
    if (req.columns.len == 0) return d.fail(.binding, "the stream has no fields: a table needs at least one column", .{});
    for (req.columns, 1..) |c, i| {
        if (c.name.len == 0) return d.fail(.binding, "field {d} of the stream has no name: every column needs one", .{i});
    }
    const own = s.transaction == null;
    const tx = s.transaction orelse try Transaction.begin(gpa, &db.main, clock(db.io));
    defer if (own) tx.rollback();
    const mark = try tx.mark();
    ingestInTransaction(s, tx, a, req, d, result) catch |err| {
        tx.restore(mark);
        return err;
    };
    tx.forget(mark);
    if (own) try db.commit(tx, s.user, s.timeZone(), d);
}

fn ingestInTransaction(s: *Session, tx: *Transaction, a: std.mem.Allocator, req: *const ingest_mod.Request, d: *types.Diagnostic, result: *Result) error{ Sql, OutOfMemory }!void {
    const db = s.db;
    const gpa = db.allocator();
    const target: ingest_mod.Target = .{
        .catalog = nonEmpty(req.catalog) orelse catalog.catalog_name,
        .schema = nonEmpty(req.schema) orelse catalog.default_schema,
        .table = req.table,
    };
    // The rows first: running out of memory leaves nothing to undo.
    const column_types = try a.alloc(SqlType, req.columns.len);
    const stored = try a.alloc(plan.binder.StoredColumn, req.columns.len);
    const defaults = try a.alloc(?[]const u8, req.columns.len);
    for (column_types, stored, defaults, req.columns) |*t, *o, *def, c| {
        t.* = c.type;
        o.* = .{ .name = c.name, .type = c.type, .not_null = false };
        def.* = null;
    }
    const version = try ingest_mod.buildStream(gpa, column_types, req.batches);
    defer version.release(gpa);

    const exists = switch (try resolveName(db, tx, .{ .catalog = target.catalog, .schema = target.schema, .name = target.table })) {
        .found => |f| f.schema.find(target.table) != null,
        else => false,
    };
    var drop = false;
    var create = false;
    if (exists) switch (req.if_exists) {
        // `CREATE TABLE` fails with the message of what is there.
        .fail => create = true,
        .append => {},
        .replace => {
            drop = true;
            create = true;
        },
    } else if (req.if_missing == .create) create = true;
    if (drop) try ingestStatement(s, tx, a, try std.fmt.allocPrint(a, "DROP TABLE {f}", .{target}), d, null);
    if (create) try ingestStatement(s, tx, a, try ingest_mod.createText(a, target, req.columns), d, null);
    if (exists and req.if_exists == .fail) return d.fail(.binding, "table {f} already exists", .{ingest_mod.quoted(target.table)});
    s.ingest_stream = .{ .version = version, .columns = stored, .defaults = defaults };
    defer s.ingest_stream = null;
    try ingestStatement(s, tx, a, try ingest_mod.insertText(a, target, req.columns), d, result);
}

/// Runs one statement an ingest generated in `tx`; its result goes to
/// `result`, if given.
fn ingestStatement(s: *Session, tx: *Transaction, a: std.mem.Allocator, text: []const u8, d: *types.Diagnostic, result: ?*Result) error{ Sql, OutOfMemory }!void {
    var failure: sql.parser.Failure = .{};
    const statement = sql.parser.parse(a, text, &failure) catch |err| switch (err) {
        error.SyntaxError => return d.fail(.internal, "the ingest's statement does not parse: {s}: {s}", .{ failure.message, text }),
        error.OutOfMemory => return error.OutOfMemory,
    };
    var scratch: Result = .{ .arena = .init(s.db.allocator()), .columns = &.{}, .batches = &.{}, .row_count = 0 };
    defer scratch.deinit();
    return runInTransaction(s, tx, a, text, statement, null, d, result orelse &scratch, null);
}

fn nonEmpty(name: ?[]const u8) ?[]const u8 {
    const n = name orelse return null;
    return if (n.len == 0) null else n;
}

/// The real clock in microseconds.
fn clock(io: std.Io) i64 {
    return @intCast(@divFloor(std.Io.Clock.real.now(io).nanoseconds, 1000));
}

/// `BEGIN`, `COMMIT`, `ROLLBACK` and the rejected forms (design D8 of
/// transactions).
fn transactionStatement(s: *Session, t: sql.ast.Transaction, d: *types.Diagnostic) error{ Sql, OutOfMemory }!void {
    const db = s.db;
    switch (t.kind) {
        .begin => {
            if (s.transaction != null) return d.failHint(.execution, "a transaction is already open", .{}, "COMMIT or ROLLBACK it first", .{});
            // The snapshot and the clock are taken at BEGIN (design D3, D7).
            s.transaction = try Transaction.begin(db.allocator(), &db.main, clock(db.io));
        },
        .commit, .rollback => {
            const tx = s.transaction orelse return d.failHint(.execution, "no transaction is open", .{}, "BEGIN starts one", .{});
            // Afterwards the session is outside a transaction, also when
            // the commit fails.
            defer {
                tx.rollback();
                s.transaction = null;
            }
            if (t.kind == .commit) try db.commit(tx, s.user, s.timeZone(), d);
        },
        .unsupported => {
            if (std.mem.eql(u8, t.what, "transaction options")) {
                return d.fail(.binding, "transaction options are not supported: every transaction runs with snapshot isolation", .{});
            }
            return d.fail(.binding, "{s} is not supported: a transaction commits or rolls back as a whole", .{t.what});
        },
    }
}

/// Runs a statement that reads or changes the catalog in `tx`.
fn runInTransaction(s: *Session, tx: *Transaction, a: std.mem.Allocator, text: []const u8, statement: sql.ast.Statement, params: ?*plan.binder.Env.Parameters, d: *types.Diagnostic, result: *Result, pending: ?*Query) error{ Sql, OutOfMemory }!void {
    const db = s.db;
    const gpa = db.allocator();
    const io = db.io;
    // A statement that waited past its deadline for the lock fails here
    // (design D5 of statement-cancellation).
    if (s.cancel) |c| try c.check(d);
    const rights = try access_mod.rightsOf(db, a, s.user);
    switch (statement) {
        // Run against the catalog without binding (design D6 of
        // schemas-and-views).
        .drop_table => |dt| return dropObject(db, tx, rights, dt.name, dt.if_exists, .table, d),
        .drop_view => |dv| return dropObject(db, tx, rights, dv.name, dv.if_exists, .view, d),
        .create_schema => |cs| return createSchema(db, tx, rights, cs, d),
        .drop_schema => |ds| return dropSchema(db, tx, rights, ds, d),
        .show_list => |sl| return showList(s, tx, a, sl.kind, d, result, pending),
        .show_grants => |sg| return showGrants(s, tx, a, sg, d, result, pending),
        else => {},
    }
    // The tables the statement reads, held until it ends (design D2 of
    // in-memory-tables), also after a failure.
    var held: Held = .{ .gpa = gpa, .db = db, .tx = tx, .arena = a, .own = &s.settings, .prepared = s.prepared.items, .stream = s.ingest_stream, .rights = rights, .user = s.user };
    defer if (!(pending != null and pending.?.bound)) held.release();
    // The transaction's start and the session's zone (design D5 of
    // time-zones, D7 of transactions): one instant and one zone for every
    // part of the statement.
    const env: plan.binder.Env = .{
        .io = io,
        .functions = &db.extensions.registry,
        .types = &db.types,
        .time_zone = s.timeZone(),
        .zones = &db.zones,
        .lists = &db.lists,
        .now = tx.now,
        .user = s.user,
        .settings = .{ .ctx = s, .value = settingValue },
        .tables = .{ .ctx = &held, .find = Held.find },
        .version = build_options.version,
        .memory = .{ .ctx = db, .read = Database.readMemory, .cache = Database.cacheRows, .cache_stats = Database.cacheStats },
        .parameters = params,
        // Checked only for a signed-in user who is no admin (design D16 of
        // privileges-and-roles).
        .access = if (rights.admin or s.unchecked) null else .{ .ctx = &held, .allowed = Held.accessAllowed, .files = Held.accessFiles },
    };
    held.env = &env;
    var exec_env: exec.pipeline.Env = .{ .io = io, .time_zone = s.timeZone(), .zones = &db.zones, .brotli = &db.brotli, .spill = try spillOf(db, a, &s.settings), .cache = db.cacheFor(), .threads = db.view(&s.settings).threads(), .morsel_rows = db.morsel_rows, .gauge = db.gauge(), .cancel = s.cancel };
    // Under `EXPLAIN ANALYZE`, what runs counts into its profile (design
    // D5 of explain).
    if (s.explain_profile) |pr| {
        exec_env.profile = pr;
        if (exec_env.spill) |*sp| sp.written = &pr.written;
    }
    switch (statement) {
        .explain => |ex| return explainStatement(s, tx, a, env, exec_env, text, ex, params, d, result),
        .create_table => |ct| return createTable(db, tx, rights, a, env, exec_env, text, ct, d, result),
        .alter_table => |at| return alterTable(db, tx, rights, a, env, exec_env, text, at, d),
        .show_create => |sc| return showCreate(a, env, sc, d, result),
        .create_view => |cv| return createView(db, tx, rights, a, env, text, cv, d),
        .insert => |ins| {
            const ip = try plan.binder.bindInsert(a, env, text, ins, d);
            const part = tx.partNamed(ip.table.catalog) orelse return d.fail(.internal, "catalog \"{s}\" vanished", .{ip.table.catalog});
            try tx.writable(part, d);
            const schema = part.work.schema(ip.table.schema) orelse return d.fail(.internal, "schema \"{s}\" vanished", .{ip.table.schema});
            const e = schema.findTable(ip.table.name) orelse return d.fail(.internal, "table \"{s}\" vanished", .{ip.table.name});
            if (ip.upsert) |*up| return countResult(result, try upsertRows(tx, part, schema.id, e, exec_env, &up.plan, .upsert, up.key, d));
            return countResult(result, try insertRows(tx, part, schema.id, e, exec_env, &ip.plan, ip.skip, d));
        },
        .delete => |del| return changeStatement(tx, try plan.binder.bindDelete(a, env, text, del, d), .delete, exec_env, d, result),
        .update => |up| return changeStatement(tx, try plan.binder.bindUpdate(a, env, text, up, d), .update, exec_env, d, result),
        .merge => |m| {
            const mp = try plan.binder.bindMerge(a, env, text, m, d);
            const part = tx.partNamed(mp.table.catalog) orelse return d.fail(.internal, "catalog \"{s}\" vanished", .{mp.table.catalog});
            try tx.writable(part, d);
            const schema = part.work.schema(mp.table.schema) orelse return d.fail(.internal, "schema \"{s}\" vanished", .{mp.table.schema});
            const e = schema.findTable(mp.table.name) orelse return d.fail(.internal, "table \"{s}\" vanished", .{mp.table.name});
            return countResult(result, try upsertRows(tx, part, schema.id, e, exec_env, &mp.plan, .merge, 0, d));
        },
        .copy => |c| return countResult(result, try copyTo(db, a, gpa, env, exec_env, text, c, d)),
        .describe => |ds| return describe(a, env, text, ds, d, result),
        .prepare => |pr| return prepareStatement(s, a, env, text, pr, d),
        else => {},
    }
    const p = try plan.binder.bind(a, env, text, statement, d);
    if (pending) |q| {
        // Run later, outside this statement (design D2 of
        // streamed-results).
        const columns = try a.alloc(Column, p.query.columns.len);
        for (columns, p.query.columns) |*c, src| c.* = .{ .name = src.name, .type = src.type };
        held.env = null;
        q.held = held;
        q.plan = p;
        q.exec_env = exec_env;
        // Waiting for its consumer ends at the deadline (design D5 of
        // statement-cancellation).
        q.buffer.token = exec_env.cancel;
        q.columns = columns;
        q.time_zone = s.timeZone();
        q.bound = true;
        if (q.record) |r| r.unstarted.store(true, .monotonic);
        return;
    }
    const ra = result.arena.allocator();
    const columns = try ra.alloc(Column, p.query.columns.len);
    for (columns, p.query.columns) |*c, src| c.* = .{ .name = try ra.dupe(u8, src.name), .type = src.type };
    result.columns = columns;

    var sink: ResultSink = .{ .result = result };
    // Outside the lock (design D1, D2 of concurrent-queries); taken again
    // before the held tables are released.
    db.leave();
    defer db.enter();
    try exec.pipeline.run(gpa, exec_env, &p, d, sink.asSink());
    result.batches = sink.batches.items;
}

/// `EXPLAIN` (design D5 of explain): the statement bound and its plan
/// written; under `ANALYZE` run first, with every operator counting into a
/// profile, a query's rows counted and dropped, a write done for real.
fn explainStatement(s: *Session, tx: *Transaction, a: std.mem.Allocator, env: plan.binder.Env, exec_env: exec.pipeline.Env, text: []const u8, ex: sql.ast.Explain, params: ?*plan.binder.Env.Parameters, d: *types.Diagnostic, result: *Result) error{ Sql, OutOfMemory }!void {
    const db = s.db;
    const gpa = db.allocator();
    const inner = ex.statement.*;
    // The plan as bound now, and the row a write starts with.
    var top: ?exec.explain.Top = null;
    const bound_plan: plan.bound.Plan = switch (inner) {
        .query => try plan.binder.bind(a, env, text, inner, d),
        .insert => |ins| blk: {
            const ip = try plan.binder.bindInsert(a, env, text, ins, d);
            var details: std.ArrayList(exec.explain.Detail) = .empty;
            try details.append(a, .{ .key = "table", .value = try tableName(a, ip.table) });
            if (ip.upsert == null and ip.skip.len > 0) try details.append(a, .{ .key = "on conflict do nothing" });
            top = .{ .name = if (ip.upsert != null) "upsert" else "insert", .details = details.items };
            break :blk if (ip.upsert) |up| up.plan else ip.plan;
        },
        .delete => |del| blk: {
            const dp = try plan.binder.bindDelete(a, env, text, del, d);
            top = .{ .name = "delete", .details = try tableDetail(a, dp.table) };
            break :blk dp.plan;
        },
        .update => |up| blk: {
            const dp = try plan.binder.bindUpdate(a, env, text, up, d);
            top = .{ .name = "update", .details = try tableDetail(a, dp.table) };
            break :blk dp.plan;
        },
        .merge => |m| blk: {
            const mp = try plan.binder.bindMerge(a, env, text, m, d);
            top = .{ .name = "merge", .details = try tableDetail(a, mp.table) };
            break :blk mp.plan;
        },
        .create_table => |ct| blk: {
            const def = try plan.binder.bindCreateTable(a, env, text, ct, d);
            const p = def.plan orelse return explainRefused(d);
            const details = try a.alloc(exec.explain.Detail, 1);
            details[0] = .{ .key = "table", .value = def.name };
            top = .{ .name = "create table", .details = details };
            break :blk p;
        },
        .copy => |c| blk: {
            const cp = try plan.binder.bindCopy(a, env, text, c, d);
            const details = try a.alloc(exec.explain.Detail, 2);
            details[0] = .{ .key = "file", .value = cp.path };
            details[1] = .{ .key = "format", .value = @tagName(cp.format) };
            top = .{ .name = "copy", .details = details };
            break :blk cp.plan;
        },
        else => return explainRefused(d),
    };

    var how: exec.explain.How = .{ .gpa = gpa, .threads = exec_env.threads, .morsel_rows = exec_env.morsel_rows, .tz = .{ .zone = exec_env.time_zone, .zones = exec_env.zones } };
    var analyze: ?exec.explain.Analyze = null;
    var profile: exec.profile.Profile = .init(gpa, db.io);
    defer profile.deinit();
    var shown = &bound_plan;
    if (ex.analyze) {
        const started = profile.now();
        var rows: u64 = 0;
        const was = s.explain_profile;
        s.explain_profile = &profile;
        defer s.explain_profile = was;
        if (inner == .query) {
            var run_env = exec_env;
            run_env.profile = &profile;
            if (run_env.spill) |*sp| sp.written = &profile.written;
            var counting: CountingSink = .{};
            db.leave();
            defer db.enter();
            try exec.pipeline.run(gpa, run_env, &bound_plan, d, counting.asSink());
            rows = counting.rows;
        } else {
            var scratch: Result = .{ .arena = .init(gpa), .columns = &.{}, .batches = &.{}, .row_count = 0 };
            defer scratch.deinit();
            try runInTransaction(s, tx, a, text, inner, params, d, &scratch, null);
            rows = scratch.count orelse 0;
            if (top) |*t| t.rows = rows;
        }
        const elapsed = profile.now() -| started;
        if (profile.plan) |*p| shown = p;
        how.profile = &profile;
        analyze = .{ .profile = &profile, .timing = ex.timing orelse true, .rows = rows, .ns = elapsed, .spilled = profile.written.load(.monotonic) };
    }
    const roots = try exec.explain.build(a, shown, how, top);

    const ra = result.arena.allocator();
    const columns = try ra.alloc(Column, 1);
    columns[0] = .{ .name = "plan", .type = .varchar };
    result.columns = columns;
    const lines: []const []const u8 = switch (ex.format) {
        .text => try exec.explain.text(a, roots, analyze),
        .json => blk: {
            const one = try a.alloc([]const u8, 1);
            one[0] = try exec.explain.json(a, roots, analyze);
            break :blk one;
        },
    };
    var batches: std.ArrayList(Batch) = .empty;
    var at: usize = 0;
    while (at < lines.len) {
        const n = @min(lines.len - at, exec.vector.batch_size);
        const vectors = try ra.alloc(Vector, 1);
        vectors[0] = try Vector.init(ra, .varchar, n);
        for (0..n) |i| try vectors[0].set(ra, @intCast(i), .{ .varchar = try ra.dupe(u8, lines[at + i]) });
        try batches.append(ra, .{ .len = @intCast(n), .columns = vectors });
        at += n;
    }
    result.batches = batches.items;
    result.row_count = lines.len;
}

fn explainRefused(d: *types.Diagnostic) error{ Sql, OutOfMemory } {
    return d.failHint(.binding, "EXPLAIN shows statements with a plan", .{}, "queries, INSERT, UPDATE, DELETE, MERGE, CREATE TABLE ... AS and COPY ... TO have one", .{});
}

/// A table as `EXPLAIN` names it: with its schema, and its catalog when it
/// is not the main one.
fn tableName(a: std.mem.Allocator, t: plan.binder.TableInfo) error{OutOfMemory}![]const u8 {
    if (!std.mem.eql(u8, t.catalog, plan.binder.main_catalog)) return std.fmt.allocPrint(a, "{s}.{s}.{s}", .{ t.catalog, t.schema, t.name });
    return std.fmt.allocPrint(a, "{s}.{s}", .{ t.schema, t.name });
}

fn tableDetail(a: std.mem.Allocator, t: plan.binder.TableInfo) error{OutOfMemory}![]const exec.explain.Detail {
    const details = try a.alloc(exec.explain.Detail, 1);
    details[0] = .{ .key = "table", .value = try tableName(a, t) };
    return details;
}

/// Counts a query's rows and drops them (`EXPLAIN ANALYZE`).
const CountingSink = struct {
    rows: u64 = 0,

    fn asSink(c: *CountingSink) exec.vector.Sink {
        return .{ .ctx = c, .push = push };
    }

    fn push(ctx: *anyopaque, batch: *const Batch) error{ Sql, OutOfMemory }!exec.vector.Flow {
        const c: *CountingSink = @ptrCast(@alignCast(ctx));
        c.rows += batch.len;
        return .more;
    }
};

/// `SHOW TABLES`, `SHOW SCHEMAS`, `SHOW DATABASES` (design D5 of
/// introspection): their queries over `information_schema`, run in their
/// place.
fn showList(s: *Session, tx: *Transaction, a: std.mem.Allocator, kind: sql.ast.ShowList.Kind, d: *types.Diagnostic, result: *Result, pending: ?*Query) error{ Sql, OutOfMemory }!void {
    const query_text = showListQuery(kind);
    var failure: sql.parser.Failure = .{};
    const statement = sql.parser.parse(a, query_text, &failure) catch |err| switch (err) {
        error.SyntaxError => return d.fail(.internal, "SHOW {s}: {s}", .{ @tagName(kind), failure.message }),
        error.OutOfMemory => return error.OutOfMemory,
    };
    return runInTransaction(s, tx, a, query_text, statement, null, d, result, pending);
}

/// `SHOW GRANTS [FOR name]` (design D13 of privileges-and-roles): a query
/// over `information_schema.grants`.
fn showGrants(s: *Session, tx: *Transaction, a: std.mem.Allocator, sg: sql.ast.ShowGrants, d: *types.Diagnostic, result: *Result, pending: ?*Query) error{ Sql, OutOfMemory }!void {
    const filter = if (sg.name) |n| blk: {
        const escaped = try std.mem.replaceOwned(u8, a, n.value, "'", "''");
        break :blk try std.fmt.allocPrint(a, " WHERE lower(grantee) = lower('{s}')", .{escaped});
    } else "";
    const query_text = try std.fmt.allocPrint(a, "SELECT * FROM information_schema.grants{s} ORDER BY ALL", .{filter});
    var failure: sql.parser.Failure = .{};
    const statement = sql.parser.parse(a, query_text, &failure) catch |err| switch (err) {
        error.SyntaxError => return d.fail(.internal, "SHOW GRANTS: {s}", .{failure.message}),
        error.OutOfMemory => return error.OutOfMemory,
    };
    return runInTransaction(s, tx, a, query_text, statement, null, d, result, pending);
}

/// The query a `SHOW` list runs.
fn showListQuery(kind: sql.ast.ShowList.Kind) []const u8 {
    return switch (kind) {
        .tables => "SELECT table_catalog, table_schema, table_name, table_type FROM information_schema.tables WHERE table_schema <> 'information_schema' ORDER BY 1, 2, 3",
        .schemas => "SELECT catalog_name, schema_name FROM information_schema.schemata WHERE schema_name <> 'information_schema' ORDER BY 1, 2",
        .databases => "SELECT catalog_name AS database_name, data_dir FROM information_schema.catalogs",
        .all => "SELECT name, value, source FROM information_schema.settings ORDER BY lower(name)",
        .users => "SELECT user_name FROM information_schema.users ORDER BY lower(user_name), user_name",
        .roles => "SELECT role_name FROM information_schema.roles ORDER BY lower(role_name), role_name",
    };
}

/// `PREPARE` (design D4, D5 of statement-parameters): the statement bound
/// once to fix its parameters' types, then once more with them fixed for
/// its result columns; kept in the session.
fn prepareStatement(s: *Session, a: std.mem.Allocator, env_in: plan.binder.Env, text: []const u8, pr: sql.ast.Prepare, d: *types.Diagnostic) error{ Sql, OutOfMemory }!void {
    if (pr.name.value.len > 0 and s.findPrepared(pr.name.value) != null) {
        return d.failHint(.binding, "prepared statement {f} already exists", .{quoted(pr.name.value)}, "DEALLOCATE {s} first", .{pr.name.value});
    }
    const slots = try a.alloc(?SqlType, pr.parameters);
    @memset(slots, null);
    for (pr.types, 0..) |tn, i| slots[i] = try plan.binder.bindTypeName(a, env_in, text, tn, d);
    var params: plan.binder.Env.Parameters = .{ .types = slots };
    var env = env_in;
    env.parameters = &params;
    _ = try bindPrepared(a, env, text, pr.statement.*, d);
    for (slots) |*t| {
        if (t.* == null) t.* = .varchar;
    }
    const columns = try bindPrepared(a, env, text, pr.statement.*, d);

    const gpa = s.db.allocator();
    var arena = std.heap.ArenaAllocator.init(gpa);
    errdefer arena.deinit();
    const pa = arena.allocator();
    const types_out = try pa.alloc(SqlType, slots.len);
    for (types_out, slots) |*o, t| o.* = t.?;
    const columns_out: ?[]const Column = if (columns) |cs| blk: {
        const out = try pa.alloc(Column, cs.len);
        for (out, cs) |*o, c| o.* = .{ .name = try pa.dupe(u8, c.name), .type = c.type };
        break :blk out;
    } else null;
    const p = try pa.create(Prepared);
    p.* = .{
        .arena = undefined,
        .name = try pa.dupe(u8, pr.name.value),
        .text = try pa.dupe(u8, text[pr.statement_span.start..pr.statement_span.end]),
        .types = types_out,
        .columns = columns_out,
    };
    try s.prepared.ensureUnusedCapacity(gpa, 1);
    p.arena = arena;
    s.prepared.appendAssumeCapacity(p);
}

/// Binds a statement that `PREPARE` keeps, if it is one that binds: a
/// query's result columns, null for any other statement.
fn bindPrepared(a: std.mem.Allocator, env: plan.binder.Env, text: []const u8, statement: sql.ast.Statement, d: *types.Diagnostic) error{ Sql, OutOfMemory }!?[]const Column {
    switch (statement) {
        .query => {
            const p = try plan.binder.bind(a, env, text, statement, d);
            return p.query.columns;
        },
        .insert => |ins| _ = try plan.binder.bindInsert(a, env, text, ins, d),
        .update => |up| _ = try plan.binder.bindUpdate(a, env, text, up, d),
        .delete => |del| _ = try plan.binder.bindDelete(a, env, text, del, d),
        .merge => |m| _ = try plan.binder.bindMerge(a, env, text, m, d),
        // Statements with rows that are not queries report their columns
        // too, so that clients that prepare every statement read their
        // rows (design D6 of flight-sql-prepared-statements); they are
        // checked only when executed.
        .show => return &show_columns,
        .describe => return &describe_columns,
        .show_create => return &show_create_columns,
        .show_list => |sl| {
            const query_text = showListQuery(sl.kind);
            var failure: sql.parser.Failure = .{};
            const statement_of_list = sql.parser.parse(a, query_text, &failure) catch |err| switch (err) {
                error.SyntaxError => return d.fail(.internal, "SHOW {s}: {s}", .{ @tagName(sl.kind), failure.message }),
                error.OutOfMemory => return error.OutOfMemory,
            };
            const p = try plan.binder.bind(a, env, query_text, statement_of_list, d);
            return p.query.columns;
        },
        else => {},
    }
    return null;
}

/// The columns of `SHOW <setting>` and of `DESCRIBE`.
const show_columns = [_]Column{ .{ .name = "name", .type = .varchar }, .{ .name = "value", .type = .varchar } };
const show_create_columns = [_]Column{.{ .name = "sql", .type = .varchar }};
const describe_columns = [_]Column{ .{ .name = "column_name", .type = .varchar }, .{ .name = "data_type", .type = .varchar }, .{ .name = "is_nullable", .type = .varchar }, .{ .name = "key", .type = .varchar }, .{ .name = "default", .type = .varchar } };

/// `EXECUTE` (design D6 of statement-parameters): the prepared statement
/// parsed again and run in its place with the values bound.
fn executePrepared(s: *Session, a: std.mem.Allocator, text: []const u8, ex: sql.ast.Execute, d: *types.Diagnostic, result: *Result, pending: ?*Query) error{ Sql, OutOfMemory }!void {
    const i = s.findPrepared(ex.name.value) orelse
        return d.failHint(.binding, "prepared statement {f} does not exist", .{quoted(ex.name.value)}, "PREPARE {s} AS <statement> first", .{ex.name.value});
    const p = s.prepared.items[i];
    if (ex.values.len != p.types.len) {
        return d.fail(.binding, "prepared statement {f} takes {d} parameter{s}, but {d} value{s} given", .{ quoted(p.name), p.types.len, if (p.types.len == 1) "" else "s", ex.values.len, if (ex.values.len == 1) " was" else "s were" });
    }
    return runPreparedText(s, a, text, p, .{ .values = ex.values }, d, result, pending);
}

/// A prepared statement run with typed values (design D2 of
/// flight-sql-prepared-statements): the values' text, each value's span
/// over its own, is the first line of the binder's text, as `EXECUTE`'s
/// text is.
fn runPreparedValues(s: *Session, a: std.mem.Allocator, p: *const Prepared, values: []const ParameterValue, d: *types.Diagnostic, result: *Result, pending: ?*Query) error{ Sql, OutOfMemory }!void {
    if (values.len != p.types.len) {
        return d.fail(.binding, "the prepared statement takes {d} parameter{s}, but {d} value{s} given", .{ p.types.len, if (p.types.len == 1) "" else "s", values.len, if (values.len == 1) " was" else "s were" });
    }
    const zone = s.timeZone();
    var head: std.Io.Writer.Allocating = .init(a);
    const constants = try a.alloc(plan.binder.Env.Constant, values.len);
    for (values, constants, 0..) |v, *c, i| {
        if (i > 0) head.writer.writeAll(", ") catch return error.OutOfMemory;
        const start = head.written().len;
        writeValueText(&head.writer, v, zone) catch return error.OutOfMemory;
        // Strings into the statement's arena: a bound query runs later,
        // after the caller's values may be gone.
        const value: Value = if (v.value == .varchar) .{ .varchar = try a.dupe(u8, v.value.varchar) } else v.value;
        c.* = .{ .type = v.type, .value = value, .untyped = v.untyped, .span = .{ .start = @intCast(start), .end = @intCast(head.written().len) } };
    }
    return runPreparedText(s, a, head.written(), p, .{ .constants = constants }, d, result, pending);
}

/// A value's text in the first line of a prepared statement's binder
/// text: `NULL`, text quoted as a literal, else the value's text.
fn writeValueText(w: *std.Io.Writer, v: ParameterValue, zone: Zone) std.Io.Writer.Error!void {
    if (v.value == .null) return w.writeAll("NULL");
    if (v.untyped) {
        try w.writeByte('\'');
        for (v.value.varchar) |ch| {
            if (ch == '\'') try w.writeByte('\'');
            try w.writeByte(ch);
        }
        return w.writeByte('\'');
    }
    return types.value.writeText(w, v.value, v.type, zone);
}

/// Values of a prepared statement: `EXECUTE`'s expressions, or typed
/// constants.
const PreparedValues = union(enum) {
    values: []const *const sql.ast.Expr,
    constants: []const plan.binder.Env.Constant,
};

/// Runs `p` in place with `values`: the binder's text holds `head` (the
/// values' text) and then the statement, which is parsed from a copy that
/// starts with spaces as long as `head` and a newline, so that spans
/// point into the combined text.
fn runPreparedText(s: *Session, a: std.mem.Allocator, head: []const u8, p: *const Prepared, values: PreparedValues, d: *types.Diagnostic, result: *Result, pending: ?*Query) error{ Sql, OutOfMemory }!void {
    const combined = try std.mem.concat(a, u8, &.{ head, "\n", p.text });
    const padded = try a.dupe(u8, combined);
    @memset(padded[0 .. head.len + 1], ' ');
    var failure: sql.parser.Failure = .{};
    const parsed = sql.parser.parsePrepared(a, padded, &failure) catch |err| switch (err) {
        error.SyntaxError => return d.fail(.internal, "prepared statement {f} does not parse: {s}", .{ quoted(p.name), failure.message }),
        error.OutOfMemory => return error.OutOfMemory,
    };
    const slots = try a.alloc(?SqlType, p.types.len);
    for (slots, p.types) |*o, t| o.* = t;
    var params: plan.binder.Env.Parameters = switch (values) {
        .values => |v| .{ .types = slots, .values = v },
        .constants => |c| .{ .types = slots, .constants = c },
    };
    return runParsed(s, a, combined, parsed.statement, &params, d, result, pending);
}

/// `DEALLOCATE` (design D4 of statement-parameters).
fn deallocate(s: *Session, da: sql.ast.Deallocate, d: *types.Diagnostic) error{ Sql, OutOfMemory }!void {
    const n = da.name orelse {
        for (s.prepared.items) |p| p.destroy();
        s.prepared.clearRetainingCapacity();
        return;
    };
    const i = s.findPrepared(n.value) orelse return d.fail(.binding, "prepared statement {f} does not exist", .{quoted(n.value)});
    s.prepared.orderedRemove(i).destroy();
}

/// `DESCRIBE` (design D6 of introspection): the query bound, one row per
/// output column: name, type name, and whether it may be NULL.
fn describe(a: std.mem.Allocator, env: plan.binder.Env, text: []const u8, ds: sql.ast.Describe, d: *types.Diagnostic, result: *Result) error{ Sql, OutOfMemory }!void {
    const p = try plan.binder.bind(a, env, text, .{ .query = ds.query.* }, d);
    const ra = result.arena.allocator();
    const columns = try ra.dupe(Column, &describe_columns);
    const out = p.query.columns;
    var batches: std.ArrayList(Batch) = .empty;
    var first: usize = 0;
    while (first < out.len) {
        const n: u32 = @intCast(@min(out.len - first, exec.vector.batch_size));
        const vectors = try ra.alloc(Vector, describe_columns.len);
        for (vectors) |*v| v.* = try Vector.init(ra, .varchar, n);
        for (0..n) |k| {
            const i: u32 = @intCast(k);
            const c = out[first + k];
            try vectors[0].set(ra, i, .{ .varchar = c.name });
            try vectors[1].set(ra, i, .{ .varchar = try introspection.typeName(a, c.type) });
            try vectors[2].set(ra, i, .{ .varchar = if (notNull(&p.query, first + k)) "NO" else "YES" });
            // Keys and defaults of a table's columns (design D10 of
            // alter-table).
            const info = tableColumn(&p.query, first + k);
            const key: Value = if (info) |tc| switch (tc.scan.keys[tc.column]) {
                .primary => .{ .varchar = "PRI" },
                .unique => .{ .varchar = "UNI" },
                .none => .null,
            } else .null;
            try vectors[3].set(ra, i, key);
            const default: Value = if (info) |tc| (if (tc.scan.defaults[tc.column]) |dflt| .{ .varchar = dflt } else .null) else .null;
            try vectors[4].set(ra, i, default);
        }
        try batches.append(ra, .{ .len = n, .columns = vectors });
        first += n;
    }
    result.columns = columns;
    result.batches = batches.items;
    result.row_count = out.len;
}

/// The table column output column `i` of `q` is, when it is a plain
/// column of a table scan (with its keys and defaults).
fn tableColumn(q: *const plan.bound.Query, i: usize) ?struct { scan: plan.bound.TableScan, column: usize } {
    if (q.aggregation != null or q.window != null or q.unnest != null) return null;
    const c = switch (q.projections[i].kind) {
        .column => |c| c,
        else => return null,
    };
    return switch (q.source) {
        .table => |ts| if (c < ts.keys.len and c < ts.defaults.len) .{ .scan = ts, .column = c } else null,
        else => null,
    };
}

/// Whether output column `i` of `q` is certain to be non-NULL: a plain
/// column of a table scan that is `NOT NULL`, or of a Parquet set that
/// every file stores as required (design D6 of introspection).
fn notNull(q: *const plan.bound.Query, i: usize) bool {
    if (q.aggregation != null or q.window != null or q.unnest != null) return false;
    const c = switch (q.projections[i].kind) {
        .column => |c| c,
        else => return false,
    };
    switch (q.source) {
        .table => |ts| return c < ts.not_null.len and ts.not_null[c],
        .parquet => |pq| {
            if (pq.files.len == 0) return false;
            for (pq.files) |f| {
                switch (f.columns[c]) {
                    .constant => return false,
                    .file => |j| switch (f.file.columns[j].kind) {
                        .unsupported => return false,
                        .supported => |sup| {
                            const optional = if (sup.list) |shape|
                                shape.present.len > 0 and shape.present[0] > 0
                            else if (sup.fields != null)
                                sup.struct_def > 0
                            else
                                sup.optional;
                            if (optional) return false;
                        },
                    },
                }
            }
            return true;
        },
        else => return false,
    }
}

/// `COPY ... TO` (design D3, D4 of copy-to): bound first, then the target
/// is checked and a temporary file created, the query's rows are written,
/// and the file is moved into place. Any failure deletes the temporary
/// file. The file is not part of the transaction. Returns the row count.
fn copyTo(db: *Database, a: std.mem.Allocator, gpa: std.mem.Allocator, env: plan.binder.Env, exec_env: exec.pipeline.Env, text: []const u8, c: sql.ast.Copy, d: *types.Diagnostic) error{ Sql, OutOfMemory }!u64 {
    const cp = try plan.binder.bindCopy(a, env, text, c, d);
    // Outside the lock, as a query (design D1 of concurrent-queries).
    db.leave();
    defer db.enter();
    const out = try a.create(fs.Output);
    try out.create(exec_env.io, cp.path, cp.overwrite, d);
    defer out.abort();
    const rows = try exec.copy.run(gpa, exec_env, &cp, out, d);
    try out.commit(d);
    return rows;
}

/// The tables a statement has bound (design D2 of in-memory-tables): each
/// looked-up table and the version its snapshot lists, retained until the
/// statement ends, so the statement's plan never depends on how long the
/// snapshot it was bound in lives.
const Held = struct {
    gpa: std.mem.Allocator,
    db: *Database,
    /// The statement's transaction: names resolve in its parts' working
    /// snapshots (design D6 of attach).
    tx: *Transaction,
    /// The statement's arena.
    arena: std.mem.Allocator,
    /// The session's own settings, for `information_schema.settings`.
    own: *const settings.Settings,
    /// The session's prepared statements, for `information_schema`
    /// (design D8 of statement-parameters).
    prepared: []const *Prepared = &.{},
    tables: std.ArrayList(catalog.TableEntry) = .empty,
    /// The statement's binder environment, for binding views while
    /// `information_schema.columns` is built (design D3 of introspection).
    env: ?*const plan.binder.Env = null,
    /// The `information_schema` tables built for the statement, each once
    /// (design D1 of introspection).
    system: [introspection.Table.all.len]?*exec.table.Version = @splat(null),
    /// Set while `columns` is built: a view that reads `columns` then
    /// sees an empty one.
    building_columns: bool = false,
    /// Empty `columns` tables built while `columns` was being built.
    extra: std.ArrayList(*exec.table.Version) = .empty,
    /// An ingest's stream, found by its unqualified name (design D4 of
    /// bulk-ingest); owned by the ingest.
    stream: ?IngestStream = null,
    /// What the session's user may do, and the user (design D16, D18 of
    /// privileges-and-roles).
    rights: access_mod.Rights = .everything,
    /// The file-access policy, built at the first file check (design
    /// D13 of file-access).
    files: ?files_mod.Policy = null,
    user: ?[]const u8 = null,

    /// The transaction's part of the catalog `name`.
    fn partOf(h: *Held, name: []const u8) ?*Part {
        return h.tx.partNamed(name);
    }

    /// `Env.Access.allowed`: the session's rights, or a view owner's.
    fn accessAllowed(ctx: *anyopaque, who: plan.binder.Env.Acting, catalog_name: []const u8, schema: []const u8, name: []const u8, need: plan.binder.Env.Need) error{OutOfMemory}!bool {
        const h: *Held = @ptrCast(@alignCast(ctx));
        const r = switch (who) {
            .session => h.rights,
            .owner => |o| if (o) |u| try access_mod.rightsOf(h.db, h.arena, u) else return true,
        };
        if (r.admin) return true;
        const part = h.partOf(catalog_name) orelse return false;
        if (access_mod.createdSince(part.base, schema, name)) return true;
        const bits: u8 = @bitCast(need);
        return access_mod.allowed(h.arena, r, part.catalog, schema, name, @bitCast(bits));
    }

    /// `Env.Access.files` (design D12, D13 of file-access): admins, and
    /// views of admins or of no one, reach every file; anyone else what
    /// the policy allows.
    fn accessFiles(ctx: *anyopaque, who: plan.binder.Env.Acting, path: []const u8, mode: plan.binder.Env.FileMode) error{OutOfMemory}!plan.binder.Env.FileVerdict {
        const h: *Held = @ptrCast(@alignCast(ctx));
        const admin = switch (who) {
            .session => h.rights.admin,
            .owner => |o| if (o) |u| try access_mod.isAdmin(h.db, h.arena, u) else true,
        };
        if (admin) return .allowed;
        const policy = h.files orelse blk: {
            const p = try h.filePolicy();
            h.files = p;
            break :blk p;
        };
        return switch (try policy.check(h.arena, path, if (mode == .read) .read else .write)) {
            .allowed => .allowed,
            .outside => .outside,
            .protected => .protected,
        };
    }

    /// The statement's file-access policy: the settings' directories and
    /// the directories of the database (data directories, temporary
    /// directory).
    fn filePolicy(h: *Held) error{OutOfMemory}!files_mod.Policy {
        const v = h.db.view(h.own);
        var protected: std.ArrayList([]const u8) = .empty;
        if (h.db.main.directory) |dir| try protected.append(h.arena, dir.path);
        for (h.db.attached.items) |c| if (c.directory) |dir| try protected.append(h.arena, dir.path);
        const tmp = try v.tempDirectory(h.arena);
        if (tmp.len > 0) try protected.append(h.arena, tmp);
        return files_mod.Policy.init(h.arena, h.db.io, v.fileReadDirectories(), v.fileWriteDirectories(), protected.items);
    }

    /// `introspection.Access.owner`: as recorded, or the session's user
    /// for what its transaction created.
    fn ownerOf(ctx: *anyopaque, catalog_name: []const u8, schema: []const u8, name: ?[]const u8) error{OutOfMemory}!?[]const u8 {
        const h: *Held = @ptrCast(@alignCast(ctx));
        const part = h.partOf(catalog_name) orelse return null;
        if (access_mod.createdSince(part.base, schema, name)) return h.user;
        return access_mod.ownerOf(h.arena, part.catalog, schema, name);
    }

    /// `introspection.Access.visible` (design D18).
    fn visible(ctx: *anyopaque, catalog_name: []const u8, schema: *const catalog.Schema, name: ?[]const u8) error{OutOfMemory}!bool {
        const h: *Held = @ptrCast(@alignCast(ctx));
        if (h.rights.admin) return true;
        const part = h.partOf(catalog_name) orelse return false;
        if (access_mod.createdSince(part.base, schema.name, name)) return true;
        if (try access_mod.visible(h.arena, h.rights, part.catalog, schema.name, name)) return true;
        if (name != null) return false;
        for (schema.entries) |e| {
            if (try access_mod.visible(h.arena, h.rights, part.catalog, schema.name, e.name())) return true;
        }
        return false;
    }

    /// An `information_schema` table of the catalog of `part`, built on
    /// first use; `missing` for an unknown name.
    fn systemTable(h: *Held, part: *Part, name: []const u8) error{OutOfMemory}!plan.binder.Lookup {
        const t = introspection.Table.find(name) orelse return .missing;
        const slot = &h.system[@backingInt(t)];
        const version = slot.* orelse blk: {
            const nested = t == .columns and h.building_columns;
            if (t == .columns) h.building_columns = true;
            defer if (t == .columns and !nested) {
                h.building_columns = false;
            };
            const v = try introspection.build(h.gpa, h.arena, try h.source(), t, nested);
            // A nested, empty one is not kept.
            if (nested) {
                try h.extra.append(h.arena, v);
                break :blk v;
            }
            slot.* = v;
            break :blk v;
        };
        const cols = t.columnList();
        const columns = try h.arena.alloc(plan.binder.StoredColumn, cols.len);
        for (columns, cols) |*o, c| o.* = .{ .name = c.name, .type = c.type, .not_null = false };
        const defaults = try h.arena.alloc(?[]const u8, cols.len);
        @memset(defaults, null);
        return .{ .table = .{
            .catalog = try h.arena.dupe(u8, part.catalog.name),
            .schema = introspection.schema_name,
            .name = @tagName(t),
            .columns = columns,
            .defaults = defaults,
            .version = version,
            .system = true,
        } };
    }

    /// The catalogs as the statement sees them, the main one first.
    fn source(h: *Held) error{OutOfMemory}!introspection.Source {
        var list: std.ArrayList(introspection.CatalogView) = .empty;
        const main = (try catalogPart(h.db, h.tx, catalog.catalog_name)).?;
        try list.append(h.arena, .{ .name = main.catalog.name, .data_dir = h.db.dataDir(), .snapshot = main.work });
        for (h.db.attached.items) |c| {
            const p = try catalogPart(h.db, h.tx, c.name) orelse continue;
            try list.append(h.arena, .{ .name = c.name, .data_dir = if (c.directory) |dir| dir.path else null, .snapshot = p.work });
        }
        const prepared = try h.arena.alloc(introspection.PreparedStatement, h.prepared.len);
        for (prepared, h.prepared) |*o, p| o.* = .{ .name = p.name, .statement = p.text, .types = p.types };
        const names = try users_mod.sortedNames(h.arena, h.db.users());
        const user_rows = try h.arena.alloc(introspection.User, names.len);
        for (user_rows, names) |*o, n| o.* = .{ .name = n, .admin = try access_mod.isAdmin(h.db, h.arena, n) };
        const member_list = try access_mod.members(h.db, h.arena);
        const member_rows = try h.arena.alloc(introspection.Member, member_list.len);
        for (member_rows, member_list) |*o, m| o.* = .{ .role = m.role, .member = m.member, .is_user = m.is_user };
        var grant_list: std.ArrayList(access_mod.Grant) = .empty;
        for (list.items) |c| {
            const part = h.partOf(c.name) orelse continue;
            try access_mod.grants(h.db, h.arena, h.rights, part.catalog, c.name, c.snapshot, &grant_list);
        }
        const grant_rows = try h.arena.alloc(introspection.Grant, grant_list.items.len);
        for (grant_rows, grant_list.items) |*o, g| o.* = .{ .grantee = g.grantee, .catalog = g.catalog, .schema = g.schema, .name = g.name, .view = g.view, .privilege = g.privilege, .owner = g.owner };
        return .{
            .catalogs = list.items,
            .functions = &h.db.extensions.registry,
            .settings = h.db.view(h.own),
            .prepared = prepared,
            .users = user_rows,
            .roles = try access_mod.roleNames(h.db, h.arena),
            .members = member_rows,
            .grants = grant_rows,
            .activity = try h.db.activity.snapshot(h.arena, h.db.io, .{ .admin = h.rights.admin, .user = h.user }),
            .access = .{ .ctx = h, .owner = ownerOf, .visible = visible },
            .ctx = h,
            .view_columns = viewColumns,
        };
    }

    /// A view's columns, by binding `SELECT * FROM` it; null when it does
    /// not bind (design D3 of introspection).
    fn viewColumns(ctx: *anyopaque, catalog_name: []const u8, schema: []const u8, view: []const u8) error{OutOfMemory}!?[]const plan.bound.Column {
        const h: *Held = @ptrCast(@alignCast(ctx));
        const env = h.env orelse return null;
        const query_text = try std.fmt.allocPrint(h.arena, "SELECT * FROM {f}.{f}.{f}", .{ quoted(catalog_name), quoted(schema), quoted(view) });
        var failure: sql.parser.Failure = .{};
        const statement = sql.parser.parse(h.arena, query_text, &failure) catch |err| switch (err) {
            error.SyntaxError => return null,
            error.OutOfMemory => return error.OutOfMemory,
        };
        var d: types.Diagnostic = .{ .arena = h.arena };
        const p = plan.binder.bind(h.arena, env.*, query_text, statement, &d) catch |err| switch (err) {
            error.Sql => return null,
            error.OutOfMemory => return error.OutOfMemory,
        };
        return p.query.columns;
    }

    /// Resolves a name (design D3 of schemas-and-views, D4 of attach): a
    /// table, whose version is retained, or a view, whose text and column
    /// names are copied into the statement's arena.
    fn find(ctx: *anyopaque, name: plan.binder.ObjectName) error{OutOfMemory}!plan.binder.Lookup {
        const h: *Held = @ptrCast(@alignCast(ctx));
        if (h.stream) |st| if (name.catalog == null and name.schema == null and std.mem.eql(u8, name.name, ingest_mod.stream_name)) {
            return .{ .table = .{ .name = ingest_mod.stream_name, .columns = st.columns, .defaults = st.defaults, .version = st.version, .system = true } };
        };
        const target = switch (try resolveName(h.db, h.tx, name)) {
            .found => |f| f,
            .system => |p| return h.systemTable(p, name.name),
            .no_catalog => return .no_catalog,
            .no_schema => return .no_schema,
            .ambiguous => return .ambiguous,
        };
        const schema = target.schema;
        const catalog_name = try h.arena.dupe(u8, target.part.catalog.name);
        switch (schema.find(name.name) orelse return .missing) {
            .table => |e| {
                const t = e.table;
                const columns = try h.arena.alloc(plan.binder.StoredColumn, t.columns.len);
                for (columns, t.columns) |*o, c| o.* = .{ .name = c.name, .type = c.type, .not_null = c.not_null };
                try h.tables.append(h.arena, e);
                t.retain();
                e.version.retain();
                const keys = try h.arena.alloc(plan.binder.TableDef.Key, t.keys.len);
                for (keys, t.keys) |*o, k| o.* = .{ .primary = k.primary, .columns = k.columns };
                return .{ .table = .{ .catalog = catalog_name, .schema = try h.arena.dupe(u8, schema.name), .name = t.name, .columns = columns, .defaults = t.defaults, .version = e.version, .keys = keys } };
            },
            .view => |v| {
                const columns = try h.arena.alloc([]const u8, v.columns.len);
                for (columns, v.columns) |*o, c| o.* = try h.arena.dupe(u8, c);
                // Read with its owner's privileges (design D10 of
                // privileges-and-roles).
                const owner = if (access_mod.createdSince(target.part.base, schema.name, v.name))
                    h.user
                else if (try access_mod.ownerOf(h.arena, target.part.catalog, schema.name, v.name)) |o| try h.arena.dupe(u8, o) else null;
                return .{ .view = .{
                    .catalog = catalog_name,
                    .schema = try h.arena.dupe(u8, schema.name),
                    .name = try h.arena.dupe(u8, v.name),
                    .text = try h.arena.dupe(u8, v.text),
                    .columns = columns,
                    .owner = owner,
                } };
            },
        }
    }

    fn release(h: *Held) void {
        for (h.tables.items) |e| {
            e.version.release(h.gpa);
            e.table.release(h.gpa);
        }
        for (h.system) |v| if (v) |version| version.release(h.gpa);
        for (h.extra.items) |v| v.release(h.gpa);
    }
};

/// A schema of a catalog that a transaction uses.
const Target = struct { part: *Part, schema: *catalog.Schema };

const Resolution = union(enum) {
    found: Target,
    /// The catalog's `information_schema` (design D4 of introspection).
    system: *Part,
    no_catalog,
    no_schema,
    ambiguous,
};

/// The transaction's part of the catalog `name`: one it uses already
/// (also when detached since), else an attached or the main catalog.
fn catalogPart(db: *Database, tx: *Transaction, name: []const u8) error{OutOfMemory}!?*Part {
    if (tx.partNamed(name)) |p| return p;
    const c = db.findCatalog(name) orelse return null;
    return try tx.part(c);
}

/// A name in double quotes, inner quotes doubled.
fn quoted(name: []const u8) Quoted {
    return .{ .name = name };
}

const Quoted = struct {
    name: []const u8,

    pub fn format(q: Quoted, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try w.writeByte('"');
        for (q.name) |c| {
            if (c == '"') try w.writeByte('"');
            try w.writeByte(c);
        }
        try w.writeByte('"');
    }
};

/// Where a table's or view's name points (design D4 of attach): `c.s.n`
/// to catalog `c`; `x.n` to schema `x` of the default catalog, or else to
/// catalog `x`'s `public` (both: ambiguous); `n` to the default catalog's
/// `public`.
fn resolveName(db: *Database, tx: *Transaction, name: plan.binder.ObjectName) error{OutOfMemory}!Resolution {
    if (name.catalog) |c| {
        const p = try catalogPart(db, tx, c) orelse return .no_catalog;
        if (name.schema) |sc| if (introspection.isSchema(sc)) return .{ .system = p };
        return .{ .found = .{ .part = p, .schema = p.work.schema(name.schema orelse catalog.default_schema) orelse return .no_schema } };
    }
    const default = try catalogPart(db, tx, name.default_catalog orelse catalog.catalog_name) orelse return .no_catalog;
    const x = name.schema orelse return .{ .found = .{ .part = default, .schema = default.work.schema(catalog.default_schema) orelse return .no_schema } };
    if (introspection.isSchema(x)) return .{ .system = default };
    const in_default = default.work.schema(x);
    const is_catalog = tx.partNamed(x) != null or db.findCatalog(x) != null;
    if (in_default != null and is_catalog) return .ambiguous;
    if (in_default) |sc| return .{ .found = .{ .part = default, .schema = sc } };
    if (!is_catalog) return .no_schema;
    const p = (try catalogPart(db, tx, x)).?;
    return .{ .found = .{ .part = p, .schema = p.work.schema(catalog.default_schema) orelse return .no_schema } };
}

/// The failure of naming a schema or catalog `information_schema` (design
/// D4 of introspection).
fn reserved(d: *types.Diagnostic) error{ Sql, OutOfMemory } {
    return d.fail(.binding, "information_schema is reserved", .{});
}

fn noCatalog(d: *types.Diagnostic, name: []const u8) error{ Sql, OutOfMemory } {
    return d.failHint(.binding, "catalog \"{s}\" does not exist", .{name}, "ATTACH adds catalogs", .{});
}

/// Runs an insert's plan into the table entry `e` of the schema
/// `schema_id` in `tx`'s snapshot (design D7 of in-memory-tables, D2 and D4
/// of transactions), and puts the new version into a new working
/// snapshot; on failure nothing changes. Returns the row count.
fn insertRows(tx: *Transaction, part: *Part, schema_id: u64, e: catalog.TableEntry, env: exec.pipeline.Env, p: *const plan.bound.Plan, skip: []const bool, d: *types.Diagnostic) error{ Sql, OutOfMemory }!u64 {
    const gpa = tx.gpa;
    var ins = try exec.insert.Insert.begin(gpa, e.table, e.version, try tx.privateKeys(e.table));
    defer ins.deinit();
    errdefer ins.undoKeys();
    if (skip.len > 0) try ins.skipConflicts(skip);
    // With a data directory, a large insert writes a load file (design D2
    // of streaming-loads).
    var load: ?*storage.loads.Writer = null;
    defer if (load) |l| l.destroy();
    if (part.catalog.directory) |dir| if (!part.catalog.detached) {
        const schema = part.work.schemaById(schema_id) orelse return d.fail(.internal, "a schema vanished", .{});
        const name = try std.fmt.allocPrint(d.arena, "{s}.{s}", .{ schema.name, e.table.name });
        load = try storage.loads.Writer.create(gpa, env.io, dir.path, e.table, name, .{ .threads = env.threads, .gauge = env.gauge });
        ins.loader = load.?.loader();
    };
    try ins.run(env, p, d);
    try ins.checkStored(d);
    if (ins.loading) try tx.noteLoaded(e.table);
    const rows = ins.rows();
    const v = try ins.finish();
    defer v.release(gpa);
    tx.setWork(part, try part.work.withEntry(gpa, schema_id, e.table.name, .{ .table = .{ .table = e.table, .version = v } }));
    return rows;
}

/// `DELETE` or `UPDATE`, bound (design D3 of delete-and-update): finds the
/// target in the transaction, runs the plan, and returns the row count.
fn changeStatement(tx: *Transaction, dp: plan.binder.DmlPlan, kind: exec.dml.Kind, env: exec.pipeline.Env, d: *types.Diagnostic, result: *Result) error{ Sql, OutOfMemory }!void {
    const part = tx.partNamed(dp.table.catalog) orelse return d.fail(.internal, "catalog \"{s}\" vanished", .{dp.table.catalog});
    try tx.writable(part, d);
    const schema = part.work.schema(dp.table.schema) orelse return d.fail(.internal, "schema \"{s}\" vanished", .{dp.table.schema});
    const e = schema.findTable(dp.table.name) orelse return d.fail(.internal, "table \"{s}\" vanished", .{dp.table.name});
    return countResult(result, try changeRows(tx, part, schema.id, e, env, &dp, kind, d));
}

/// Runs a `DELETE` or `UPDATE` plan over the table entry `e` of the schema
/// `schema_id` in `tx`'s snapshot (design D3, D5, D6 of delete-and-update):
/// collects the changed rows, builds the next version, rebuilds the keys
/// when rows were removed or a key column assigned, and puts the version
/// into a new working snapshot. Nothing changes on failure, nor when no
/// row matched. Returns the row count.
fn changeRows(tx: *Transaction, part: *Part, schema_id: u64, e: catalog.TableEntry, env: exec.pipeline.Env, dp: *const plan.binder.DmlPlan, kind: exec.dml.Kind, d: *types.Diagnostic) error{ Sql, OutOfMemory }!u64 {
    const gpa = tx.gpa;
    const t = e.table;
    var m = try exec.dml.Dml.begin(gpa, t, e.version, kind);
    defer m.deinit();
    try m.run(env, &dp.plan, d);
    const changed = try m.finish();
    const v = changed.version orelse return 0;
    defer v.release(gpa);
    const assigns = kind != .delete and assignsKey(t, dp.assigned);
    const rebuild = t.keys.len > 0 and (kind == .delete or assigns);
    try publishRewrite(tx, part, schema_id, t, v, rebuild, rebuild and assigns, env, d);
    return changed.rows;
}

/// `ON CONFLICT DO UPDATE` (design D6 of upserts) and `MERGE` (design D4
/// of merge, `kind` `merge`): runs the plan into the DML sink. Without
/// updated or deleted rows, the new rows are inserted as by `INSERT`;
/// otherwise the next version is the rewrite followed by them, with every
/// key rebuilt. Returns the rows inserted, updated and deleted. `key` is
/// the upsert's arbiter key.
fn upsertRows(tx: *Transaction, part: *Part, schema_id: u64, e: catalog.TableEntry, env: exec.pipeline.Env, p: *const plan.bound.Plan, kind: exec.dml.Kind, key: usize, d: *types.Diagnostic) error{ Sql, OutOfMemory }!u64 {
    const gpa = tx.gpa;
    const t = e.table;
    var m = try exec.dml.Dml.begin(gpa, t, e.version, kind);
    defer m.deinit();
    m.key = key;
    try m.run(env, p, d);
    const changed = try m.finish();
    const rewritten = changed.version orelse {
        if (m.new_count == 0) return 0;
        var ins = try exec.insert.Insert.begin(gpa, t, e.version, try tx.privateKeys(t));
        defer ins.deinit();
        errdefer ins.undoKeys();
        ins.zone = env.time_zone;
        ins.cache = env.cache;
        for (m.new_rows.items) |seg| try ins.add(&.{ .len = seg.len, .columns = seg.columns }, d);
        try ins.checkStored(d);
        const v = try ins.finish();
        defer v.release(gpa);
        tx.setWork(part, try part.work.withEntry(gpa, schema_id, t.name, .{ .table = .{ .table = t, .version = v } }));
        return m.new_count;
    };
    defer rewritten.release(gpa);
    // The new rows after the rewrite, its last segment refilled.
    for (m.new_rows.items) |seg| seg.retain();
    const added = exec.table.Version.create(gpa, m.new_rows.items) catch |err| {
        for (m.new_rows.items) |seg| seg.release(gpa);
        return err;
    };
    defer added.release(gpa);
    const column_types = try t.columnTypes(gpa);
    defer gpa.free(column_types);
    const v = try exec.table.rebase(gpa, rewritten, added, 0, column_types, d);
    defer v.release(gpa);
    try publishRewrite(tx, part, schema_id, t, v, t.keys.len > 0, t.keys.len > 0, env, d);
    return changed.rows + m.new_count;
}

/// Puts the rewritten version `v` of `t` into a new working snapshot of
/// `part`, after rebuilding `t`'s key indexes over its held rows when
/// `rebuild` (a duplicate is the `constraint` failure of `INSERT`) and,
/// when the statement may have added keys (`probe`), checking them
/// against its stored rows (design D4 of keys-from-files: new rows are
/// held, and the held rows that were there before were distinct from the
/// stored ones).
fn publishRewrite(tx: *Transaction, part: *Part, schema_id: u64, t: *exec.table.Table, v: *exec.table.Version, rebuild: bool, probe: bool, env: exec.pipeline.Env, d: *types.Diagnostic) error{ Sql, OutOfMemory }!void {
    const gpa = tx.gpa;
    var indexes: []exec.hash.GroupTable = &.{};
    defer gpa.free(indexes);
    var own_indexes = false;
    defer if (own_indexes) for (indexes) |*index| index.deinit();
    if (rebuild) {
        indexes = try gpa.alloc(exec.hash.GroupTable, t.keys.len);
        if (try exec.table.buildKeys(gpa, t, v, indexes, d)) |dup| {
            return exec.insert.duplicateValues(d, t, &t.keys[dup.key], dup.values, env.time_zone);
        }
        own_indexes = true;
        if (probe) {
            const probes = try gpa.alloc(?exec.keycheck.Probe, t.keys.len);
            defer gpa.free(probes);
            for (probes, indexes) |*pr, *index| pr.* = .{ .index = index };
            try exec.keycheck.checkStored(gpa, t, v.segments, probes, env.cache, env.time_zone, d);
        }
    }
    const next = try part.work.withEntry(gpa, schema_id, t.name, .{ .table = .{ .table = t, .version = v } });
    errdefer next.release(gpa);
    if (rebuild) {
        // Swaps the indexes in; `indexes` then holds freed ones.
        try tx.setKeys(t, indexes);
        own_indexes = false;
    }
    tx.setWork(part, next);
}

/// Whether an `UPDATE` assigns a column of one of `t`'s keys.
fn assignsKey(t: *const exec.table.Table, assigned: []const bool) bool {
    for (t.keys) |k| {
        for (k.columns) |c| if (assigned[c]) return true;
    }
    return false;
}

/// The schema a table's or view's qualified name points to, for a
/// statement that writes it (design D4, D6 of attach); an unknown catalog
/// or schema, or an ambiguous one, is a `binding` failure.
fn targetOf(db: *Database, tx: *Transaction, qn: sql.ast.QualifiedName, d: *types.Diagnostic) error{ Sql, OutOfMemory }!Target {
    const name: plan.binder.ObjectName = .{
        .catalog = if (qn.catalog) |c| c.value else null,
        .schema = if (qn.schema) |sc| sc.value else null,
        .name = qn.name.value,
    };
    return switch (try resolveName(db, tx, name)) {
        .found => |f| f,
        .system => d.fail(.binding, "information_schema is read-only", .{}),
        .no_catalog => noCatalog(d, if (qn.catalog) |c| c.value else catalog.catalog_name),
        .no_schema => d.fail(.binding, "schema \"{s}\" does not exist", .{if (qn.schema) |sc| sc.value else catalog.default_schema}),
        .ambiguous => {
            const x = if (qn.schema) |sc| sc.value else qn.name.value;
            return d.failHint(.binding, "\"{s}\" is ambiguous: a schema and a catalog", .{x}, "write scratchdb.{s}.{s} for the schema or {s}.public.{s} for the catalog", .{ x, qn.name.value, x, qn.name.value });
        },
    };
}

/// A table's or view's name in messages: as created, with its schema
/// unless that is `public`.
fn displayName(a: std.mem.Allocator, schema: *const catalog.Schema, name: []const u8) error{OutOfMemory}![]const u8 {
    if (std.ascii.eqlIgnoreCase(schema.name, catalog.default_schema)) return name;
    return std.fmt.allocPrint(a, "{s}.{s}", .{ schema.name, name });
}

/// The error for a name taken by an object of the other kind under `OR
/// REPLACE` (design D6 of schemas-and-views).
fn wrongKind(a: std.mem.Allocator, schema: *const catalog.Schema, entry: catalog.Entry, statement: []const u8, d: *types.Diagnostic) error{ Sql, OutOfMemory } {
    const name = try displayName(a, schema, entry.name());
    return switch (entry) {
        .table => d.failHint(.binding, "\"{s}\" is a table", .{name}, "{s} works on views; use the statement for tables (DROP TABLE, CREATE OR REPLACE TABLE)", .{statement}),
        .view => d.failHint(.binding, "\"{s}\" is a view", .{name}, "{s} works on tables; use the statement for views (DROP VIEW, CREATE OR REPLACE VIEW)", .{statement}),
    };
}

/// `name already exists`, naming the existing object's kind.
fn alreadyExists(a: std.mem.Allocator, schema: *const catalog.Schema, entry: catalog.Entry, d: *types.Diagnostic) error{ Sql, OutOfMemory } {
    return d.fail(.binding, "{s} \"{s}\" already exists", .{ entry.kind(), try displayName(a, schema, entry.name()) });
}

/// `CREATE TABLE` (design D4, D7, D9 of in-memory-tables; D6 of
/// schemas-and-views), into `tx`'s snapshot.
fn createTable(db: *Database, tx: *Transaction, rights: access_mod.Rights, a: std.mem.Allocator, env: plan.binder.Env, exec_env: exec.pipeline.Env, text: []const u8, ct: sql.ast.CreateTable, d: *types.Diagnostic, result: *Result) error{ Sql, OutOfMemory }!void {
    const gpa = tx.gpa;
    const target = try targetOf(db, tx, ct.name, d);
    const part = target.part;
    const schema = target.schema;
    try mayCreate(a, rights, target, d);
    if (schema.find(ct.name.name.value)) |existing| {
        // IF NOT EXISTS: nothing runs.
        if (ct.if_not_exists) return if (ct.query != null) countResult(result, 0);
        if (!ct.or_replace) return alreadyExists(a, schema, existing, d);
        if (existing == .view) return wrongKind(a, schema, existing, "CREATE OR REPLACE TABLE", d);
        try mustOwn(a, rights, target, existing, d);
    }
    try tx.writable(part, d);
    const schema_id = schema.id;
    const def = try plan.binder.bindCreateTable(a, env, text, ct, d);
    const columns = try a.alloc(exec.table.Column, def.columns.len);
    for (columns, def.columns) |*o, c| o.* = .{ .name = c.name, .type = c.type, .not_null = c.not_null };
    const keys = try a.alloc(exec.table.Definition.KeyDefinition, def.keys.len);
    for (keys, def.keys) |*o, k| o.* = .{ .primary = k.primary, .columns = k.columns };
    const t = try exec.table.Table.create(gpa, .{ .id = part.catalog.next_id, .name = def.name, .columns = columns, .defaults = def.defaults, .keys = keys });
    defer t.release(gpa);
    part.catalog.next_id += 1;
    const empty = try exec.table.Version.create(gpa, &.{});
    defer empty.release(gpa);
    // The table is private to the transaction until it commits; replacing
    // leaves statements and snapshots holding the old one reading it.
    const entry: catalog.TableEntry = .{ .table = t, .version = empty };
    if (def.plan) |*p| {
        try countResult(result, try insertRows(tx, part, schema_id, entry, exec_env, p, &.{}, d));
    } else {
        tx.setWork(part, try part.work.withEntry(gpa, schema_id, t.name, .{ .table = entry }));
    }
}

/// `ALTER TABLE` (change alter-table): the actions applied to a working
/// definition (design D5), the views' references to renamed names
/// recorded (D6), the new table built with the old identity, its rows
/// kept and checked (D3, D4) or rebuilt by a query, the old name
/// removed (D1), and every view that bound before bound again.
fn alterTable(db: *Database, tx: *Transaction, rights: access_mod.Rights, a: std.mem.Allocator, env: plan.binder.Env, exec_env: exec.pipeline.Env, text: []const u8, at: sql.ast.AlterTable, d: *types.Diagnostic) error{ Sql, OutOfMemory }!void {
    const gpa = tx.gpa;
    const target = targetOf(db, tx, at.name, d) catch |err| {
        if (err == error.Sql and at.if_exists and d.category == .binding and !std.mem.endsWith(u8, d.message, "read-only")) return;
        return err;
    };
    const part = target.part;
    const schema = target.schema;
    const entry = schema.find(at.name.name.value) orelse {
        if (at.if_exists) return;
        return d.fail(.binding, "table \"{s}\" does not exist", .{try displayName(a, schema, at.name.name.value)});
    };
    if (entry == .view) return d.failHint(.binding, "\"{s}\" is a view", .{try displayName(a, schema, entry.name())}, "ALTER TABLE works on tables; to change a view, use CREATE OR REPLACE VIEW", .{});
    try mustOwn(a, rights, target, entry, d);
    try tx.writable(part, d);
    const old = entry.table;
    var w = try alter_mod.Working.init(a, old.table);
    for (at.actions) |action| try w.apply(action, env, text, d);
    if (schema.find(w.name)) |other| {
        const itself = other == .table and other.table.table == old.table;
        if (!itself) return alreadyExists(a, schema, other, d);
    }
    // The old table as the generated queries name it.
    const from = try std.fmt.allocPrint(a, "{f}.{f}.{f}", .{ quoted(part.catalog.name), quoted(schema.name), quoted(old.table.name) });
    // Views see nothing of access checks while bound for the check
    // (design D6), as `information_schema.columns` binds them.
    var view_env = env;
    view_env.access = null;
    view_env.parameters = null;
    const views = try viewsBefore(a, part, view_env, &w, old.table, schema, d);

    const t = try exec.table.Table.create(gpa, try w.definition(old.table.id));
    defer t.release(gpa);
    if (w.keepsLayout()) {
        try checkKeptRows(a, gpa, env, exec_env, &w, t, from, d);
        // The keys of the held rows; stored rows were checked by query
        // (design D4).
        if (t.keys.len > 0) {
            const indexes = try a.alloc(exec.hash.GroupTable, t.keys.len);
            if (try exec.table.buildKeys(gpa, t, old.version, indexes, d)) |dup| {
                return exec.insert.duplicateValues(d, t, &t.keys[dup.key], dup.values, env.time_zone);
            }
            for (t.keys, indexes) |*k, *index| {
                std.mem.swap(exec.hash.GroupTable, &k.index, index);
                index.deinit();
            }
        }
        const without = try part.work.withEntry(gpa, schema.id, old.table.name, null);
        defer without.release(gpa);
        tx.setWork(part, try without.withEntry(gpa, schema.id, t.name, .{ .table = .{ .table = t, .version = old.version } }));
    } else {
        // The rows rebuilt by a query over the old table (design D3).
        const query_text = try w.rebuildQuery(from);
        var failure: sql.parser.Failure = .{};
        const statement = sql.parser.parse(a, query_text, &failure) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.SyntaxError => return d.fail(.internal, "the query that rebuilds table \"{s}\" does not parse: {s}", .{ old.table.name, failure.message }),
        };
        const converted = try w.convertedNames(a);
        const p = plan.binder.bind(a, env, query_text, statement, d) catch |err| return convertFailure(err, converted, d);
        for (p.query.columns, t.columns) |c, tc| {
            if (!c.type.eql(tc.type)) return d.fail(.internal, "the query that rebuilds table \"{s}\" gives column \"{s}\" the type {f}", .{ old.table.name, tc.name, c.type });
        }
        const without = try part.work.withEntry(gpa, schema.id, old.table.name, null);
        tx.setWork(part, without);
        const empty = try exec.table.Version.create(gpa, &.{});
        defer empty.release(gpa);
        _ = insertRows(tx, part, schema.id, .{ .table = t, .version = empty }, exec_env, &p, &.{}, d) catch |err| return convertFailure(err, converted, d);
    }
    try viewsAfter(a, gpa, tx, part, view_env, views, try displayName(a, schema, old.table.name), d);
}

/// A failure while the rows are converted names the converted columns.
fn convertFailure(err: error{ Sql, OutOfMemory }, converted: []const u8, d: *types.Diagnostic) error{ Sql, OutOfMemory } {
    if (err == error.Sql and d.category == .type and converted.len > 0) try d.prefix("column {s}: ", .{converted});
    return err;
}

/// The rows of a table whose layout `ALTER TABLE` keeps, checked by
/// query against what the actions tightened (design D4): no NULL in a
/// column made `NOT NULL`, no duplicate of a key added.
fn checkKeptRows(a: std.mem.Allocator, gpa: std.mem.Allocator, env: plan.binder.Env, exec_env: exec.pipeline.Env, w: *const alter_mod.Working, t: *const exec.table.Table, from: []const u8, d: *types.Diagnostic) error{ Sql, OutOfMemory }!void {
    for (w.tightened.items) |c| {
        const name = w.old.columns[c].name;
        const q = try std.fmt.allocPrint(a, "SELECT 1 FROM {s} WHERE {s} IS NULL LIMIT 1", .{ from, try plan.binder.nameText(a, name) });
        if (try firstRow(a, gpa, env, exec_env, q, d) != null) {
            return d.fail(.constraint, "NULL value in column \"{s}\" of table \"{s}\" violates NOT NULL", .{ t.columns[c].name, t.name });
        }
    }
    for (w.added_keys.items) |k| {
        const key = w.keys.items[k];
        var cols: std.ArrayList(u8) = .empty;
        var cond: std.ArrayList(u8) = .empty;
        for (key.columns, 0..) |c, i| {
            const name = try plan.binder.nameText(a, w.old.columns[c].name);
            if (i > 0) {
                try cols.appendSlice(a, ", ");
                try cond.appendSlice(a, " AND ");
            }
            try cols.appendSlice(a, name);
            try cond.print(a, "{s} IS NOT NULL", .{name});
        }
        const q = try std.fmt.allocPrint(a, "SELECT {s} FROM {s} WHERE {s} GROUP BY {s} HAVING count(*) > 1 LIMIT 1", .{ cols.items, from, cond.items, cols.items });
        if (try firstRow(a, gpa, env, exec_env, q, d)) |values| {
            const index = for (t.keys, 0..) |tk, i| {
                if (tk.primary == key.primary and std.mem.eql(u16, tk.columns, key.columns)) break i;
            } else return d.fail(.internal, "a key added to table \"{s}\" vanished", .{t.name});
            return exec.insert.duplicateValues(d, t, &t.keys[index], values, env.time_zone);
        }
    }
}

/// The first row of a generated query's result, or null without one.
fn firstRow(a: std.mem.Allocator, gpa: std.mem.Allocator, env: plan.binder.Env, exec_env: exec.pipeline.Env, q: []const u8, d: *types.Diagnostic) error{ Sql, OutOfMemory }!?[]const Value {
    var failure: sql.parser.Failure = .{};
    const statement = sql.parser.parse(a, q, &failure) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.SyntaxError => return d.fail(.internal, "a query of ALTER TABLE does not parse: {s}", .{failure.message}),
    };
    const p = try plan.binder.bind(a, env, q, statement, d);
    var result: Result = .{ .arena = .init(a), .columns = &.{}, .batches = &.{}, .row_count = 0 };
    const columns = try a.alloc(Column, p.query.columns.len);
    for (columns, p.query.columns) |*c, src| c.* = .{ .name = src.name, .type = src.type };
    result.columns = columns;
    var sink: ResultSink = .{ .result = &result };
    try exec.pipeline.run(gpa, exec_env, &p, d, sink.asSink());
    for (sink.batches.items) |b| {
        if (b.len == 0) continue;
        const values = try a.alloc(Value, b.columns.len);
        for (values, b.columns) |*v, *col| v.* = col.get(0);
        return values;
    }
    return null;
}

/// A view of the altered table's catalog and whether `ALTER TABLE`
/// changes its text (design D6).
const ViewState = struct { schema: u64, schema_name: []const u8, name: []const u8, columns: []const []const u8, text: ?[]const u8 };

/// Every view of `part`'s catalog that binds before the change, with its
/// text rewritten where it names a renamed column or the renamed table.
fn viewsBefore(a: std.mem.Allocator, part: *Part, env_in: plan.binder.Env, w: *const alter_mod.Working, old: *const exec.table.Table, table_schema: *const catalog.Schema, d: *types.Diagnostic) error{ Sql, OutOfMemory }![]const ViewState {
    _ = d;
    const renames = try a.alloc(?[]const u8, old.columns.len);
    @memset(renames, null);
    var renamed = !std.mem.eql(u8, w.name, old.name);
    for (w.columns.items) |c| switch (c.source) {
        .old => |o| if (!std.mem.eql(u8, c.name, old.columns[o].name)) {
            renames[o] = c.name;
            renamed = true;
        },
        else => {},
    };
    const old_names = try a.alloc([]const u8, old.columns.len);
    for (old_names, old.columns) |*n, c| n.* = c.name;
    var out: std.ArrayList(ViewState) = .empty;
    for (part.work.schemas) |s| for (s.entries) |e| {
        const v = switch (e) {
            .view => |v| v,
            else => continue,
        };
        var watch: plan.binder.Watch = .{
            .view = .{ .catalog = part.catalog.name, .schema = s.name, .name = v.name },
            .table = .{ .catalog = part.catalog.name, .schema = table_schema.name, .name = old.name },
            .old_names = old_names,
            .renames = renames,
            .new_name = if (std.mem.eql(u8, w.name, old.name)) null else w.name,
        };
        var env = env_in;
        if (renamed) env.watch = &watch;
        if (!try viewBinds(a, env, part.catalog.name, s.name, v.name, null)) continue;
        const text = if (watch.edits.items.len > 0) try watch.apply(a, v.text) else null;
        try out.append(a, .{ .schema = s.id, .schema_name = s.name, .name = try a.dupe(u8, v.name), .columns = v.columns, .text = text });
    };
    return out.items;
}

/// Whether `SELECT * FROM` the view binds; its failure into `failed`.
fn viewBinds(a: std.mem.Allocator, env: plan.binder.Env, catalog_name: []const u8, schema: []const u8, view: []const u8, failed: ?*types.Diagnostic) error{OutOfMemory}!bool {
    const q = try std.fmt.allocPrint(a, "SELECT * FROM {f}.{f}.{f}", .{ quoted(catalog_name), quoted(schema), quoted(view) });
    var failure: sql.parser.Failure = .{};
    const statement = sql.parser.parse(a, q, &failure) catch |err| switch (err) {
        error.SyntaxError => return false,
        error.OutOfMemory => return error.OutOfMemory,
    };
    var vd: types.Diagnostic = .{ .arena = a };
    _ = plan.binder.bind(a, env, q, statement, failed orelse &vd) catch |err| switch (err) {
        error.Sql => return false,
        error.OutOfMemory => return error.OutOfMemory,
    };
    return true;
}

/// Puts the rewritten views into the working snapshot, then binds every
/// view that bound before; the first that no longer binds fails the
/// `ALTER TABLE` (design D6).
fn viewsAfter(a: std.mem.Allocator, gpa: std.mem.Allocator, tx: *Transaction, part: *Part, env: plan.binder.Env, views: []const ViewState, table: []const u8, d: *types.Diagnostic) error{ Sql, OutOfMemory }!void {
    for (views) |v| {
        const text = v.text orelse continue;
        const nv = try catalog.View.create(gpa, v.name, text, v.columns);
        defer nv.release(gpa);
        tx.setWork(part, try part.work.withEntry(gpa, v.schema, v.name, .{ .view = nv }));
    }
    for (views) |v| {
        var vd: types.Diagnostic = .{ .arena = a };
        if (try viewBinds(a, env, part.catalog.name, v.schema_name, v.name, &vd)) continue;
        const display = if (std.ascii.eqlIgnoreCase(v.schema_name, catalog.default_schema)) v.name else try std.fmt.allocPrint(a, "{s}.{s}", .{ v.schema_name, v.name });
        const prefix = try std.fmt.allocPrint(a, "view \"{s}\": ", .{display});
        const inner = if (std.mem.startsWith(u8, vd.message, prefix)) vd.message[prefix.len..] else vd.message;
        return d.failHint(.binding, "cannot alter table \"{s}\": view \"{s}\" would fail: {s}", .{ table, display, inner }, "change or drop the view first", .{});
    }
}

/// `SHOW CREATE TABLE` and `SHOW CREATE VIEW` (design D10): one row of
/// the column `sql`.
fn showCreate(a: std.mem.Allocator, env: plan.binder.Env, sc: sql.ast.ShowCreate, d: *types.Diagnostic, result: *Result) error{ Sql, OutOfMemory }!void {
    const qn = sc.name;
    const name: plan.binder.ObjectName = .{ .catalog = if (qn.catalog) |c| c.value else null, .schema = if (qn.schema) |s| s.value else null, .name = qn.name.value };
    const found = try env.tables.?.find(env.tables.?.ctx, name);
    const display = if (qn.schema) |s| try std.fmt.allocPrint(a, "{s}.{s}", .{ s.value, qn.name.value }) else qn.name.value;
    const kind = if (sc.kind == .table) "table" else "view";
    const sql_text = switch (found) {
        .table => |info| blk: {
            if (info.system) return d.fail(.binding, "\"{s}\" is a table of information_schema", .{display});
            if (sc.kind == .view) return d.failHint(.binding, "\"{s}\" is a table", .{display}, "SHOW CREATE TABLE shows tables", .{});
            try checkShowAccess(env, info.catalog, info.schema, info.name, "table", display, d);
            break :blk try alter_mod.createTableText(a, info.schema, info);
        },
        .view => |info| blk: {
            try checkShowAccess(env, info.catalog, info.schema, info.name, "view", display, d);
            break :blk try alter_mod.createViewText(a, info.schema, info);
        },
        .no_catalog => return noCatalog(d, qn.catalog.?.value),
        .no_schema => return d.fail(.binding, "schema \"{s}\" does not exist", .{qn.schema.?.value}),
        .ambiguous => return d.fail(.binding, "\"{s}\" is ambiguous: a schema and a catalog", .{qn.schema.?.value}),
        .missing => return d.fail(.binding, "{s} \"{s}\" does not exist", .{ kind, display }),
    };
    const ra = result.arena.allocator();
    const columns = try ra.alloc(Column, 1);
    columns[0] = .{ .name = "sql", .type = .varchar };
    const vectors = try ra.alloc(Vector, 1);
    vectors[0] = try Vector.init(ra, .varchar, 1);
    try vectors[0].set(ra, 0, .{ .varchar = try ra.dupe(u8, sql_text) });
    const batches = try ra.alloc(Batch, 1);
    batches[0] = .{ .len = 1, .columns = vectors };
    result.columns = columns;
    result.batches = batches;
    result.row_count = 1;
}

/// `SHOW CREATE` reads an object: a user who is no admin needs a
/// privilege on it (design D10).
fn checkShowAccess(env: plan.binder.Env, catalog_name: []const u8, schema: []const u8, name: []const u8, kind: []const u8, display: []const u8, d: *types.Diagnostic) error{ Sql, OutOfMemory }!void {
    const access = env.access orelse return;
    if (try access.allowed(access.ctx, .session, catalog_name, schema, name, .{ .select = true })) return;
    return d.fail(.permission, "permission denied for {s} \"{s}\"", .{ kind, display });
}

/// `CREATE VIEW` (design D5 of schemas-and-views): the existence checks,
/// then the query bound once for its errors and column names, then the
/// text stored.
fn createView(db: *Database, tx: *Transaction, rights: access_mod.Rights, a: std.mem.Allocator, env: plan.binder.Env, text: []const u8, cv: sql.ast.CreateView, d: *types.Diagnostic) error{ Sql, OutOfMemory }!void {
    const gpa = tx.gpa;
    const target = try targetOf(db, tx, cv.name, d);
    const part = target.part;
    const schema = target.schema;
    try mayCreate(a, rights, target, d);
    if (schema.find(cv.name.name.value)) |existing| {
        if (cv.if_not_exists) return;
        if (!cv.or_replace) return alreadyExists(a, schema, existing, d);
        if (existing == .table) return wrongKind(a, schema, existing, "CREATE OR REPLACE VIEW", d);
        try mustOwn(a, rights, target, existing, d);
    }
    try tx.writable(part, d);
    const def = try plan.binder.bindCreateView(a, env, text, cv, part.catalog.name, schema.name, d);
    const v = try catalog.View.create(gpa, cv.name.name.value, cv.query_span.text(text), def.columns);
    defer v.release(gpa);
    tx.setWork(part, try part.work.withEntry(gpa, schema.id, v.name, .{ .view = v }));
}

/// `DROP TABLE` and `DROP VIEW` (design D6 of schemas-and-views): `IF
/// EXISTS` skips only names (and schemas) that do not exist, never the
/// other kind.
fn dropObject(db: *Database, tx: *Transaction, rights: access_mod.Rights, name: sql.ast.QualifiedName, if_exists: bool, kind: std.meta.Tag(catalog.Entry), d: *types.Diagnostic) error{ Sql, OutOfMemory }!void {
    const word = if (kind == .table) "table" else "view";
    const target = targetOf(db, tx, name, d) catch |err| {
        if (err == error.Sql and if_exists and d.category == .binding) return;
        return err;
    };
    const schema = target.schema;
    const entry = schema.find(name.name.value) orelse {
        if (if_exists) return;
        return d.fail(.binding, "{s} \"{s}\" does not exist", .{ word, try displayName(d.arena, schema, name.name.value) });
    };
    if (entry != kind) return wrongKind(d.arena, schema, entry, if (kind == .table) "DROP TABLE" else "DROP VIEW", d);
    try mustOwn(d.arena, rights, target, entry, d);
    try tx.writable(target.part, d);
    tx.setWork(target.part, try target.part.work.withEntry(tx.gpa, schema.id, entry.name(), null));
}

/// `CREATE SCHEMA` (design D6 of schemas-and-views).
fn createSchema(db: *Database, tx: *Transaction, rights: access_mod.Rights, cs: sql.ast.CreateSchema, d: *types.Diagnostic) error{ Sql, OutOfMemory }!void {
    const catalog_name = if (cs.catalog) |c| c.value else catalog.catalog_name;
    if (introspection.isSchema(cs.name.value)) return reserved(d);
    const part = try catalogPart(db, tx, catalog_name) orelse return noCatalog(d, catalog_name);
    // CREATE on the catalog (design D1 of privileges-and-roles).
    if (!try access_mod.allowed(d.arena, rights, part.catalog, null, null, .{ .create = true })) {
        return d.failHint(.permission, "permission denied for catalog \"{s}\"", .{part.catalog.name}, "CREATE SCHEMA needs CREATE on the catalog", .{});
    }
    if (part.work.schema(cs.name.value)) |existing| {
        if (cs.if_not_exists) return;
        return d.fail(.binding, "schema \"{s}\" already exists", .{existing.name});
    }
    try tx.writable(part, d);
    const schema = try catalog.Schema.create(tx.gpa, part.catalog.next_id, cs.name.value, &.{});
    defer schema.release(tx.gpa);
    tx.setWork(part, try part.work.with(tx.gpa, schema.id, schema));
    part.catalog.next_id += 1;
}

/// `DROP SCHEMA` (design D6 of schemas-and-views): never `public`; a
/// schema with tables or views only with `CASCADE`.
fn dropSchema(db: *Database, tx: *Transaction, rights: access_mod.Rights, ds: sql.ast.DropSchema, d: *types.Diagnostic) error{ Sql, OutOfMemory }!void {
    const catalog_name = if (ds.catalog) |c| c.value else catalog.catalog_name;
    if (introspection.isSchema(ds.name.value)) return reserved(d);
    const part = try catalogPart(db, tx, catalog_name) orelse {
        if (ds.if_exists) return;
        return noCatalog(d, catalog_name);
    };
    if (std.ascii.eqlIgnoreCase(ds.name.value, catalog.default_schema)) {
        return d.fail(.binding, "schema \"public\" is the default schema and cannot be dropped", .{});
    }
    const schema = part.work.schema(ds.name.value) orelse {
        if (ds.if_exists) return;
        return d.fail(.binding, "schema \"{s}\" does not exist", .{ds.name.value});
    };
    try mustOwnSchema(d.arena, rights, part, schema, d);
    if (!ds.cascade and !schema.empty()) {
        return d.failHint(.binding, "schema \"{s}\" is not empty", .{schema.name}, "DROP SCHEMA {s} CASCADE drops its tables and views too", .{schema.name});
    }
    try tx.writable(part, d);
    tx.setWork(part, try part.work.with(tx.gpa, schema.id, null));
}

/// Fails with `permission` unless `rights` may create in the target's
/// schema: CREATE on it or its catalog, its owner, or a schema the
/// transaction created (design D1, D3 of privileges-and-roles).
fn mayCreate(a: std.mem.Allocator, rights: access_mod.Rights, target: Target, d: *types.Diagnostic) error{ Sql, OutOfMemory }!void {
    if (rights.admin or access_mod.createdSince(target.part.base, target.schema.name, null)) return;
    if (try access_mod.allowed(a, rights, target.part.catalog, target.schema.name, null, .{ .create = true })) return;
    return d.failHint(.permission, "permission denied for schema \"{s}\"", .{target.schema.name}, "creating a table or view needs CREATE on its schema", .{});
}

/// Fails with `permission` unless `rights` owns `entry` of the target's
/// schema (or the schema), or the transaction created it (design D3).
fn mustOwn(a: std.mem.Allocator, rights: access_mod.Rights, target: Target, entry: catalog.Entry, d: *types.Diagnostic) error{ Sql, OutOfMemory }!void {
    if (rights.admin or access_mod.createdSince(target.part.base, target.schema.name, entry.name())) return;
    if (try access_mod.owns(a, rights, target.part.catalog, target.schema.name, entry.name())) return;
    return d.fail(.permission, "must be the owner of {s} \"{s}\"", .{ entry.kind(), try displayName(a, target.schema, entry.name()) });
}

fn mustOwnSchema(a: std.mem.Allocator, rights: access_mod.Rights, part: *Part, schema: *const catalog.Schema, d: *types.Diagnostic) error{ Sql, OutOfMemory }!void {
    if (rights.admin or access_mod.createdSince(part.base, schema.name, null)) return;
    if (try access_mod.owns(a, rights, part.catalog, schema.name, null)) return;
    return d.fail(.permission, "must be the owner of schema \"{s}\"", .{schema.name});
}

/// `GRANT` and `REVOKE` (design D4, D12 of privileges-and-roles): of
/// roles, or of privileges on objects as committed, each object's grants
/// kept in its catalog.
fn grantStatement(db: *Database, a: std.mem.Allocator, rights: access_mod.Rights, g: sql.ast.Grant, d: *types.Diagnostic) error{ Sql, OutOfMemory }!void {
    if (g.roles.len > 0) return access_mod.grantRoles(db, a, rights, g, d);
    const verb = if (g.revoke) "REVOKE" else "GRANT";
    for (g.grantees) |m| _ = try access_mod.grantee(db, a, m.value, d);
    // The committed catalogs: a transaction of its own, never committed.
    const tx = try Transaction.begin(db.allocator(), &db.main, 0);
    defer tx.rollback();
    const Change = struct { cat: *catalogs.Catalog, prefix: []const []const u8, head: []const u8, privileges: access_mod.Privileges };
    var changes: std.ArrayList(Change) = .empty;
    var asked: access_mod.Privileges = .none;
    for (g.privileges) |p| asked = asked.join(switch (p) {
        .select => .{ .select = true },
        .insert => .{ .insert = true },
        .update => .{ .update = true },
        .delete => .{ .delete = true },
        .create => .{ .create = true },
    });
    for (g.objects) |o| switch (o) {
        .catalog => |c| {
            const part = try catalogPart(db, tx, c.value) orelse return noCatalog(d, c.value);
            try access_mod.requireAdmin(rights, try std.fmt.allocPrint(a, "{s} ON CATALOG", .{verb}), d);
            try changes.append(a, .{ .cat = part.catalog, .prefix = &.{}, .head = "grant/catalog", .privileges = if (g.all) .all else asked });
        },
        .schema => |sc| {
            const catalog_name = if (sc.catalog) |c| c.value else catalog.catalog_name;
            if (introspection.isSchema(sc.name.value)) return d.fail(.binding, "information_schema is read-only", .{});
            const part = try catalogPart(db, tx, catalog_name) orelse return noCatalog(d, catalog_name);
            const schema = part.work.schema(sc.name.value) orelse return d.fail(.binding, "schema \"{s}\" does not exist", .{sc.name.value});
            try mustOwnSchema(a, rights, part, schema, d);
            const prefix = try a.dupe([]const u8, &.{schema.name});
            try changes.append(a, .{ .cat = part.catalog, .prefix = prefix, .head = "grant/schema", .privileges = if (g.all) .all else asked });
        },
        .table => |qn| {
            const target = try targetOf(db, tx, qn, d);
            const entry = target.schema.find(qn.name.value) orelse return d.fail(.binding, "table \"{s}\" does not exist", .{try displayName(a, target.schema, qn.name.value)});
            const fits: access_mod.Privileges = if (entry == .view) .view else .table;
            if (!fits.covers(asked)) {
                const extra = asked.without(fits).first();
                if (entry == .view) return d.failHint(.binding, "{s} cannot be granted on view \"{s}\"", .{ extra, try displayName(a, target.schema, entry.name()) }, "views are read with SELECT only", .{});
                return d.failHint(.binding, "{s} cannot be granted on table \"{s}\"", .{ extra, try displayName(a, target.schema, entry.name()) }, "CREATE is granted on schemas and catalogs", .{});
            }
            try mustOwn(a, rights, target, entry, d);
            const prefix = try a.dupe([]const u8, &.{ target.schema.name, entry.name() });
            try changes.append(a, .{ .cat = target.part.catalog, .prefix = prefix, .head = "grant/object", .privileges = if (g.all) fits else asked });
        },
    };
    // Per catalog, one change of every grantee's entry.
    for (changes.items) |c| {
        const store = access_mod.store(c.cat);
        var pairs: std.ArrayList(storage.directory.AccessPair) = .empty;
        for (g.grantees) |m| {
            var parts: std.ArrayList([]const u8) = .empty;
            try parts.appendSlice(a, c.prefix);
            try parts.append(a, m.value);
            const k = try access_mod.key(a, c.head, parts.items);
            const before: access_mod.Privileges = if (store.map.get(k)) |v| .parse(v) else .none;
            const after = if (g.revoke) before.without(c.privileges) else before.join(c.privileges);
            if (after == before) continue;
            const buf = try a.create([5]u8);
            try pairs.append(a, .{ .key = k, .value = if (after.isEmpty()) null else try a.dupe(u8, after.text(buf)) });
        }
        try access_mod.save(db, c.cat, pairs.items, d);
    }
}

/// One row of the `BIGINT` column `count`.
fn countResult(result: *Result, rows: u64) error{OutOfMemory}!void {
    const ra = result.arena.allocator();
    const columns = try ra.alloc(Column, 1);
    columns[0] = .{ .name = "count", .type = .bigint };
    const vectors = try ra.alloc(Vector, 1);
    vectors[0] = try Vector.init(ra, .bigint, 1);
    try vectors[0].set(ra, 0, .{ .int = @intCast(rows) });
    const batches = try ra.alloc(Batch, 1);
    batches[0] = .{ .len = 1, .columns = vectors };
    result.columns = columns;
    result.batches = batches;
    result.row_count = 1;
    result.count = rows;
}

/// `current_setting(name)` for the binder: the value in its type, or a
/// `binding` failure for an unknown name (design D3 of
/// typed-current-setting).
fn settingValue(ctx: *anyopaque, a: std.mem.Allocator, name: []const u8, d: *types.Diagnostic) error{ Sql, OutOfMemory }!plan.binder.Env.SettingValue {
    const s: *Session = @ptrCast(@alignCast(ctx));
    return switch (try s.db.view(&s.settings).typed(a, try settings.findOrFail(name, d))) {
        .text => |v| .{ .varchar = v },
        .bigint => |v| .{ .bigint = v },
        .list => |v| .{ .list = v },
        .boolean => |v| .{ .boolean = v },
    };
}

/// `SHOW name`: one row of the `VARCHAR` columns `name` and `value` (NULL
/// for `data_dir` in memory).
fn showSetting(s: *Session, name: []const u8, d: *types.Diagnostic, result: *Result) error{ Sql, OutOfMemory }!void {
    const setting = try settings.findOrFail(name, d);
    const ra = result.arena.allocator();
    const columns = try ra.alloc(Column, 2);
    columns[0] = .{ .name = "name", .type = .varchar };
    columns[1] = .{ .name = "value", .type = .varchar };
    const vectors = try ra.alloc(Vector, 2);
    vectors[0] = try Vector.init(ra, .varchar, 1);
    try vectors[0].set(ra, 0, .{ .varchar = setting.name() });
    vectors[1] = try Vector.init(ra, .varchar, 1);
    const value = try s.db.view(&s.settings).value(ra, setting);
    try vectors[1].set(ra, 0, if (value) |v| .{ .varchar = v } else .null);
    const batches = try ra.alloc(Batch, 1);
    batches[0] = .{ .len = 1, .columns = vectors };
    result.columns = columns;
    result.batches = batches;
    result.row_count = 1;
}

/// Copies every pushed batch into the result's arena.
const ResultSink = struct {
    result: *Result,
    batches: std.ArrayList(Batch) = .empty,

    fn asSink(s: *ResultSink) exec.pipeline.Sink {
        return .{ .ctx = s, .push = push };
    }

    fn push(ctx: *anyopaque, batch: *const Batch) exec.pipeline.Error!exec.pipeline.Flow {
        const s: *ResultSink = @ptrCast(@alignCast(ctx));
        const ra = s.result.arena.allocator();
        try s.batches.append(ra, try copyBatch(ra, s.result.columns, batch));
        s.result.row_count += batch.len;
        return .more;
    }
};

/// A copy of `batch` in `ra`, its columns of the types of `columns`.
fn copyBatch(ra: std.mem.Allocator, columns: []const Column, batch: *const Batch) error{OutOfMemory}!Batch {
    const vectors = try ra.alloc(Vector, batch.columns.len);
    for (vectors, batch.columns, columns) |*dst, *src, c| {
        dst.* = try Vector.init(ra, c.type, batch.len);
        for (0..batch.len) |ii| {
            const i: u32 = @intCast(ii);
            try dst.set(ra, i, src.get(i));
        }
    }
    return .{ .len = batch.len, .columns = vectors };
}

// Tests -------------------------------------------------------------------

const testing = std.testing;

fn columnSummary(a: std.mem.Allocator, r: *const Result) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (r.columns, 0..) |c, i| try out.print(a, "{s}{s} {f}", .{ if (i == 0) "" else " | ", c.name, c.type });
    return out.items;
}

fn expectColumns(s: *Session, text: []const u8, expected: []const u8) !void {
    var outcome = try s.execute(text);
    defer outcome.deinit();
    switch (outcome) {
        .failure => |f| {
            std.debug.print("{s}: {f}\n", .{ text, &f });
            return error.TestUnexpectedResult;
        },
        .result => |*r| {
            var arena = std.heap.ArenaAllocator.init(testing.allocator);
            defer arena.deinit();
            try testing.expectEqualStrings(expected, try columnSummary(arena.allocator(), r));
        },
    }
}

test "Session.prepare: parameter types and result columns, nothing kept (design D7 of statement-parameters)" {
    var db = Database.init(testing.allocator, testing.io, .{});
    defer db.deinit();
    var s = db.session();
    defer s.deinit();
    try expectOk(&s, "CREATE TABLE p (id INTEGER, name VARCHAR)");

    {
        const outcome = try s.prepare("SELECT name, id + ? AS n FROM p WHERE id = ?");
        const p = outcome.prepared;
        defer p.destroy();
        try testing.expectEqual(2, p.types.len);
        // Next to an INTEGER column: INTEGER (the sum is BIGINT).
        try testing.expect(p.types[0].eql(.integer));
        try testing.expect(p.types[1].eql(.integer));
        const columns = p.columns.?;
        try testing.expectEqual(2, columns.len);
        try testing.expectEqualStrings("name", columns[0].name);
        try testing.expect(columns[0].type.eql(.varchar));
        try testing.expectEqualStrings("n", columns[1].name);
        try testing.expect(columns[1].type.eql(.bigint));
    }
    {
        const outcome = try s.prepare("INSERT INTO p VALUES ($1, $2)");
        const p = outcome.prepared;
        defer p.destroy();
        try testing.expect(p.types[0].eql(.integer));
        try testing.expect(p.types[1].eql(.varchar));
        try testing.expect(p.columns == null);
    }
    {
        // A statement without parameters, not bound.
        const outcome = try s.prepare("CREATE TABLE q (a INTEGER)");
        const p = outcome.prepared;
        defer p.destroy();
        try testing.expectEqual(0, p.types.len);
    }
    {
        var outcome: PrepareOutcome = try s.prepare("SELECT nope + $1");
        defer outcome.failure.deinit();
        try testing.expectEqual(Category.binding, outcome.failure.category);
    }
    {
        var outcome: PrepareOutcome = try s.prepare("PREPARE x AS SELECT 1");
        defer outcome.failure.deinit();
        try testing.expectEqual(Category.syntax, outcome.failure.category);
    }
    // Nothing is kept, and the statements PREPARE keeps are apart.
    try testing.expectEqual(0, s.prepared.items.len);
    try expectOk(&s, "PREPARE a AS SELECT 1");
    const outcome = try s.prepare("SELECT 2");
    outcome.prepared.destroy();
    try testing.expectEqual(1, s.prepared.items.len);
    try testing.expectEqualStrings("a", s.prepared.items[0].name);
}

fn ingestValue(ctx: *const anyopaque, row: u32) Value {
    const values: *const []const Value = @ptrCast(@alignCast(ctx));
    return values.*[row];
}

test "ingest creates, appends, replaces and rolls back (design D4 of bulk-ingest)" {
    var db = Database.init(testing.allocator, testing.io, .{});
    defer db.deinit();
    var s = db.session();
    defer s.deinit();
    const ids: []const Value = &.{ .{ .int = 1 }, .{ .int = 2 } };
    const names: []const Value = &.{ .{ .varchar = "a" }, .null };
    const columns = [_]ingest_mod.Column{ .{ .name = "id", .type = .bigint, .not_null = true }, .{ .name = "Name", .type = .varchar } };
    const batch: ingest_mod.Batch = .{ .len = 2, .columns = &.{ .{ .ctx = @ptrCast(&ids), .get = ingestValue }, .{ .ctx = @ptrCast(&names), .get = ingestValue } } };
    var req: ingest_mod.Request = .{ .table = "t", .columns = &columns, .batches = &.{batch}, .if_missing = .create, .if_exists = .fail };
    try testing.expectEqual(@as(u64, 2), (try s.ingest(&req)).count);
    try expectText(&s, "SELECT string_agg(column_name || ' ' || data_type || ' ' || is_nullable, ', ') FROM information_schema.columns WHERE table_name = 't'", "id BIGINT NO, Name VARCHAR YES");
    {
        var o = try s.ingest(&req);
        defer o.failure.deinit();
        try testing.expect(std.mem.indexOf(u8, o.failure.message, "already exists") != null);
    }
    req.if_exists = .append;
    try testing.expectEqual(@as(u64, 2), (try s.ingest(&req)).count);
    try expectText(&s, "SELECT count(*) FROM t", "4");
    req.if_exists = .replace;
    try testing.expectEqual(@as(u64, 2), (try s.ingest(&req)).count);
    try expectText(&s, "SELECT count(*) FROM t", "2");
    // In an open transaction: undone by ROLLBACK.
    try expectOk(&s, "BEGIN");
    req.table = "u";
    try testing.expectEqual(@as(u64, 2), (try s.ingest(&req)).count);
    try expectText(&s, "SELECT count(*) FROM u", "2");
    try expectOk(&s, "ROLLBACK");
    try expectFailure(&s, "SELECT * FROM u", .binding, "does not exist");
}

test "prepared statements with typed values, rows and counts (design D2, D5 to D8 of flight-sql-prepared-statements)" {
    var db = Database.init(testing.allocator, testing.io, .{});
    defer db.deinit();
    var s = db.session();
    defer s.deinit();
    try expectOk(&s, "CREATE TABLE p (id INTEGER, name VARCHAR)");

    // Result.count: set for counted statements only.
    {
        var o = try s.execute("INSERT INTO p VALUES (1, 'alice'), (2, 'bob')");
        defer o.deinit();
        try testing.expectEqual(@as(?u64, 2), o.result.count);
        var q = try s.execute("SELECT 1");
        defer q.deinit();
        try testing.expectEqual(@as(?u64, null), q.result.count);
        var d = try s.execute("DELETE FROM p WHERE id = 99");
        defer d.deinit();
        try testing.expectEqual(@as(?u64, 0), d.result.count);
    }

    // Returns rows: parsed only.
    try testing.expect(try s.returnsRows("SELECT 1"));
    try testing.expect(try s.returnsRows("SHOW threads"));
    try testing.expect(try s.returnsRows("SHOW TABLES"));
    try testing.expect(try s.returnsRows("DESCRIBE p"));
    try testing.expect(!(try s.returnsRows("INSERT INTO p VALUES (3, 'c')")));
    try testing.expect(!(try s.returnsRows("SELEC 1")));
    try expectOk(&s, "PREPARE q AS SELECT 1");
    try expectOk(&s, "PREPARE i AS INSERT INTO p VALUES (9, 'z')");
    try testing.expect(try s.returnsRows("EXECUTE q"));
    try testing.expect(!(try s.returnsRows("EXECUTE i")));
    try testing.expect(!(try s.returnsRows("EXECUTE nope")));

    // Prepared SHOW and DESCRIBE report their columns.
    inline for (.{ .{ "SHOW threads", "value" }, .{ "SHOW TABLES", "table_type" }, .{ "DESCRIBE p", "default" } }) |case| {
        const outcome = try s.prepare(case[0]);
        const p = outcome.prepared;
        defer p.destroy();
        const columns = p.columns.?;
        try testing.expectEqualStrings(case[1], columns[columns.len - 1].name);
    }

    const by_id = (try s.prepare("SELECT name FROM p WHERE id = $1")).prepared;
    defer by_id.destroy();
    // A typed value, converted by assignment.
    {
        var o = try s.openPrepared(by_id, &.{.{ .type = .bigint, .value = .{ .int = 2 } }});
        try testing.expect(o == .query);
        defer o.query.deinit();
        o.query.stream();
        var next = o.query.next();
        try testing.expect(next == .chunk);
        defer next.chunk.destroy(db.allocator());
        try testing.expectEqualStrings("bob", next.chunk.batch.columns[0].get(0).varchar);
    }
    // Untyped text, read as a quoted literal; a NULL; a failing one.
    {
        var text: [1]u8 = .{'1'};
        var o = try s.openPrepared(by_id, &.{.{ .type = .varchar, .value = .{ .varchar = &text }, .untyped = true }});
        defer o.query.deinit();
        // The value was copied: changing the caller's bytes changes nothing.
        text[0] = '2';
        o.query.stream();
        var next = o.query.next();
        defer next.chunk.destroy(db.allocator());
        try testing.expectEqualStrings("alice", next.chunk.batch.columns[0].get(0).varchar);
    }
    {
        var o = try s.openPrepared(by_id, &.{.{ .type = .null, .value = .null }});
        defer o.query.deinit();
        o.query.stream();
        try testing.expect(o.query.next() == .end);
    }
    {
        var o = try s.openPrepared(by_id, &.{.{ .type = .varchar, .value = .{ .varchar = "it's" }, .untyped = true }});
        defer o.failure.deinit();
        try testing.expectEqual(Category.type, o.failure.category);
        try testing.expect(std.mem.indexOf(u8, o.failure.message, "it's") != null);
    }
    {
        var o = try s.openPrepared(by_id, &.{});
        defer o.failure.deinit();
        try testing.expectEqual(Category.binding, o.failure.category);
        try testing.expect(std.mem.indexOf(u8, o.failure.message, "parameter") != null);
    }

    // Rows: summed counts; a failing row rolls the batch back.
    const insert = (try s.prepare("INSERT INTO p VALUES ($1, $2)")).prepared;
    defer insert.destroy();
    {
        const rows: []const []const ParameterValue = &.{
            &.{ .{ .type = .integer, .value = .{ .int = 3 } }, .{ .type = .varchar, .value = .{ .varchar = "carol" } } },
            &.{ .{ .type = .integer, .value = .{ .int = 4 } }, .{ .type = .varchar, .value = .{ .varchar = "dave" } } },
        };
        const o = try s.executeRows(insert, rows);
        try testing.expectEqual(@as(u64, 2), o.count);
        try testing.expect(s.transaction == null);
    }
    {
        const rows: []const []const ParameterValue = &.{
            &.{ .{ .type = .varchar, .value = .{ .varchar = "5" }, .untyped = true }, .{ .type = .varchar, .value = .{ .varchar = "eve" } } },
            &.{ .{ .type = .varchar, .value = .{ .varchar = "x" }, .untyped = true }, .{ .type = .varchar, .value = .{ .varchar = "frank" } } },
        };
        var o = try s.executeRows(insert, rows);
        defer o.failure.deinit();
        try testing.expectEqual(Category.type, o.failure.category);
        try testing.expect(s.transaction == null);
    }
    var count = try s.execute("SELECT count(*) FROM p");
    defer count.deinit();
    try testing.expectEqual(@as(i64, 4), count.result.batches[0].columns[0].get(0).int);
    // One row inside an open transaction is a statement of it.
    try expectOk(&s, "BEGIN");
    {
        const rows: []const []const ParameterValue = &.{&.{ .{ .type = .integer, .value = .{ .int = 5 } }, .{ .type = .null, .value = .null } }};
        const o = try s.executeRows(insert, rows);
        try testing.expectEqual(@as(u64, 1), o.count);
        try testing.expect(s.transaction != null);
    }
    try expectOk(&s, "ROLLBACK");
}

test "results have named, typed columns and rows" {
    var db = Database.init(testing.allocator, testing.io, .{});
    defer db.deinit();
    var s = db.session();
    defer s.deinit();
    var outcome = try s.execute("SELECT y, x FROM (VALUES (1, 'a'), (2, 'a string longer than twelve')) AS t(x, y)");
    defer outcome.deinit();
    const r = &outcome.result;
    try testing.expectEqual(2, r.row_count);
    var it = r.rows();
    try testing.expect(it.next());
    try testing.expectEqualStrings("a", it.value(0).varchar);
    try testing.expectEqual(Value{ .int = 1 }, it.value(1));
    try testing.expect(it.next());
    try testing.expectEqualStrings("a string longer than twelve", it.value(0).varchar);
    try testing.expect(!it.next());
}

test "column names and types through the session API" {
    var db = Database.init(testing.allocator, testing.io, .{});
    defer db.deinit();
    var s = db.session();
    defer s.deinit();
    // query-execution: Empty result keeps its columns
    try expectColumns(&s, "SELECT 1 AS x WHERE false", "x BIGINT");
    // Result column names
    try expectColumns(&s, "SELECT 1 + 2, upper('a'), x * 2 FROM (VALUES (1)) AS t(x)", "1 + 2 BIGINT | upper('a') VARCHAR | x * 2 BIGINT");
    try expectColumns(&s, "SELECT UPPER(  'a'  ),  1\n+   2", "UPPER( 'a' ) VARCHAR | 1 + 2 BIGINT");
    try expectColumns(&s, "SELECT x, t.y, x + 1 AS z FROM (VALUES (1, 2)) AS t(x, y)", "x BIGINT | y BIGINT | z BIGINT");
    try expectColumns(&s, "SELECT 1 + 1, 1 + 1, 1 + 1", "1 + 1 BIGINT | 1 + 1_1 BIGINT | 1 + 1_2 BIGINT");
    try expectColumns(&s, "SELECT \"x + 1\" FROM (SELECT x + 1 FROM (VALUES (1)) AS t(x)) AS s", "x + 1 BIGINT");
    // Name matching
    try expectColumns(&s, "SELECT customerid, CUSTOMERID AS c FROM (SELECT 1 AS CustomerID) AS t", "CustomerID BIGINT | c BIGINT");
    // Execute SQL queries without tables
    try expectColumns(&s, "SELECT 1 + 2 AS three, 'a' || 'b' AS s", "three BIGINT | s VARCHAR");
    try expectColumns(&s, "VALUES (1, 'a'), (2, 'b')", "column1 BIGINT | column2 VARCHAR");
    try expectColumns(&s, "SELECT t.*, 0 AS z FROM (VALUES (1, 'a')) AS t(x, y)", "x BIGINT | y VARCHAR | z BIGINT");
    // query-execution spec, "SELECT * EXCLUDE and REPLACE" and "DISTINCT ON".
    try expectColumns(&s, "SELECT * EXCLUDE (X, \"y\") FROM (VALUES (1, 3, 'a')) AS t(g, x, y)", "g BIGINT");
    try expectColumns(&s, "SELECT * EXCLUDE x FROM (VALUES (1, 3, 'a')) AS t(g, x, y)", "g BIGINT | y VARCHAR");
    try expectColumns(&s, "SELECT * EXCLUDE (g) FROM (VALUES (1, 3, 'a')) AS t(g, x, y) JOIN (VALUES (1, 9)) AS u(g, z) ON t.g = u.g", "x BIGINT | y VARCHAR | z BIGINT");
    try expectColumns(&s, "SELECT * EXCLUDE (t.g) FROM (VALUES (1, 3, 'a')) AS t(g, x, y) JOIN (VALUES (1, 9)) AS u(g, z) ON t.g = u.g", "x BIGINT | y VARCHAR | g BIGINT | z BIGINT");
    try expectColumns(&s, "SELECT * EXCLUDE (g) FROM (VALUES (1, 3, 'a')) AS t(g, x, y) JOIN (VALUES (1, 9)) AS u(g, z) USING (g)", "x BIGINT | y VARCHAR | z BIGINT");
    try expectColumns(&s, "SELECT t.* EXCLUDE (x), u.* FROM (VALUES (1, 3, 'a')) AS t(g, x, y), (VALUES (1, 9)) AS u(g, z)", "g BIGINT | y VARCHAR | g BIGINT | z BIGINT");
    try expectColumns(&s, "SELECT * REPLACE (x * 10 AS x) FROM (VALUES (1, 3, 'a')) AS t(g, x, y)", "g BIGINT | x BIGINT | y VARCHAR");
    try expectColumns(&s, "SELECT * REPLACE (upper(y) AS y, 'q' AS g) FROM (VALUES (1, 3, 'a')) AS t(g, x, y)", "g VARCHAR | x BIGINT | y VARCHAR");
    try expectColumns(&s, "SELECT * EXCLUDE (g) REPLACE (x + 1 AS x) FROM (VALUES (1, 3, 'a')) AS t(g, x, y)", "x BIGINT | y VARCHAR");
    try expectColumns(&s, "SELECT * REPLACE (t.g * 10 AS g) FROM (VALUES (1, 3, 'a')) AS t(g, x, y) JOIN (VALUES (1, 9)) AS u(g, z) ON t.g = u.g", "g BIGINT | x BIGINT | y VARCHAR | g BIGINT | z BIGINT");
    try expectColumns(&s, "SELECT * EXCLUDE (g, x, y), 0 AS zero FROM (VALUES (1, 3, 'a')) AS t(g, x, y)", "zero BIGINT");
    try expectColumns(&s, "SELECT 1 AS exclude, replace('ab', 'a', 'c') AS replace", "exclude BIGINT | replace VARCHAR");
    try expectColumns(&s, "SELECT 2 exclude", "exclude BIGINT");
    try expectColumns(&s, "SELECT DISTINCT ON (a) g AS a, x FROM (VALUES (1, 3)) AS t(g, x) ORDER BY a, x", "a BIGINT | x BIGINT");
    try expectColumns(&s, "SELECT DISTINCT ON (g) x FROM (VALUES (1, 3)) AS t(g, x) ORDER BY g % 2", "x BIGINT");
    // Aggregate functions: columns named after their text
    try expectColumns(&s, "SELECT 1 + 2, upper('a'), count(*) FROM (VALUES (1)) AS t(x)", "1 + 2 BIGINT | upper('a') VARCHAR | count(*) BIGINT");
    // GROUP BY: grouping and ordering by expressions; no rows keep their columns
    try expectColumns(&s, "SELECT x % 2, count(*) FROM (VALUES (1), (2), (3)) AS t(x) GROUP BY x % 2 ORDER BY x % 2", "x % 2 BIGINT | count(*) BIGINT");
    try expectColumns(&s, "SELECT x, count(*) FROM (VALUES (1)) AS t(x) WHERE x > 5 GROUP BY x", "x BIGINT | count(*) BIGINT");
}

test "introspection: version() and the columns of the listing statements (sql-admin spec)" {
    var db = Database.init(testing.allocator, testing.io, .{});
    defer db.deinit();
    var s = db.session();
    defer s.deinit();
    {
        var outcome = try s.execute("SELECT version() AS v");
        defer outcome.deinit();
        var it = outcome.result.rows();
        try testing.expect(it.next());
        try testing.expectEqualStrings("scratchdb " ++ build_options.version, it.value(0).varchar);
    }
    try expectColumns(&s, "SHOW TABLES", "table_catalog VARCHAR | table_schema VARCHAR | table_name VARCHAR | table_type VARCHAR");
    try expectColumns(&s, "SHOW SCHEMAS", "catalog_name VARCHAR | schema_name VARCHAR");
    try expectColumns(&s, "SHOW DATABASES", "database_name VARCHAR | data_dir VARCHAR");
    try expectColumns(&s, "DESCRIBE SELECT 1 AS x", "column_name VARCHAR | data_type VARCHAR | is_nullable VARCHAR | key VARCHAR | default VARCHAR");
    try expectColumns(&s, "SELECT * FROM information_schema.columns", "table_catalog VARCHAR | table_schema VARCHAR | table_name VARCHAR | column_name VARCHAR | ordinal_position INTEGER | column_default VARCHAR | is_nullable VARCHAR | data_type VARCHAR");
    // A view over `columns` is listed in `columns` itself (design D3).
    var outcome = try s.execute("CREATE VIEW cv AS SELECT column_name FROM information_schema.columns");
    outcome.deinit();
    outcome = try s.execute("SELECT data_type FROM information_schema.columns WHERE table_name = 'cv'");
    defer outcome.deinit();
    var it = outcome.result.rows();
    try testing.expect(it.next());
    try testing.expectEqualStrings("VARCHAR", it.value(0).varchar);
    try testing.expect(!it.next());
}

test "failures carry category, message and hint" {
    var db = Database.init(testing.allocator, testing.io, .{});
    defer db.deinit();
    var s = db.session();
    defer s.deinit();
    const cases = [_]struct { text: []const u8, category: Category, fragment: []const u8, hint: ?[]const u8 }{
        .{ .text = "SELEC 1", .category = .syntax, .fragment = "SELEC", .hint = null },
        .{ .text = "SELECT foo", .category = .binding, .fragment = "\"foo\"", .hint = null },
        .{ .text = "SELECT CAST('abc' AS INTEGER)", .category = .type, .fragment = "abc", .hint = null },
        .{ .text = "SELECT x / 0 FROM (VALUES (1)) AS t(x)", .category = .execution, .fragment = "division by zero", .hint = "NULLIF" },
    };
    for (cases) |case| {
        var outcome = try s.execute(case.text);
        defer outcome.deinit();
        const f = outcome.failure;
        try testing.expectEqual(case.category, f.category);
        try testing.expect(std.mem.indexOf(u8, f.message, case.fragment) != null);
        if (case.hint) |h| try testing.expect(std.mem.indexOf(u8, f.hint.?, h) != null);
    }
    var outcome = try s.execute("SELECT 1 / 0");
    defer outcome.deinit();
    var buf: [256]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try w.print("{f}", .{&outcome.failure});
    try testing.expect(std.mem.startsWith(u8, w.buffered(), "Error [execution]: division by zero in 1 / 0\nHint: "));
}

fn expectText(s: *Session, text: []const u8, expected: []const u8) !void {
    var outcome = try s.execute(text);
    defer outcome.deinit();
    switch (outcome) {
        .failure => |f| {
            std.debug.print("{s}: {f}\n", .{ text, &f });
            return error.TestUnexpectedResult;
        },
        .result => |*r| {
            var arena = std.heap.ArenaAllocator.init(testing.allocator);
            defer arena.deinit();
            var it = r.rows();
            try testing.expect(it.next());
            try testing.expectEqualStrings(expected, try types.value.toText(arena.allocator(), it.value(0), r.columns[0].type, r.time_zone));
            try testing.expect(!it.next());
        },
    }
}

test "settings are per session" {
    // sql-admin spec, "Settings are per session"; SET returns no columns
    // and no rows, SHOW the columns name and value.
    var db = Database.init(testing.allocator, testing.io, .{});
    defer db.deinit();
    var one = db.session();
    defer one.deinit();
    var two = db.session();
    defer two.deinit();
    {
        var outcome = try one.execute("SET TimeZone = 'Asia/Tokyo'");
        defer outcome.deinit();
        try testing.expectEqual(0, outcome.result.columns.len);
        try testing.expectEqual(0, outcome.result.row_count);
    }
    try expectColumns(&one, "SHOW TimeZone", "name VARCHAR | value VARCHAR");
    try expectText(&one, "SELECT current_setting('TimeZone')", "Asia/Tokyo");
    try expectText(&two, "SELECT current_setting('TimeZone')", "UTC");
    // A database opened with another default.
    var tokyo = Database.init(testing.allocator, testing.io, .{ .time_zone = "Asia/Tokyo" });
    defer tokyo.deinit();
    var three = tokyo.session();
    defer three.deinit();
    try expectText(&three, "SELECT TIMESTAMPTZ '2024-07-01 12:00+00'", "2024-07-01 21:00:00+09");
    // An unknown default falls back to UTC.
    var nowhere = Database.init(testing.allocator, testing.io, .{ .time_zone = "Nowhere/City" });
    defer nowhere.deinit();
    var four = nowhere.session();
    defer four.deinit();
    try expectText(&four, "SELECT current_setting('TimeZone')", "UTC");
}

test "without a time zone database" {
    // sql-types spec, "Without a time zone database": offsets and UTC work,
    // names fail with a message naming the directory.
    var db = Database.init(testing.allocator, testing.io, .{ .zoneinfo_dir = ".zig-cache/tmp/no-such-zoneinfo" });
    defer db.deinit();
    var s = db.session();
    defer s.deinit();
    try expectText(&s, "SELECT TIMESTAMPTZ '2024-07-01 12:00+00' AT TIME ZONE '+02:00'", "2024-07-01 14:00:00");
    try expectText(&s, "SELECT TIMESTAMPTZ '2024-07-01 12:00+00' AT TIME ZONE 'UTC'", "2024-07-01 12:00:00");
    var outcome = try s.execute("SELECT TIMESTAMPTZ '2024-07-01 12:00+00' AT TIME ZONE 'Europe/Berlin'");
    defer outcome.deinit();
    try testing.expectEqual(Category.execution, outcome.failure.category);
    try testing.expect(std.mem.indexOf(u8, outcome.failure.message, "Europe/Berlin") != null);
    try testing.expect(std.mem.indexOf(u8, outcome.failure.message, ".zig-cache/tmp/no-such-zoneinfo") != null);
}

test "AT TIME ZONE binds tighter than + and leaves AT a name" {
    // query-execution spec, "Precedence": the column names.
    var db = Database.init(testing.allocator, testing.io, .{});
    defer db.deinit();
    var s = db.session();
    defer s.deinit();
    try expectColumns(&s, "SELECT TIMESTAMPTZ '2024-07-01 12:00+00' AT TIME ZONE 'Europe/Berlin' + INTERVAL '1 hour' AS a, x at FROM (VALUES (1)) AS t(x)", "a TIMESTAMP | at BIGINT");
    try expectText(&s, "SELECT TIMESTAMPTZ '2024-07-01 12:00+00' AT TIME ZONE 'Europe/Berlin' + INTERVAL '1 hour'", "2024-07-01 15:00:00");
}

test "a type added at runtime" {
    // Design D3 of numeric-types: only Zig code adds types in this step.
    var db = Database.init(testing.allocator, testing.io, .{});
    defer db.deinit();
    _ = try db.types.add(db.allocator(), "label", .varchar);
    try testing.expectError(error.NameTaken, db.types.add(db.allocator(), "INTEGER", .bigint));
    try testing.expectError(error.NameTaken, db.types.add(db.allocator(), "Label", .bigint));
    var s = db.session();
    defer s.deinit();
    {
        var outcome = try s.execute("SELECT typeof(CAST(NULL AS label)) AS t, CAST(NULL AS label) AS v");
        defer outcome.deinit();
        try expectColumns(&s, "SELECT CAST(NULL AS label) AS v", "v LABEL");
        var it = outcome.result.rows();
        try testing.expect(it.next());
        try testing.expectEqualStrings("LABEL", it.value(0).varchar);
        try testing.expectEqual(Value.null, it.value(1));
    }
    const failures = [_]struct { []const u8, Category, []const u8 }{
        .{ "SELECT CAST('x' AS label)", .type, "LABEL" },
        .{ "SELECT CAST(CAST(NULL AS label) AS VARCHAR)", .type, "LABEL" },
        .{ "SELECT CAST(NULL AS label) = 'x'", .type, "LABEL" },
        .{ "SELECT CAST(NULL AS label(3))", .type, "LABEL" },
    };
    for (failures) |f| {
        var outcome = try s.execute(f[0]);
        defer outcome.deinit();
        try testing.expectEqual(f[1], outcome.failure.category);
        try testing.expect(std.mem.indexOf(u8, outcome.failure.message, f[2]) != null);
    }
}

test "statement memory is released" {
    var db = Database.init(testing.allocator, testing.io, .{});
    defer db.deinit();
    var s = db.session();
    defer s.deinit();
    // Only the session's entry in the activity list (design D1 of
    // sessions-and-kill).
    try testing.expect(db.bytesUsed() < 1024);
    // The first statement makes the catalog's first snapshot.
    try expectOk(&s, "SELECT 1");
    const catalog_bytes = db.bytesUsed();
    var outcome = try s.execute("SELECT x || ' and a long suffix' FROM (VALUES ('a'), ('b')) AS t(x)");
    // Only the result remains allocated.
    try testing.expect(db.bytesUsed() > catalog_bytes);
    outcome.deinit();
    try testing.expectEqual(catalog_bytes, db.bytesUsed());
    var failed = try s.execute("SELECT 10 / x FROM (VALUES (5), (0)) AS t(x)");
    failed.deinit();
    try testing.expectEqual(catalog_bytes, db.bytesUsed());
}

test "running out of memory is a resources failure" {
    // Fail an allocation in the middle of execution; the failure itself is
    // still reported (its strings are small and allocated after the failure).
    var fail_index: usize = 1;
    var saw_resources = false;
    while (fail_index < 200) : (fail_index += 7) {
        var failing = std.testing.FailingAllocator.init(testing.allocator, .{ .fail_index = fail_index });
        var db = Database.init(failing.allocator(), testing.io, .{});
        defer db.deinit();
        var s = db.session();
        defer s.deinit();
        var outcome = s.execute("SELECT x * 2 FROM (VALUES (1), (2), (3)) AS t(x)") catch continue;
        defer outcome.deinit();
        if (outcome == .failure) {
            try testing.expectEqual(Category.resources, outcome.failure.category);
            saw_resources = true;
        }
    }
    try testing.expect(saw_resources);
}

test "A partition directory that is not UTF-8" {
    // parquet-reader spec, "Paths that are not valid UTF-8": the bytes
    // \xFC and \xFF in directory names become U+FFFD in `filename`, keys
    // and values. macOS refuses such names: skipped there.
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    const parquet = try std.Io.Dir.cwd().readFileAlloc(io, "testdata/glob/a.parquet", testing.allocator, .limited(1 << 20));
    defer testing.allocator.free(parquet);
    for ([_][]const u8{ "t/region=M\xFCnchen", "t/k\xFF=1" }) |dir| {
        tmp.dir.createDirPath(io, dir) catch return error.SkipZigTest;
        const file = try std.mem.concat(testing.allocator, u8, &.{ dir, "/a.parquet" });
        defer testing.allocator.free(file);
        try tmp.dir.writeFile(io, .{ .sub_path = file, .data = parquet });
    }
    var buf: [256]u8 = undefined;
    const root = try std.fmt.bufPrint(&buf, ".zig-cache/tmp/{s}/t/", .{tmp.sub_path});

    var db = Database.init(testing.allocator, io, .{});
    defer db.deinit();
    var s = db.session();
    defer s.deinit();
    var sql_buf: [512]u8 = undefined;
    var outcome = try s.execute(try std.fmt.bufPrint(&sql_buf, "SELECT f, region, filename FROM '{s}region=*/*.parquet'", .{root}));
    defer outcome.deinit();
    try testing.expect(outcome == .result);
    const r = &outcome.result;
    var it = r.rows();
    try testing.expect(it.next());
    try testing.expectEqualStrings("a", it.value(0).varchar);
    try testing.expectEqualStrings("M\u{FFFD}nchen", it.value(1).varchar);
    var want_buf: [256]u8 = undefined;
    try testing.expectEqualStrings(try std.fmt.bufPrint(&want_buf, "{s}region=M\u{FFFD}nchen/a.parquet", .{root}), it.value(2).varchar);
    try testing.expect(!it.next());

    var keys = try s.execute(try std.fmt.bufPrint(&sql_buf, "SELECT * FROM '{s}k*/*.parquet'", .{root}));
    defer keys.deinit();
    try testing.expect(keys == .result);
    try testing.expectEqual(2, keys.result.columns.len);
    try testing.expectEqualStrings("f", keys.result.columns[0].name);
    try testing.expectEqualStrings("k\u{FFFD}", keys.result.columns[1].name);
    var kit = keys.result.rows();
    try testing.expect(kit.next());
    try testing.expectEqualStrings("a", kit.value(0).varchar);
    try testing.expectEqual(Value{ .int = 1 }, kit.value(1));
}

fn expectOk(s: *Session, text: []const u8) !void {
    var outcome = try s.execute(text);
    defer outcome.deinit();
    if (outcome == .failure) {
        std.debug.print("{s}: {f}\n", .{ text, &outcome.failure });
        return error.TestUnexpectedResult;
    }
}

test "tables: names keep their spelling, scans leave segments unchanged, nothing leaks (design D3 of in-memory-tables)" {
    var db = Database.init(testing.allocator, testing.io, .{});
    defer db.deinit();
    var s = db.session();
    defer s.deinit();
    try expectOk(&s, "CREATE TABLE Items (Id INTEGER, Name VARCHAR, Tags INTEGER)");
    try expectColumns(&s, "SELECT * FROM items", "Id INTEGER | Name VARCHAR | Tags INTEGER");
    try expectColumns(&s, "INSERT INTO ITEMS VALUES (1, 'a string longer than twelve', NULL), (2, 'b', 5)", "count BIGINT");
    try expectColumns(&s, "CREATE TABLE l AS SELECT i FROM 'testdata/lists.parquet'", "count BIGINT");
    try expectColumns(&s, "SELECT * FROM l", "i INTEGER[]");

    // Filters, projections, sorts, joins and aggregates over the table.
    const segment = db.main.current.?.schema("public").?.findTable("items").?.version.segments[0];
    try expectOk(&s, "SELECT Id * 10, upper(Name), coalesce(Tags, 0) FROM items WHERE Id > 1 OR Name LIKE 'a%'");
    try expectOk(&s, "SELECT a.Id, b.Name FROM items a JOIN items b ON a.Id = b.Id ORDER BY b.Name DESC");
    try expectOk(&s, "SELECT Name, count(*) FROM items GROUP BY Name HAVING count(*) > 0");
    try expectOk(&s, "SELECT DISTINCT Tags FROM items WHERE Tags IS NULL");
    try testing.expectEqual(2, segment.len);
    try testing.expectEqual(Value{ .int = 1 }, segment.columns[0].get(0));
    try testing.expectEqualStrings("a string longer than twelve", segment.columns[1].get(0).varchar);
    try testing.expectEqual(Value.null, segment.columns[2].get(0));
    try testing.expectEqual(Value{ .int = 5 }, segment.columns[2].get(1));
    try testing.expectEqualStrings("b", segment.columns[1].get(1).varchar);

    // Table data counts against the database's memory; dropping frees it.
    const with_tables = db.bytesUsed();
    try expectOk(&s, "DROP TABLE items");
    try expectOk(&s, "DROP TABLE l");
    try testing.expect(db.bytesUsed() < with_tables);
}

test "Shared database: catalog shared by sessions, settings per session (catalog spec)" {
    var db = Database.init(testing.allocator, testing.io, .{ .zoneinfo_dir = "testdata/zoneinfo" });
    defer db.deinit();
    var a = db.session();
    defer a.deinit();
    var b = db.session();
    defer b.deinit();
    // Table visible in another session
    try expectOk(&a, "CREATE TABLE shared (a INTEGER)");
    try expectOk(&a, "INSERT INTO shared VALUES (1)");
    try expectText(&b, "SELECT a FROM shared", "1");
    // Schemas and views visible in another session
    try expectOk(&a, "CREATE SCHEMA s");
    try expectOk(&a, "CREATE VIEW s.v AS SELECT 1 AS one");
    try expectText(&b, "SELECT one FROM s.v", "1");
    try expectOk(&b, "DROP SCHEMA s CASCADE");
    var gone = try a.execute("SELECT one FROM s.v");
    defer gone.deinit();
    try testing.expectEqual(Category.binding, gone.failure.category);
    // Settings stay per session
    try expectOk(&a, "SET TimeZone = 'UTC'");
    try expectOk(&b, "SET TimeZone = 'Europe/Berlin'");
    try expectText(&a, "SELECT current_setting('TimeZone')", "UTC");
    try expectText(&b, "SELECT current_setting('TimeZone')", "Europe/Berlin");
}

test "views and schemas: memory is freed, names keep their spelling" {
    var db = Database.init(testing.allocator, testing.io, .{});
    defer db.deinit();
    var s = db.session();
    defer s.deinit();
    // Make the first snapshot before measuring.
    try expectOk(&s, "CREATE SCHEMA warm");
    try expectOk(&s, "CREATE VIEW warm AS SELECT 1");
    try expectOk(&s, "DROP VIEW warm");
    try expectOk(&s, "DROP SCHEMA warm");
    const empty = db.bytesUsed();
    try expectOk(&s, "CREATE SCHEMA Sales");
    try expectOk(&s, "CREATE TABLE sales.Orders (Id INTEGER)");
    try expectOk(&s, "CREATE VIEW SALES.Big (Ident) AS SELECT Id FROM sales.orders WHERE Id > 10");
    try expectColumns(&s, "SELECT * FROM sales.big", "Ident INTEGER");
    try expectColumns(&s, "SELECT Id * 2 FROM sales.orders", "Id * 2 BIGINT");
    try testing.expectEqualStrings("Sales", db.main.current.?.schema("SALES").?.name);
    const v = db.main.current.?.schema("sales").?.find("BIG").?.view;
    try testing.expectEqualStrings("Big", v.name);
    try testing.expectEqualStrings("SELECT Id FROM sales.orders WHERE Id > 10", v.text);
    try testing.expectEqualStrings("Ident", v.columns[0]);
    // A view's text is bound with the reading statement's: expression
    // names quote it, and nothing of it is left after the statement.
    try expectOk(&s, "CREATE VIEW doubled AS SELECT Ident * 2 FROM sales.big");
    try expectColumns(&s, "SELECT * FROM doubled", "Ident * 2 BIGINT");
    const before = db.bytesUsed();
    try expectOk(&s, "SELECT * FROM doubled d1, doubled d2");
    try testing.expectEqual(before, db.bytesUsed());
    try expectOk(&s, "DROP VIEW doubled");
    try expectOk(&s, "DROP SCHEMA sales CASCADE");
    try testing.expectEqual(empty, db.bytesUsed());
}

/// Runs `texts` in order in a session of its own; counts every failure.
fn runAll(db: *Database, texts: []const []const u8, failures: *std.atomic.Value(u32)) void {
    var s = db.session();
    defer s.deinit();
    for (texts) |text| {
        var outcome = s.execute(text) catch {
            _ = failures.fetchAdd(1, .monotonic);
            continue;
        };
        defer outcome.deinit();
        if (outcome == .failure) {
            std.debug.print("{s}: {f}\n", .{ text, &outcome.failure });
            _ = failures.fetchAdd(1, .monotonic);
        }
    }
}

test "Concurrent inserts lose nothing (table-storage spec, Atomic statements)" {
    var db = Database.init(testing.allocator, testing.io, .{});
    defer db.deinit();
    {
        var s = db.session();
        defer s.deinit();
        try expectOk(&s, "CREATE TABLE t (a INTEGER)");
    }
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var failures: std.atomic.Value(u32) = .init(0);
    var threads: [10]std.Thread = undefined;
    for (&threads, 0..) |*th, k| {
        const texts = try arena.alloc([]const u8, 100);
        for (texts, 0..) |*t, i| t.* = try std.fmt.allocPrint(arena, "INSERT INTO t VALUES ({d})", .{k * 100 + i});
        th.* = try std.Thread.spawn(.{}, runAll, .{ &db, texts, &failures });
    }
    for (threads) |th| th.join();
    try testing.expectEqual(0, failures.load(.monotonic));
    var s = db.session();
    defer s.deinit();
    try expectText(&s, "SELECT count(*) FROM t", "1000");
    try expectText(&s, "SELECT count(DISTINCT a) FROM t", "1000");
}

test "Concurrent transactions lose nothing (transactions spec, Sessions on several threads)" {
    var db = Database.init(testing.allocator, testing.io, .{});
    defer db.deinit();
    {
        var s = db.session();
        defer s.deinit();
        try expectOk(&s, "CREATE TABLE t (id INTEGER PRIMARY KEY, n INTEGER)");
    }
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var failures: std.atomic.Value(u32) = .init(0);
    var threads: [8]std.Thread = undefined;
    for (&threads, 0..) |*th, k| {
        var texts: std.ArrayList([]const u8) = .empty;
        for (0..50) |i| {
            const id = (k * 50 + i) * 2;
            try texts.append(arena, "BEGIN");
            try texts.append(arena, try std.fmt.allocPrint(arena, "INSERT INTO t VALUES ({d}, {d})", .{ id, k }));
            try texts.append(arena, try std.fmt.allocPrint(arena, "INSERT INTO t VALUES ({d}, {d})", .{ id + 1, k }));
            try texts.append(arena, "COMMIT");
        }
        th.* = try std.Thread.spawn(.{}, runAll, .{ &db, texts.items, &failures });
    }
    for (threads) |th| th.join();
    try testing.expectEqual(0, failures.load(.monotonic));
    var s = db.session();
    defer s.deinit();
    try expectText(&s, "SELECT count(*) FROM t", "800");
    try expectText(&s, "SELECT count(DISTINCT id) FROM t", "800");
}

test "Ending a session discards its transaction (transactions spec, Session end rolls back)" {
    var db = Database.init(testing.allocator, testing.io, .{});
    defer db.deinit();
    var b = db.session();
    defer b.deinit();
    {
        var a = db.session();
        defer a.deinit();
        try expectOk(&a, "CREATE TABLE t (a INTEGER)");
        try expectOk(&a, "BEGIN");
        try expectOk(&a, "INSERT INTO t VALUES (1)");
        try expectOk(&a, "CREATE TABLE u (a INTEGER)");
    }
    try expectText(&b, "SELECT count(*) FROM t", "0");
    var gone = try b.execute("SELECT * FROM u");
    defer gone.deinit();
    try testing.expectEqual(Category.binding, gone.failure.category);
}

test "transaction statements return no columns and no rows" {
    var db = Database.init(testing.allocator, testing.io, .{});
    defer db.deinit();
    var s = db.session();
    defer s.deinit();
    for ([_][]const u8{ "BEGIN", "COMMIT", "START TRANSACTION", "ROLLBACK" }) |text| {
        var outcome = try s.execute(text);
        defer outcome.deinit();
        try testing.expectEqual(0, outcome.result.columns.len);
        try testing.expectEqual(0, outcome.result.row_count);
    }
}

/// A temporary directory for `COPY` tests, its path as SQL sees it.
const CopyDir = struct {
    tmp: testing.TmpDir,
    arena_state: std.heap.ArenaAllocator,

    fn init(c: *CopyDir) void {
        c.tmp = testing.tmpDir(.{ .iterate = true });
        c.arena_state = .init(testing.allocator);
    }

    fn deinit(c: *CopyDir) void {
        c.arena_state.deinit();
        c.tmp.cleanup();
    }

    /// `text` with every `D` followed by `/` or `'` replaced by the
    /// directory's path.
    fn sql(c: *CopyDir, text: []const u8) ![]const u8 {
        const a = c.arena_state.allocator();
        const dir = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{c.tmp.sub_path});
        var out: std.ArrayList(u8) = .empty;
        var i: usize = 0;
        while (i < text.len) : (i += 1) {
            if (text[i] == 'D' and i > 0 and text[i - 1] == '\'' and i + 1 < text.len and (text[i + 1] == '/' or text[i + 1] == '\'')) {
                try out.appendSlice(a, dir);
            } else try out.append(a, text[i]);
        }
        return out.items;
    }

    fn read(c: *CopyDir, name: []const u8) ![]const u8 {
        return c.tmp.dir.readFileAlloc(testing.io, name, c.arena_state.allocator(), .unlimited);
    }

    /// The directory's names, sorted, joined by spaces.
    fn listing(c: *CopyDir) ![]const u8 {
        const a = c.arena_state.allocator();
        var names: std.ArrayList([]const u8) = .empty;
        var it = c.tmp.dir.iterate();
        while (try it.next(testing.io)) |e| try names.append(a, try a.dupe(u8, e.name));
        std.mem.sort([]const u8, names.items, {}, struct {
            fn lt(_: void, x: []const u8, y: []const u8) bool {
                return std.mem.order(u8, x, y) == .lt;
            }
        }.lt);
        return std.mem.join(a, " ", names.items);
    }
};

fn expectFailure(s: *Session, text: []const u8, category: Category, fragment: []const u8) !void {
    var outcome = try s.execute(text);
    defer outcome.deinit();
    switch (outcome) {
        .result => {
            std.debug.print("{s}: succeeded\n", .{text});
            return error.TestUnexpectedResult;
        },
        .failure => |f| {
            if (f.category != category or std.mem.indexOf(u8, f.message, fragment) == null) {
                std.debug.print("{s}: {f}\n", .{ text, &f });
                return error.TestUnexpectedResult;
            }
        },
    }
}

test "COPY writes exactly these CSV and JSON files (data-export spec)" {
    var c: CopyDir = undefined;
    c.init();
    defer c.deinit();
    var db = Database.init(testing.allocator, testing.io, .{});
    defer db.deinit();
    var s = db.session();
    defer s.deinit();
    try expectOk(&s, "CREATE TABLE people (id INTEGER NOT NULL, name VARCHAR, age INTEGER)");
    try expectOk(&s, "INSERT INTO people VALUES (1, 'alice', 34), (2, 'bob', NULL), (3, 'carol', 27)");
    const cases = [_]struct { sql: []const u8, file: []const u8, contents: []const u8 }{
        // CSV by extension
        .{ .sql = "COPY (SELECT id, name FROM people ORDER BY id) TO 'D/p.csv'", .file = "p.csv", .contents = "id,name\n1,alice\n2,bob\n3,carol\n" },
        // CSV quoting and NULL
        .{ .sql = "COPY (SELECT * FROM (VALUES (1, 'a,\"b'), (2, NULL)) AS t(n, s)) TO 'D/q.csv'", .file = "q.csv", .contents = "n,s\n1,\"a,\"\"b\"\n2,\n" },
        // CSV empty string and white space
        .{ .sql = "COPY (SELECT '' AS e, CAST(NULL AS VARCHAR) AS n, ' x' AS w) TO 'D/ws.csv'", .file = "ws.csv", .contents = "e,n,w\n\"\",,\" x\"\n" },
        // JSON by extension, NULL leaves the key out
        .{ .sql = "COPY (SELECT id, age FROM people ORDER BY id) TO 'D/p.json'", .file = "p.json", .contents = "{\"id\":1,\"age\":34}\n{\"id\":2}\n{\"id\":3,\"age\":27}\n" },
        // JSON lines extensions
        .{ .sql = "COPY (SELECT 1 AS a) TO 'D/a.jsonl'", .file = "a.jsonl", .contents = "{\"a\":1}\n" },
        .{ .sql = "COPY (SELECT 1 AS a) TO 'D/a.ndjson'", .file = "a.ndjson", .contents = "{\"a\":1}\n" },
        // FORMAT with an unrecognized extension
        .{ .sql = "COPY (SELECT 1 AS a) TO 'D/a.txt' (FORMAT csv)", .file = "a.txt", .contents = "a\n1\n" },
        // FORMAT as a quoted string, with WITH
        .{ .sql = "COPY (SELECT 1 AS a) TO 'D/b.out' WITH (FORMAT 'JSON')", .file = "b.out", .contents = "{\"a\":1}\n" },
        // JSON value kinds
        .{ .sql = "COPY (SELECT 1.50 AS m, true AS b, DATE '2024-01-02' AS d, 'a\"b' AS s, X'01' AS x) TO 'D/kinds.json'", .file = "kinds.json", .contents = "{\"m\":1.50,\"b\":true,\"d\":\"2024-01-02\",\"s\":\"a\\\"b\",\"x\":\"\\\\x01\"}\n" },
        // NaN in JSON
        .{ .sql = "COPY (SELECT id, d FROM 'testdata/nan.parquet' ORDER BY id) TO 'D/nan.json'", .file = "nan.json", .contents = "{\"id\":1,\"d\":1.5}\n{\"id\":2,\"d\":\"NaN\"}\n{\"id\":3}\n" },
        // No header, semicolon delimiter
        .{ .sql = "COPY (SELECT id, name FROM people WHERE id = 1) TO 'D/e.csv' (HEADER false, DELIMITER ';')", .file = "e.csv", .contents = "1;alice\n" },
        // HEADER without a value
        .{ .sql = "COPY (SELECT 1 AS a) TO 'D/f.csv' (HEADER)", .file = "f.csv", .contents = "a\n1\n" },
        // a semicolon delimiter quotes fields containing it, not commas
        .{ .sql = "COPY (SELECT 'a;b' AS \"x;y\", 'c,d' AS z) TO 'D/g.csv' (DELIMITER ';')", .file = "g.csv", .contents = "\"x;y\";z\n\"a;b\";c,d\n" },
        // lists in JSON (List column in Parquet) and as CSV value text
        .{ .sql = "COPY (SELECT i FROM 'testdata/lists.parquet' ORDER BY n) TO 'D/l.json'", .file = "l.json", .contents = "{\"i\":[1,2,3]}\n{\"i\":[]}\n{}\n{\"i\":[null,-5]}\n" },
        .{ .sql = "COPY (SELECT i FROM 'testdata/lists.parquet' ORDER BY n) TO 'D/l.csv'", .file = "l.csv", .contents = "i\n\"[1, 2, 3]\"\n[]\n\n\"[NULL, -5]\"\n" },
        // instants in the session's zone; an empty result writes the header only
        .{ .sql = "COPY (SELECT TIMESTAMPTZ '2024-07-01 12:00:00+00' AS t) TO 'D/tz.json'", .file = "tz.json", .contents = "{\"t\":\"2024-07-01 21:00:00+09\"}\n" },
        .{ .sql = "COPY (SELECT 1 AS a WHERE false) TO 'D/empty.csv'", .file = "empty.csv", .contents = "a\n" },
        .{ .sql = "COPY (SELECT 1 AS a WHERE false) TO 'D/empty.json'", .file = "empty.json", .contents = "" },
    };
    try expectOk(&s, "SET TimeZone = 'Asia/Tokyo'");
    for (cases) |case| {
        try expectOk(&s, try c.sql(case.sql));
        try testing.expectEqualStrings(case.contents, try c.read(case.file));
    }
}

test "COPY leaves the directory as it was when it fails (data-export spec)" {
    var c: CopyDir = undefined;
    c.init();
    defer c.deinit();
    var db = Database.init(testing.allocator, testing.io, .{});
    defer db.deinit();
    var s = db.session();
    defer s.deinit();
    // Failing query creates no file
    try expectFailure(&s, try c.sql("COPY (SELECT 1 / x FROM (VALUES (1), (0)) AS t(x)) TO 'D/r.parquet'"), .execution, "division by zero");
    try expectFailure(&s, try c.sql("COPY (SELECT 1 / x FROM (VALUES (1), (0)) AS t(x)) TO 'D/r.csv' (OVERWRITE)"), .execution, "division by zero");
    try testing.expectEqualStrings("", try c.listing());
    // Failing overwrite keeps the old file
    try expectOk(&s, try c.sql("COPY (SELECT 1 AS a) TO 'D/s.csv'"));
    try expectFailure(&s, try c.sql("COPY (SELECT 1 / x AS a FROM (VALUES (0)) AS t(x)) TO 'D/s.csv' (OVERWRITE)"), .execution, "division by zero");
    try testing.expectEqualStrings("a\n1\n", try c.read("s.csv"));
    try testing.expectEqualStrings("s.csv", try c.listing());
    // Unknown source table, intervals and lists Parquet cannot hold
    try expectFailure(&s, try c.sql("COPY nosuch TO 'D/x.parquet'"), .binding, "nosuch");
    try expectFailure(&s, try c.sql("COPY (SELECT INTERVAL '-1 day' AS i) TO 'D/neg.parquet'"), .execution, "INTERVAL");
    try expectFailure(&s, try c.sql("COPY (SELECT i FROM 'testdata/lists.parquet') TO 'D/l.parquet'"), .type, "\"i\"");
    // Target is a directory
    try c.tmp.dir.createDir(testing.io, "sub", .default_dir);
    try expectFailure(&s, try c.sql("COPY (SELECT 1 AS a) TO 'D/sub' (FORMAT parquet, OVERWRITE)"), .io, "directory");
    try expectFailure(&s, try c.sql("COPY (SELECT 1 AS a) TO 'D/sub' (FORMAT parquet)"), .io, "directory");
    try expectFailure(&s, try c.sql("COPY (SELECT 1 AS a) TO 'D' (FORMAT parquet, OVERWRITE)"), .io, "directory");
    // Directory target
    try expectFailure(&s, try c.sql("COPY (SELECT 1 AS a) TO 'D/out/' (FORMAT parquet)"), .binding, "file");
    // Missing parent directory
    try expectFailure(&s, try c.sql("COPY (SELECT 1 AS a) TO 'D/nope/deep/q.csv'"), .io, "does not exist");
    try expectFailure(&s, try c.sql("COPY (SELECT 1 AS a) TO 'D/s.csv/q.csv'"), .io, "does not exist");
    try testing.expectEqualStrings("s.csv sub", try c.listing());
    var sub = try c.tmp.dir.openDir(testing.io, "sub", .{ .iterate = true });
    defer sub.close(testing.io);
    var it = sub.iterate();
    try testing.expectEqual(null, try it.next(testing.io));
}

test "COPY to Parquet: row groups, statistics, NaN left out of bounds (data-export spec)" {
    var c: CopyDir = undefined;
    c.init();
    defer c.deinit();
    var db = Database.init(testing.allocator, testing.io, .{});
    defer db.deinit();
    var s = db.session();
    defer s.deinit();
    try expectOk(&s, try c.sql("COPY (WITH d(n) AS (VALUES (0), (1), (2), (3), (4), (5), (6), (7), (8), (9)) SELECT 1 + a.n + 10 * b.n + 100 * c.n + 1000 * e.n + 10000 * f.n + 100000 * g.n AS x FROM d a, d b, d c, d e, d f, (VALUES (0), (1), (2)) AS g(n) ORDER BY x) TO 'D/big.parquet'"));
    try expectOk(&s, try c.sql("COPY (SELECT id, d FROM 'testdata/nan.parquet') TO 'D/nan.parquet'"));
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var d: types.Diagnostic = .{ .arena = a };

    const big = try c.read("big.parquet");
    const f = try parquet_mod.File.openWhole(a, "big.parquet", big, &d);
    try testing.expectEqual(3, f.row_groups.len);
    const expected = [_][3]i64{ .{ 122_880, 1, 122_880 }, .{ 122_880, 122_881, 245_760 }, .{ 54_240, 245_761, 300_000 } };
    for (f.row_groups, expected) |rg, e| {
        try testing.expectEqual(e[0], rg.num_rows);
        const b = parquet_mod.metadata.bounds(rg.columns[0].statistics, f.columns[0].kind.supported);
        try testing.expectEqual(e[1], b.min.?.int);
        try testing.expectEqual(e[2], b.max.?.int);
        try testing.expectEqual(0, b.null_count.?);
    }

    const nan = try c.read("nan.parquet");
    const g = try parquet_mod.File.openWhole(a, "nan.parquet", nan, &d);
    const b = parquet_mod.metadata.bounds(g.row_groups[0].columns[1].statistics, g.columns[1].kind.supported);
    try testing.expectEqual(1.5, b.min.?.double);
    try testing.expectEqual(1.5, b.max.?.double);
    try testing.expectEqual(1, b.null_count.?);
}

/// A database on a data directory in a fresh temporary directory.
const DataDir = struct {
    tmp: testing.TmpDir,
    path_buf: [64]u8 = undefined,

    fn path(t: *DataDir) []const u8 {
        return std.fmt.bufPrint(&t.path_buf, ".zig-cache/tmp/{s}/db", .{t.tmp.sub_path}) catch "";
    }

    fn open(t: *DataDir, db: *Database) !void {
        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena_state.deinit();
        var d: types.Diagnostic = .{ .arena = arena_state.allocator() };
        db.openDirectory(t.path(), &d) catch |err| {
            std.debug.print("{s}\n", .{d.message});
            return err;
        };
    }
};

test "A failed log write rolls back (persistence spec, Failed log writes)" {
    var t: DataDir = .{ .tmp = testing.tmpDir(.{}) };
    defer t.tmp.cleanup();
    {
        var db = Database.init(testing.allocator, testing.io, .{});
        defer db.deinit();
        try t.open(&db);
        var s = db.session();
        defer s.deinit();
        try expectOk(&s, "CREATE TABLE t (a INTEGER PRIMARY KEY)");
        try expectOk(&s, "BEGIN");
        try expectOk(&s, "INSERT INTO t VALUES (1)");
        db.main.directory.?.log.fail_next = .write;
        try expectFailure(&s, "COMMIT", .io, "scratchdb.wal");
        try expectText(&s, "SELECT count(*) FROM t", "0");
        try expectFailure(&s, "COMMIT", .execution, "no transaction");
        // The undone commit left the key index as it was: the same key
        // goes in now, and only once.
        try expectOk(&s, "INSERT INTO t VALUES (1)");
        try expectFailure(&s, "INSERT INTO t VALUES (1)", .constraint, "duplicate key");
        // An autocommitted statement fails the same way.
        db.main.directory.?.log.fail_next = .write;
        try expectFailure(&s, "INSERT INTO t VALUES (2)", .io, "scratchdb.wal");
    }
    var db = Database.init(testing.allocator, testing.io, .{});
    defer db.deinit();
    try t.open(&db);
    var s = db.session();
    defer s.deinit();
    try expectText(&s, "SELECT string_agg(a::VARCHAR, ',' ORDER BY a) FROM t", "1");
}

test "A commit that cannot be undone leaves the log broken; reading still works" {
    var t: DataDir = .{ .tmp = testing.tmpDir(.{}) };
    defer t.tmp.cleanup();
    var db = Database.init(testing.allocator, testing.io, .{});
    defer db.deinit();
    try t.open(&db);
    var s = db.session();
    defer s.deinit();
    try expectOk(&s, "CREATE TABLE t (a INTEGER)");
    try expectOk(&s, "INSERT INTO t VALUES (1)");
    db.main.directory.?.log.fail_next = .write_and_cut_back;
    try expectFailure(&s, "INSERT INTO t VALUES (2)", .io, "scratchdb.wal");
    try expectFailure(&s, "INSERT INTO t VALUES (3)", .io, "earlier write failed");
    try expectFailure(&s, "CREATE TABLE u (a INTEGER)", .io, "earlier write failed");
    try expectText(&s, "SELECT count(*) FROM t", "1");
    try expectOk(&s, "BEGIN");
    try expectText(&s, "SELECT a FROM t", "1");
    try expectOk(&s, "COMMIT");
}

// Checkpoints (persistence spec, "Checkpoints", "Tables as Iceberg
// tables", "Interrupted and failed checkpoints", "Changes by other
// tools").

const iceberg_mod = @import("../iceberg.zig");

/// A database on `t`'s data directory, for one phase of a test.
const Phase = struct {
    db: Database,
    s: Session,

    /// Opens `t`'s directory. `close` ends the phase.
    fn open(p: *Phase, t: *DataDir) !void {
        p.db = Database.init(testing.allocator, testing.io, .{});
        errdefer p.db.deinit();
        try t.open(&p.db);
        p.s = p.db.session();
    }

    /// Closes the database; without a checkpoint when `stop` (as a
    /// process that stops).
    fn close(p: *Phase, stop: bool) void {
        p.s.deinit();
        if (stop) p.db.checkpoint_at_close = false;
        p.db.deinit();
    }
};

/// The names in `sub` of `t`'s temporary directory, sorted, joined by
/// spaces.
fn listing(a: std.mem.Allocator, t: *DataDir, sub: []const u8) ![]const u8 {
    var dir = try t.tmp.dir.openDir(testing.io, sub, .{ .iterate = true });
    defer dir.close(testing.io);
    var names: std.ArrayList([]const u8) = .empty;
    var it = dir.iterate();
    while (try it.next(testing.io)) |e| try names.append(a, try a.dupe(u8, e.name));
    std.mem.sort([]const u8, names.items, {}, struct {
        fn lt(_: void, x: []const u8, y: []const u8) bool {
            return std.mem.order(u8, x, y) == .lt;
        }
    }.lt);
    return std.mem.join(a, " ", names.items);
}

fn fileSize(t: *DataDir, sub: []const u8) !u64 {
    const stat = try t.tmp.dir.statFile(testing.io, sub, .{});
    return stat.size;
}

/// Opening `t`'s directory fails with `io` and a message containing
/// every fragment.
fn expectOpenFailure(t: *DataDir, fragments: []const []const u8) !void {
    var db = Database.init(testing.allocator, testing.io, .{});
    defer db.deinit();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var d: types.Diagnostic = .{ .arena = arena_state.allocator() };
    try testing.expectError(error.Sql, db.openDirectory(t.path(), &d));
    try testing.expectEqual(Category.io, d.category);
    for (fragments) |f| {
        if (std.mem.indexOf(u8, d.message, f) == null) {
            std.debug.print("\"{s}\" lacks \"{s}\"\n", .{ d.message, f });
            return error.TestUnexpectedResult;
        }
    }
}

/// The directory of `t`'s table `<name>-<id>` in schema `public`,
/// relative to `t`'s temporary directory.
fn tableSub(a: std.mem.Allocator, t: *DataDir, name: []const u8) ![]const u8 {
    var it = std.mem.splitScalar(u8, try listing(a, t, "db/tables/public"), ' ');
    while (it.next()) |n| {
        if (std.mem.startsWith(u8, n, name) and n.len > name.len and n[name.len] == '-') {
            return std.fmt.allocPrint(a, "db/tables/public/{s}", .{n});
        }
    }
    return error.TestUnexpectedResult;
}

/// Another tool commits a version (an empty append) to the table at
/// `sub` of `t`'s temporary directory.
fn commitAsOtherTool(t: *DataDir, sub: []const u8) !void {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var d: types.Diagnostic = .{ .arena = a };
    const dir = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}/{s}", .{ t.tmp.sub_path, sub });
    var ice = try iceberg_mod.Table.open(testing.allocator, testing.io, dir, &d);
    defer ice.deinit();
    try ice.commit(.{ .operation = .append }, &d);
}

/// Whether the table at `sub` has the metadata version `v`.
fn hasVersion(a: std.mem.Allocator, t: *DataDir, sub: []const u8, v: u32) !bool {
    const names = try listing(a, t, try std.fmt.allocPrint(a, "{s}/metadata", .{sub}));
    return std.mem.indexOf(u8, names, try std.fmt.allocPrint(a, "v{d}.metadata.json", .{v})) != null;
}

test "Tables survive checkpoints and later commits; a checkpoint empties the log" {
    var t: DataDir = .{ .tmp = testing.tmpDir(.{ .iterate = true }) };
    defer t.tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    {
        var p: Phase = undefined;
        try p.open(&t);
        defer p.close(true);
        try expectOk(&p.s, "CREATE TABLE t (a INTEGER PRIMARY KEY, b VARCHAR DEFAULT 'x')");
        try expectOk(&p.s, "INSERT INTO t (a) VALUES (1), (2)");
        try testing.expect(try fileSize(&t, "db/scratchdb.wal") > 8);
        try expectOk(&p.s, "CHECKPOINT");
        // Scenario: A checkpoint empties the log.
        try testing.expectEqual(8, try fileSize(&t, "db/scratchdb.wal"));
        try testing.expectEqualStrings("scratchdb.catalog scratchdb.format scratchdb.lock scratchdb.wal tables", try listing(a, &t, "db"));
        const names = try listing(a, &t, "db/tables/public");
        try testing.expect(std.mem.startsWith(u8, names, "t-"));
        try expectOk(&p.s, "INSERT INTO t VALUES (3, 'y')");
        try expectOk(&p.s, "CHECKPOINT");
        try expectOk(&p.s, "INSERT INTO t (a) VALUES (4)");
        // The last insert is only in the log; the process stops.
        try testing.expect(try fileSize(&t, "db/scratchdb.wal") > 8);
    }
    var p: Phase = undefined;
    try p.open(&t);
    defer p.close(false);
    try expectText(&p.s, "SELECT string_agg(a || b, ',' ORDER BY a) FROM t", "1x,2x,3y,4x");
    try expectFailure(&p.s, "INSERT INTO t VALUES (2, 'z')", .constraint, "duplicate key");
    // Identities continue after those of the checkpoint and the log.
    try expectOk(&p.s, "CREATE TABLE u (a INTEGER)");
    try expectOk(&p.s, "CHECKPOINT");
    const names = try listing(a, &t, "db/tables/public");
    try testing.expect(std.mem.indexOf(u8, names, "u-2") != null);
}

/// Fields of the current Iceberg snapshot of the table at `sub` of `t`'s
/// temporary directory, as `key=value` joined by spaces.
fn snapshotSummary(a: std.mem.Allocator, t: *DataDir, sub: []const u8, keys: []const []const u8) ![]const u8 {
    var d: types.Diagnostic = .{ .arena = a };
    const dir = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}/{s}", .{ t.tmp.sub_path, sub });
    const version = try iceberg_mod.table.newestVersion(testing.io, a, dir, &d);
    var parts: std.ArrayList([]const u8) = .empty;
    for (keys) |k| {
        const v = try iceberg_mod.table.summaryField(testing.io, a, dir, version, k, &d) orelse "(none)";
        try parts.append(a, try std.fmt.allocPrint(a, "{s}={s}", .{ k, v }));
    }
    return std.mem.join(a, " ", parts.items);
}

const file_counts = [_][]const u8{ "operation", "added-data-files", "deleted-data-files", "total-data-files" };
const dv_counts = file_counts ++ [_][]const u8{"total-delete-files"};

test "Checkpoints after deletes and updates; a table emptied by DELETE (delete-and-update)" {
    var t: DataDir = .{ .tmp = testing.tmpDir(.{ .iterate = true }) };
    defer t.tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    {
        var p: Phase = undefined;
        try p.open(&t);
        defer p.close(false);
        try expectOk(&p.s, "CREATE TABLE t (id INTEGER, v VARCHAR)");
        try expectOk(&p.s, "INSERT INTO t VALUES (1, 'a'), (2, 'b')");
        try expectOk(&p.s, "CHECKPOINT");
        const sub = try tableSub(a, &t, "t");
        try testing.expectEqualStrings("operation=append added-data-files=1 deleted-data-files=0 total-data-files=1", try snapshotSummary(a, &t, sub, &file_counts));
        try expectOk(&p.s, "INSERT INTO t VALUES (3, 'c'), (4, 'd')");
        try expectOk(&p.s, "CHECKPOINT");
        try testing.expectEqualStrings("operation=append added-data-files=1 deleted-data-files=0 total-data-files=2", try snapshotSummary(a, &t, sub, &file_counts));
        // The first file holds no changed row: kept; the second one, half
        // of its rows deleted, is written again, the updated row last
        // (design D7 of deletion-vectors).
        try expectOk(&p.s, "UPDATE t SET v = 'C' WHERE id = 3");
        try expectOk(&p.s, "CHECKPOINT");
        try testing.expectEqualStrings("operation=overwrite added-data-files=1 deleted-data-files=1 total-data-files=2", try snapshotSummary(a, &t, sub, &file_counts));
        // A deleted first row: one deleted row against three left from the
        // first file on, so a deletion vector.
        try expectOk(&p.s, "DELETE FROM t WHERE id = 1");
        try expectOk(&p.s, "CHECKPOINT");
        try testing.expectEqualStrings("operation=delete added-data-files=0 deleted-data-files=0 total-data-files=2 total-delete-files=1", try snapshotSummary(a, &t, sub, &dv_counts));
        // Nothing changed: no new snapshot.
        try expectOk(&p.s, "UPDATE t SET v = 'x' WHERE false");
        try expectOk(&p.s, "CHECKPOINT");
        try testing.expectEqualStrings("operation=delete added-data-files=0 deleted-data-files=0 total-data-files=2 total-delete-files=1", try snapshotSummary(a, &t, sub, &dv_counts));

        try expectOk(&p.s, "CREATE TABLE e (a INTEGER)");
        try expectOk(&p.s, "INSERT INTO e VALUES (1)");
        try expectOk(&p.s, "CHECKPOINT");
        try expectOk(&p.s, "DELETE FROM e");
        try expectOk(&p.s, "CHECKPOINT");
        try testing.expectEqualStrings("operation=delete added-data-files=0 deleted-data-files=1 total-data-files=0", try snapshotSummary(a, &t, try tableSub(a, &t, "e"), &file_counts));
    }
    var p: Phase = undefined;
    try p.open(&t);
    defer p.close(false);
    try expectText(&p.s, "SELECT string_agg(id || v, ',') FROM t", "2b,4d,3C");
    try expectText(&p.s, "SELECT count(*) FROM e", "0");
}

const dv_summary = [_][]const u8{ "operation", "added-data-files", "deleted-data-files", "added-delete-files", "removed-delete-files", "total-data-files", "total-delete-files", "total-position-deletes" };

test "Deletion vectors at checkpoints (deletion-vectors)" {
    var t: DataDir = .{ .tmp = testing.tmpDir(.{ .iterate = true }) };
    defer t.tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    {
        var p: Phase = undefined;
        try p.open(&t);
        defer p.close(false);
        // Scenario: Deletion vectors.
        try expectOk(&p.s, "CREATE TABLE d AS SELECT i AS id FROM range(10) AS r(i)");
        try expectOk(&p.s, "CHECKPOINT");
        try expectOk(&p.s, "DELETE FROM d WHERE id IN (2, 5)");
        try expectOk(&p.s, "CHECKPOINT");
        const d_sub = try tableSub(a, &t, "d");
        try testing.expectEqualStrings("operation=delete added-data-files=0 deleted-data-files=0 added-delete-files=1 removed-delete-files=0 total-data-files=1 total-delete-files=1 total-position-deletes=2", try snapshotSummary(a, &t, d_sub, &dv_summary));
        try testing.expect(std.mem.indexOf(u8, try listing(a, &t, try std.fmt.allocPrint(a, "{s}/data", .{d_sub})), ".puffin") != null);
        // Scenario: An update after deletes.
        try expectOk(&p.s, "UPDATE d SET id = id + 100 WHERE id = 7");
        try expectOk(&p.s, "CHECKPOINT");
        try testing.expectEqualStrings("operation=overwrite added-data-files=1 deleted-data-files=0 added-delete-files=1 removed-delete-files=1 total-data-files=2 total-delete-files=1 total-position-deletes=3", try snapshotSummary(a, &t, d_sub, &dv_summary));
        try expectText(&p.s, "SELECT string_agg(id::VARCHAR, ',') FROM d", "0,1,3,4,6,8,9,107");

        // Scenario: A data file without rows left.
        try expectOk(&p.s, "CREATE TABLE f (a INTEGER)");
        try expectOk(&p.s, "INSERT INTO f SELECT i FROM range(10) AS r(i)");
        try expectOk(&p.s, "CHECKPOINT");
        try expectOk(&p.s, "INSERT INTO f SELECT i FROM range(10, 13) AS r(i)");
        try expectOk(&p.s, "CHECKPOINT");
        try expectOk(&p.s, "DELETE FROM f WHERE a IN (1, 10, 11, 12)");
        try expectOk(&p.s, "CHECKPOINT");
        try testing.expectEqualStrings("operation=delete added-data-files=0 deleted-data-files=1 added-delete-files=1 removed-delete-files=0 total-data-files=1 total-delete-files=1 total-position-deletes=1", try snapshotSummary(a, &t, try tableSub(a, &t, "f"), &dv_summary));
        try expectText(&p.s, "SELECT count(*) || ' ' || sum(a) FROM f", "9 44");

        // Scenario: Many deleted rows rewrite the files.
        try expectOk(&p.s, "CREATE TABLE h AS SELECT i AS a FROM range(10) AS r(i)");
        try expectOk(&p.s, "CHECKPOINT");
        try expectOk(&p.s, "DELETE FROM h WHERE a < 3");
        try expectOk(&p.s, "CHECKPOINT");
        const h_sub = try tableSub(a, &t, "h");
        try testing.expectEqualStrings("operation=delete added-data-files=0 deleted-data-files=0 added-delete-files=1 removed-delete-files=0 total-data-files=1 total-delete-files=1 total-position-deletes=3", try snapshotSummary(a, &t, h_sub, &dv_summary));
        try expectOk(&p.s, "DELETE FROM h WHERE a < 5");
        try expectOk(&p.s, "CHECKPOINT");
        try testing.expectEqualStrings("operation=overwrite added-data-files=1 deleted-data-files=1 added-delete-files=0 removed-delete-files=1 total-data-files=1 total-delete-files=0 total-position-deletes=0", try snapshotSummary(a, &t, h_sub, &dv_summary));
        try expectText(&p.s, "SELECT string_agg(a::VARCHAR, ',') FROM h", "5,6,7,8,9");
    }
    var p: Phase = undefined;
    try p.open(&t);
    defer p.close(false);
    try expectText(&p.s, "SELECT string_agg(id::VARCHAR, ',') FROM d", "0,1,3,4,6,8,9,107");
    try expectText(&p.s, "SELECT count(*) || ' ' || sum(a) FROM f", "9 44");
    try expectText(&p.s, "SELECT string_agg(a::VARCHAR, ',') FROM h", "5,6,7,8,9");
    // A deletion vector read back keeps its rows deleted for later changes.
    try expectOk(&p.s, "DELETE FROM d WHERE id = 0");
    try expectOk(&p.s, "CHECKPOINT");
    try expectText(&p.s, "SELECT string_agg(id::VARCHAR, ',') FROM d", "1,3,4,6,8,9,107");
}

test "A table of format version 2 is upgraded (deletion-vectors)" {
    var t: DataDir = .{ .tmp = testing.tmpDir(.{ .iterate = true }) };
    defer t.tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    {
        var p: Phase = undefined;
        try p.open(&t);
        defer p.close(false);
        try expectOk(&p.s, "CREATE TABLE v AS SELECT i AS a FROM range(5) AS r(i)");
        try expectOk(&p.s, "CHECKPOINT");
    }
    const sub = try tableSub(a, &t, "v");
    const dir = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}/{s}", .{ t.tmp.sub_path, sub });
    var d: types.Diagnostic = .{ .arena = a };
    try iceberg_mod.table.downgradeForTests(testing.allocator, testing.io, dir, &d);
    {
        var p: Phase = undefined;
        try p.open(&t);
        defer p.close(false);
        try expectOk(&p.s, "DELETE FROM v WHERE a = 1");
        try expectOk(&p.s, "CHECKPOINT");
    }
    var ice = try iceberg_mod.Table.open(testing.allocator, testing.io, dir, &d);
    defer ice.deinit();
    try testing.expectEqual(3, iceberg_mod.schema.integerField(ice.meta, "format-version"));
    try testing.expect(iceberg_mod.schema.integerField(ice.meta, "next-row-id") != null);
    var p: Phase = undefined;
    try p.open(&t);
    defer p.close(false);
    try expectText(&p.s, "SELECT string_agg(a::VARCHAR, ',') FROM v", "0,2,3,4");
}

test "Deletes of checkpointed rows hold no rows; the log holds a bit per row (deletion-vectors)" {
    var t: DataDir = .{ .tmp = testing.tmpDir(.{ .iterate = true }) };
    defer t.tmp.cleanup();
    const queries = [_][2][]const u8{
        .{ "SELECT used_by_tables < 1048576 FROM scratchdb_memory()", "true" },
        .{ "SELECT count(*) || ' ' || sum(x) FROM z", "900000 449999999988" },
        .{ "SELECT string_agg(x::VARCHAR, ',') FROM (SELECT x FROM z LIMIT 2 OFFSET 899998)", "-2,-3" },
    };
    {
        var p: Phase = undefined;
        try p.open(&t);
        defer p.close(true);
        try expectOk(&p.s, "CREATE TABLE z AS SELECT generate_series AS x FROM generate_series(1, 1000000)");
        try expectOk(&p.s, "CHECKPOINT");
        try expectOk(&p.s, "DELETE FROM z WHERE x % 10 = 0");
        try expectOk(&p.s, "UPDATE z SET x = -x WHERE x <= 3");
        for (queries) |q| try expectText(&p.s, q[0], q[1]);
        try testing.expect(try fileSize(&t, "db/scratchdb.wal") < 1 << 20);
    }
    // Replayed from the log, then checkpointed and read back.
    {
        var p: Phase = undefined;
        try p.open(&t);
        defer p.close(false);
        for (queries) |q| try expectText(&p.s, q[0], q[1]);
        try expectOk(&p.s, "CHECKPOINT");
        for (queries) |q| try expectText(&p.s, q[0], q[1]);
    }
    var p: Phase = undefined;
    try p.open(&t);
    defer p.close(false);
    for (queries) |q| try expectText(&p.s, q[0], q[1]);
}

/// A current data file of a table: its bytes and footer.
const TableFile = struct { bytes: []const u8, file: parquet_mod.File };

/// The data files of the current Iceberg version of the table at `sub`
/// of `t`'s temporary directory, in row order.
fn icebergFiles(a: std.mem.Allocator, t: *DataDir, sub: []const u8) ![]TableFile {
    var d: types.Diagnostic = .{ .arena = a };
    const dir = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}/{s}", .{ t.tmp.sub_path, sub });
    var ice = try iceberg_mod.Table.open(testing.allocator, testing.io, dir, &d);
    defer ice.deinit();
    const files = try a.dupe(iceberg_mod.table.DataFile, ice.files);
    std.mem.sort(iceberg_mod.table.DataFile, files, {}, struct {
        fn lt(_: void, x: iceberg_mod.table.DataFile, y: iceberg_mod.table.DataFile) bool {
            return x.sequence_number < y.sequence_number;
        }
    }.lt);
    const out = try a.alloc(TableFile, files.len);
    for (out, files) |*o, f| {
        const path = try a.dupe(u8, f.path);
        const bytes = try std.Io.Dir.cwd().readFileAlloc(testing.io, path, a, .unlimited);
        o.* = .{ .bytes = bytes, .file = try parquet_mod.File.openWhole(a, path, bytes, &d) };
    }
    return out;
}

/// The pages of column `col` in the first row group of `f`.
fn columnPages(a: std.mem.Allocator, f: TableFile, col: usize) !parquet_mod.writer.ChunkPages {
    return parquet_mod.writer.chunkPages(a, f.bytes, f.file.row_groups[0].columns[col]);
}

test "Table file encoding (table-file-layout)" {
    var t: DataDir = .{ .tmp = testing.tmpDir(.{ .iterate = true }) };
    defer t.tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const Encoding = parquet_mod.metadata.Encoding;
    {
        var p: Phase = undefined;
        try p.open(&t);
        defer p.close(false);
        // persistence spec, "A column of few distinct values is dictionary encoded".
        try expectOk(&p.s, "CREATE TABLE t AS SELECT i AS id, 'status ' || (i % 4) AS s, i % 3 AS k, i % 2 = 0 AS b FROM range(10000) AS r(i)");
        try expectOk(&p.s, "CHECKPOINT");
        const files = try icebergFiles(a, &t, try tableSub(a, &t, "t"));
        try testing.expectEqual(1, files.len);
        try testing.expectEqual(1, files[0].file.row_groups.len);
        for (files[0].file.row_groups[0].columns) |c| try testing.expectEqual(parquet_mod.metadata.Codec.lz4_raw, c.codec);
        const id = try columnPages(a, files[0], 0);
        try testing.expectEqual(null, id.dictionary);
        const s = try columnPages(a, files[0], 1);
        try testing.expectEqual(4, s.dictionary.?);
        try testing.expect(std.mem.indexOfScalar(Encoding, s.encodings, .rle_dictionary) != null);
        const k = try columnPages(a, files[0], 2);
        try testing.expectEqual(3, k.dictionary.?);
        try testing.expect(std.mem.indexOfScalar(Encoding, k.encodings, .rle_dictionary) != null);
        try testing.expectEqual(null, (try columnPages(a, files[0], 3)).dictionary);

        // "A dictionary that grows beyond 1 MiB".
        try expectOk(&p.s, "CREATE TABLE w AS SELECT i, repeat('x', 50) || (i - i % 2) AS s FROM range(50000) AS r(i)");
        try expectOk(&p.s, "CHECKPOINT");
        const w = try columnPages(a, (try icebergFiles(a, &t, try tableSub(a, &t, "w")))[0], 1);
        try testing.expect(w.dictionary != null);
        try testing.expectEqual(Encoding.rle_dictionary, w.encodings[0]);
        try testing.expectEqual(Encoding.plain, w.encodings[w.encodings.len - 1]);

        // "NULLs and a column without values".
        try expectOk(&p.s, "CREATE TABLE n (a INTEGER, s VARCHAR)");
        try expectOk(&p.s, "INSERT INTO n SELECT CASE WHEN i % 3 = 0 THEN NULL ELSE i % 5 END, NULL FROM range(1000) AS r(i)");
        try expectOk(&p.s, "CHECKPOINT");
    }
    var p: Phase = undefined;
    try p.open(&t);
    defer p.close(false);
    // "Rows read back from dictionary-encoded files".
    try expectText(&p.s, "SELECT count(*) || ',' || count(DISTINCT s) || ',' || sum(k) || ',' || sum(id) || ',' || count(*) FILTER (WHERE b) FROM t", "10000,4,9999,49995000,5000");
    try expectText(&p.s, "SELECT count(*) || ',' || count(DISTINCT s) || ',' || min(s) || ',' || max(length(s)) FROM w", "50000,25000,xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx0,55");
    try expectText(&p.s, "SELECT count(a) || ',' || count(DISTINCT a) || ',' || count(s) || ',' || sum(a) FROM n", "666,5,0,1332");
}

test "Compaction of table files (table-file-layout)" {
    var t: DataDir = .{ .tmp = testing.tmpDir(.{ .iterate = true }) };
    defer t.tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    {
        var p: Phase = undefined;
        try p.open(&t);
        defer p.close(false);
        // persistence spec, "The eighth small file merges the run".
        try expectOk(&p.s, "CREATE TABLE t (a INTEGER)");
        try expectOk(&p.s, "CHECKPOINT");
        const sub = try tableSub(a, &t, "t");
        for (1..9) |n| {
            try expectOk(&p.s, try std.fmt.allocPrint(a, "INSERT INTO t VALUES ({d})", .{n}));
            try expectOk(&p.s, "CHECKPOINT");
            if (n == 7) try testing.expectEqualStrings("operation=append added-data-files=1 deleted-data-files=0 total-data-files=7", try snapshotSummary(a, &t, sub, &file_counts));
        }
        try testing.expectEqualStrings("operation=overwrite added-data-files=1 deleted-data-files=7 total-data-files=1", try snapshotSummary(a, &t, sub, &file_counts));
        try expectOk(&p.s, "INSERT INTO t VALUES (9)");
        try expectOk(&p.s, "CHECKPOINT");
        {
            // No manifest whose entries are all deleted.
            var d: types.Diagnostic = .{ .arena = a };
            var ice = try iceberg_mod.Table.open(testing.allocator, testing.io, try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}/{s}", .{ t.tmp.sub_path, sub }), &d);
            defer ice.deinit();
            try testing.expectEqual(2, ice.manifests.len);
            for (ice.entries) |es| {
                var live = false;
                for (es) |e| live = live or e.status != .deleted;
                try testing.expect(live);
            }
        }

        // "Fewer than seven small files stay".
        try expectOk(&p.s, "CREATE TABLE u (a INTEGER)");
        try expectOk(&p.s, "INSERT INTO u VALUES (1)");
        try expectOk(&p.s, "CHECKPOINT");
        try expectOk(&p.s, "INSERT INTO u VALUES (2)");
        try expectOk(&p.s, "CHECKPOINT");
        try testing.expectEqualStrings("operation=append added-data-files=1 deleted-data-files=0 total-data-files=2", try snapshotSummary(a, &t, try tableSub(a, &t, "u"), &file_counts));

        // "Large files are kept".
        try expectOk(&p.s, "CREATE TABLE big AS SELECT i AS a FROM range(1000000) AS r(i)");
        try expectOk(&p.s, "CHECKPOINT");
        for (0..8) |_| {
            try expectOk(&p.s, "INSERT INTO big VALUES (-1)");
            try expectOk(&p.s, "CHECKPOINT");
        }
        const files = try icebergFiles(a, &t, try tableSub(a, &t, "big"));
        try testing.expectEqual(2, files.len);
        var rows: [2]i64 = @splat(0);
        for (files, &rows) |f, *r| {
            for (f.file.row_groups) |rg| r.* += rg.num_rows;
        }
        try testing.expectEqual(1_000_000, rows[0]);
        try testing.expectEqual(8, rows[1]);
    }
    var p: Phase = undefined;
    try p.open(&t);
    defer p.close(false);
    try expectText(&p.s, "SELECT string_agg(a::VARCHAR, ',') FROM t", "1,2,3,4,5,6,7,8,9");
    try expectText(&p.s, "SELECT count(*) || ',' || sum(a) FROM big", "1000008,499999499992");
}

test "Deletes and updates survive a restart without a checkpoint (delete-and-update)" {
    var t: DataDir = .{ .tmp = testing.tmpDir(.{ .iterate = true }) };
    defer t.tmp.cleanup();
    {
        var p: Phase = undefined;
        try p.open(&t);
        defer p.close(true);
        try expectOk(&p.s, "CREATE TABLE t (id INTEGER PRIMARY KEY, v VARCHAR)");
        try expectOk(&p.s, "INSERT INTO t SELECT i, 'v' || i FROM (WITH RECURSIVE r(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM r WHERE i < 5000) SELECT i FROM r)");
        try expectOk(&p.s, "DELETE FROM t WHERE id % 1000 = 0");
        try expectOk(&p.s, "UPDATE t SET v = 'changed' WHERE id IN (1, 2500, 4999)");
        try expectOk(&p.s, "DELETE FROM t WHERE id = 3");
    }
    // Only the log holds the table.
    try testing.expectError(error.FileNotFound, t.tmp.dir.statFile(testing.io, "db/scratchdb.catalog", .{}));
    var p: Phase = undefined;
    try p.open(&t);
    defer p.close(false);
    try expectText(&p.s, "SELECT count(*) || ',' || sum(id) FROM t", "4994,12487497");
    try expectText(&p.s, "SELECT string_agg(id::VARCHAR, ',' ORDER BY id) FROM t WHERE v = 'changed'", "1,2500,4999");
    try expectText(&p.s, "SELECT string_agg(id::VARCHAR, ',') FROM (SELECT id FROM t LIMIT 3)", "1,2,4");
    try expectOk(&p.s, "INSERT INTO t VALUES (1000, 'again')");
    try expectFailure(&p.s, "INSERT INTO t VALUES (1, 'dup')", .constraint, "duplicate key");
}

test "Automatic checkpoints" {
    var t: DataDir = .{ .tmp = testing.tmpDir(.{ .iterate = true }) };
    defer t.tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var p: Phase = undefined;
    try p.open(&t);
    defer p.close(true);
    // persistence spec, "Saved settings": "The threshold starts checkpoints".
    try expectOk(&p.s, "SET GLOBAL checkpoint_threshold = '1KiB'");
    try expectOk(&p.s, "CREATE TABLE t (a VARCHAR)");
    try expectOk(&p.s, "INSERT INTO t SELECT 'x' FROM (VALUES (1), (2), (3)) AS v(x)");
    // Small commits stay in the log.
    try testing.expect(try fileSize(&t, "db/scratchdb.wal") > 8);
    try testing.expectError(error.FileNotFound, t.tmp.dir.statFile(testing.io, "db/scratchdb.catalog", .{}));
    try expectOk(&p.s, "INSERT INTO t WITH RECURSIVE r(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM r WHERE i < 1000) SELECT lpad(i::VARCHAR, 10, '0') FROM r");
    try testing.expectEqual(8, try fileSize(&t, "db/scratchdb.wal"));
    const data = try listing(a, &t, try std.fmt.allocPrint(a, "{s}/data", .{try tableSub(a, &t, "t")}));
    try testing.expect(std.mem.endsWith(u8, data, ".parquet"));
    try expectText(&p.s, "SELECT count(*) FROM t", "1003");
}

// Saved settings (persistence spec, "Saved settings"; design D4 of
// settings).

test "A saved setting survives a restart" {
    var t: DataDir = .{ .tmp = testing.tmpDir(.{ .iterate = true }) };
    defer t.tmp.cleanup();
    {
        var p: Phase = undefined;
        try p.open(&t);
        defer p.close(true);
        try expectOk(&p.s, "SET GLOBAL TimeZone = 'Asia/Tokyo'");
        try expectOk(&p.s, "SET GLOBAL checkpoint_threshold = '1MiB'");
    }
    // Stopped without a checkpoint: the values come from the log.
    try testing.expectError(error.FileNotFound, t.tmp.dir.statFile(testing.io, "db/scratchdb.catalog", .{}));
    var p: Phase = undefined;
    try p.open(&t);
    defer p.close(true);
    try expectText(&p.s, "SELECT current_setting('TimeZone')", "Asia/Tokyo");
    try expectText(&p.s, "SELECT current_setting('checkpoint_threshold')", "1048576");
    try expectText(&p.s, "SELECT source FROM information_schema.settings WHERE name = 'checkpoint_threshold'", "SET GLOBAL");
    try expectText(&p.s, "SELECT source FROM information_schema.settings WHERE name = 'data_dir'", "command line");
}

test "Checkpoints keep saved settings, RESET GLOBAL drops them" {
    var t: DataDir = .{ .tmp = testing.tmpDir(.{ .iterate = true }) };
    defer t.tmp.cleanup();
    {
        var p: Phase = undefined;
        try p.open(&t);
        defer p.close(true);
        try expectOk(&p.s, "SET GLOBAL checkpoint_threshold = '1MiB'");
        try expectOk(&p.s, "SET GLOBAL TimeZone = 'Asia/Tokyo'");
        try expectOk(&p.s, "CHECKPOINT");
        // The log is empty now: the catalog file holds both.
        try testing.expectEqual(8, try fileSize(&t, "db/scratchdb.wal"));
        try expectOk(&p.s, "RESET GLOBAL TimeZone");
    }
    {
        var p: Phase = undefined;
        try p.open(&t);
        defer p.close(false);
        try expectText(&p.s, "SELECT current_setting('checkpoint_threshold')", "1048576");
        try expectText(&p.s, "SELECT current_setting('TimeZone')", "UTC");
        try expectText(&p.s, "SELECT source FROM information_schema.settings WHERE name = 'TimeZone'", "default");
        try expectOk(&p.s, "SET GLOBAL TimeZone = 'Asia/Tokyo'");
        try expectOk(&p.s, "CHECKPOINT");
    }
    // A saved value this system cannot read is skipped; the setting keeps
    // its default.
    var buf: [4096]u8 = undefined;
    const text = try t.tmp.dir.readFile(testing.io, "db/scratchdb.catalog", &buf);
    const at = std.mem.indexOf(u8, text, "Asia/Tokyo") orelse return error.TestUnexpectedResult;
    var changed: [4096]u8 = undefined;
    @memcpy(changed[0..text.len], text);
    @memcpy(changed[at..][0.."Mars/Olymp".len], "Mars/Olymp");
    // Same length: "Asia/Tokyo" and "Mars/Olymp" are both 10 bytes.
    try t.tmp.dir.writeFile(testing.io, .{ .sub_path = "db/scratchdb.catalog", .data = changed[0..text.len] });
    var p: Phase = undefined;
    try p.open(&t);
    defer p.close(false);
    try expectText(&p.s, "SELECT current_setting('TimeZone')", "UTC");
    try expectText(&p.s, "SELECT current_setting('checkpoint_threshold')", "1048576");
}

test "Global values are per database" {
    var one = Database.init(testing.allocator, testing.io, .{});
    defer one.deinit();
    var two = Database.init(testing.allocator, testing.io, .{});
    defer two.deinit();
    var a = one.session();
    defer a.deinit();
    var b = two.session();
    defer b.deinit();
    try expectOk(&a, "SET GLOBAL checkpoint_threshold = '1MiB'");
    try expectOk(&a, "SET GLOBAL TimeZone = 'Asia/Tokyo'");
    try expectText(&b, "SELECT current_setting('checkpoint_threshold')", "16777216");
    try expectText(&b, "SELECT current_setting('TimeZone')", "UTC");
    try expectText(&a, "SELECT current_setting('TimeZone')", "Asia/Tokyo");
}

// The config file (sql-admin spec, "Config file", "Config file setting";
// design D2 to D5 of config-file).

/// A temporary directory for config files.
const ConfigDir = struct {
    tmp: testing.TmpDir,
    arena_state: std.heap.ArenaAllocator,

    fn init() ConfigDir {
        return .{ .tmp = testing.tmpDir(.{}), .arena_state = .init(testing.allocator) };
    }

    fn deinit(c: *ConfigDir) void {
        c.arena_state.deinit();
        c.tmp.cleanup();
    }

    /// Writes `text` to `name` and returns its path.
    fn write(c: *ConfigDir, name: []const u8, text: []const u8) ![]const u8 {
        try c.tmp.dir.writeFile(testing.io, .{ .sub_path = name, .data = text });
        return c.path(name);
    }

    fn path(c: *ConfigDir, name: []const u8) ![]const u8 {
        return std.fmt.allocPrint(c.arena_state.allocator(), ".zig-cache/tmp/{s}/{s}", .{ c.tmp.sub_path, name });
    }

    /// Loading `text` fails with `category`, a message containing every
    /// fragment and, if given, the hint.
    fn expectFailure(c: *ConfigDir, text: []const u8, category: Category, fragments: []const []const u8, hint: ?[]const u8) !void {
        const file = try c.write("v.toml", text);
        var db = Database.init(testing.allocator, testing.io, .{});
        defer db.deinit();
        var d: types.Diagnostic = .{ .arena = c.arena_state.allocator() };
        try testing.expectError(error.Sql, db.loadConfig(file, .command_line, &d));
        var ok = d.category == category;
        for (fragments) |f| ok = ok and std.mem.indexOf(u8, d.message, f) != null;
        if (hint) |h| ok = ok and d.hint != null and std.mem.eql(u8, d.hint.?, h);
        if (!ok) {
            std.debug.print("{s}\n=> [{s}] {s} (hint: {?s})\n", .{ text, @tagName(d.category), d.message, d.hint });
            return error.TestUnexpectedResult;
        }
        try testing.expect(db.config_path == null);
    }
};

fn loadConfigOk(db: *Database, file: []const u8, origin: config.Origin) !void {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var d: types.Diagnostic = .{ .arena = arena_state.allocator() };
    db.loadConfig(file, origin, &d) catch |err| {
        std.debug.print("{s}\n", .{d.message});
        return err;
    };
}

test "Defaults from the file; SET GLOBAL overrides it, RESET GLOBAL returns to it" {
    var c = ConfigDir.init();
    defer c.deinit();
    const file = try c.write("a.toml", "# defaults\ncheckpoint_threshold = \"64MiB\"\nTimeZone = 'Asia/Tokyo'\n");
    var db = Database.init(testing.allocator, testing.io, .{});
    defer db.deinit();
    try loadConfigOk(&db, file, .command_line);
    try testing.expect(std.fs.path.isAbsolute(db.config_path.?));
    try testing.expect(std.mem.endsWith(u8, db.config_path.?, "/a.toml"));
    var s = db.session();
    defer s.deinit();
    try expectText(&s, "SELECT string_agg(name || ' ' || value || ' ' || source, ', ' ORDER BY lower(name)) FROM information_schema.settings WHERE name IN ('checkpoint_threshold', 'TimeZone')", "checkpoint_threshold 64.0 MiB config file, TimeZone Asia/Tokyo config file");
    try expectText(&s, "SELECT count(*) FROM information_schema.settings WHERE source_file = current_setting('config_file')", "2");
    try expectText(&s, "SELECT source FROM information_schema.settings WHERE name = 'config_file'", "command line");
    try expectText(&s, "SELECT source_file IS NULL FROM information_schema.settings WHERE name = 'config_file'", "true");
    try expectOk(&s, "SET GLOBAL checkpoint_threshold = '1MiB'");
    try expectText(&s, "SELECT current_setting('checkpoint_threshold')", "1048576");
    try expectOk(&s, "RESET GLOBAL checkpoint_threshold");
    try expectText(&s, "SELECT current_setting('checkpoint_threshold')", "67108864");
    // A session's own zone over the file's.
    try expectOk(&s, "SET TimeZone = 'UTC'");
    try expectText(&s, "SELECT source FROM information_schema.settings WHERE name = 'TimeZone'", "SET");
    try expectOk(&s, "RESET TimeZone");
    try expectText(&s, "SELECT current_setting('TimeZone')", "Asia/Tokyo");
    try expectFailure(&s, "SET GLOBAL config_file = 'x.toml'", .binding, "--config");
}

test "A saved value overrides the file after a restart" {
    var t: DataDir = .{ .tmp = testing.tmpDir(.{ .iterate = true }) };
    defer t.tmp.cleanup();
    var c = ConfigDir.init();
    defer c.deinit();
    const file = try c.write("a.toml", "checkpoint_threshold = \"64MiB\"\n");
    {
        var db = Database.init(testing.allocator, testing.io, .{});
        defer db.deinit();
        try loadConfigOk(&db, file, .environment);
        try t.open(&db);
        var s = db.session();
        defer s.deinit();
        try expectOk(&s, "SET GLOBAL checkpoint_threshold = '1MiB'");
    }
    var db = Database.init(testing.allocator, testing.io, .{});
    defer db.deinit();
    try loadConfigOk(&db, file, .environment);
    try t.open(&db);
    var s = db.session();
    defer s.deinit();
    try expectText(&s, "SELECT value || ' ' || source FROM information_schema.settings WHERE name = 'checkpoint_threshold'", "1.0 MiB SET GLOBAL");
    try expectText(&s, "SELECT source FROM information_schema.settings WHERE name = 'config_file'", "environment");
}

test "The data directory's file; data_dir relative to a named file" {
    var c = ConfigDir.init();
    defer c.deinit();
    {
        const file = try c.write("c.toml", "data_dir = \"sub/db\"\n");
        var db = Database.init(testing.allocator, testing.io, .{});
        defer db.deinit();
        try loadConfigOk(&db, file, .command_line);
        const dir = db.config_data_dir.?;
        try testing.expect(std.fs.path.isAbsolute(dir));
        try testing.expect(std.mem.endsWith(u8, dir, try std.fmt.allocPrint(c.arena_state.allocator(), "/{s}/sub/db", .{c.tmp.sub_path})));
    }
    {
        // A missing file of the data directory is none.
        var db = Database.init(testing.allocator, testing.io, .{});
        defer db.deinit();
        try loadConfigOk(&db, try c.path("none.toml"), .data_dir);
        try testing.expect(db.config_path == null);
    }
    {
        const file = try c.write("scratchdb.toml", "TimeZone = \"Asia/Tokyo\"\n");
        var db = Database.init(testing.allocator, testing.io, .{});
        defer db.deinit();
        try loadConfigOk(&db, file, .data_dir);
        var s = db.session();
        defer s.deinit();
        try expectText(&s, "SELECT current_setting('TimeZone')", "Asia/Tokyo");
        try expectText(&s, "SELECT source FROM information_schema.settings WHERE name = 'config_file'", "default");
    }
    var db = Database.init(testing.allocator, testing.io, .{});
    defer db.deinit();
    var d: types.Diagnostic = .{ .arena = c.arena_state.allocator() };
    try testing.expectError(error.Sql, db.loadConfig(try c.write("scratchdb.toml", "data_dir = \"/x\"\n"), .data_dir, &d));
    try testing.expectEqual(Category.binding, d.category);
    try testing.expect(std.mem.indexOf(u8, d.hint.?, "--data-dir") != null);
    try testing.expectError(error.Sql, db.loadConfig(try c.path("none.toml"), .command_line, &d));
    try testing.expectEqual(Category.io, d.category);
    try testing.expect(std.mem.indexOf(u8, d.message, "none.toml") != null);
}

test "The listener list of the config file, and a database that serves" {
    var c = ConfigDir.init();
    defer c.deinit();
    {
        var db = Database.init(testing.allocator, testing.io, .{});
        defer db.deinit();
        try loadConfigOk(&db, try c.write("l.toml", "listen = \"flight=0,flight=0.0.0.0:7\"\nallow_plaintext = true\n"), .command_line);
        const entries = db.config_listen.?.entries();
        try testing.expectEqual(@as(usize, 2), entries.len);
        try testing.expectEqual(@as(u16, 0), entries[0].address.getPort());
        try testing.expectEqual(@as(?bool, true), db.config_allow_plaintext);
        // Serving: the bootstrap settings show it, and LOAD is refused
        // before the file is touched (server spec, "Extensions are not
        // loaded by the server").
        try db.startServing(db.config_listen.?, .config_file, 41234, null, .{ .allowed = true, .source = .config_file });
        var s = db.session();
        defer s.deinit();
        try expectText(&s, "SELECT current_setting('flight_port')", "41234");
        try expectText(&s, "SELECT current_setting('listen')", "flight=127.0.0.1:0,flight=0.0.0.0:7");
        try expectText(&s, "SELECT current_setting('allow_plaintext')", "true");
        try expectText(&s, "SELECT typeof(current_setting('allow_plaintext'))", "BOOLEAN");
        try expectText(&s, "SELECT source FROM information_schema.settings WHERE name = 'allow_plaintext'", "config file");
        try expectText(&s, "SELECT source FROM information_schema.settings WHERE name = 'listen'", "config file");
        try expectFailure(&s, "LOAD '/does/not/exist.sdbx'", .binding, "LOAD is not allowed on the server");
        try expectText(&s, "SELECT 1", "1");
    }
    try c.expectFailure("listen = \"pg=5433\"\n", .binding, &.{ "v.toml:1:", "pg" }, "the only protocol is flight");
    try c.expectFailure("\nlisten = \"flight=db.example.com:1\"\n", .binding, &.{ "v.toml:2:", "db.example.com", "IP address" }, null);
    try c.expectFailure("allow_plaintext = \"yes\"\n", .binding, &.{ "v.toml:1:", "allow_plaintext" }, null);
    try c.expectFailure("listen = 5\n", .binding, &.{ "v.toml:1:", "listen takes a string" }, null);
    try c.expectFailure("flight_port = \"6000\"\n", .binding, &.{ "v.toml:1:", "flight_port cannot be set" }, null);
}

test "Unknown keys, invalid values and syntax in the config file" {
    var c = ConfigDir.init();
    defer c.deinit();
    const near = "did you mean \"checkpoint_threshold\"?";
    try c.expectFailure("# one\n\ncheckpoint_treshold = \"1MiB\"\n", .binding, &.{ "v.toml:3:", "unknown setting", "checkpoint_treshold" }, near);
    try c.expectFailure("[checkpoint]\nthreshold = 2048\n", .binding, &.{ "v.toml:2:", "unknown setting", "checkpoint.threshold" }, near);
    try c.expectFailure("checkpoint . threshold = \"2KiB\"\n", .binding, &.{ "v.toml:1:", "unknown setting", "checkpoint.threshold" }, near);
    try c.expectFailure("work_mem = \"1GiB\"\n", .binding, &.{ "v.toml:1:", "work_mem" }, "SHOW ALL lists the settings");
    try c.expectFailure("TimeZone = \"Mars/Olympus\"", .binding, &.{ "v.toml:1:", "time zone" }, null);
    try c.expectFailure("TimeZone = 3", .binding, &.{ "v.toml:1:", "TimeZone" }, null);
    try c.expectFailure("checkpoint_threshold = \"lots\"", .type, &.{ "v.toml:1:", "checkpoint_threshold" }, null);
    try c.expectFailure("checkpoint_threshold = -1", .type, &.{ "v.toml:1:", "checkpoint_threshold" }, null);
    try c.expectFailure("checkpoint_threshold = true", .binding, &.{ "v.toml:1:", "checkpoint_threshold" }, null);
    try c.expectFailure("checkpoint_threshold = 1.5", .binding, &.{ "v.toml:1:", "checkpoint_threshold" }, null);
    try c.expectFailure("checkpoint_threshold = [1]", .binding, &.{ "v.toml:1:", "checkpoint_threshold" }, null);
    try c.expectFailure("TimeZone = \"\"\"UTC\"\"\"", .syntax, &.{ "v.toml:1:", "not supported in a config file" }, null);
    try c.expectFailure("x = 1 2", .syntax, &.{"v.toml:1:"}, null);
    try c.expectFailure("TimeZone = \"UTC\"\ntimezone = \"UTC\"", .binding, &.{ "v.toml:2:", "TimeZone", "lines 1 and 2" }, null);
    try c.expectFailure("config_file = \"x.toml\"", .binding, &.{ "v.toml:1:", "config_file" }, null);
    try c.expectFailure("data_dir = 1", .binding, &.{ "v.toml:1:", "data_dir" }, null);
    // Integers are bytes; the file is read as SET reads it.
    const file = try c.write("ok.toml", "checkpoint_threshold = 2048\n");
    var db = Database.init(testing.allocator, testing.io, .{});
    defer db.deinit();
    try loadConfigOk(&db, file, .command_line);
    try testing.expectEqual(2048, db.file.checkpoint_threshold.?);
}

test "Arrays in the config file (sql-admin spec, Config file: Arrays)" {
    var c = ConfigDir.init();
    defer c.deinit();
    const file = try c.write("c.toml", "file_read_directories = [\n  \"/data\",   # comment\n  'in',\n]\nfile_write_directories = \"/exports\"\n");
    var db = Database.init(testing.allocator, testing.io, .{});
    defer db.deinit();
    try loadConfigOk(&db, file, .command_line);
    var s = db.session();
    defer s.deinit();
    const dir = std.fs.path.dirname(db.config_path.?).?;
    const a = c.arena_state.allocator();
    try expectText(&s, "SELECT current_setting('file_read_directories')", try std.fmt.allocPrint(a, "['/data', '{s}/in']", .{dir}));
    try expectText(&s, "SELECT current_setting('file_write_directories')", "['/exports']");
    try expectText(&s, "SELECT source FROM information_schema.settings WHERE name = 'file_read_directories'", "config file");
    // SET GLOBAL overrides the file, RESET GLOBAL returns to it.
    try expectOk(&s, "SET GLOBAL file_write_directories = []");
    try expectText(&s, "SELECT current_setting('file_write_directories')", "[]");
    try expectOk(&s, "RESET GLOBAL file_write_directories");
    try expectText(&s, "SELECT current_setting('file_write_directories')", "['/exports']");
}

test "Arrays the config file refuses" {
    var c = ConfigDir.init();
    defer c.deinit();
    try c.expectFailure("file_read_directories = [[\"/a\"]]", .syntax, &.{ "v.toml:1:", "not supported in a config file" }, null);
    try c.expectFailure("file_read_directories = [\"/a\"\n", .syntax, &.{"v.toml:"}, null);
    try c.expectFailure("file_read_directories = [1]", .binding, &.{ "v.toml:1:", "file_read_directories" }, null);
    try c.expectFailure("file_read_directories = 1", .binding, &.{ "v.toml:1:", "file_read_directories" }, null);
    try c.expectFailure("file_read_directories = [\"/a\", \"\"]", .type, &.{ "v.toml:1:", "file_read_directories", "empty" }, null);
    try c.expectFailure("TimeZone = [\"UTC\"]", .binding, &.{ "v.toml:1:", "TimeZone" }, null);
    try c.expectFailure("temp_directory = [\"/x\"]", .binding, &.{ "v.toml:1:", "temp_directory" }, null);
}

test "A format-1 directory is upgraded" {
    var t: DataDir = .{ .tmp = testing.tmpDir(.{ .iterate = true }) };
    defer t.tmp.cleanup();
    {
        var p: Phase = undefined;
        try p.open(&t);
        defer p.close(true);
        try expectOk(&p.s, "CREATE TABLE t (a INTEGER)");
        try expectOk(&p.s, "INSERT INTO t VALUES (1)");
    }
    // As step 10.2.2.1 left it: a log, the marker of format 1.
    try t.tmp.dir.writeFile(testing.io, .{ .sub_path = "db/scratchdb.format", .data = "scratchdb data directory\nformat 1\n" });
    {
        var p: Phase = undefined;
        try p.open(&t);
        defer p.close(false);
        try expectText(&p.s, "SELECT a FROM t", "1");
    }
    var buf: [64]u8 = undefined;
    const marker = try t.tmp.dir.readFile(testing.io, "db/scratchdb.format", &buf);
    try testing.expectEqualStrings("scratchdb data directory\nformat 2\n", marker);
}

test "A checkpoint cut off after writing a table, or before truncating the log" {
    var t: DataDir = .{ .tmp = testing.tmpDir(.{ .iterate = true }) };
    defer t.tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    {
        var p: Phase = undefined;
        try p.open(&t);
        defer p.close(true);
        try expectOk(&p.s, "CREATE TABLE t (a INTEGER)");
        try expectOk(&p.s, "INSERT INTO t VALUES (1)");
        try expectOk(&p.s, "CHECKPOINT");
        try expectOk(&p.s, "INSERT INTO t VALUES (2)");
        p.db.main.directory.?.stop = .after_tables;
        try expectFailure(&p.s, "CHECKPOINT", .io, "stopped");
    }
    const sub = try tableSub(a, &t, "t");
    // The unfinished checkpoint wrote version 3.
    try testing.expect(try hasVersion(a, &t, sub, 3));
    {
        var p: Phase = undefined;
        try p.open(&t);
        defer p.close(true);
        try expectText(&p.s, "SELECT string_agg(a::VARCHAR, ',' ORDER BY a) FROM t", "1,2");
        // Removed at opening: the newest version is the first checkpoint's.
        try testing.expect(!try hasVersion(a, &t, sub, 3));
        // A checkpoint cut off before truncating the log.
        try expectOk(&p.s, "INSERT INTO t VALUES (3)");
        p.db.main.directory.?.stop = .after_catalog;
        try expectFailure(&p.s, "CHECKPOINT", .io, "stopped");
        try testing.expect(try fileSize(&t, "db/scratchdb.wal") > 8);
    }
    var p: Phase = undefined;
    try p.open(&t);
    defer p.close(false);
    // No commit applied twice.
    try expectText(&p.s, "SELECT string_agg(a::VARCHAR, ',' ORDER BY a) FROM t", "1,2,3");
    try expectOk(&p.s, "INSERT INTO t VALUES (4)");
    try expectOk(&p.s, "CHECKPOINT");
    try expectText(&p.s, "SELECT count(*) FROM t", "4");
}

test "A damaged catalog file" {
    var t: DataDir = .{ .tmp = testing.tmpDir(.{ .iterate = true }) };
    defer t.tmp.cleanup();
    {
        var p: Phase = undefined;
        try p.open(&t);
        defer p.close(false);
        try expectOk(&p.s, "CREATE TABLE t (a INTEGER)");
        try expectOk(&p.s, "CHECKPOINT");
    }
    try t.tmp.dir.writeFile(testing.io, .{ .sub_path = "db/scratchdb.catalog", .data = "{" });
    try expectOpenFailure(&t, &.{ "scratchdb.catalog", "damaged" });
}

test "A version written by another tool, found at opening and at a checkpoint" {
    var t: DataDir = .{ .tmp = testing.tmpDir(.{ .iterate = true }) };
    defer t.tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    {
        var p: Phase = undefined;
        try p.open(&t);
        defer p.close(true);
        try expectOk(&p.s, "CREATE TABLE t (a INTEGER)");
        try expectOk(&p.s, "INSERT INTO t VALUES (1)");
        try expectOk(&p.s, "CREATE TABLE u (a INTEGER)");
        try expectOk(&p.s, "INSERT INTO u VALUES (1)");
        try expectOk(&p.s, "CHECKPOINT");
    }
    const t_sub = try tableSub(a, &t, "t");
    const u_sub = try tableSub(a, &t, "u");
    try commitAsOtherTool(&t, t_sub);
    try expectOpenFailure(&t, &.{ "public.t", "another tool" });
    // Nothing removed.
    try testing.expect(try hasVersion(a, &t, t_sub, 3));
    try t.tmp.dir.deleteFile(testing.io, try std.fmt.allocPrint(a, "{s}/metadata/v3.metadata.json", .{t_sub}));

    var p: Phase = undefined;
    try p.open(&t);
    defer p.close(false);
    // t is written before u, whose next version another tool made.
    try commitAsOtherTool(&t, u_sub);
    try expectOk(&p.s, "INSERT INTO t VALUES (2)");
    try expectOk(&p.s, "INSERT INTO u VALUES (2)");
    try expectFailure(&p.s, "CHECKPOINT", .io, "public.u");
    try expectFailure(&p.s, "CHECKPOINT", .io, "another tool");
    try expectText(&p.s, "SELECT count(*) FROM u", "2");
    // The failed checkpoint removed the version it wrote of t.
    try testing.expect(!try hasVersion(a, &t, t_sub, 3));
    // Once that version is gone, checkpoints work again.
    try t.tmp.dir.deleteFile(testing.io, try std.fmt.allocPrint(a, "{s}/metadata/v3.metadata.json", .{u_sub}));
    try expectOk(&p.s, "CHECKPOINT");
    try testing.expectEqual(8, try fileSize(&t, "db/scratchdb.wal"));
    try testing.expect(try hasVersion(a, &t, t_sub, 3));
}

test "Names that are no safe file names" {
    var t: DataDir = .{ .tmp = testing.tmpDir(.{ .iterate = true }) };
    defer t.tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var p: Phase = undefined;
    try p.open(&t);
    defer p.close(false);
    try expectOk(&p.s, "CREATE SCHEMA \"a/b\"");
    try expectOk(&p.s, "CREATE TABLE \"a/b\".\"x:y\" (n INTEGER)");
    try expectOk(&p.s, "CHECKPOINT");
    try testing.expectEqualStrings("x%3Ay-2", try listing(a, &t, "db/tables/a%2Fb"));
}

/// How many names in `sub` of `t`'s temporary directory contain `part`.
fn countFiles(a: std.mem.Allocator, t: *DataDir, sub: []const u8, part: []const u8) !usize {
    var n: usize = 0;
    var it = std.mem.tokenizeScalar(u8, try listing(a, t, sub), ' ');
    while (it.next()) |name| {
        if (std.mem.indexOf(u8, name, part) != null) n += 1;
    }
    return n;
}

/// The files of the table at `sub`: its metadata and data listings.
fn tableFiles(a: std.mem.Allocator, t: *DataDir, sub: []const u8) ![]const u8 {
    return std.fmt.allocPrint(a, "{s} | {s}", .{
        try listing(a, t, try std.fmt.allocPrint(a, "{s}/metadata", .{sub})),
        try listing(a, t, try std.fmt.allocPrint(a, "{s}/data", .{sub})),
    });
}

test "A data file missing under a running database (persistence spec, Tables read from their files)" {
    var t: DataDir = .{ .tmp = testing.tmpDir(.{ .iterate = true }) };
    defer t.tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var p: Phase = undefined;
    try p.open(&t);
    defer p.close(true);
    try expectOk(&p.s, "CREATE TABLE m AS SELECT 1 AS x");
    try expectOk(&p.s, "CHECKPOINT");
    const data = try std.fmt.allocPrint(a, "{s}/data", .{try tableSub(a, &t, "m")});
    const name = try listing(a, &t, data);
    try t.tmp.dir.deleteFile(testing.io, try std.fmt.allocPrint(a, "{s}/{s}", .{ data, name }));
    try expectFailure(&p.s, "SELECT x FROM m", .io, name);
    try expectText(&p.s, "SELECT 1", "1");
}

test "Stored rows: row groups pruned by a filter, read once by a rewrite (design D3, D4 of tables-from-files)" {
    var t: DataDir = .{ .tmp = testing.tmpDir(.{ .iterate = true }) };
    defer t.tmp.cleanup();
    var p: Phase = undefined;
    try p.open(&t);
    defer p.close(true);
    // Three row groups: 122,880 + 122,880 + 54,240 rows.
    try expectOk(&p.s, "CREATE TABLE t AS SELECT generate_series AS x, generate_series::VARCHAR AS s FROM generate_series(0, 299999)");
    try expectOk(&p.s, "CHECKPOINT");
    exec.stored.test_groups_read = 0;
    try expectText(&p.s, "SELECT count(*) FROM t WHERE x >= 250000", "50000");
    try testing.expectEqual(1, exec.stored.test_groups_read);
    exec.stored.test_groups_read = 0;
    try expectText(&p.s, "SELECT count(*) FROM t WHERE x < 0", "0");
    try testing.expectEqual(0, exec.stored.test_groups_read);
    // Every segment changes: the scan reads each group once; the rewrite
    // reads none, as it masks stored rows instead of copying them (design
    // D3 of deletion-vectors).
    exec.stored.test_groups_read = 0;
    try expectOk(&p.s, "UPDATE t SET s = 'changed' WHERE x % 1000 = 7");
    try testing.expectEqual(3, exec.stored.test_groups_read);
    try expectText(&p.s, "SELECT count(*) FROM t WHERE s = 'changed'", "300");
    try expectText(&p.s, "SELECT s FROM t WHERE x = 123456", "123456");
    try expectOk(&p.s, "CHECKPOINT");
    try expectText(&p.s, "SELECT count(*) || ' ' || sum(x) FROM t WHERE s <> 'changed'", "299700 44954997900");
}

test "Inserts read only the row groups of their keys (persistence spec, Keys of stored rows)" {
    var t: DataDir = .{ .tmp = testing.tmpDir(.{ .iterate = true }) };
    defer t.tmp.cleanup();
    var p: Phase = undefined;
    try p.open(&t);
    defer p.close(true);
    // Three row groups: 0 .. 122,879, 122,880 .. 245,759, 245,760 .. 299,999.
    try expectOk(&p.s, "CREATE TABLE r (id BIGINT PRIMARY KEY)");
    try expectOk(&p.s, "INSERT INTO r SELECT generate_series FROM generate_series(0, 299999)");
    try expectOk(&p.s, "CHECKPOINT");
    exec.stored.test_groups_read = 0;
    try expectOk(&p.s, "INSERT INTO r VALUES (300000)");
    try testing.expectEqual(0, exec.stored.test_groups_read);
    exec.stored.test_groups_read = 0;
    try expectFailure(&p.s, "INSERT INTO r VALUES (5)", .constraint, "duplicate key");
    try testing.expectEqual(1, exec.stored.test_groups_read);
    // A key below every group's range.
    exec.stored.test_groups_read = 0;
    try expectOk(&p.s, "INSERT INTO r VALUES (-1)");
    try testing.expectEqual(0, exec.stored.test_groups_read);
    // ON CONFLICT DO NOTHING reads the group of its batch's keys.
    exec.stored.test_groups_read = 0;
    try expectText(&p.s, "INSERT INTO r VALUES (130000), (300001) ON CONFLICT DO NOTHING", "1");
    try testing.expectEqual(2, exec.stored.test_groups_read);
}

test "A data file a transaction still reads (persistence spec, Cleanup of table files)" {
    var t: DataDir = .{ .tmp = testing.tmpDir(.{ .iterate = true }) };
    defer t.tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var p: Phase = undefined;
    try p.open(&t);
    defer p.close(true);
    try expectOk(&p.s, "CREATE TABLE t (a INTEGER)");
    try expectOk(&p.s, "INSERT INTO t VALUES (1)");
    try expectOk(&p.s, "CHECKPOINT");
    const data = try std.fmt.allocPrint(a, "{s}/data", .{try tableSub(a, &t, "t")});
    const first = try listing(a, &t, data);
    var reader = p.db.session();
    defer reader.deinit();
    try expectOk(&reader, "BEGIN");
    try expectText(&reader, "SELECT a FROM t", "1");
    for ([_][]const u8{ "DELETE FROM t", "INSERT INTO t VALUES (2)", "INSERT INTO t VALUES (3)" }) |change| {
        try expectOk(&p.s, change);
        try expectOk(&p.s, "CHECKPOINT");
    }
    // The first file is in no kept version any more, but still read.
    try testing.expect(std.mem.indexOf(u8, try listing(a, &t, data), first) != null);
    try expectText(&reader, "SELECT a FROM t", "1");
    try expectOk(&reader, "COMMIT");
    try expectOk(&p.s, "INSERT INTO t VALUES (4)");
    try expectOk(&p.s, "CHECKPOINT");
    try testing.expect(std.mem.indexOf(u8, try listing(a, &t, data), first) == null);
    try expectText(&p.s, "SELECT sum(a) FROM t", "9");
}

test "The directory of a dropped table a transaction still reads (persistence spec, Cleanup of table files)" {
    var t: DataDir = .{ .tmp = testing.tmpDir(.{ .iterate = true }) };
    defer t.tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var p: Phase = undefined;
    try p.open(&t);
    defer p.close(true);
    try expectOk(&p.s, "CREATE TABLE d (a INTEGER)");
    try expectOk(&p.s, "INSERT INTO d VALUES (1)");
    try expectOk(&p.s, "CHECKPOINT");
    const sub = try tableSub(a, &t, "d");
    var reader = p.db.session();
    defer reader.deinit();
    try expectOk(&reader, "BEGIN");
    try expectText(&reader, "SELECT a FROM d", "1");
    try expectOk(&p.s, "DROP TABLE d");
    try expectOk(&p.s, "CHECKPOINT");
    try testing.expectEqualStrings(std.fs.path.basename(sub), try listing(a, &t, "db/tables/public"));
    try expectText(&reader, "SELECT a FROM d", "1");
    try expectOk(&reader, "COMMIT");
    // Nothing to write, but the directory goes.
    try expectOk(&p.s, "CHECKPOINT");
    try testing.expectError(error.FileNotFound, t.tmp.dir.openDir(testing.io, sub, .{}));
}

test "Old versions are removed (table-file-cleanup)" {
    var t: DataDir = .{ .tmp = testing.tmpDir(.{ .iterate = true }) };
    defer t.tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    {
        var p: Phase = undefined;
        try p.open(&t);
        defer p.close(true);
        try expectOk(&p.s, "CREATE TABLE t (a INTEGER)");
        for ([_][]const u8{ "1", "2", "3" }) |v| {
            try expectOk(&p.s, try std.fmt.allocPrint(a, "INSERT INTO t VALUES ({s})", .{v}));
            try expectOk(&p.s, "CHECKPOINT");
        }
    }
    const sub = try tableSub(a, &t, "t");
    const metadata = try std.fmt.allocPrint(a, "{s}/metadata", .{sub});
    // Version 1 (created) and 2 to 4 (one per checkpoint): 3 and 4 stay.
    try testing.expectEqual(2, try countFiles(a, &t, metadata, ".metadata.json"));
    try testing.expect(try hasVersion(a, &t, sub, 3));
    try testing.expect(try hasVersion(a, &t, sub, 4));
    try testing.expectEqual(2, try countFiles(a, &t, metadata, "snap-"));
    try testing.expectEqual(3, try countFiles(a, &t, metadata, "-m0.avro"));
    try testing.expectEqual(3, try countFiles(a, &t, try std.fmt.allocPrint(a, "{s}/data", .{sub}), ".parquet"));
    const text = try t.tmp.dir.readFileAlloc(testing.io, try std.fmt.allocPrint(a, "{s}/v4.metadata.json", .{metadata}), a, .limited(1 << 20));
    const meta = try std.json.parseFromSliceLeaky(std.json.Value, a, text, .{});
    try testing.expectEqual(2, meta.object.get("snapshots").?.array.items.len);
    var p: Phase = undefined;
    try p.open(&t);
    defer p.close(false);
    try expectText(&p.s, "SELECT string_agg(a::VARCHAR, ',' ORDER BY a) FROM t", "1,2,3");
}

test "The directories of dropped and replaced tables (table-file-cleanup)" {
    var t: DataDir = .{ .tmp = testing.tmpDir(.{ .iterate = true }) };
    defer t.tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var p: Phase = undefined;
    try p.open(&t);
    defer p.close(false);
    try expectOk(&p.s, "CREATE SCHEMA s");
    try expectOk(&p.s, "CREATE TABLE s.a (x INTEGER)");
    try expectOk(&p.s, "CHECKPOINT");
    try expectOk(&p.s, "DROP TABLE s.a");
    // Still needed until a checkpoint's catalog file no longer lists it.
    try testing.expect(std.mem.startsWith(u8, try listing(a, &t, "db/tables/s"), "a-"));
    try expectOk(&p.s, "CHECKPOINT");
    try testing.expectEqualStrings("", try listing(a, &t, "db/tables"));

    try expectOk(&p.s, "CREATE TABLE a (x INTEGER)");
    try expectOk(&p.s, "CHECKPOINT");
    const old = try listing(a, &t, "db/tables/public");
    try expectOk(&p.s, "CREATE OR REPLACE TABLE a (y VARCHAR)");
    try expectOk(&p.s, "CHECKPOINT");
    const now = try listing(a, &t, "db/tables/public");
    try testing.expect(std.mem.indexOfScalar(u8, now, ' ') == null);
    try testing.expect(std.mem.startsWith(u8, now, "a-"));
    try testing.expect(!std.mem.eql(u8, old, now));
}

test "Files of interrupted and failed checkpoints (table-file-cleanup)" {
    var t: DataDir = .{ .tmp = testing.tmpDir(.{ .iterate = true }) };
    defer t.tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var before: []const u8 = undefined;
    {
        var p: Phase = undefined;
        try p.open(&t);
        defer p.close(true);
        try expectOk(&p.s, "CREATE TABLE t (a INTEGER)");
        try expectOk(&p.s, "INSERT INTO t VALUES (1)");
        try expectOk(&p.s, "CHECKPOINT");
        before = try tableFiles(a, &t, try tableSub(a, &t, "t"));
        try expectOk(&p.s, "INSERT INTO t VALUES (2)");
        // Scenario: Files of a failed checkpoint.
        p.db.main.directory.?.stop = .fail_after_tables;
        try expectFailure(&p.s, "CHECKPOINT", .io, "stopped");
        try testing.expectEqualStrings(before, try tableFiles(a, &t, try tableSub(a, &t, "t")));
        // Scenario: Files of an interrupted checkpoint.
        p.db.main.directory.?.stop = .after_tables;
        try expectFailure(&p.s, "CHECKPOINT", .io, "stopped");
        try testing.expect(!std.mem.eql(u8, before, try tableFiles(a, &t, try tableSub(a, &t, "t"))));
    }
    const sub = try tableSub(a, &t, "t");
    var p: Phase = undefined;
    try p.open(&t);
    defer p.close(false);
    try testing.expectEqualStrings(before, try tableFiles(a, &t, sub));
    try testing.expectEqual(1, try countFiles(a, &t, try std.fmt.allocPrint(a, "{s}/data", .{sub}), ".parquet"));
    try expectText(&p.s, "SELECT string_agg(a::VARCHAR, ',' ORDER BY a) FROM t", "1,2");
}

test "Leftovers at opening (table-file-cleanup)" {
    var t: DataDir = .{ .tmp = testing.tmpDir(.{ .iterate = true }) };
    defer t.tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    {
        var p: Phase = undefined;
        try p.open(&t);
        defer p.close(true);
        try expectOk(&p.s, "CREATE TABLE t (a INTEGER)");
        try expectOk(&p.s, "INSERT INTO t VALUES (1), (2)");
        try expectOk(&p.s, "CHECKPOINT");
    }
    const sub = try tableSub(a, &t, "t");
    const before = try tableFiles(a, &t, sub);
    const io = testing.io;
    try t.tmp.dir.writeFile(io, .{ .sub_path = try std.fmt.allocPrint(a, "{s}/data/stray.parquet", .{sub}), .data = "x" });
    try t.tmp.dir.writeFile(io, .{ .sub_path = try std.fmt.allocPrint(a, "{s}/metadata/stray.avro", .{sub}), .data = "x" });
    try t.tmp.dir.createDirPath(io, "db/tables/public/z-99/data");
    try t.tmp.dir.createDirPath(io, "db/tables/gone");
    try t.tmp.dir.writeFile(io, .{ .sub_path = "db/tables/stray", .data = "x" });
    var p: Phase = undefined;
    try p.open(&t);
    defer p.close(false);
    try testing.expectEqualStrings(before, try tableFiles(a, &t, sub));
    try testing.expectEqualStrings("public", try listing(a, &t, "db/tables"));
    try testing.expectEqualStrings(sub["db/tables/public/".len..], try listing(a, &t, "db/tables/public"));
    try expectText(&p.s, "SELECT count(*) FROM t", "2");
}

test "Attached catalogs: shared by sessions, detached under a transaction, checkpointed at close (attach)" {
    var t: DataDir = .{ .tmp = testing.tmpDir(.{ .iterate = true }) };
    defer t.tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const dir = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}/o", .{t.tmp.sub_path});
    const attach_sql = try std.fmt.allocPrint(a, "ATTACH '{s}' AS o", .{dir});
    {
        var db = Database.init(testing.allocator, testing.io, .{});
        defer db.deinit();
        var s1 = db.session();
        defer s1.deinit();
        var s2 = db.session();
        defer s2.deinit();
        try expectOk(&s1, attach_sql);
        // Another session sees the catalog.
        try expectOk(&s2, "CREATE TABLE o.t (a INTEGER)");
        try expectOk(&s1, "INSERT INTO o.t VALUES (1)");
        try expectText(&s2, "SELECT count(*) FROM o.t", "1");

        // Scenario: A catalog detached under a transaction.
        try expectOk(&s1, "BEGIN");
        try expectOk(&s1, "INSERT INTO o.t VALUES (2)");
        try expectOk(&s2, "DETACH o");
        // The transaction still reads its snapshot of the catalog.
        try expectText(&s1, "SELECT count(*) FROM o.t", "2");
        try expectFailure(&s1, "COMMIT", .conflict, "catalog \"o\" was detached");

        // DETACH released the lock: another database opens the directory.
        {
            var other = Database.init(testing.allocator, testing.io, .{});
            defer other.deinit();
            var od: types.Diagnostic = .{ .arena = a };
            try other.openDirectory(dir, &od);
            var s = other.session();
            defer s.deinit();
            try expectText(&s, "SELECT count(*) FROM t", "1");
            try expectOk(&s, "INSERT INTO t VALUES (3)");
        }
        try expectOk(&s1, attach_sql);
        try expectText(&s1, "SELECT string_agg(a::VARCHAR, ',' ORDER BY a) FROM o.t", "1,3");
        try expectOk(&s1, "INSERT INTO o.t VALUES (4)");
        // Only in the log until the database closes.
        try testing.expect(try fileSize(&t, "o/scratchdb.wal") > 8);
    }
    // Closing the database checkpointed the attached directory.
    try testing.expectEqual(8, try fileSize(&t, "o/scratchdb.wal"));
    var db = Database.init(testing.allocator, testing.io, .{});
    defer db.deinit();
    var s = db.session();
    defer s.deinit();
    try expectOk(&s, attach_sql);
    try expectText(&s, "SELECT string_agg(a::VARCHAR, ',' ORDER BY a) FROM o.t", "1,3,4");
}

// memory-management spec -------------------------------------------------

test "Default limit and Percentage (memory-management spec)" {
    var db = Database.init(testing.allocator, testing.io, .{});
    defer db.deinit();
    var s = db.session();
    defer s.deinit();
    const total = system_memory.total(testing.io) orelse return error.SkipZigTest;
    var buf: [32]u8 = undefined;
    try expectText(&s, "SELECT memory_limit FROM scratchdb_memory()", try std.fmt.bufPrint(&buf, "{d}", .{total * 4 / 5}));
    try testing.expectEqual(@as(usize, @intCast(total * 4 / 5)), db.accounting.limit.load(.monotonic));
    try expectOk(&s, "SET GLOBAL memory_limit = '50%'");
    try expectText(&s, "SELECT memory_limit FROM scratchdb_memory()", try std.fmt.bufPrint(&buf, "{d}", .{total / 2}));
    try expectText(&s, "SELECT source FROM information_schema.settings WHERE name = 'memory_limit'", "SET GLOBAL");
    try expectOk(&s, "RESET GLOBAL memory_limit");
    try expectText(&s, "SELECT memory_limit FROM scratchdb_memory()", try std.fmt.bufPrint(&buf, "{d}", .{total * 4 / 5}));
}

test "Limit applies to all sessions; SHOW ALL lists the limit (memory-management spec)" {
    var db = Database.init(testing.allocator, testing.io, .{});
    defer db.deinit();
    var a = db.session();
    defer a.deinit();
    var b = db.session();
    defer b.deinit();
    try expectOk(&a, "SET GLOBAL memory_limit = '2GiB'");
    try expectText(&b, "SELECT current_setting('memory_limit')", "2147483648");
    try testing.expectEqual(@as(usize, 2 << 30), db.accounting.limit.load(.monotonic));
    try expectOk(&b, "SET GLOBAL memory_limit = '3GiB'");
    var outcome = try a.execute("SHOW ALL");
    defer outcome.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const r = &outcome.result;
    var it = r.rows();
    var found = false;
    while (it.next()) {
        const name = try types.value.toText(arena.allocator(), it.value(0), .varchar, r.time_zone);
        if (!std.mem.eql(u8, name, "memory_limit")) continue;
        try testing.expectEqualStrings("3.0 GiB", try types.value.toText(arena.allocator(), it.value(1), .varchar, r.time_zone));
        try testing.expectEqualStrings("SET GLOBAL", try types.value.toText(arena.allocator(), it.value(2), .varchar, r.time_zone));
        found = true;
    }
    try testing.expect(found);
}

test "Saved and from the config file (memory-management spec)" {
    var t: DataDir = .{ .tmp = testing.tmpDir(.{ .iterate = true }) };
    defer t.tmp.cleanup();
    var c = ConfigDir.init();
    defer c.deinit();
    const file = try c.write("a.toml", "memory_limit = \"3GiB\"\n");
    {
        var db = Database.init(testing.allocator, testing.io, .{});
        defer db.deinit();
        try loadConfigOk(&db, file, .command_line);
        try t.open(&db);
        try testing.expectEqual(@as(usize, 3 << 30), db.accounting.limit.load(.monotonic));
        var s = db.session();
        defer s.deinit();
        try expectText(&s, "SELECT current_setting('memory_limit')", "3221225472");
        try expectOk(&s, "SET GLOBAL memory_limit = '1GiB'");
    }
    var db = Database.init(testing.allocator, testing.io, .{});
    defer db.deinit();
    try loadConfigOk(&db, file, .command_line);
    try t.open(&db);
    try testing.expectEqual(@as(usize, 1 << 30), db.accounting.limit.load(.monotonic));
    var s = db.session();
    defer s.deinit();
    try expectText(&s, "SELECT value || ' ' || source FROM information_schema.settings WHERE name = 'memory_limit'", "1.0 GiB SET GLOBAL");
    // An integer in the file is a number of bytes; a value below 1 MiB fails.
    try c.expectFailure("memory_limit = 1\n", .type, &.{ "v.toml:1:", "memory_limit", "\"1\"" }, null);
    try c.expectFailure("memory_limit = \"512KiB\"\n", .type, &.{ "v.toml:1:", "memory_limit", "512KiB" }, null);
}

test "Threads from the config file (sql-admin spec)" {
    var c = ConfigDir.init();
    defer c.deinit();
    const file = try c.write("t.toml", "threads = 2\n");
    var db = Database.init(testing.allocator, testing.io, .{});
    defer db.deinit();
    try loadConfigOk(&db, file, .command_line);
    var s = db.session();
    defer s.deinit();
    try expectText(&s, "SELECT value || ' ' || source FROM information_schema.settings WHERE name = 'threads'", "2 config file");
    try expectOk(&s, "SET threads = 3");
    try expectText(&s, "SELECT current_setting('threads')", "3");
    try c.expectFailure("threads = 0\n", .type, &.{ "v.toml:1:", "threads", "\"0\"" }, null);
    try c.expectFailure("threads = \"many\"\n", .type, &.{ "v.toml:1:", "threads", "many" }, null);
}

test "Opening beyond the limit (memory-management spec)" {
    var t: DataDir = .{ .tmp = testing.tmpDir(.{ .iterate = true }) };
    defer t.tmp.cleanup();
    var c = ConfigDir.init();
    defer c.deinit();
    {
        var p: Phase = undefined;
        try p.open(&t);
        // No checkpoint: the rows come back from the log into memory
        // (checkpointed rows would be read from their files instead).
        // Inserts below the threshold of streaming loads, whose rows
        // would be read from their load file.
        defer p.close(true);
        try expectOk(&p.s, "CREATE TABLE t (generate_series BIGINT)");
        var buf: [128]u8 = undefined;
        for (0..10) |i| {
            try expectOk(&p.s, try std.fmt.bufPrint(&buf, "INSERT INTO t SELECT * FROM generate_series({d}, {d})", .{ i * 100_000 + 1, (i + 1) * 100_000 }));
        }
    }
    const file = try c.write("small.toml", "memory_limit = \"2MiB\"\n");
    var db = Database.init(testing.allocator, testing.io, .{});
    defer db.deinit();
    try loadConfigOk(&db, file, .command_line);
    try t.open(&db);
    var s = db.session();
    defer s.deinit();
    // The tables are loaded; statements that need memory fail until the
    // limit is raised.
    try expectFailure(&s, "SELECT count(*) FROM t", .resources, "memory limit");
    try expectFailure(&s, "SET GLOBAL memory_limit = '4MiB'", .resources, "memory limit");
    try expectOk(&s, "SET GLOBAL memory_limit = '64MiB'");
    try expectText(&s, "SELECT count(*) FROM t", "1000000");
}

test "A statement failing at the memory limit changes nothing and leaks nothing (design D11 of memory-limit)" {
    var db = Database.init(testing.allocator, testing.io, .{});
    defer db.deinit();
    var s = db.session();
    defer s.deinit();
    try expectOk(&s, "CREATE TABLE t (x BIGINT PRIMARY KEY, y VARCHAR)");
    try expectOk(&s, "INSERT INTO t SELECT generate_series, 'row ' || generate_series FROM generate_series(1, 5000)");
    var limit: u64 = 1 << 20;
    var failures: usize = 0;
    while (true) : (limit += 96 << 10) {
        var buf: [64]u8 = undefined;
        try expectOk(&s, try std.fmt.bufPrint(&buf, "SET GLOBAL memory_limit = {d}", .{limit}));
        var outcome = try s.execute("INSERT INTO t SELECT generate_series, 'row ' || generate_series FROM generate_series(5001, 60000)");
        defer outcome.deinit();
        switch (outcome) {
            .failure => |f| {
                if (f.category != .resources or !std.mem.eql(u8, f.message, "memory limit exceeded")) {
                    std.debug.print("{f}\n", .{&f});
                    return error.TestUnexpectedResult;
                }
                failures += 1;
            },
            .result => break,
        }
        try expectOk(&s, "RESET GLOBAL memory_limit");
        try expectText(&s, "SELECT count(*) || ' ' || sum(x) || ' ' || count(DISTINCT y) FROM t", "5000 12502500 5000");
    }
    try testing.expect(failures > 3);
    try expectOk(&s, "RESET GLOBAL memory_limit");
    try expectText(&s, "SELECT count(*) || ' ' || count(DISTINCT y) FROM t", "60000 60000");
    try expectFailure(&s, "INSERT INTO t VALUES (1, 'again')", .constraint, "x");
}

test "The temporary directory's defaults (memory-management spec)" {
    {
        // In memory: TMPDIR without its trailing slash, else /tmp.
        var db = Database.init(testing.allocator, testing.io, .{ .temp_dir = "/var/tmp/x/" });
        defer db.deinit();
        var s = db.session();
        defer s.deinit();
        try expectText(&s, "SELECT current_setting('temp_directory')", "/var/tmp/x");
        try expectText(&s, "SELECT source FROM information_schema.settings WHERE name = 'temp_directory'", "default");
    }
    for ([_]?[]const u8{ null, "" }) |tmpdir| {
        var db = Database.init(testing.allocator, testing.io, .{ .temp_dir = tmpdir });
        defer db.deinit();
        var s = db.session();
        defer s.deinit();
        try expectText(&s, "SELECT current_setting('temp_directory')", "/tmp");
    }
    // With a data directory: its subdirectory tmp.
    var t: DataDir = .{ .tmp = testing.tmpDir(.{}) };
    defer t.tmp.cleanup();
    var p: Phase = undefined;
    try p.open(&t);
    defer p.close(false);
    try expectText(&p.s, "SELECT current_setting('temp_directory') = current_setting('data_dir') || '/tmp'", "true");
}

test "The temporary directory: created when needed, unusable, nothing left behind (memory-management spec)" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var db = Database.init(testing.allocator, testing.io, .{});
    defer db.deinit();
    var s = db.session();
    defer s.deinit();
    const query = "SELECT generate_series FROM generate_series(1, 2000000) ORDER BY generate_series DESC LIMIT 1 OFFSET 1999999";
    try expectOk(&s, "SET GLOBAL memory_limit = '8MiB'");

    // Scenario: Created when needed
    const deep = try exec.spill.testPath(a, &tmp, "a/b");
    try expectOk(&s, try std.fmt.allocPrint(a, "SET GLOBAL temp_directory = '{s}'", .{deep}));
    try expectText(&s, query, "1");
    try testing.expectEqual(0, try exec.spill.testEntries(deep));

    // Scenario: A failure while spilling leaves nothing behind
    const failing = try exec.spill.testPath(a, &tmp, "f");
    try expectOk(&s, try std.fmt.allocPrint(a, "SET GLOBAL temp_directory = '{s}'", .{failing}));
    try expectFailure(&s, "SELECT generate_series, 1 / (generate_series - 1999999) FROM generate_series(1, 2000000) ORDER BY generate_series", .execution, "division by zero");
    try testing.expectEqual(0, try exec.spill.testEntries(failing));

    // Scenario: Unusable directory
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "file", .data = "x" });
    const unusable = try exec.spill.testPath(a, &tmp, "file/sub");
    try expectOk(&s, try std.fmt.allocPrint(a, "SET GLOBAL temp_directory = '{s}'", .{unusable}));
    try expectFailure(&s, query, .io, try std.fmt.allocPrint(a, "temp_directory \"{s}\"", .{unusable}));
    // The session goes on; turned off, the sort fails at the limit.
    try expectOk(&s, "SET GLOBAL temp_directory = ''");
    try expectFailure(&s, query, .resources, "memory limit exceeded");
    try expectOk(&s, "RESET GLOBAL memory_limit");
}

test "EXPLAIN ANALYZE: times with three decimals, spilled bytes (query-execution spec)" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var db = Database.init(testing.allocator, testing.io, .{});
    defer db.deinit();
    var s = db.session();
    defer s.deinit();

    // Scenario: Times
    {
        var outcome = try s.execute("EXPLAIN ANALYZE SELECT 1");
        defer outcome.deinit();
        var it = outcome.result.rows();
        var rows: usize = 0;
        while (it.next()) : (rows += 1) {
            const line = it.value(0).varchar;
            const at = std.mem.indexOf(u8, line, "time: ") orelse return error.TestUnexpectedResult;
            const number = line[at + "time: ".len .. line.len - " ms]".len];
            try testing.expect(std.mem.endsWith(u8, line, " ms]"));
            const dot = std.mem.indexOfScalar(u8, number, '.') orelse return error.TestUnexpectedResult;
            try testing.expectEqual(3, number.len - dot - 1);
            _ = try std.fmt.parseFloat(f64, number);
        }
        try testing.expectEqual(3, rows);
    }

    // Scenario: Spilled bytes
    const dir = try exec.spill.testPath(a, &tmp, "spill");
    try expectOk(&s, try std.fmt.allocPrint(a, "SET GLOBAL temp_directory = '{s}'", .{dir}));
    try expectOk(&s, "SET GLOBAL memory_limit = '8MiB'");
    {
        var outcome = try s.execute("EXPLAIN (ANALYZE, TIMING false) SELECT generate_series FROM generate_series(1, 2000000) ORDER BY generate_series DESC LIMIT 1 OFFSET 1999999");
        defer outcome.deinit();
        var it = outcome.result.rows();
        var last: []const u8 = "";
        while (it.next()) last = it.value(0).varchar;
        try testing.expect(std.mem.startsWith(u8, last, "total  spilled: "));
        try testing.expect(std.mem.endsWith(u8, last, "  [rows: 1]"));
        try testing.expect(std.mem.indexOf(u8, last, "MiB") != null);
    }
    try expectOk(&s, "RESET GLOBAL memory_limit");
}

test "The temporary directory: relative paths, saved across a restart, from the config file (memory-management spec)" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    // Relative to the working directory when set.
    {
        var db = Database.init(testing.allocator, testing.io, .{});
        defer db.deinit();
        var s = db.session();
        defer s.deinit();
        try expectOk(&s, "SET GLOBAL temp_directory = 'rel/./spill/'");
        const cwd = try std.process.currentPathAlloc(testing.io, a);
        try expectText(&s, "SELECT current_setting('temp_directory')", try std.fs.path.join(a, &.{ cwd, "rel/spill" }));
    }
    // Relative to the config file's directory in a config file.
    var c = ConfigDir.init();
    defer c.deinit();
    const file = try c.write("t.toml", "temp_directory = \"spill\"\n");
    var t: DataDir = .{ .tmp = testing.tmpDir(.{ .iterate = true }) };
    defer t.tmp.cleanup();
    {
        var db = Database.init(testing.allocator, testing.io, .{});
        defer db.deinit();
        try loadConfigOk(&db, file, .command_line);
        try t.open(&db);
        var s = db.session();
        defer s.deinit();
        const dir = try c.tmp.dir.realPathFileAlloc(testing.io, ".", a);
        try expectText(&s, "SELECT current_setting('temp_directory')", try std.fs.path.join(a, &.{ dir, "spill" }));
        try expectText(&s, "SELECT source FROM information_schema.settings WHERE name = 'temp_directory'", "config file");
        try expectOk(&s, "SET GLOBAL temp_directory = '/var/tmp/saved'");
        db.checkpoint_at_close = false;
    }
    // Saved in the data directory: over the file's value after a restart.
    var db = Database.init(testing.allocator, testing.io, .{});
    defer db.deinit();
    try loadConfigOk(&db, file, .command_line);
    try t.open(&db);
    var s = db.session();
    defer s.deinit();
    try expectText(&s, "SELECT value || ' ' || source FROM information_schema.settings WHERE name = 'temp_directory'", "/var/tmp/saved SET GLOBAL");
    // A config file's value must be a string.
    try c.expectFailure("temp_directory = 5\n", .binding, &.{ "v.toml:1:", "temp_directory" }, null);
}

// Streaming loads (persistence spec, "Streaming loads"; change
// streaming-loads): the scenarios that look at files or stop the process.
// The others are in tests/slt/persistence/streaming_loads.slt.

/// The names in `db/loads` of `t`, or "" when there is no such directory.
fn loadNames(a: std.mem.Allocator, t: *DataDir) ![]const u8 {
    return listing(a, t, "db/loads") catch |err| switch (err) {
        error.FileNotFound => "",
        else => err,
    };
}

/// The current Iceberg version of the table at `sub`: its data files'
/// paths and row counts, in the order of their rows.
fn icebergDataFiles(a: std.mem.Allocator, t: *DataDir, sub: []const u8) ![]iceberg_mod.table.DataFile {
    var d: types.Diagnostic = .{ .arena = a };
    const dir = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}/{s}", .{ t.tmp.sub_path, sub });
    var ice = try iceberg_mod.Table.open(testing.allocator, testing.io, dir, &d);
    defer ice.deinit();
    const files = try a.dupe(iceberg_mod.table.DataFile, ice.files);
    for (files) |*f| f.path = try a.dupe(u8, f.path);
    std.sort.insertion(iceberg_mod.table.DataFile, files, {}, struct {
        fn lt(_: void, x: iceberg_mod.table.DataFile, y: iceberg_mod.table.DataFile) bool {
            return x.sequence_number < y.sequence_number;
        }
    }.lt);
    return files;
}

/// The row counts of `files`, joined by commas.
fn rowCounts(a: std.mem.Allocator, files: []const iceberg_mod.table.DataFile) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (files, 0..) |f, i| try out.print(a, "{s}{d}", .{ if (i == 0) "" else ",", f.record_count });
    return out.items;
}

test "A load larger than the memory limit; the log holds a reference (streaming-loads)" {
    var t: DataDir = .{ .tmp = testing.tmpDir(.{ .iterate = true }) };
    defer t.tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    {
        var p: Phase = undefined;
        try p.open(&t);
        defer p.close(true);
        try expectOk(&p.s, "SET GLOBAL memory_limit = '16MiB'");
        try expectOk(&p.s, "CREATE TABLE big (x BIGINT)");
        try expectText(&p.s, "INSERT INTO big SELECT generate_series FROM generate_series(1, 4000000)", "4000000");
        try expectText(&p.s, "SELECT count(*) || ',' || sum(x) FROM big", "4000000,8000002000000");
        try expectText(&p.s, "SELECT used_by_tables < 1048576 FROM scratchdb_memory()", "true");
        // Scenario: The log holds a reference.
        try testing.expect(try fileSize(&t, "db/scratchdb.wal") < 64 * 1024);
        const names = try loadNames(a, &t);
        try testing.expect(std.mem.endsWith(u8, names, ".parquet") and std.mem.indexOfScalar(u8, names, ' ') == null);
        try expectOk(&p.s, "RESET GLOBAL memory_limit");
    }
    var p: Phase = undefined;
    try p.open(&t);
    defer p.close(true);
    try expectText(&p.s, "SELECT count(*) || ',' || sum(x) FROM big", "4000000,8000002000000");
    try testing.expect(std.mem.indexOfScalar(u8, try loadNames(a, &t), ' ') == null);
    // Without a data directory the same insert fails.
    var db = Database.init(testing.allocator, testing.io, .{});
    defer db.deinit();
    var s = db.session();
    defer s.deinit();
    try expectOk(&s, "SET GLOBAL memory_limit = '16MiB'");
    try expectOk(&s, "CREATE TABLE big (x BIGINT)");
    try expectFailure(&s, "INSERT INTO big SELECT generate_series FROM generate_series(1, 4000000)", .resources, "memory limit");
}

test "The threshold; a failed statement and a rollback leave no file (streaming-loads)" {
    var t: DataDir = .{ .tmp = testing.tmpDir(.{ .iterate = true }) };
    defer t.tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var p: Phase = undefined;
    try p.open(&t);
    defer p.close(true);
    try expectOk(&p.s, "CREATE TABLE s AS SELECT generate_series AS x FROM generate_series(1, 122879)");
    try testing.expectEqualStrings("", try loadNames(a, &t));
    try expectOk(&p.s, "CREATE TABLE l AS SELECT generate_series AS x FROM generate_series(1, 122880)");
    const one = try loadNames(a, &t);
    try testing.expect(one.len > 0 and std.mem.indexOfScalar(u8, one, ' ') == null);
    try expectText(&p.s, "SELECT count(*) FROM s", "122879");
    try expectText(&p.s, "SELECT count(*) FROM l", "122880");
    try expectOk(&p.s, "CHECKPOINT");
    try testing.expectEqualStrings("", try loadNames(a, &t));

    try expectOk(&p.s, "CREATE TABLE k (id BIGINT PRIMARY KEY)");
    try expectFailure(&p.s, "INSERT INTO k SELECT generate_series FROM generate_series(1, 200000) UNION ALL SELECT 5", .constraint, "duplicate key");
    try testing.expectEqualStrings("", try loadNames(a, &t));
    try expectOk(&p.s, "BEGIN");
    try expectOk(&p.s, "INSERT INTO k SELECT generate_series FROM generate_series(1, 200000)");
    try testing.expect((try loadNames(a, &t)).len > 0);
    try expectOk(&p.s, "ROLLBACK");
    try expectText(&p.s, "SELECT count(*) FROM k", "0");
    try testing.expectEqualStrings("", try loadNames(a, &t));
    // A table created and dropped in one transaction: its file goes too.
    try expectOk(&p.s, "BEGIN");
    try expectOk(&p.s, "CREATE TABLE gone AS SELECT generate_series AS x FROM generate_series(1, 200000)");
    try expectOk(&p.s, "DROP TABLE gone");
    try expectOk(&p.s, "COMMIT");
    try testing.expectEqualStrings("", try loadNames(a, &t));
}

test "Keys of loaded rows across a restart; loaded rows changed in the same transaction (streaming-loads)" {
    var t: DataDir = .{ .tmp = testing.tmpDir(.{ .iterate = true }) };
    defer t.tmp.cleanup();
    {
        var p: Phase = undefined;
        try p.open(&t);
        defer p.close(true);
        try expectOk(&p.s, "CREATE TABLE k (id BIGINT PRIMARY KEY)");
        try expectOk(&p.s, "INSERT INTO k SELECT generate_series FROM generate_series(1, 200000)");
        try expectOk(&p.s, "BEGIN");
        try expectOk(&p.s, "CREATE TABLE r AS SELECT generate_series AS x FROM generate_series(1, 200000)");
        try expectOk(&p.s, "DELETE FROM r WHERE x <= 10");
        try expectOk(&p.s, "UPDATE r SET x = -x WHERE x = 199999");
        try expectOk(&p.s, "COMMIT");
    }
    var p: Phase = undefined;
    try p.open(&t);
    defer p.close(false);
    try expectFailure(&p.s, "INSERT INTO k VALUES (7)", .constraint, "duplicate key");
    try expectOk(&p.s, "INSERT INTO k VALUES (200001)");
    try expectText(&p.s, "SELECT count(*) FROM k", "200001");
    try expectText(&p.s, "SELECT count(*) || ',' || sum(x) || ',' || min(x) FROM r", "199990,19999699947,-199999");
}

test "Loaded rows keep their place among other rows; a checkpoint takes a load file as it is (streaming-loads)" {
    var t: DataDir = .{ .tmp = testing.tmpDir(.{ .iterate = true }) };
    defer t.tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const first = "SELECT string_agg(x::VARCHAR, ',') FROM (SELECT x FROM o LIMIT 3)";
    const last = "SELECT string_agg(x::VARCHAR, ',') FROM (SELECT x FROM o LIMIT 2 OFFSET 150001)";
    {
        var p: Phase = undefined;
        try p.open(&t);
        defer p.close(true);
        try expectOk(&p.s, "CREATE TABLE o (x BIGINT)");
        try expectOk(&p.s, "BEGIN");
        try expectOk(&p.s, "INSERT INTO o VALUES (-2), (-1)");
        try expectOk(&p.s, "INSERT INTO o SELECT generate_series FROM generate_series(1, 150000)");
        try expectOk(&p.s, "INSERT INTO o VALUES (-3)");
        try expectOk(&p.s, "COMMIT");
        try expectText(&p.s, first, "-2,-1,1");
        try expectText(&p.s, last, "150000,-3");
    }
    {
        var p: Phase = undefined;
        try p.open(&t);
        defer p.close(false);
        try expectText(&p.s, first, "-2,-1,1");
        try expectText(&p.s, last, "150000,-3");
        try expectOk(&p.s, "CHECKPOINT");
        const files = try icebergDataFiles(a, &t, try tableSub(a, &t, "o"));
        try testing.expectEqualStrings("2,150000,1", try rowCounts(a, files));
        try testing.expectEqualStrings("operation=append added-data-files=3 deleted-data-files=0 total-data-files=3", try snapshotSummary(a, &t, try tableSub(a, &t, "o"), &file_counts));

        // Scenario: A checkpoint takes a load file as it is.
        try expectOk(&p.s, "CREATE TABLE c AS SELECT generate_series AS x FROM generate_series(1, 200000)");
        const name = try loadNames(a, &t);
        const before = try t.tmp.dir.statFile(testing.io, try std.fmt.allocPrint(a, "db/loads/{s}", .{name}), .{});
        try expectOk(&p.s, "CHECKPOINT");
        const sub = try tableSub(a, &t, "c");
        const c_files = try icebergDataFiles(a, &t, sub);
        try testing.expectEqualStrings("200000", try rowCounts(a, c_files));
        try testing.expectEqualStrings("operation=append added-data-files=1 deleted-data-files=0 total-data-files=1", try snapshotSummary(a, &t, sub, &file_counts));
        const after = try std.Io.Dir.cwd().statFile(testing.io, c_files[0].path, .{});
        try testing.expectEqual(before.inode, after.inode);
        try testing.expectEqualStrings("", try loadNames(a, &t));
    }
    var p: Phase = undefined;
    try p.open(&t);
    defer p.close(false);
    try expectText(&p.s, first, "-2,-1,1");
    try expectText(&p.s, last, "150000,-3");
    try expectText(&p.s, "SELECT count(*) || ',' || sum(x) FROM c", "200000,20000100000");
}

test "A load committed after others; a transaction reads a load file after a checkpoint (streaming-loads)" {
    var t: DataDir = .{ .tmp = testing.tmpDir(.{ .iterate = true }) };
    defer t.tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    {
        var p: Phase = undefined;
        try p.open(&t);
        defer p.close(false);
        var b = p.db.session();
        defer b.deinit();
        try expectOk(&p.s, "CREATE TABLE m (x BIGINT)");
        try expectOk(&p.s, "BEGIN");
        try expectOk(&p.s, "INSERT INTO m SELECT generate_series FROM generate_series(1, 200000)");
        try expectOk(&b, "INSERT INTO m VALUES (0)");
        try expectOk(&p.s, "COMMIT");
        try expectText(&p.s, "SELECT count(*) || ',' || sum(x) || ',' || min(x) FROM m", "200001,20000100000,0");
        try expectText(&p.s, "SELECT used_by_tables < 1048576 FROM scratchdb_memory()", "true");

        // A transaction that read the loaded rows keeps reading them after
        // a checkpoint took the file; the file goes when it ends.
        try expectOk(&b, "BEGIN");
        try expectText(&b, "SELECT count(*) FROM m", "200001");
        try expectOk(&p.s, "DELETE FROM m WHERE x < 100");
        try expectOk(&p.s, "CHECKPOINT");
        try expectText(&b, "SELECT count(*) FROM m", "200001");
        try testing.expect((try loadNames(a, &t)).len > 0);
        try expectOk(&b, "COMMIT");
        try expectOk(&p.s, "CHECKPOINT");
        try testing.expectEqualStrings("", try loadNames(a, &t));
    }
    var p: Phase = undefined;
    try p.open(&t);
    defer p.close(false);
    try expectText(&p.s, "SELECT count(*) || ',' || sum(x) || ',' || min(x) FROM m", "199901,20000095050,100");
}

test "Files a crash left behind are deleted at opening (streaming-loads)" {
    var t: DataDir = .{ .tmp = testing.tmpDir(.{ .iterate = true }) };
    defer t.tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    {
        var p: Phase = undefined;
        try p.open(&t);
        defer p.close(true);
        try expectOk(&p.s, "CREATE TABLE f AS SELECT generate_series AS x FROM generate_series(1, 200000)");
    }
    const kept = try loadNames(a, &t);
    try t.tmp.dir.writeFile(testing.io, .{ .sub_path = "db/loads/stray.parquet", .data = "PAR1" });
    {
        var p: Phase = undefined;
        try p.open(&t);
        defer p.close(true);
        // The referenced file stays, the other one goes.
        try testing.expectEqualStrings(kept, try loadNames(a, &t));
        try expectText(&p.s, "SELECT count(*) FROM f", "200000");
    }
    // A referenced file that is missing fails the open.
    try t.tmp.dir.deleteFile(testing.io, try std.fmt.allocPrint(a, "db/loads/{s}", .{kept}));
    try expectOpenFailure(&t, &.{kept});
}

test "COPY writes the same bytes at any number of threads (data-export spec, Writing on several threads)" {
    var c: CopyDir = undefined;
    c.init();
    defer c.deinit();
    var db = Database.init(testing.allocator, testing.io, .{});
    defer db.deinit();
    var s = db.session();
    defer s.deinit();
    const q = "SELECT x, x % 7 AS k, 'v' || (x % 1000) AS s FROM generate_series(1, 300000) AS g(x)";
    for ([_][]const u8{ "1", "4" }) |n| {
        try expectOk(&s, try std.fmt.allocPrint(c.arena_state.allocator(), "SET threads = {s}", .{n}));
        for ([_][]const u8{ "parquet", "csv", "json" }) |ext| {
            const text = try std.fmt.allocPrint(c.arena_state.allocator(), "COPY ({s}) TO 'D/f{s}.{s}'", .{ q, n, ext });
            try expectText(&s, try c.sql(text), "300000");
        }
    }
    for ([_][]const u8{ "parquet", "csv", "json" }) |ext| {
        const a = c.arena_state.allocator();
        const one = try c.read(try std.fmt.allocPrint(a, "f1.{s}", .{ext}));
        const four = try c.read(try std.fmt.allocPrint(a, "f4.{s}", .{ext}));
        try testing.expect(one.len > 1 << 20);
        try testing.expectEqualSlices(u8, one, four);
        if (std.mem.eql(u8, ext, "parquet")) continue;
        const csv = std.mem.eql(u8, ext, "csv");
        try testing.expectEqual(@as(usize, if (csv) 300001 else 300000), std.mem.count(u8, four, "\n"));
        const body = four[0 .. four.len - 1];
        const last = body[std.mem.lastIndexOfScalar(u8, body, '\n').? + 1 ..];
        if (csv) {
            try testing.expect(std.mem.startsWith(u8, four, "x,k,s\n1,1,v1\n"));
            try testing.expectEqualStrings("300000,1,v0", last);
        } else try testing.expectEqualStrings("{\"x\":300000,\"k\":1,\"s\":\"v0\"}", last);
    }
}

/// The bytes of every file under `sub` of `t`'s directory (recursively),
/// in order of their paths, with the paths' last parts left out (names
/// are random).
fn treeBytes(a: std.mem.Allocator, t: *DataDir, sub: []const u8) ![]const []const u8 {
    var dir = try t.tmp.dir.openDir(testing.io, sub, .{ .iterate = true });
    defer dir.close(testing.io);
    var walker = try dir.walk(a);
    defer walker.deinit();
    var paths: std.ArrayList([]const u8) = .empty;
    while (try walker.next(testing.io)) |e| if (e.kind == .file) try paths.append(a, try a.dupe(u8, e.path));
    std.mem.sort([]const u8, paths.items, {}, struct {
        fn lt(_: void, x: []const u8, y: []const u8) bool {
            return std.mem.order(u8, x, y) == .lt;
        }
    }.lt);
    const out = try a.alloc([]const u8, paths.items.len);
    for (out, paths.items) |*o, p| o.* = try dir.readFileAlloc(testing.io, p, a, .unlimited);
    return out;
}

test "The same table files at any number of threads (persistence spec, Table files written on several threads)" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var files: [2][]const []const u8 = undefined;
    var loads: [2][]const []const u8 = undefined;
    for ([_][]const u8{ "1", "4" }, 0..) |n, i| {
        var t: DataDir = .{ .tmp = testing.tmpDir(.{ .iterate = true }) };
        defer t.tmp.cleanup();
        var p: Phase = undefined;
        try p.open(&t);
        defer p.close(true);
        try expectOk(&p.s, try std.fmt.allocPrint(a, "SET GLOBAL threads = {s}", .{n}));
        try expectOk(&p.s, "CREATE TABLE t AS SELECT x, 'v' || (x % 1000) AS s FROM generate_series(1, 300000) AS g(x)");
        try expectOk(&p.s, "CREATE TABLE h AS SELECT x FROM generate_series(1, 100000) AS g(x)");
        try expectOk(&p.s, "INSERT INTO h SELECT x FROM generate_series(100001, 200000) AS g(x)");
        loads[i] = try treeBytes(a, &t, "db/loads");
        try expectOk(&p.s, "CHECKPOINT");
        // Data files only: metadata holds times and random names.
        var data: std.ArrayList([]const u8) = .empty;
        for ([_][]const u8{"db/tables"}) |sub| {
            var dir = try t.tmp.dir.openDir(testing.io, sub, .{ .iterate = true });
            defer dir.close(testing.io);
            var walker = try dir.walk(a);
            defer walker.deinit();
            var paths: std.ArrayList([]const u8) = .empty;
            while (try walker.next(testing.io)) |e| if (e.kind == .file and std.mem.endsWith(u8, e.path, ".parquet")) try paths.append(a, try a.dupe(u8, e.path));
            // Tables in order of their directories (named after them).
            std.mem.sort([]const u8, paths.items, {}, struct {
                fn lt(_: void, x: []const u8, y: []const u8) bool {
                    return std.mem.order(u8, std.fs.path.dirname(std.fs.path.dirname(x).?).?, std.fs.path.dirname(std.fs.path.dirname(y).?).?) == .lt;
                }
            }.lt);
            for (paths.items) |path| try data.append(a, try dir.readFileAlloc(testing.io, path, a, .unlimited));
        }
        files[i] = data.items;
    }
    try testing.expectEqual(@as(usize, 1), loads[0].len);
    try testing.expectEqual(loads[0].len, loads[1].len);
    for (loads[0], loads[1]) |x, y| try testing.expectEqualSlices(u8, x, y);
    try testing.expectEqual(@as(usize, 2), files[0].len);
    try testing.expectEqual(files[0].len, files[1].len);
    for (files[0], files[1]) |x, y| try testing.expectEqualSlices(u8, x, y);
}

test "Checkpoints use the global threads, not the session's (persistence spec, Table files written on several threads)" {
    var db = Database.init(testing.allocator, testing.io, .{});
    defer db.deinit();
    var s = db.session();
    defer s.deinit();
    try expectOk(&s, "SET GLOBAL threads = 3");
    try expectOk(&s, "SET threads = 7");
    try testing.expectEqual(@as(u32, 3), db.writing().threads);
    try expectOk(&s, "RESET GLOBAL threads");
    try testing.expectEqual(db.defaults.threads, db.writing().threads);
    // The default limit (a share of the memory) gives a gauge.
    try testing.expect(db.writing().gauge != null);
}

// Queries of several sessions at the same time (query-execution spec,
// "Queries of several sessions run at the same time"; design D6 of
// concurrent-queries). A `Gate` holds the queries of the threads it was
// told about in `Database.test_running`, until released or until as many
// queries as it needs are inside; every wait ends after 10 s, so a
// statement held up by the lock fails the test instead of hanging it.

const Gate = struct {
    io: std.Io,
    mutex: std.Io.Mutex = .init,
    cond: std.Io.Condition = .init,
    held: [4]std.Thread.Id = undefined,
    held_len: usize = 0,
    /// Queries that have come into the hook.
    entered: u32 = 0,
    /// The queries inside leave once this many came in.
    need: u32 = std.math.maxInt(u32),
    released: bool = false,
    timed_out: bool = false,

    const wait_time: std.Io.Timeout = .{ .duration = .{ .raw = .fromSeconds(10), .clock = .awake } };

    fn hook(g: *Gate) Database.Hook {
        return .{ .ctx = g, .run = run };
    }

    fn run(ctx: *anyopaque) void {
        const g: *Gate = @ptrCast(@alignCast(ctx));
        g.mutex.lockUncancelable(g.io);
        defer g.mutex.unlock(g.io);
        const me = std.Thread.getCurrentId();
        if (std.mem.indexOfScalar(std.Thread.Id, g.held[0..g.held_len], me) == null) return;
        g.entered += 1;
        g.cond.broadcast(g.io);
        while (!g.released and g.entered < g.need) {
            g.cond.waitTimeout(g.io, &g.mutex, wait_time) catch {
                g.timed_out = true;
                return;
            };
        }
    }

    /// Holds the queries of the calling thread from now on.
    fn holdMe(g: *Gate) void {
        g.mutex.lockUncancelable(g.io);
        defer g.mutex.unlock(g.io);
        g.held[g.held_len] = std.Thread.getCurrentId();
        g.held_len += 1;
    }

    /// Waits until `n` queries came in; false after the timeout.
    fn awaitEntered(g: *Gate, n: u32) bool {
        g.mutex.lockUncancelable(g.io);
        defer g.mutex.unlock(g.io);
        while (g.entered < n) g.cond.waitTimeout(g.io, &g.mutex, wait_time) catch return false;
        return true;
    }

    fn release(g: *Gate) void {
        g.mutex.lockUncancelable(g.io);
        defer g.mutex.unlock(g.io);
        g.released = true;
        g.cond.broadcast(g.io);
    }

    fn timedOut(g: *Gate) bool {
        g.mutex.lockUncancelable(g.io);
        defer g.mutex.unlock(g.io);
        return g.timed_out;
    }
};

/// Statements run in a session of their own on a thread of their own;
/// the last one is held by the gate (if any). Earlier statements must
/// succeed (`setup_failed` otherwise).
const Background = struct {
    db: *Database,
    texts: []const []const u8,
    gate: ?*Gate,
    outcome: ?Outcome = null,
    setup_failed: bool = false,
    done: std.atomic.Value(bool) = .init(false),
    thread: std.Thread = undefined,

    fn start(b: *Background) !void {
        b.thread = try std.Thread.spawn(.{}, work, .{b});
    }

    fn work(b: *Background) void {
        defer b.done.store(true, .release);
        var s = b.db.session();
        defer s.deinit();
        for (b.texts, 0..) |text, i| {
            if (i + 1 == b.texts.len) {
                if (b.gate) |g| g.holdMe();
                b.outcome = s.execute(text) catch null;
                return;
            }
            var o = s.execute(text) catch {
                b.setup_failed = true;
                return;
            };
            defer o.deinit();
            if (o == .failure) b.setup_failed = true;
        }
    }

    fn join(b: *Background) void {
        b.thread.join();
    }

    fn deinit(b: *Background) void {
        if (b.outcome) |*o| o.deinit();
    }

    /// The single value of the last statement's result, as text.
    fn expectText(b: *Background, expected: []const u8) !void {
        try testing.expect(!b.setup_failed);
        const o = &(b.outcome orelse return error.TestUnexpectedResult);
        switch (o.*) {
            .failure => |*f| {
                std.debug.print("{f}\n", .{f});
                return error.TestUnexpectedResult;
            },
            .result => |*r| {
                var rows = r.rows();
                try testing.expect(rows.next());
                var buf: [64]u8 = undefined;
                var w: std.Io.Writer = .fixed(&buf);
                try types.value.writeText(&w, rows.value(0), r.columns[0].type, r.time_zone);
                try testing.expectEqualStrings(expected, w.buffered());
            },
        }
    }

    fn expectFailure(b: *Background, category: Category, fragment: []const u8) !void {
        try testing.expect(!b.setup_failed);
        const o = &(b.outcome orelse return error.TestUnexpectedResult);
        switch (o.*) {
            .failure => |f| {
                try testing.expectEqual(category, f.category);
                try testing.expect(std.mem.indexOf(u8, f.message, fragment) != null);
            },
            .result => return error.TestUnexpectedResult,
        }
    }
};

test "Other sessions' statements do not wait for a running query (query-execution spec)" {
    var db = Database.init(testing.allocator, testing.io, .{});
    defer db.deinit();
    var gate: Gate = .{ .io = testing.io };
    db.test_running = gate.hook();
    var s = db.session();
    defer s.deinit();
    try expectOk(&s, "CREATE TABLE t (a INTEGER)");
    try expectOk(&s, "INSERT INTO t VALUES (1), (2), (3)");
    var a: Background = .{ .db = &db, .texts = &.{"SELECT sum(a) FROM t"}, .gate = &gate };
    defer a.deinit();
    try a.start();
    try testing.expect(gate.awaitEntered(1));
    try expectOk(&s, "INSERT INTO t VALUES (4)");
    try expectText(&s, "SELECT sum(a) FROM t", "10");
    try expectOk(&s, "CREATE TABLE u (b INTEGER)");
    try expectOk(&s, "SET threads = 2");
    try expectOk(&s, "BEGIN");
    try expectOk(&s, "COMMIT");
    // All of it while A's query ran.
    try testing.expect(!a.done.load(.acquire));
    gate.release();
    a.join();
    try testing.expect(!gate.timedOut());
    try a.expectText("6");
}

test "Two queries run together (query-execution spec)" {
    var db = Database.init(testing.allocator, testing.io, .{});
    defer db.deinit();
    var gate: Gate = .{ .io = testing.io, .need = 2 };
    db.test_running = gate.hook();
    var a: Background = .{ .db = &db, .texts = &.{"SELECT count(*) FROM generate_series(1, 1000)"}, .gate = &gate };
    defer a.deinit();
    var b: Background = .{ .db = &db, .texts = &.{"SELECT count(*) FROM generate_series(1, 1000)"}, .gate = &gate };
    defer b.deinit();
    try a.start();
    try b.start();
    a.join();
    b.join();
    // Each waited inside until the other came in.
    try testing.expect(!gate.timedOut());
    try a.expectText("1000");
    try b.expectText("1000");
}

test "A query sees its own transaction's changes (query-execution spec)" {
    var db = Database.init(testing.allocator, testing.io, .{});
    defer db.deinit();
    var gate: Gate = .{ .io = testing.io };
    db.test_running = gate.hook();
    var s = db.session();
    defer s.deinit();
    try expectOk(&s, "CREATE TABLE t (a INTEGER)");
    try expectOk(&s, "INSERT INTO t VALUES (1)");
    var a: Background = .{ .db = &db, .texts = &.{ "BEGIN", "INSERT INTO t VALUES (2)", "SELECT sum(a) FROM t" }, .gate = &gate };
    defer a.deinit();
    try a.start();
    try testing.expect(gate.awaitEntered(1));
    try expectText(&s, "SELECT sum(a) FROM t", "1");
    try testing.expect(!a.done.load(.acquire));
    gate.release();
    a.join();
    try testing.expect(!gate.timedOut());
    try a.expectText("3");
}

test "A failing query (query-execution spec)" {
    var db = Database.init(testing.allocator, testing.io, .{});
    defer db.deinit();
    var gate: Gate = .{ .io = testing.io };
    db.test_running = gate.hook();
    var s = db.session();
    defer s.deinit();
    try expectOk(&s, "CREATE TABLE t (a INTEGER)");
    try expectOk(&s, "INSERT INTO t VALUES (1)");
    var a: Background = .{ .db = &db, .texts = &.{"SELECT 1 / (a - a) FROM t"}, .gate = &gate };
    defer a.deinit();
    try a.start();
    try testing.expect(gate.awaitEntered(1));
    try expectOk(&s, "INSERT INTO t VALUES (2)");
    try testing.expect(!a.done.load(.acquire));
    gate.release();
    a.join();
    try testing.expect(!gate.timedOut());
    try a.expectFailure(.execution, "division by zero");
    try expectText(&s, "SELECT count(*) FROM t", "2");
}

test "COPY TO runs at the same time (query-execution spec)" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const path = try std.fmt.allocPrint(arena, ".zig-cache/tmp/{s}/t.csv", .{tmp.sub_path});
    var db = Database.init(testing.allocator, testing.io, .{});
    defer db.deinit();
    var gate: Gate = .{ .io = testing.io };
    db.test_running = gate.hook();
    var s = db.session();
    defer s.deinit();
    try expectOk(&s, "CREATE TABLE t (a INTEGER)");
    try expectOk(&s, "INSERT INTO t VALUES (1), (2)");
    var a: Background = .{ .db = &db, .texts = &.{try std.fmt.allocPrint(arena, "COPY t TO '{s}' (HEADER false)", .{path})}, .gate = &gate };
    defer a.deinit();
    try a.start();
    try testing.expect(gate.awaitEntered(1));
    try expectOk(&s, "INSERT INTO t VALUES (3)");
    try testing.expect(!a.done.load(.acquire));
    gate.release();
    a.join();
    try testing.expect(!gate.timedOut());
    try a.expectText("2");
    const content = try tmp.dir.readFileAlloc(testing.io, "t.csv", arena, .limited(1 << 10));
    try testing.expectEqualStrings("1\n2\n", content);
}

test "The memory limit with other sessions (query-execution spec)" {
    var db = Database.init(testing.allocator, testing.io, .{});
    defer db.deinit();
    var s = db.session();
    defer s.deinit();
    try expectOk(&s, "SET GLOBAL memory_limit = '8MiB'");
    try expectOk(&s, "SET GLOBAL temp_directory = ''");
    var a: Background = .{ .db = &db, .texts = &.{"SELECT list(x) FROM generate_series(1, 5000000) AS s(x)"}, .gate = null };
    defer a.deinit();
    try a.start();
    // B's statements start and end while A runs; each may run into the
    // limit A uses up, but none clears what A ran into.
    var runs: usize = 0;
    while (!a.done.load(.acquire) or runs == 0) : (runs += 1) {
        var o = try s.execute("SELECT 1");
        defer o.deinit();
        if (o == .failure) try testing.expectEqualStrings("memory limit exceeded", o.failure.message);
    }
    a.join();
    try a.expectFailure(.resources, "memory limit exceeded");
    try testing.expectEqualStrings("memory limit exceeded", a.outcome.?.failure.message);
    try expectOk(&s, "RESET GLOBAL memory_limit");
}

// Checkpoints and running queries (persistence spec, "Checkpoints";
// design D3 of concurrent-queries).

test "CHECKPOINT waits for a running query (persistence spec)" {
    var t: DataDir = .{ .tmp = testing.tmpDir(.{ .iterate = true }) };
    defer t.tmp.cleanup();
    var p: Phase = undefined;
    try p.open(&t);
    defer p.close(true);
    var gate: Gate = .{ .io = testing.io };
    p.db.test_running = gate.hook();
    try expectOk(&p.s, "CREATE TABLE t (a INTEGER)");
    try expectOk(&p.s, "INSERT INTO t VALUES (1), (2), (3)");
    var a: Background = .{ .db = &p.db, .texts = &.{"SELECT sum(a) FROM t"}, .gate = &gate };
    defer a.deinit();
    try a.start();
    try testing.expect(gate.awaitEntered(1));
    var b: Background = .{ .db = &p.db, .texts = &.{ "INSERT INTO t VALUES (4)", "CHECKPOINT" }, .gate = null };
    defer b.deinit();
    try b.start();
    // B's insert went through; its checkpoint waits for A's query.
    try std.Io.sleep(testing.io, .fromMilliseconds(200), .awake);
    try testing.expect(!a.done.load(.acquire));
    try testing.expect(!b.done.load(.acquire));
    try testing.expect(try fileSize(&t, "db/scratchdb.wal") > 8);
    gate.release();
    a.join();
    b.join();
    try testing.expect(!gate.timedOut());
    try a.expectText("6");
    try testing.expect(!b.setup_failed);
    try testing.expect(b.outcome.? == .result);
    try testing.expectEqual(8, try fileSize(&t, "db/scratchdb.wal"));
    try expectText(&p.s, "SELECT sum(a) FROM t", "10");
}

test "Automatic checkpoint put off while a query runs (persistence spec)" {
    var t: DataDir = .{ .tmp = testing.tmpDir(.{ .iterate = true }) };
    defer t.tmp.cleanup();
    var p: Phase = undefined;
    try p.open(&t);
    defer p.close(true);
    var gate: Gate = .{ .io = testing.io };
    p.db.test_running = gate.hook();
    try expectOk(&p.s, "SET GLOBAL checkpoint_threshold = '1KiB'");
    try expectOk(&p.s, "CREATE TABLE t (a VARCHAR)");
    var a: Background = .{ .db = &p.db, .texts = &.{"SELECT count(*) FROM t"}, .gate = &gate };
    defer a.deinit();
    try a.start();
    try testing.expect(gate.awaitEntered(1));
    try expectOk(&p.s, "INSERT INTO t SELECT lpad(x::VARCHAR, 10, '0') FROM generate_series(1, 1000) AS s(x)");
    try testing.expect(try fileSize(&t, "db/scratchdb.wal") > 1024);
    gate.release();
    a.join();
    try testing.expect(!gate.timedOut());
    try a.expectText("0");
    try expectOk(&p.s, "INSERT INTO t VALUES ('x')");
    try testing.expectEqual(8, try fileSize(&t, "db/scratchdb.wal"));
    try expectText(&p.s, "SELECT count(*) FROM t", "1001");
}

// Queries bound now and run later (flight-sql spec, "Statement queries",
// "Streamed results"; persistence spec, "Checkpoints"; design D2, D3, D4
// of streamed-results).

/// What a streamed query gave: its rows, the sum of its first column (an
/// integer) and its failure, if any.
const Drained = struct {
    rows: u64 = 0,
    chunks: u64 = 0,
    sum: i128 = 0,
    failure: ?Failure = null,

    fn deinit(d: *Drained) void {
        if (d.failure) |*f| f.deinit();
    }
};

fn drain(q: *Query) Drained {
    var out: Drained = .{};
    while (true) switch (q.next()) {
        .chunk => |c| {
            defer c.destroy(q.db.allocator());
            out.chunks += 1;
            out.rows += c.batch.len;
            for (0..c.batch.len) |i| switch (c.batch.columns[0].get(@intCast(i))) {
                .int => |v| out.sum += v,
                .decimal => |v| out.sum += v,
                else => {},
            };
        },
        .end => return out,
        .failure => |f| {
            out.failure = f;
            return out;
        },
    };
}

fn openQuery(s: *Session, text: []const u8) !*Query {
    var o = try s.open(text);
    switch (o) {
        .query => |q| return q,
        .failure => |*f| {
            defer f.deinit();
            std.debug.print("{s}: {f}\n", .{ text, f });
            return error.TestUnexpectedResult;
        },
        .result => |*r| {
            r.deinit();
            return error.TestUnexpectedResult;
        },
    }
}

test "open: a query is bound, then streamed" {
    var db = Database.init(testing.allocator, testing.io, .{});
    defer db.deinit();
    var s = db.session();
    defer s.deinit();
    const q = try openQuery(&s, "SELECT x AS v FROM generate_series(1, 5000) AS g(x)");
    defer q.deinit();
    try testing.expectEqual(@as(usize, 1), q.columns.len);
    try testing.expectEqualStrings("v", q.columns[0].name);
    q.stream();
    var d = drain(q);
    defer d.deinit();
    try testing.expect(d.failure == null);
    try testing.expectEqual(@as(u64, 5000), d.rows);
    try testing.expectEqual(@as(i128, 12_502_500), d.sum);
    try testing.expect(d.chunks >= 3);
    // An empty result.
    const e = try openQuery(&s, "SELECT 1 AS a WHERE false");
    defer e.deinit();
    e.stream();
    var de = drain(e);
    defer de.deinit();
    try testing.expectEqual(@as(u64, 0), de.rows);
    try testing.expect(de.failure == null);
    // The SHOW lists are queries too.
    const sh = try openQuery(&s, "SHOW TABLES");
    sh.deinit();
}

test "open: the query keeps its text, which the caller may free" {
    var db = Database.init(testing.allocator, testing.io, .{});
    defer db.deinit();
    var s = db.session();
    defer s.deinit();
    const text = try testing.allocator.dupe(u8, "SELECT count(*) AS n FROM generate_series(1, 10) AS g(x) WHERE 'abc/db' LIKE '%/db'");
    const q = try openQuery(&s, text);
    defer q.deinit();
    @memset(text, ' ');
    testing.allocator.free(text);
    q.stream();
    var d = drain(q);
    defer d.deinit();
    try testing.expect(d.failure == null);
    try testing.expectEqual(@as(i128, 10), d.sum);
}

test "open: other statements run, and binding errors fail at once" {
    var db = Database.init(testing.allocator, testing.io, .{});
    defer db.deinit();
    var s = db.session();
    defer s.deinit();
    {
        var o = try s.open("CREATE TABLE t (a INTEGER)");
        defer if (o == .result) o.result.deinit();
        try testing.expect(o == .result);
        try testing.expectEqual(@as(usize, 0), o.result.columns.len);
    }
    {
        var o = try s.open("INSERT INTO t VALUES (1), (2)");
        defer if (o == .result) o.result.deinit();
        try testing.expect(o == .result);
        try testing.expectEqual(@as(usize, 1), o.result.row_count);
    }
    {
        var o = try s.open("SELECT nope FROM t");
        defer if (o == .failure) o.failure.deinit();
        try testing.expect(o == .failure);
        try testing.expectEqual(Category.binding, o.failure.category);
    }
    // Neither was left open: the session goes on.
    try expectText(&s, "SELECT sum(a) FROM t", "3");
}

test "a query reads the data as of open, also after its transaction ended" {
    var db = Database.init(testing.allocator, testing.io, .{});
    defer db.deinit();
    var s = db.session();
    defer s.deinit();
    var other = db.session();
    defer other.deinit();
    try expectOk(&s, "CREATE TABLE t AS SELECT 1 AS a");
    const q = try openQuery(&s, "SELECT sum(a) AS s FROM t");
    defer q.deinit();
    try expectOk(&other, "INSERT INTO t VALUES (2)");
    q.stream();
    var d = drain(q);
    defer d.deinit();
    try testing.expectEqual(@as(i128, 1), d.sum);

    try expectOk(&s, "BEGIN");
    try expectOk(&s, "INSERT INTO t VALUES (4)");
    const r = try openQuery(&s, "SELECT sum(a) AS s FROM t");
    defer r.deinit();
    try expectOk(&s, "ROLLBACK");
    r.stream();
    var dr = drain(r);
    defer dr.deinit();
    try testing.expectEqual(@as(i128, 7), dr.sum);
    try expectText(&s, "SELECT sum(a) FROM t", "3");
}

test "a streamed query that fails after rows" {
    var db = Database.init(testing.allocator, testing.io, .{});
    defer db.deinit();
    var s = db.session();
    defer s.deinit();
    const q = try openQuery(&s, "SELECT 1 // (x - 50000) AS v FROM generate_series(1, 100000) AS g(x)");
    defer q.deinit();
    q.stream();
    var d = drain(q);
    defer d.deinit();
    try testing.expect(d.rows > 0 and d.rows < 50000);
    const f = d.failure orelse return error.TestUnexpectedResult;
    try testing.expectEqual(Category.execution, f.category);
}

/// Set when a streamed query first waits for its consumer.
const StreamFull = struct {
    hit: std.atomic.Value(bool) = .init(false),

    fn hook(f: *StreamFull) Database.Hook {
        return .{ .ctx = f, .run = run };
    }

    fn run(ctx: *anyopaque) void {
        const f: *StreamFull = @ptrCast(@alignCast(ctx));
        f.hit.store(true, .release);
    }

    /// Waits up to 10 s.
    fn await(f: *StreamFull) bool {
        for (0..10_000) |_| {
            if (f.hit.load(.acquire)) return true;
            std.Io.sleep(testing.io, .fromMilliseconds(1), .awake) catch {};
        }
        return false;
    }
};

/// Waits up to 10 s for a background session to finish.
fn awaitDone(b: *Background) bool {
    for (0..10_000) |_| {
        if (b.done.load(.acquire)) return true;
        std.Io.sleep(testing.io, .fromMilliseconds(1), .awake) catch {};
    }
    return false;
}

test "CHECKPOINT while a streamed query's consumer reads nothing (persistence spec)" {
    var t: DataDir = .{ .tmp = testing.tmpDir(.{ .iterate = true }) };
    defer t.tmp.cleanup();
    var p: Phase = undefined;
    try p.open(&t);
    defer p.close(true);
    var full: StreamFull = .{};
    p.db.test_stream_full = full.hook();
    const q = try openQuery(&p.s, "SELECT x AS v FROM generate_series(1, 1000000) AS g(x)");
    defer q.deinit();
    q.stream();
    try testing.expect(full.await());
    var b: Background = .{ .db = &p.db, .texts = &.{ "CREATE TABLE t AS SELECT 1 AS a", "SELECT count(*) FROM t", "CHECKPOINT" }, .gate = null };
    defer b.deinit();
    try b.start();
    const done = awaitDone(&b);
    // Read in any case, so that a failure does not leave the thread waiting.
    var d = drain(q);
    defer d.deinit();
    b.join();
    try testing.expect(done);
    try testing.expect(!b.setup_failed);
    try testing.expect(b.outcome.? == .result);
    try testing.expect(d.failure == null);
    try testing.expectEqual(@as(u64, 1_000_000), d.rows);
    try testing.expectEqual(@as(i128, 500_000_500_000), d.sum);
    try testing.expectEqual(8, try fileSize(&t, "db/scratchdb.wal"));
}

test "a streamed query given up by its consumer ends" {
    var db = Database.init(testing.allocator, testing.io, .{});
    defer db.deinit();
    var s = db.session();
    defer s.deinit();
    var full: StreamFull = .{};
    db.test_stream_full = full.hook();
    const q = try openQuery(&s, "SELECT x AS v FROM generate_series(1, 1000000) AS g(x)");
    q.stream();
    try testing.expect(full.await());
    switch (q.next()) {
        .chunk => |c| c.destroy(db.allocator()),
        else => return error.TestUnexpectedResult,
    }
    q.deinit();
    db.lock.lockUncancelable(db.io);
    const running = db.running;
    db.lock.unlock(db.io);
    try testing.expectEqual(@as(usize, 0), running);
    try expectOk(&s, "CHECKPOINT");
}

/// Whether `outcome` signed `name` in as `expected` (users spec).
fn expectSignIn(c: *const users_mod.Credentials, name: []const u8, password: []const u8, expected: ?[]const u8) !void {
    const outcome = try c.check(testing.allocator, name, password);
    switch (outcome) {
        .user => |u| {
            defer testing.allocator.free(u);
            try testing.expectEqualStrings(expected orelse return error.TestUnexpectedResult, u);
        },
        .refused => try testing.expect(expected == null),
    }
}

test "users: sign-in, any spelling, changed and dropped users (users spec)" {
    var db = Database.init(testing.allocator, testing.io, .{});
    defer db.deinit();
    db.password_params = users_mod.test_params;
    var creds = try users_mod.Credentials.init(&db);
    defer creds.deinit();
    var s = db.session();
    defer s.deinit();
    try expectOk(&s, "CREATE USER \"Alice\" PASSWORD 'apw' ADMIN");
    try expectSignIn(&creds, "Alice", "apw", "Alice");
    try expectSignIn(&creds, "ALICE", "apw", "Alice");
    try expectSignIn(&creds, "alice", "wrong", null);
    try expectSignIn(&creds, "nobody", "apw", null);
    // IF NOT EXISTS changes nothing, also not the password.
    try expectOk(&s, "CREATE USER IF NOT EXISTS alice PASSWORD 'other'");
    try expectSignIn(&creds, "alice", "other", null);
    try expectSignIn(&creds, "alice", "apw", "Alice");
    // A new password replaces the old one.
    try expectOk(&s, "ALTER USER alice PASSWORD 'new'");
    try expectSignIn(&creds, "alice", "apw", null);
    try expectSignIn(&creds, "alice", "new", "Alice");
    // A password with ':' is just a password.
    try expectOk(&s, "CREATE USER bob PASSWORD 'a:b'");
    try expectSignIn(&creds, "bob", "a:b", "bob");

    // The session of a user sees its name, cannot drop itself, and
    // outlives its user.
    var as_alice = try db.sessionAs("Alice");
    defer as_alice.deinit();
    try expectText(&as_alice, "SELECT current_user || '/' || session_user", "Alice/Alice");
    try expectFailure(&as_alice, "DROP USER alice", .binding, "cannot drop the current user");
    try expectOk(&as_alice, "CREATE TABLE t (a INTEGER)");
    try expectOk(&as_alice, "DROP USER bob");
    try expectSignIn(&creds, "bob", "a:b", null);
    // An owner is dropped after what it owns (privileges spec, Owners).
    try expectFailure(&s, "DROP USER alice", .binding, "owns scratchdb.public.t");
    try expectOk(&s, "DROP TABLE t");
    try expectOk(&s, "DROP USER alice");
    try expectSignIn(&creds, "alice", "new", null);
    try expectText(&as_alice, "SELECT current_user", "Alice");
    try expectText(&s, "SELECT count(*) FROM information_schema.users", "0");
}

test "users: hashes in the data directory, no password in its files, a crash keeps users (users spec)" {
    var t: DataDir = .{ .tmp = testing.tmpDir(.{ .iterate = true }) };
    defer t.tmp.cleanup();
    {
        var db = Database.init(testing.allocator, testing.io, .{});
        defer db.deinit();
        try t.open(&db);
        var s = db.session();
        defer s.deinit();
        // Default parameters: what the catalog file holds is checked.
        try expectOk(&s, "CREATE USER alice PASSWORD 's3cret-pw'");
        try expectOk(&s, "CHECKPOINT");
        // A failed log write changes nothing.
        db.main.directory.?.log.fail_next = .write;
        try expectFailure(&s, "CREATE USER carol PASSWORD 'c'", .io, "scratchdb.wal");
        try expectText(&s, "SELECT count(*) FROM information_schema.users", "1");
        // Then a crash: no checkpoint at close.
        db.password_params = users_mod.test_params;
        try expectOk(&s, "CREATE USER bob PASSWORD 'b'");
        db.checkpoint_at_close = false;
    }
    var dir = try t.tmp.dir.openDir(testing.io, "db", .{ .iterate = true });
    defer dir.close(testing.io);
    const text = try dir.readFileAlloc(testing.io, "scratchdb.catalog", testing.allocator, .limited(1 << 20));
    defer testing.allocator.free(text);
    try testing.expect(std.mem.indexOf(u8, text, "\"alice\": \"$argon2id$v=19$m=19456,t=2,p=1$") != null);
    var walker = try dir.walk(testing.allocator);
    defer walker.deinit();
    while (try walker.next(testing.io)) |e| {
        if (e.kind != .file) continue;
        const bytes = try dir.readFileAlloc(testing.io, e.path, testing.allocator, .limited(1 << 24));
        defer testing.allocator.free(bytes);
        try testing.expect(std.mem.indexOf(u8, bytes, "s3cret-pw") == null);
    }
    var db = Database.init(testing.allocator, testing.io, .{});
    defer db.deinit();
    try t.open(&db);
    var creds = try users_mod.Credentials.init(&db);
    defer creds.deinit();
    var s = db.session();
    defer s.deinit();
    try expectText(&s, "SELECT string_agg(user_name, ',' ORDER BY user_name) FROM information_schema.users", "alice,bob");
    try expectSignIn(&creds, "bob", "b", "bob");
    try expectSignIn(&creds, "alice", "s3cret-pw", "alice");
}

test "users: the first admin (users spec, The first admin)" {
    var db = Database.init(testing.allocator, testing.io, .{});
    defer db.deinit();
    db.password_params = users_mod.test_params;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var d: types.Diagnostic = .{ .arena = arena.allocator() };
    try testing.expect(!db.hasUsers());
    try db.firstAdmin("first", &d);
    try testing.expect(db.hasUsers());
    var creds = try users_mod.Credentials.init(&db);
    defer creds.deinit();
    try expectSignIn(&creds, "scratchdb", "first", "scratchdb");
}

test "privileges: a step 18.1 data directory makes its users admins, once (users spec, The first admin)" {
    var t: DataDir = .{ .tmp = testing.tmpDir(.{}) };
    defer t.tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var d: types.Diagnostic = .{ .arena = arena_state.allocator() };
    {
        // As step 18.1 left it: a user and no access entries.
        var db = Database.init(testing.allocator, testing.io, .{});
        defer db.deinit();
        try t.open(&db);
        const phc = try users_mod.hash(testing.allocator, testing.io, users_mod.test_params, "pw");
        defer testing.allocator.free(phc);
        try db.saveUser("Old", phc, &d);
        try testing.expectEqual(@as(usize, 0), db.main.directory.?.access.map.count());
    }
    {
        var db = Database.init(testing.allocator, testing.io, .{});
        defer db.deinit();
        db.password_params = users_mod.test_params;
        try t.open(&db);
        var s = db.session();
        defer s.deinit();
        try expectText(&s, "SELECT is_admin FROM information_schema.users WHERE user_name = 'Old'", "YES");
        try expectOk(&s, "CREATE USER new PASSWORD 'pw'");
    }
    // Opened again, a user of this version stays what it was.
    var db = Database.init(testing.allocator, testing.io, .{});
    defer db.deinit();
    try t.open(&db);
    var s = db.session();
    defer s.deinit();
    try expectText(&s, "SELECT string_agg(user_name || '=' || is_admin, ',' ORDER BY user_name) FROM information_schema.users", "Old=YES,new=NO");
}

test "privileges: a role cannot sign in; a user is checked (query-execution spec, Permission)" {
    var db = Database.init(testing.allocator, testing.io, .{});
    defer db.deinit();
    db.password_params = users_mod.test_params;
    var creds = try users_mod.Credentials.init(&db);
    defer creds.deinit();
    var s = db.session();
    defer s.deinit();
    try expectOk(&s, "CREATE ROLE r");
    try expectSignIn(&creds, "r", "", null);
    try expectSignIn(&creds, "r", "r", null);
    try expectOk(&s, "CREATE USER alice PASSWORD 'pw'");
    try expectOk(&s, "CREATE TABLE t (a INTEGER)");
    var as_alice = try db.sessionAs("alice");
    defer as_alice.deinit();
    try expectFailure(&as_alice, "SELECT * FROM t", .permission, "permission denied for table \"t\"");
    // The session goes on.
    try expectText(&as_alice, "SELECT 1", "1");
}

// Cancelling statements (query-execution spec, "Cancelling statements";
// design D5 of statement-cancellation).

test "Waiting for the lock counts toward statement_timeout (query-execution spec)" {
    var db = Database.init(testing.allocator, testing.io, .{});
    defer db.deinit();
    var s = db.session();
    defer s.deinit();
    try expectOk(&s, "SET GLOBAL statement_timeout = '50ms'");
    // Another holder keeps the lock for 300 ms.
    db.lock.lockUncancelable(db.io);
    var b: Background = .{ .db = &db, .texts = &.{"SELECT 1"}, .gate = null };
    defer b.deinit();
    b.start() catch |err| {
        db.lock.unlock(db.io);
        return err;
    };
    std.Io.sleep(testing.io, .fromMilliseconds(300), .awake) catch {};
    db.lock.unlock(db.io);
    b.join();
    const o = b.outcome orelse return error.TestUnexpectedResult;
    try testing.expect(o == .failure);
    try testing.expectEqual(Category.cancelled, o.failure.category);
    try testing.expect(std.mem.indexOf(u8, o.failure.message, "statement timeout") != null);
    // Without anyone holding the lock, the same statement runs.
    try expectText(&s, "SELECT 1", "1");
}

test "A streamed query whose consumer reads nothing ends at its deadline (statement-cancellation)" {
    var db = Database.init(testing.allocator, testing.io, .{});
    defer db.deinit();
    var s = db.session();
    defer s.deinit();
    var full: StreamFull = .{};
    db.test_stream_full = full.hook();
    try expectOk(&s, "SET statement_timeout = '200ms'");
    const q = try openQuery(&s, "SELECT x AS v FROM generate_series(1, 100000000) AS g(x)");
    defer q.deinit();
    q.stream();
    try testing.expect(full.await());
    std.Io.sleep(testing.io, .fromMilliseconds(400), .awake) catch {};
    var d = drain(q);
    defer d.deinit();
    try testing.expect(d.rows > 0 and d.rows < 100_000_000);
    const f = d.failure orelse return error.TestUnexpectedResult;
    try testing.expectEqual(Category.cancelled, f.category);
    try testing.expect(std.mem.indexOf(u8, f.message, "statement timeout") != null);
    // The session goes on.
    try expectOk(&s, "RESET statement_timeout");
    try expectText(&s, "SELECT 2", "2");
}

test "statement_timeout from the config file (sql-admin spec)" {
    var c = ConfigDir.init();
    defer c.deinit();
    const file = try c.write("t.toml", "statement_timeout = \"2min\"\n");
    var db = Database.init(testing.allocator, testing.io, .{});
    defer db.deinit();
    try loadConfigOk(&db, file, .command_line);
    var s = db.session();
    defer s.deinit();
    try expectText(&s, "SELECT value || ' ' || scope || ' ' || source FROM information_schema.settings WHERE name = 'statement_timeout'", "2min session config file");
    try expectText(&s, "SELECT current_setting('statement_timeout')", "120000");

    const ms = try c.write("m.toml", "statement_timeout = 1500\n");
    var db2 = Database.init(testing.allocator, testing.io, .{});
    defer db2.deinit();
    try loadConfigOk(&db2, ms, .command_line);
    var s2 = db2.session();
    defer s2.deinit();
    try expectText(&s2, "SELECT value FROM information_schema.settings WHERE name = 'statement_timeout'", "1500ms");

    try c.expectFailure("statement_timeout = \"-1s\"\n", .type, &.{ "v.toml:1:", "statement_timeout" }, null);
    try c.expectFailure("statement_timeout = true\n", .binding, &.{ "v.toml:1:", "statement_timeout" }, null);
}

test "the server's limits from the config file (sql-admin spec, Flight SQL limit settings)" {
    var c = ConfigDir.init();
    defer c.deinit();
    const file = try c.write("t.toml", "max_sessions = 20\nidle_session_timeout = \"10min\"\n");
    var db = Database.init(testing.allocator, testing.io, .{});
    defer db.deinit();
    try loadConfigOk(&db, file, .command_line);
    var s = db.session();
    defer s.deinit();
    try expectText(&s, "SELECT string_agg(name || ' ' || value || ' ' || source, ', ' ORDER BY name) FROM information_schema.settings WHERE name IN ('max_sessions', 'idle_session_timeout')", "idle_session_timeout 10min config file, max_sessions 20 config file");
    // The server reads them without the lock (design D5 of
    // flight-sql-limits).
    try testing.expectEqual(@as(u32, 20), db.limits.max_sessions.load(.monotonic));
    try testing.expectEqual(@as(u64, 600_000), db.limits.idle_ms.load(.monotonic));
    try testing.expectEqual(@as(u64, 300_000), db.limits.ticket_ms.load(.monotonic));
    try expectText(&s, "SELECT 'x' FROM (SELECT 1) WHERE false UNION ALL SELECT 'ok'", "ok");
    var r = try s.execute("SET GLOBAL ticket_timeout = '1s'");
    r.deinit();
    try testing.expectEqual(@as(u64, 1000), db.limits.ticket_ms.load(.monotonic));

    try c.expectFailure("max_sessions = 0\n", .type, &.{ "v.toml:1:", "max_sessions" }, null);
    try c.expectFailure("max_sessions = true\n", .binding, &.{ "v.toml:1:", "max_sessions" }, null);
    try c.expectFailure("stream_timeout = \"later\"\n", .type, &.{ "v.toml:1:", "stream_timeout" }, null);
}

// Sessions, running statements and KILL (sql-admin spec, "Sessions and
// running statements", "Stopping statements and sessions"; design D1 to
// D5 of sessions-and-kill).

/// The first column of the first row of `text` as an integer; null
/// without rows.
fn firstInt(s: *Session, text: []const u8) !?i64 {
    var outcome = try s.execute(text);
    defer outcome.deinit();
    switch (outcome) {
        .failure => |f| {
            std.debug.print("{s}: {f}\n", .{ text, &f });
            return error.TestUnexpectedResult;
        },
        .result => |*r| {
            var it = r.rows();
            if (!it.next()) return null;
            return switch (it.value(0)) {
                .int => |v| v,
                else => error.TestUnexpectedResult,
            };
        },
    }
}

/// Waits up to 10 s for a running statement whose text contains
/// `fragment` (and is no query of `information_schema`); its column
/// `column` (`query_id` or `session_id`).
fn waitForStatement(s: *Session, column: []const u8, fragment: []const u8) !i64 {
    var buf: [256]u8 = undefined;
    const text = try std.fmt.bufPrint(&buf, "SELECT {s} FROM information_schema.queries WHERE strpos(statement, '{s}') > 0 AND strpos(statement, 'information_schema') = 0", .{ column, fragment });
    for (0..2_000) |_| {
        if (try firstInt(s, text)) |id| return id;
        std.Io.sleep(testing.io, .fromMilliseconds(5), .awake) catch {};
    }
    return error.TestUnexpectedResult;
}

test "KILL QUERY stops a running statement (sql-admin spec, Stopping statements and sessions)" {
    var db = Database.init(testing.allocator, testing.io, .{});
    defer db.deinit();
    var s = db.session();
    defer s.deinit();
    var b: Background = .{ .db = &db, .texts = &.{"SELECT count(*) FROM range(10000000000)"}, .gate = null };
    defer b.deinit();
    try b.start();
    const id = waitForStatement(&s, "query_id", "range(10000000000)") catch |err| {
        // Ends the statement anyway, or the test would wait for it.
        b.join();
        return err;
    };
    var buf: [64]u8 = undefined;
    try expectOk(&s, try std.fmt.bufPrint(&buf, "KILL QUERY {d}", .{id}));
    b.join();
    try b.expectFailure(.cancelled, "the statement was cancelled by KILL");
    // Gone from the list once it ended.
    try expectText(&s, "SELECT count(*) FROM information_schema.queries", "1");
}

test "KILL SESSION ends a session while its statement runs (sql-admin spec, Stopping statements and sessions)" {
    var db = Database.init(testing.allocator, testing.io, .{});
    defer db.deinit();
    var s = db.session();
    defer s.deinit();
    var b: Background = .{ .db = &db, .texts = &.{ "BEGIN", "CREATE TABLE t (a INTEGER)", "SELECT count(*) FROM range(10000000000)" }, .gate = null };
    defer b.deinit();
    try b.start();
    const id = waitForStatement(&s, "session_id", "range(10000000000)") catch |err| {
        b.join();
        return err;
    };
    var buf: [64]u8 = undefined;
    try expectOk(&s, try std.fmt.bufPrint(&buf, "KILL SESSION {d}", .{id}));
    b.join();
    try b.expectFailure(.cancelled, "the statement was cancelled by KILL");
    try expectText(&s, "SELECT count(*) FROM information_schema.sessions", "1");
    try expectText(&s, "SELECT count(*) FROM information_schema.tables WHERE table_name = 't'", "0");
}

test "rows and memory of a streamed query waiting for its client (sql-admin spec, Sessions and running statements)" {
    var db = Database.init(testing.allocator, testing.io, .{});
    defer db.deinit();
    var s = db.session();
    defer s.deinit();
    var other = db.session();
    defer other.deinit();
    var full: StreamFull = .{};
    db.test_stream_full = full.hook();
    const q = try openQuery(&s, "SELECT x FROM range(1000000) AS t(x) ORDER BY x DESC");
    defer q.deinit();
    const where = "FROM information_schema.queries WHERE statement LIKE '%ORDER BY x DESC'";
    // Bound, not asked for yet.
    try expectText(&other, "SELECT state || ' ' || rows " ++ where, "waiting for client 0");
    q.stream();
    try testing.expect(full.await());
    try expectText(&other, "SELECT state " ++ where, "waiting for client");
    try expectText(&other, "SELECT rows > 0 AND memory > 1000000 " ++ where, "true");
    try expectText(&other, "SELECT session_id " ++ where, "1");
    // KILL QUERY ends it at the client's next read.
    const id = (try firstInt(&other, "SELECT query_id " ++ where)).?;
    var buf: [64]u8 = undefined;
    try expectOk(&other, try std.fmt.bufPrint(&buf, "KILL QUERY {d}", .{id}));
    var d = drain(q);
    defer d.deinit();
    const f = d.failure orelse return error.TestUnexpectedResult;
    try testing.expectEqual(Category.cancelled, f.category);
    try testing.expect(std.mem.indexOf(u8, f.message, "cancelled by KILL") != null);
}

test "a statement's memory counts what its threads allocate (design D2 of sessions-and-kill)" {
    var db = Database.init(testing.allocator, testing.io, .{});
    defer db.deinit();
    var token: exec.cancel.Cancel = .init(db.io, exec.cancel.Cancel.now(db.io), 0);
    const gpa = db.allocator();
    const prev = exec.cancel.adopt(&token);
    const block = try gpa.alloc(u8, 1000);
    const grown = gpa.realloc(block, 3000) catch block;
    exec.cancel.current = prev;
    try testing.expectEqual(@as(u64, grown.len), exec.cancel.memoryOf(&token));
    // Freed elsewhere, it no longer counts for the token.
    gpa.free(grown);
    try testing.expectEqual(@as(u64, grown.len), exec.cancel.memoryOf(&token));
    _ = exec.cancel.adopt(&token);
    const again = try gpa.alloc(u8, 10);
    gpa.free(again);
    exec.cancel.current = prev;
    try testing.expectEqual(@as(u64, grown.len), exec.cancel.memoryOf(&token));
}

// ALTER TABLE (change alter-table): durable through the log and through
// checkpoints, as Iceberg schema evolution.

/// The current schema of the Iceberg table at `sub` of `t`'s temporary
/// directory as `name:id` joined by spaces, then `last=<last-column-id>`
/// and the current snapshot's data files.
fn icebergColumns(a: std.mem.Allocator, t: *DataDir, sub: []const u8) ![]const u8 {
    var d: types.Diagnostic = .{ .arena = a };
    const dir = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}/{s}", .{ t.tmp.sub_path, sub });
    var ice = try iceberg_mod.Table.open(testing.allocator, testing.io, dir, &d);
    defer ice.deinit();
    var out: std.ArrayList(u8) = .empty;
    for (ice.schema.columns) |c| try out.print(a, "{s}:{d} ", .{ c.name, c.id });
    try out.print(a, "last={d} snapshot={d} files=", .{ ice.meta.get("last-column-id").?.integer, ice.meta.get("current-snapshot-id").?.integer });
    for (ice.files) |f| try out.print(a, "{s};", .{std.fs.path.basename(f.path)});
    return out.items;
}

test "An altered table after a restart without a checkpoint (alter-table, persistence spec)" {
    var t: DataDir = .{ .tmp = testing.tmpDir(.{ .iterate = true }) };
    defer t.tmp.cleanup();
    {
        var p: Phase = undefined;
        try p.open(&t);
        defer p.close(true);
        try expectOk(&p.s, "CREATE TABLE t (a INTEGER PRIMARY KEY, b VARCHAR, c INTEGER)");
        try expectOk(&p.s, "INSERT INTO t VALUES (1, '10', 3), (2, '20', 4)");
        try expectOk(&p.s, "CHECKPOINT");
        try expectOk(&p.s, "ALTER TABLE t DROP COLUMN c, ALTER b TYPE INTEGER, ADD COLUMN d VARCHAR DEFAULT 'n'");
        try expectOk(&p.s, "ALTER TABLE t RENAME COLUMN a TO id, RENAME TO items");
        // Created and altered before any checkpoint, rows kept.
        try expectOk(&p.s, "CREATE TABLE u (x INTEGER)");
        try expectOk(&p.s, "INSERT INTO u VALUES (7)");
        try expectOk(&p.s, "ALTER TABLE u ADD COLUMN y INTEGER DEFAULT 8, ADD UNIQUE (x)");
    }
    {
        var p: Phase = undefined;
        try p.open(&t);
        defer p.close(false);
        try expectText(&p.s, "SELECT string_agg(id || ':' || b || ':' || d, ',' ORDER BY id) FROM items", "1:10:n,2:20:n");
        try expectText(&p.s, "SELECT typeof(b) FROM items LIMIT 1", "INTEGER");
        try expectFailure(&p.s, "INSERT INTO items (id, b) VALUES (2, 0)", .constraint, "duplicate key");
        try expectFailure(&p.s, "SELECT * FROM t", .binding, "does not exist");
        try expectText(&p.s, "SELECT x || ':' || y FROM u", "7:8");
        try expectFailure(&p.s, "INSERT INTO u VALUES (7, 0)", .constraint, "duplicate key");
        try expectOk(&p.s, "CHECKPOINT");
    }
    var p: Phase = undefined;
    try p.open(&t);
    defer p.close(false);
    try expectText(&p.s, "SELECT string_agg(id || ':' || b || ':' || d, ',' ORDER BY id) FROM items", "1:10:n,2:20:n");
    try expectFailure(&p.s, "INSERT INTO items (id, b) VALUES (2, 0)", .constraint, "duplicate key");
    try expectText(&p.s, "SELECT x || ':' || y FROM u", "7:8");
    // Field ids continue after those the catalog file kept; the table
    // keeps the directory of its first checkpoint.
    try expectOk(&p.s, "ALTER TABLE items ADD COLUMN e INTEGER");
    try expectOk(&p.s, "CHECKPOINT");
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const cols = try icebergColumns(a, &t, try tableSub(a, &t, "t"));
    try testing.expect(std.mem.startsWith(u8, cols, "id:1 b:4 d:5 e:6 last=6 "));
}

test "Field ids and data files of altered tables in their Iceberg tables (alter-table, persistence spec)" {
    var t: DataDir = .{ .tmp = testing.tmpDir(.{ .iterate = true }) };
    defer t.tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var p: Phase = undefined;
    try p.open(&t);
    defer p.close(false);
    // Scenario: Field ids after a checkpoint.
    try expectOk(&p.s, "CREATE TABLE t (a INTEGER, b INTEGER, c INTEGER)");
    try expectOk(&p.s, "INSERT INTO t VALUES (1, 2, 3)");
    try expectOk(&p.s, "CHECKPOINT");
    const sub = try tableSub(a, &t, "t");
    try expectOk(&p.s, "ALTER TABLE t DROP COLUMN b, ALTER c TYPE BIGINT, ADD COLUMN d INTEGER, RENAME COLUMN a TO x");
    try expectOk(&p.s, "CHECKPOINT");
    const after = try icebergColumns(a, &t, sub);
    try testing.expect(std.mem.startsWith(u8, after, "x:1 c:4 d:5 last=5 "));
    try testing.expectEqualStrings(sub, try tableSub(a, &t, "t"));
    try expectText(&p.s, "SELECT x || ':' || c || ':' || coalesce(d, 0) FROM t", "1:3:0");

    // Scenario: Renames keep the data files (and the directory).
    try expectOk(&p.s, "CREATE TABLE r (a INTEGER)");
    try expectOk(&p.s, "INSERT INTO r VALUES (1)");
    try expectOk(&p.s, "CHECKPOINT");
    const r_sub = try tableSub(a, &t, "r");
    const before = try icebergColumns(a, &t, r_sub);
    try testing.expect(std.mem.startsWith(u8, before, "a:1 last=1 "));
    try expectOk(&p.s, "ALTER TABLE r RENAME COLUMN a TO b, ALTER b SET DEFAULT 5, RENAME TO renamed");
    try expectOk(&p.s, "CHECKPOINT");
    const renamed = try icebergColumns(a, &t, r_sub);
    try testing.expectEqualStrings(before[std.mem.indexOf(u8, before, "last=").?..], renamed[std.mem.indexOf(u8, renamed, "last=").?..]);
    try testing.expect(std.mem.startsWith(u8, renamed, "b:1 last=1 "));
    try expectText(&p.s, "SELECT b FROM renamed", "1");
}
