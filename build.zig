//! Build graph for scratchdb: the `scratchdb` library module (src/root.zig),
//! the single `scratchdb` binary (src/main.zig), and every project task as a
//! `zig build` step (`zig build -l` lists them).
const std = @import("std");
const zon = @import("build.zig.zon");

/// Release targets built by `zig build dist` (on demand, not part of `check`):
/// for now Linux x86_64 and macOS arm64; Linux arm64 and Windows x86_64
/// come later, Intel Macs never (see "Platforms" in ROADMAP.md). Linux
/// builds link glibc 2.28 dynamically, so extensions can be loaded with
/// `dlopen`.
const dist_targets = [_][]const u8{
    "x86_64-linux-gnu.2.28",
    "aarch64-macos",
};

/// Parquet fixtures unit tests embed (`@embedFile("fixtures/<name>")`);
/// only tests reference them, so the binary does not contain them.
const unit_fixtures = [_][]const u8{
    "arrow/scalars.arrows",
    "arrow/nested.arrows",
    "arrow/sql_info.arrows",
    "flight/flight_info.bin",
    "flight/descriptor.bin",
    "flight/ticket.bin",
    "flight/action.bin",
    "people.parquet",
    "empty.parquet",
    "types.parquet",
    "events.parquet",
    "bad_utf8.parquet",
    "many_rows.parquet",
    "people_dictionary.parquet",
    "people_brotli.parquet",
    "people_lzo.parquet",
    "people_uncompressed.parquet",
    "corrupt.parquet",
    "people_gzip.parquet",
    "people_zstd.parquet",
    "unknown_encoding.parquet",
    "encodings.parquet",
    "encodings_v2.parquet",
    "dictionary_fallback.parquet",
    "pruning.parquet",
    "numeric.parquet",
    "temporal.parquet",
    "temporal_range.parquet",
    "zoned.parquet",
    "zoneinfo/UTC",
    "zoneinfo/Europe/Berlin",
    "zoneinfo/America/New_York",
    "zoneinfo/Asia/Kolkata",
    "zoneinfo/Test/Slim",
    "zoneinfo/Test/NoFooter",
    "evolve/2024.parquet",
    "evolve/2025.parquet",
    "binary.parquet",
    "lists.parquet",
    "lists_long.parquet",
    "lists_long_v2.parquet",
    "lists_long_lz4.parquet",
    "lists_legacy.parquet",
    "lists_unsupported.parquet",
    "people_lz4.parquet",
    "parquet-testing/alltypes_dictionary.parquet",
    "parquet-testing/alltypes_plain.parquet",
    "parquet-testing/alltypes_plain.snappy.parquet",
    "parquet-testing/byte_stream_split.zstd.parquet",
    "parquet-testing/byte_stream_split_extended.gzip.parquet",
    "parquet-testing/concatenated_gzip_members.parquet",
    "parquet-testing/datapage_v2.snappy.parquet",
    "parquet-testing/datapage_v2_empty_datapage.snappy.parquet",
    "parquet-testing/delta_binary_packed.parquet",
    "parquet-testing/delta_binary_packed_expect.csv",
    "parquet-testing/delta_byte_array.parquet",
    "parquet-testing/delta_byte_array_expect.csv",
    "parquet-testing/delta_encoding_optional_column.parquet",
    "parquet-testing/delta_encoding_optional_column_expect.csv",
    "parquet-testing/delta_encoding_required_column.parquet",
    "parquet-testing/delta_encoding_required_column_expect.csv",
    "parquet-testing/delta_length_byte_array.parquet",
    "parquet-testing/dict-page-offset-zero.parquet",
    "parquet-testing/empty_data_pages_v1.parquet",
    "parquet-testing/empty_data_pages_v2.parquet",
    "parquet-testing/fixed_length_decimal.parquet",
    "parquet-testing/fixed_length_decimal_legacy.parquet",
    "parquet-testing/int32_decimal.parquet",
    "parquet-testing/int32_with_null_pages.parquet",
    "parquet-testing/int64_decimal.parquet",
    "parquet-testing/nation.dict-malformed.parquet",
    "parquet-testing/nulls.snappy.parquet",
    "parquet-testing/page_v2_empty_compressed.parquet",
    "parquet-testing/rle_boolean_encoding.parquet",
    "parquet-testing/lz4_raw_compressed.parquet",
    "parquet-testing/lz4_raw_compressed_larger.parquet",
    "parquet-testing/hadoop_lz4_compressed.parquet",
    "parquet-testing/list_columns.parquet",
    "parquet-testing/nested_lists.snappy.parquet",
    "parquet-testing/null_list.parquet",
    "parquet-testing/old_list_structure.parquet",
    "parquet-testing/repeated_primitive_no_list.parquet",
    "parquet-testing/repeated_no_annotation.parquet",
    "parquet-testing/bad_data/ARROW-GH-41317.parquet",
    "parquet-testing/bad_data/ARROW-GH-41321.parquet",
    "parquet-testing/bad_data/ARROW-GH-43605.parquet",
    "parquet-testing/bad_data/ARROW-GH-45185.parquet",
    "parquet-testing/bad_data/ARROW-GH-47662.parquet",
    "parquet-testing/bad_data/ARROW-RS-GH-11261-FLBA-DICT.parquet",
    "parquet-testing/bad_data/ARROW-RS-GH-6229-DICTHEADER.parquet",
    "parquet-testing/bad_data/ARROW-RS-GH-6229-LEVELS.parquet",
    "parquet-testing/bad_data/PARQUET-1481.parquet",
    "brotli/10x10y.compressed",
    "brotli/64x.compressed",
    "brotli/alice29.txt.compressed",
    "brotli/backward65536.compressed",
    "brotli/cp1251-utf16le.compressed",
    "brotli/cp852-utf8.compressed",
    "brotli/empty.compressed",
    "brotli/empty.compressed.00",
    "brotli/empty.compressed.01",
    "brotli/empty.compressed.02",
    "brotli/empty.compressed.03",
    "brotli/empty.compressed.04",
    "brotli/empty.compressed.05",
    "brotli/empty.compressed.06",
    "brotli/empty.compressed.07",
    "brotli/empty.compressed.08",
    "brotli/empty.compressed.09",
    "brotli/empty.compressed.10",
    "brotli/empty.compressed.11",
    "brotli/empty.compressed.12",
    "brotli/empty.compressed.13",
    "brotli/empty.compressed.14",
    "brotli/empty.compressed.15",
    "brotli/empty.compressed.16",
    "brotli/monkey.compressed",
    "brotli/quickfox.compressed",
    "brotli/quickfox_repeated.compressed",
    "brotli/random_org_10k.bin.compressed",
    "brotli/ukkonooa.compressed",
    "brotli/x.compressed",
    "brotli/x.compressed.00",
    "brotli/x.compressed.01",
    "brotli/x.compressed.02",
    "brotli/x.compressed.03",
    "brotli/xyzzy.compressed",
    "brotli/zeros.compressed",
    "brotli/zerosukkanooa.compressed",
    "brotli_long.parquet",
    "writers/duckdb_brotli.parquet",
    "writers/polars_brotli.parquet",
    "writers/arrowrs_brotli.parquet",
    "uuid.parquet",
    "interval.parquet",
    "interval_range.parquet",
    "parquet-testing/non_hadoop_lz4_compressed.parquet",
};

/// Files `zig fmt` formats and checks.
const fmt_paths = [_][]const u8{ "build.zig", "build.zig.zon", "src", "tests/extensions", "tests/iceberg", "tests/serve", "scripts/clean.zig" };

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // Engine constants fixed at build time (design D4 of zig-walking-skeleton).
    const batch_size = b.option(u16, "batch-size", "Rows per batch (default 2048)") orelse 2048;
    // The build id an extension must match (design D2 of
    // zig-extension-loading): the version plus the git commit, `-dirty`
    // for uncommitted changes; release builds (`zig build dist`) use the
    // plain version.
    const build_id = b.option([]const u8, "build-id", "Build id that extensions must match (default: version, git commit, -dirty)") orelse devBuildId(b);
    const options = buildOptions(b, batch_size, build_id);
    const ext_options = extensionOptions(b, build_id);

    // The scratchdb-extension package for other projects: the C boundary
    // and the Zig wrapper extensions are written against.
    const ext_public = b.addModule("scratchdb-extension", .{ .root_source_file = b.path("src/extension.zig") });
    ext_public.addOptions("extension_options", ext_options);

    // zig build / zig build run
    const native = addScratchdb(b, target, optimize, options, ext_options);
    const exe = native.exe;
    b.installArtifact(exe);

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    run_cmd.addPassthruArgs();
    b.step("run", "Run scratchdb with arguments after --").dependOn(&run_cmd.step);

    // The SQL logic test runner: its own executable over the library module.
    const slt_exe = b.addExecutable(.{
        .name = "scratchdb-slt",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/slt.zig"),
            .target = target,
            .optimize = optimize,
            // Every module of an executable needs the same strip setting:
            // Zig 0.17.1 crashes compiling mixed settings in release modes.
            .strip = optimize != .debug,
            .imports = &.{.{ .name = "scratchdb", .module = native.lib }},
        }),
    });

    // zig build unit: unit tests of the library, the binary and the runner.
    // Every test binary uses Zig's test runner without allocation stack
    // traces (scripts/test_runner.zig), unless -Dalloc-traces.
    const alloc_traces = b.option(bool, "alloc-traces", "Unit tests record a stack trace per allocation, for leak reports that name the allocation (Zig's own test runner; several times slower)") orelse false;
    const t: Tests = .{ .b = b, .runner = if (alloc_traces) null else testRunner(b) };
    const unit_step = b.step("unit", "Run unit tests only");
    // -Dtest-filter=<text>: only the library's tests whose names contain
    // <text> (repeatable), for a quick look while working.
    const test_filters = b.option([]const []const u8, "test-filter", "Run only the library's unit tests whose names contain this text (zig build unit)") orelse &.{};
    if (test_filters.len > 0) {
        unit_step.dependOn(t.run(.{ .root_module = native.lib, .filters = test_filters }));
    } else {
        // The library's tests as several test binaries side by side, one
        // per shard of its source files (see `unit_shards`).
        for (libraryShards(b)) |shard| {
            unit_step.dependOn(t.run(.{ .name = b.fmt("library {s}", .{shard.name}), .root_module = native.lib, .filters = shard.filters }));
        }
    }
    unit_step.dependOn(t.run(.{ .root_module = native.ext }));
    unit_step.dependOn(t.run(.{ .root_module = exe.root_module }));
    unit_step.dependOn(t.run(.{ .root_module = slt_exe.root_module }));

    // zig build focus: the quick loop while working. Only the unit tests of
    // the .zig files changed against HEAD (tracked or not), or of
    // -Dtest-filter when given; one test binary per filter, so they
    // compile and run side by side. Tests are named after their file
    // (`sql.highlight.test.…`), so src/sql/highlight.zig becomes the
    // filter `sql.highlight.test.`. The full gate (zig build check) still
    // runs before a change is archived: focus misses the tests of code
    // that uses a changed file.
    const focus_step = b.step("focus", "Unit tests of the changed .zig files only (against HEAD), or of -Dtest-filter; one test binary per filter, in parallel");
    const focus = if (test_filters.len > 0) Focus{ .filters = test_filters } else changedFiles(b);
    for (focus.filters) |filter| {
        focus_step.dependOn(t.run(.{ .name = b.fmt("focus {s}", .{filter}), .root_module = native.lib, .filters = b.dupeStrings(&.{filter}) }));
    }
    if (focus.ext) focus_step.dependOn(t.run(.{ .root_module = native.ext }));
    if (focus.exe) focus_step.dependOn(t.run(.{ .root_module = exe.root_module }));
    if (focus.slt) focus_step.dependOn(t.run(.{ .root_module = slt_exe.root_module }));
    if (focus.filters.len == 0 and !focus.ext and !focus.exe and !focus.slt)
        focus_step.dependOn(&b.addFail("focus: no .zig file under src/ changed against HEAD; name the tests with -Dtest-filter=<text>").step);
    // The Iceberg tool of the table format spike (tests/iceberg/) is run
    // by zig build conformance; compiling it here keeps it current.
    unit_step.dependOn(&b.addExecutable(.{
        .name = "scratchdb-iceberg",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/iceberg/tool.zig"),
            .target = target,
            .optimize = optimize,
            .strip = optimize != .debug,
            .imports = &.{.{ .name = "scratchdb", .module = native.lib }},
        }),
    }).step);

    // Checks that run the real binary: exit codes and stdin (cli-shell spec).
    const version_check = b.addRunArtifact(exe);
    version_check.addArg("--version");
    version_check.expectStdOutEqual("scratchdb " ++ zon.version ++ "\n");
    unit_step.dependOn(&version_check.step);
    const stdin_check = b.addRunArtifact(exe);
    stdin_check.addArgs(&.{ "--format", "csv" });
    stdin_check.setStdIn(.{ .bytes = "SELECT 1 AS a;\n" });
    stdin_check.expectStdOutEqual("a\n1\n");
    stdin_check.expectExitCode(0);
    unit_step.dependOn(&stdin_check.step);
    const error_check = b.addRunArtifact(exe);
    error_check.addArgs(&.{ "-c", "SELECT 1 AS a; SELEC 2", "--format", "csv" });
    error_check.expectStdOutEqual("a\n1\n");
    error_check.addCheck(.{ .expect_stderr_match = "Error [syntax]:" });
    error_check.expectExitCode(1);
    unit_step.dependOn(&error_check.step);
    // transactions spec, "A CLI script without COMMIT": the open
    // transaction is rolled back when the script ends, without an error.
    const open_transaction_check = b.addRunArtifact(exe);
    open_transaction_check.addArgs(&.{ "-c", "BEGIN; CREATE TABLE t (a INTEGER); SELECT 1 AS one", "--format", "csv" });
    open_transaction_check.expectStdOutEqual("one\n1\n");
    open_transaction_check.expectExitCode(0);
    unit_step.dependOn(&open_transaction_check.step);
    const usage_check = b.addRunArtifact(exe);
    usage_check.addArg("--no-such-flag");
    usage_check.addCheck(.{ .expect_stderr_match = "--no-such-flag" });
    usage_check.expectExitCode(2);
    unit_step.dependOn(&usage_check.step);
    // sql-admin spec, "Default from the operating system", and cli-shell
    // spec, "The operating system's zone": the binary's sessions start in
    // the zone of TZ (the fallbacks are unit tests of session/local_zone).
    for ([_][]const u8{ "Asia/Tokyo", ":Asia/Tokyo", "/usr/share/zoneinfo/Asia/Tokyo" }) |tz| {
        const tz_check = b.addRunArtifact(exe);
        tz_check.setEnvironmentVariable("TZ", tz);
        tz_check.addArgs(&.{ "-c", "SELECT current_setting('TimeZone') AS z", "--format", "csv" });
        tz_check.expectStdOutEqual("z\nAsia/Tokyo\n");
        unit_step.dependOn(&tz_check.step);
    }
    const tz_output_check = b.addRunArtifact(exe);
    tz_output_check.setEnvironmentVariable("TZ", "America/New_York");
    tz_output_check.addArgs(&.{ "--format", "csv", "-c", "SELECT TIMESTAMPTZ '2024-07-01 12:00:00+00' AS t" });
    tz_output_check.expectStdOutEqual("t\n2024-07-01 08:00:00-04\n");
    unit_step.dependOn(&tz_output_check.step);

    // Test extensions (tests/extensions/, design D6 of zig-extension-loading):
    // built as `.sdbx` files into one directory; not shipped.
    const test_extensions = addTestExtensions(b, target, optimize, ext_options);
    b.step("test-extensions", "Build the test extensions into zig-out/test-extensions/").dependOn(&b.addInstallDirectory(.{
        .source_dir = test_extensions,
        .install_dir = .prefix,
        .install_subdir = "test-extensions",
    }).step);
    // extensions spec, "The CLI prints nothing for LOAD": a relative path
    // without a slash, from the extensions' directory.
    const load_check = b.addRunArtifact(exe);
    load_check.setCwd(test_extensions);
    load_check.addArgs(&.{ "-c", "LOAD 'hello.sdbx'; SELECT hello('x') AS g", "--format", "csv" });
    load_check.expectStdOutEqual("g\n\"Hello, x!\"\n");
    load_check.expectExitCode(0);
    unit_step.dependOn(&load_check.step);
    // extensions spec, "Scope and repeated loads": sessions and databases
    // through the library API.
    const scope_options = b.addOptions();
    scope_options.addOptionPathDirectory("extension_dir", test_extensions);
    const scope_module = b.createModule(.{
        .root_source_file = b.path("tests/extensions/scope_test.zig"),
        .target = target,
        .optimize = optimize,
        .strip = optimize != .debug, // see scratchdb-slt
        .imports = &.{.{ .name = "scratchdb", .module = native.lib }},
    });
    scope_module.addOptions("scope_options", scope_options);
    unit_step.dependOn(t.run(.{ .root_module = scope_module }));
    // server spec: process checks of `scratchdb serve` against the built
    // binary (tests/serve/check.zig; change flight-sql-server).
    const serve_options = b.addOptions();
    serve_options.addOptionPath("binary", exe.getEmittedBin());
    serve_options.addOptionPathDirectory("extension_dir", test_extensions);
    const serve_module = b.createModule(.{
        .root_source_file = b.path("tests/serve/check.zig"),
        .target = target,
        .optimize = optimize,
        .strip = optimize != .debug, // see scratchdb-slt
        .imports = &.{.{ .name = "scratchdb", .module = native.lib }},
    });
    serve_module.addOptions("serve_options", serve_options);
    unit_step.dependOn(t.run(.{ .root_module = serve_module }));

    // zig build slt [-- <path filter>]: SQL logic tests under tests/slt/,
    // on 1 thread, and once more on 4 threads with a morsel per table
    // segment, so small test tables take the parallel paths (design D3 of
    // parallel-scans). Each run is split into `slt_shards` processes
    // (`--shard k/n`: every n-th file), which run side by side.
    const slt_step = b.step("slt", "Run SQL logic tests (tests/slt) at 1 and at 4 threads, optionally filtered by path after --");
    const slt_runs = [_][]const []const u8{
        &.{ "--threads", "1" },
        &.{ "--threads", "4", "--morsel-rows", "2048" },
    };
    for (slt_runs) |run_args| {
        for (1..slt_shards + 1) |k| {
            const slt_run = b.addRunArtifact(slt_exe);
            slt_run.setName(b.fmt("slt {s} {d}/{d}", .{ run_args[1], k, slt_shards }));
            slt_run.setCwd(b.path("."));
            slt_run.addArgs(&.{ "--quiet", "--extension-dir" });
            slt_run.addDirectoryArg(test_extensions);
            slt_run.addArgs(run_args);
            slt_run.addArgs(&.{ "--shard", b.fmt("{d}/{d}", .{ k, slt_shards }), "tests/slt" });
            slt_run.addPassthruArgs();
            // Output captured, not inherited: a step that inherits the
            // terminal holds a global lock, so no other step would run
            // beside it. Always run, since the .slt files are no inputs.
            slt_run.expectExitCode(0);
            slt_run.has_side_effects = true;
            slt_step.dependOn(&slt_run.step);
        }
    }

    // zig build bench: kernel benchmark; pass -Doptimize to compare modes.
    const bench_exe = b.addExecutable(.{
        .name = "scratchdb-bench",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/bench.zig"),
            .target = target,
            .optimize = optimize,
            .strip = optimize != .debug, // see scratchdb-slt
            .imports = &.{.{ .name = "scratchdb", .module = native.lib }},
        }),
    });
    b.step("bench", "Run the kernel benchmark (use -Doptimize=small|safe|fast)").dependOn(&b.addRunArtifact(bench_exe).step);

    // zig build test: everything.
    const test_step = b.step("test", "Run all tests: unit tests and SQL logic tests");
    test_step.dependOn(unit_step);
    test_step.dependOn(slt_step);

    // zig build fmt
    var fmt_lazy: [fmt_paths.len]std.Build.LazyPath = undefined;
    for (fmt_paths, &fmt_lazy) |path, *lazy| lazy.* = b.path(path);
    b.step("fmt", "Format the code").dependOn(&b.addFmt(.{ .paths = &fmt_lazy }).step);

    // zig build dist: size-optimized release builds for every target.
    const dist_step = b.step("dist", "Release builds for every target into zig-out/dist/<target>/");
    const dist_options = buildOptions(b, batch_size, zon.version);
    const dist_ext_options = extensionOptions(b, zon.version);
    for (dist_targets) |triple| {
        const query = std.Target.Query.parse(.{ .arch_os_abi = triple }) catch
            std.debug.panic("invalid dist target '{s}'", .{triple});
        const dist_exe = addScratchdb(b, b.resolveTargetQuery(query), .small, dist_options, dist_ext_options).exe;
        const install = b.addInstallArtifact(dist_exe, .{
            .dest_dir = .{ .override = .{ .custom = b.fmt("dist/{s}/bin", .{triple}) } },
        });
        dist_step.dependOn(&install.step);
    }

    // zig build compat: real clients against `scratchdb serve`; not in check.
    const compat = b.addSystemCommand(&.{ "bash", "scripts/compat.sh" });
    compat.step.dependOn(b.getInstallStep());
    b.step("compat", "Client compatibility tests over Flight SQL (needs uv, a JDK)").dependOn(&compat.step);

    // zig build conformance: external conformance suites (TPC-H, SQLite's
    // sqllogictest corpus); not in check. Runs its own ReleaseSafe builds
    // of scratchdb and scratchdb-slt, since the suites read large data.
    // Arguments after -- go to the runner (suite names, --sf, --query,
    // --file, --timeout).
    const conformance_build = addScratchdb(b, target, .safe, options, ext_options);
    const conformance_slt = b.addExecutable(.{
        .name = "scratchdb-slt",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/slt.zig"),
            .target = target,
            .optimize = .safe,
            .strip = true, // see scratchdb-slt
            .imports = &.{.{ .name = "scratchdb", .module = conformance_build.lib }},
        }),
    });
    // The Iceberg tool of the table format spike (step 10.1, tests/iceberg/).
    const conformance_iceberg = b.addExecutable(.{
        .name = "scratchdb-iceberg",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/iceberg/tool.zig"),
            .target = target,
            .optimize = .safe,
            .strip = true, // see scratchdb-slt
            .imports = &.{.{ .name = "scratchdb", .module = conformance_build.lib }},
        }),
    });
    const conformance = b.addSystemCommand(&.{ "uv", "run", "--quiet", "--script", "scripts/conformance.py", "--scratchdb" });
    conformance.addArtifactArg(conformance_build.exe);
    conformance.addArg("--slt");
    conformance.addArtifactArg(conformance_slt);
    conformance.addArg("--iceberg");
    conformance.addArtifactArg(conformance_iceberg);
    conformance.addPassthruArgs();
    conformance.setCwd(b.path("."));
    conformance.has_side_effects = true;
    b.step("conformance", "External conformance suites: tpch, sqlite, export, iceberg (needs uv, network; -- [suite ...] [--sf N] [--query N] [--file S])").dependOn(&conformance.step);

    // zig build fixtures: regenerate the Parquet fixtures in testdata/ (needs
    // uv; not in check, the generated files are committed).
    const fixtures = b.addSystemCommand(&.{ "uv", "run", "--quiet", "--script", "scripts/fixtures.py", "testdata" });
    fixtures.setCwd(b.path("."));
    b.step("fixtures", "Regenerate the Parquet test fixtures in testdata/ (needs uv)").dependOn(&fixtures.step);

    // zig build unicode: regenerate the Unicode case and display width
    // tables (needs uv and network; not in check, the generated files are
    // committed).
    const unicode = b.addSystemCommand(&.{ "uv", "run", "--quiet", "--script", "scripts/unicode.py", "src/types/unicode_case.zig", "src/types/unicode_width.zig" });
    unicode.setCwd(b.path("."));
    b.step("unicode", "Regenerate the Unicode case and display width tables in src/types/ (needs uv, network)").dependOn(&unicode.step);

    // zig build clean: delete zig-out and .zig-cache in the repository root,
    // never the install prefix (`--prefix ~/.local` would name ~/.local) nor
    // a cache moved elsewhere with --cache-dir.
    const clean_exe = b.addExecutable(.{
        .name = "scratchdb-clean",
        .root_module = b.createModule(.{
            .root_source_file = b.path("scripts/clean.zig"),
            .target = b.graph.host,
            .optimize = .debug,
        }),
    });
    const clean = b.addRunArtifact(clean_exe);
    clean.addArgs(&.{ "zig-out", ".zig-cache" });
    clean.setCwd(b.path("."));
    clean.has_side_effects = true;
    b.step("clean", "Delete zig-out and .zig-cache (start from scratch)").dependOn(&clean.step);

    // cli-shell spec, "Data directory option": runs of the binary on
    // .zig-cache/cli-data-dir, removed first (by the clean program); each
    // run waits for the one before and always runs.
    {
        const dir = ".zig-cache/cli-data-dir";
        const remove = b.addRunArtifact(clean_exe);
        remove.addArg(dir);
        remove.setCwd(b.path("."));
        remove.has_side_effects = true;
        var last: *std.Build.Step = &remove.step;
        const Check = struct {
            args: []const []const u8,
            env: ?[]const u8 = null,
            stdout: ?[]const u8 = null,
            stderr: []const []const u8 = &.{},
            code: u8 = 0,
            foreign_arg: bool = false,
        };
        // A directory that is no data directory: only notes.txt in it.
        const foreign = b.addWriteFiles();
        _ = foreign.add("notes.txt", "not a database\n");
        const checks = [_]Check{
            // Tables persist between runs.
            .{ .args = &.{ "--data-dir", dir ++ "/db", "-c", "CREATE TABLE t AS SELECT 42 AS a" }, .stdout = "count\n1\n" },
            .{ .args = &.{ "--data-dir=" ++ dir ++ "/db", "-c", "SELECT a FROM t" }, .stdout = "a\n42\n" },
            // The environment variable.
            .{ .args = &.{ "-c", "SELECT a FROM t" }, .env = dir ++ "/db", .stdout = "a\n42\n" },
            // The option wins over the variable: the variable names a file,
            // which cannot be opened (that <tmp>/other is not created is a
            // unit test in src/cli/run.zig).
            .{ .args = &.{ "--data-dir", dir ++ "/db", "-c", "SELECT a FROM t" }, .env = "build.zig", .stdout = "a\n42\n" },
            // In memory without either: an empty variable is unset.
            .{ .args = &.{ "-c", "SELECT current_setting('data_dir') IS NULL AS mem" }, .env = "", .stdout = "mem\ntrue\n" },
            // A directory that cannot be opened.
            .{ .args = &.{ "-c", "SELECT 1" }, .foreign_arg = true, .stdout = "", .stderr = &.{ "Error [io]:", "not a scratchdb data directory" }, .code = 1 },
            // Missing value.
            .{ .args = &.{"--data-dir"}, .stderr = &.{ "--data-dir", "usage:" }, .code = 2 },
        };
        for (checks) |c| {
            const run = b.addRunArtifact(exe);
            run.setCwd(b.path("."));
            run.has_side_effects = true;
            if (c.foreign_arg) {
                run.addArg("--data-dir");
                run.addDirectoryArg(foreign.getDirectory());
            }
            run.addArgs(c.args);
            if (c.code != 2) run.addArgs(&.{ "--format", "csv" });
            if (c.env) |e| run.setEnvironmentVariable("SCRATCHDB_DATA_DIR", e);
            if (c.stdout) |out| run.expectStdOutEqual(out);
            for (c.stderr) |m| run.addCheck(.{ .expect_stderr_match = m });
            run.expectExitCode(c.code);
            run.step.dependOn(last);
            last = &run.step;
        }
        unit_step.dependOn(last);
    }

    // zig build check: the full gate.
    const check = b.step("check", "Full gate: docs, fmt, tests, openspec validate");
    const docs = b.addSystemCommand(&.{ "bash", "scripts/check-docs.sh" });
    check.dependOn(&docs.step);
    check.dependOn(&b.addFmt(.{ .paths = &fmt_lazy, .check = true }).step);
    check.dependOn(test_step);
    const openspec = b.addSystemCommand(&.{ "openspec", "validate", "--all", "--strict", "--no-interactive" });
    check.dependOn(&openspec.step);
}

fn buildOptions(b: *std.Build, batch_size: u16, build_id: []const u8) *std.Build.Step.Options {
    const options = b.addOptions();
    options.addOption(u16, "batch_size", batch_size);
    options.addOption([]const u8, "version", zon.version);
    options.addOption([]const u8, "build_id", build_id);
    return options;
}

fn extensionOptions(b: *std.Build, build_id: []const u8) *std.Build.Step.Options {
    const options = b.addOptions();
    options.addOption([]const u8, "build_id", build_id);
    return options;
}

/// `<version>-dev-<commit>`, plus `-dirty` when the working tree has
/// uncommitted changes; `<version>-dev` without git or a repository (a
/// package fetched by another project).
fn devBuildId(b: *std.Build) []const u8 {
    const root = b.root.toString(b.allocator) catch @panic("OOM");
    const commit = git(b, &.{ "git", "-C", root, "rev-parse", "--short=7", "HEAD" }) orelse
        return b.fmt("{s}-dev", .{zon.version});
    const status = git(b, &.{ "git", "-C", root, "status", "--porcelain" }) orelse "";
    return b.fmt("{s}-dev-{s}{s}", .{ zon.version, commit, if (status.len > 0) "-dirty" else "" });
}

/// Processes each run of `zig build slt` is split into: the longest file
/// takes about a sixth of a run's time.
const slt_shards = 4;

/// How the library's unit tests are split into test binaries that run side
/// by side (one test binary runs its tests one after another). Each source
/// file goes to the first shard that names it or a part its dotted name
/// starts with (`exec/subquery.zig` is `exec.subquery`, in `exec`), every
/// other file to `rest`. The shards of one file hold the slowest tests. A
/// directory's root file stays with the directory: filters match anywhere
/// in a test's name, so `session.test` also matches the tests of
/// `session.session`, which must not run in a second shard.
const unit_shards = [_][]const u8{ "exec.subquery", "exec.parallel", "exec", "session" };

const Shard = struct { name: []const u8, filters: []const []const u8 };

/// One test filter per library source file (`<dotted name>.test`: a test's
/// name starts with its file's), grouped by `unit_shards`. A file's tests
/// are compiled into a filtered test binary only when its directory's root
/// file references the file in its `test` block, which
/// scripts/check-docs.sh checks.
fn libraryShards(b: *std.Build) []const Shard {
    // The file list changes as files are added; the configuration cache
    // is off anyway (see `changedFiles`).
    b.graph.poisonCache();
    const io = b.graph.io;
    const root = b.root.toString(b.allocator) catch @panic("OOM");
    var lists: [unit_shards.len + 1]std.ArrayList([]const u8) = @splat(.empty);
    var src = std.Io.Dir.cwd().openDir(io, b.pathJoin(&.{ root, "src" }), .{ .iterate = true }) catch |err|
        std.debug.panic("unable to open src/: {t}", .{err});
    defer src.close(io);
    var walker = src.walk(b.allocator) catch @panic("OOM");
    defer walker.deinit();
    while (walker.next(io) catch |err| std.debug.panic("unable to list src/: {t}", .{err})) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.path, ".zig")) continue;
        const dotted = b.allocator.dupe(u8, entry.path[0 .. entry.path.len - ".zig".len]) catch @panic("OOM");
        std.mem.replaceScalar(u8, dotted, std.fs.path.sep, '.');
        const shard = for (unit_shards, 0..) |name, i| {
            if (std.mem.startsWith(u8, dotted, name) and (dotted.len == name.len or dotted[name.len] == '.')) break i;
        } else unit_shards.len;
        lists[shard].append(b.allocator, b.fmt("{s}.test", .{dotted})) catch @panic("OOM");
    }
    const shards = b.allocator.alloc(Shard, lists.len) catch @panic("OOM");
    for (shards, &lists, 0..) |*shard, *list, i| {
        std.mem.sort([]const u8, list.items, {}, struct {
            fn less(_: void, x: []const u8, y: []const u8) bool {
                return std.mem.order(u8, x, y) == .lt;
            }
        }.less);
        shard.* = .{ .name = if (i < unit_shards.len) unit_shards[i] else "rest", .filters = list.items };
    }
    return shards;
}

/// Zig's test runner without allocation stack traces, written by
/// scripts/test_runner.zig from the runner of the Zig running the build.
fn testRunner(b: *std.Build) std.Build.Step.Compile.TestRunner {
    const writer = b.addExecutable(.{
        .name = "test-runner-writer",
        .root_module = b.createModule(.{
            .root_source_file = b.path("scripts/test_runner.zig"),
            .target = b.graph.host,
            .optimize = .debug,
        }),
    });
    const run = b.addRunArtifact(writer);
    run.addFileArg(std.Build.LazyPath.zig_lib.path(b, "compiler/test_runner.zig"));
    return .{ .path = run.addOutputFileArg("test_runner.zig"), .mode = .server };
}

/// Makes the unit test binaries: always with LLVM (Zig's own x86_64
/// backend, the debug default on x86_64, ignores -ffuzz, so `--fuzz` would
/// run without coverage instrumentation), with the chosen test runner.
const Tests = struct {
    b: *std.Build,
    runner: ?std.Build.Step.Compile.TestRunner,

    fn run(t: Tests, options: std.Build.TestOptions) *std.Build.Step {
        var o = options;
        o.use_llvm = true;
        o.test_runner = t.runner;
        return &t.b.addRunArtifact(t.b.addTest(o)).step;
    }
};

/// What `zig build focus` tests: filters for the library's test binary,
/// and the other test binaries whose sources changed.
const Focus = struct {
    filters: []const []const u8 = &.{},
    ext: bool = false,
    exe: bool = false,
    slt: bool = false,
};

/// The .zig files under src/ that differ from HEAD (staged, unstaged or
/// untracked; deleted ones left out), as `zig build focus` tests them.
fn changedFiles(b: *std.Build) Focus {
    // The answer changes with every edit, so the configuration cannot be
    // cached (about 0.15 s more per zig build).
    b.graph.poisonCache();
    const root = b.root.toString(b.allocator) catch @panic("OOM");
    const status = git(b, &.{ "git", "-C", root, "status", "--porcelain", "--untracked-files=all", "--no-renames" }) orelse return .{};
    var focus: Focus = .{};
    var filters: std.ArrayList([]const u8) = .empty;
    var lines = std.mem.splitScalar(u8, status, '\n');
    while (lines.next()) |line| {
        // "XY path"; git trims the first line's leading space with the rest.
        const trimmed = std.mem.trimEnd(u8, line, "\r");
        if (trimmed.len < 4) continue;
        const code = trimmed[0..2];
        if (code[0] == 'D' or code[1] == 'D') continue;
        const path = std.mem.trimStart(u8, trimmed[2..], " ");
        if (!std.mem.startsWith(u8, path, "src/") or !std.mem.endsWith(u8, path, ".zig")) continue;
        const name = path["src/".len .. path.len - ".zig".len];
        if (std.mem.eql(u8, name, "main")) {
            focus.exe = true;
        } else if (std.mem.eql(u8, name, "slt") or std.mem.startsWith(u8, name, "slt/")) {
            focus.slt = true;
        } else if (std.mem.eql(u8, name, "extension") or std.mem.startsWith(u8, name, "extension/")) {
            focus.ext = true;
        } else {
            const dotted = b.allocator.dupe(u8, name) catch @panic("OOM");
            std.mem.replaceScalar(u8, dotted, '/', '.');
            filters.append(b.allocator, b.fmt("{s}.test.", .{dotted})) catch @panic("OOM");
        }
    }
    focus.filters = filters.items;
    return focus;
}

fn git(b: *std.Build, argv: []const []const u8) ?[]const u8 {
    return switch (b.runFallible(argv, .{ .stderr_behavior = .ignore })) {
        .success => |out| std.mem.trim(u8, out, " \t\r\n"),
        else => null,
    };
}

/// glibc targets link libc dynamically (no static glibc binaries).
fn linkLibc(target: std.Build.ResolvedTarget) ?bool {
    return if (target.result.isGnuLibC()) true else null;
}

/// The scratchdb-extension module for one target and mode.
fn extensionModule(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.lang.Optimize, ext_options: *std.Build.Step.Options) *std.Build.Module {
    const ext = b.createModule(.{
        .root_source_file = b.path("src/extension.zig"),
        .target = target,
        .optimize = optimize,
        .strip = optimize != .debug,
        .link_libc = linkLibc(target),
    });
    ext.addOptions("extension_options", ext_options);
    return ext;
}

/// The test extensions (design D6 of zig-extension-loading) as `.sdbx`
/// files in one directory.
fn addTestExtensions(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.lang.Optimize, ext_options: *std.Build.Step.Options) std.Build.LazyPath {
    const ext = extensionModule(b, target, optimize, ext_options);
    const other_ext = extensionModule(b, target, optimize, extensionOptions(b, "0.0.0-other"));
    const Library = struct { name: []const u8, source: []const u8, ext: ?*std.Build.Module };
    const libraries = [_]Library{
        .{ .name = "hello", .source = "hello.zig", .ext = ext },
        .{ .name = "hello_copy", .source = "hello.zig", .ext = ext },
        .{ .name = "hello_other_build", .source = "hello.zig", .ext = other_ext },
        .{ .name = "clash", .source = "clash.zig", .ext = ext },
        .{ .name = "failing_init", .source = "failing_init.zig", .ext = ext },
        .{ .name = "no_entry", .source = "no_entry.zig", .ext = null },
    };
    const dir = b.addWriteFiles();
    for (libraries) |l| {
        const module = b.createModule(.{
            .root_source_file = b.path(b.fmt("tests/extensions/{s}", .{l.source})),
            .target = target,
            .optimize = optimize,
            .strip = optimize != .debug,
            .link_libc = linkLibc(target),
        });
        if (l.ext) |e| module.addImport("scratchdb-extension", e);
        const lib = b.addLibrary(.{ .linkage = .dynamic, .name = l.name, .root_module = module });
        _ = dir.addCopyFile(lib.getEmittedBin(), b.fmt("{s}.sdbx", .{l.name}));
    }
    return dir.getDirectory();
}

const Scratchdb = struct {
    lib: *std.Build.Module,
    ext: *std.Build.Module,
    exe: *std.Build.Step.Compile,
};

/// The scratchdb library module and binary for one target and mode.
/// Release builds are stripped: a small binary is a product goal.
fn addScratchdb(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.lang.Optimize,
    options: *std.Build.Step.Options,
    ext_options: *std.Build.Step.Options,
) Scratchdb {
    const strip = optimize != .debug;
    const link_libc = linkLibc(target);
    const ext = extensionModule(b, target, optimize, ext_options);
    // TLS of `scratchdb serve` and the CLI client (change tls-serve): built
    // from the dependency's source as a module of our own, so it has the
    // strip setting of every other module. Used by `src/server/` only.
    const tls = b.createModule(.{
        .root_source_file = b.dependency("tls", .{}).path("src/root.zig"),
        .target = target,
        .optimize = optimize,
        .strip = strip,
        .link_libc = link_libc,
    });
    const lib = b.createModule(.{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
        .strip = strip,
        .link_libc = link_libc,
        .imports = &.{
            .{ .name = "scratchdb-extension", .module = ext },
            .{ .name = "tls", .module = tls },
        },
    });
    lib.addOptions("build_options", options);
    for (unit_fixtures) |name| {
        lib.addAnonymousImport(b.fmt("fixtures/{s}", .{name}), .{ .root_source_file = b.path(b.fmt("testdata/{s}", .{name})) });
    }
    const exe = b.addExecutable(.{
        .name = "scratchdb",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .strip = strip,
            .link_libc = link_libc,
            .imports = &.{.{ .name = "scratchdb", .module = lib }},
        }),
    });
    return .{ .lib = lib, .ext = ext, .exe = exe };
}
