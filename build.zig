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
    "people.parquet",
    "empty.parquet",
    "types.parquet",
    "events.parquet",
    "bad_utf8.parquet",
    "many_rows.parquet",
    "people_dictionary.parquet",
    "people_brotli.parquet",
    "people_uncompressed.parquet",
    "corrupt.parquet",
    "people_gzip.parquet",
    "people_zstd.parquet",
    "unknown_encoding.parquet",
    "encodings.parquet",
    "encodings_v2.parquet",
    "dictionary_fallback.parquet",
    "pruning.parquet",
    "evolve/2024.parquet",
    "evolve/2025.parquet",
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
    "parquet-testing/bad_data/ARROW-GH-41317.parquet",
    "parquet-testing/bad_data/ARROW-GH-41321.parquet",
    "parquet-testing/bad_data/ARROW-GH-43605.parquet",
    "parquet-testing/bad_data/ARROW-GH-45185.parquet",
    "parquet-testing/bad_data/ARROW-GH-47662.parquet",
    "parquet-testing/bad_data/ARROW-RS-GH-11261-FLBA-DICT.parquet",
    "parquet-testing/bad_data/ARROW-RS-GH-6229-DICTHEADER.parquet",
    "parquet-testing/bad_data/ARROW-RS-GH-6229-LEVELS.parquet",
    "parquet-testing/bad_data/PARQUET-1481.parquet",
};

/// Files `zig fmt` formats and checks.
const fmt_paths = [_][]const u8{ "build.zig", "build.zig.zon", "src" };

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // Engine constants fixed at build time (design D4 of zig-walking-skeleton).
    const batch_size = b.option(u16, "batch-size", "Rows per batch (default 2048)") orelse 2048;
    const options = b.addOptions();
    options.addOption(u16, "batch_size", batch_size);
    options.addOption([]const u8, "version", zon.version);

    // zig build / zig build run
    const native = addScratchdb(b, target, optimize, options);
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
    // LLVM always: Zig's own x86_64 backend (the debug default on x86_64)
    // ignores -ffuzz, so `--fuzz` would run without coverage instrumentation.
    const unit_step = b.step("unit", "Run unit tests only");
    unit_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = native.lib, .use_llvm = true })).step);
    unit_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = exe.root_module, .use_llvm = true })).step);
    unit_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = slt_exe.root_module, .use_llvm = true })).step);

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
    const usage_check = b.addRunArtifact(exe);
    usage_check.addArg("--no-such-flag");
    usage_check.addCheck(.{ .expect_stderr_match = "--no-such-flag" });
    usage_check.expectExitCode(2);
    unit_step.dependOn(&usage_check.step);

    // zig build slt [-- <path filter>]: SQL logic tests under tests/slt/.
    const slt_run = b.addRunArtifact(slt_exe);
    slt_run.setCwd(b.path("."));
    slt_run.addArg("tests/slt");
    slt_run.addPassthruArgs();
    const slt_step = b.step("slt", "Run SQL logic tests (tests/slt), optionally filtered by path after --");
    slt_step.dependOn(&slt_run.step);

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
    for (dist_targets) |triple| {
        const query = std.Target.Query.parse(.{ .arch_os_abi = triple }) catch
            std.debug.panic("invalid dist target '{s}'", .{triple});
        const dist_exe = addScratchdb(b, b.resolveTargetQuery(query), .small, options).exe;
        const install = b.addInstallArtifact(dist_exe, .{
            .dest_dir = .{ .override = .{ .custom = b.fmt("dist/{s}/bin", .{triple}) } },
        });
        dist_step.dependOn(&install.step);
    }

    // zig build compat: real clients against `scratchdb serve`; not in check.
    const compat = b.addSystemCommand(&.{ "bash", "scripts/compat.sh" });
    compat.step.dependOn(b.getInstallStep());
    b.step("compat", "Client compatibility tests over Flight SQL (needs uv, a JDK)").dependOn(&compat.step);

    // zig build fixtures: regenerate the Parquet fixtures in testdata/ (needs
    // uv; not in check, the generated files are committed).
    const fixtures = b.addSystemCommand(&.{ "uv", "run", "--quiet", "--script", "scripts/fixtures.py", "testdata" });
    fixtures.setCwd(b.path("."));
    b.step("fixtures", "Regenerate the Parquet test fixtures in testdata/ (needs uv)").dependOn(&fixtures.step);

    // zig build check: the full gate.
    const check = b.step("check", "Full gate: docs, fmt, tests, openspec validate");
    const docs = b.addSystemCommand(&.{ "bash", "scripts/check-docs.sh" });
    check.dependOn(&docs.step);
    check.dependOn(&b.addFmt(.{ .paths = &fmt_lazy, .check = true }).step);
    check.dependOn(test_step);
    const openspec = b.addSystemCommand(&.{ "openspec", "validate", "--all", "--strict", "--no-interactive" });
    check.dependOn(&openspec.step);
}

const Scratchdb = struct {
    lib: *std.Build.Module,
    exe: *std.Build.Step.Compile,
};

/// The scratchdb library module and binary for one target and mode.
/// Release builds are stripped: a small binary is a product goal.
fn addScratchdb(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.lang.Optimize,
    options: *std.Build.Step.Options,
) Scratchdb {
    const strip = optimize != .debug;
    // glibc targets link libc dynamically (no static glibc binaries).
    const link_libc: ?bool = if (target.result.isGnuLibC()) true else null;
    const lib = b.createModule(.{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
        .strip = strip,
        .link_libc = link_libc,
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
    return .{ .lib = lib, .exe = exe };
}
