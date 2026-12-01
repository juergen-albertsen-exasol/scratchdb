//! Build graph for scratchdb: the `scratchdb` library module (src/root.zig),
//! the single `scratchdb` binary (src/main.zig), and every project task as a
//! `zig build` step (`zig build -l` lists them).
const std = @import("std");

/// Release targets built by `zig build dist` and checked by `zig build check`.
const dist_targets = [_][]const u8{
    "x86_64-linux-musl",
    "aarch64-linux-musl",
    "x86_64-macos",
    "aarch64-macos",
    "x86_64-windows",
};

/// Files `zig fmt` formats and checks.
const fmt_paths = [_][]const u8{ "build.zig", "build.zig.zon", "src" };

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // zig build / zig build run
    const native = addScratchdb(b, target, optimize);
    const exe = native.exe;
    b.installArtifact(exe);

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    run_cmd.addPassthruArgs();
    b.step("run", "Run scratchdb with arguments after --").dependOn(&run_cmd.step);

    // zig build test
    const test_step = b.step("test", "Run all tests");
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = native.lib })).step);
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = exe.root_module })).step);

    // zig build fmt
    var fmt_lazy: [fmt_paths.len]std.Build.LazyPath = undefined;
    for (fmt_paths, &fmt_lazy) |path, *lazy| lazy.* = b.path(path);
    b.step("fmt", "Format the code").dependOn(&b.addFmt(.{ .paths = &fmt_lazy }).step);

    // zig build dist: size-optimized release builds for every target.
    const dist_step = b.step("dist", "Release builds for every target into zig-out/dist/<target>/");
    for (dist_targets) |triple| {
        const query = std.Target.Query.parse(.{ .arch_os_abi = triple }) catch
            std.debug.panic("invalid dist target '{s}'", .{triple});
        const dist_exe = addScratchdb(b, b.resolveTargetQuery(query), .small).exe;
        const install = b.addInstallArtifact(dist_exe, .{
            .dest_dir = .{ .override = .{ .custom = b.fmt("dist/{s}/bin", .{triple}) } },
        });
        dist_step.dependOn(&install.step);
    }

    // zig build compat: real clients against `scratchdb serve`; not in check.
    const compat = b.addSystemCommand(&.{ "bash", "scripts/compat.sh" });
    compat.step.dependOn(b.getInstallStep());
    b.step("compat", "Client compatibility tests over Flight SQL (needs uv, a JDK)").dependOn(&compat.step);

    // zig build check: the full gate.
    const check = b.step("check", "Full gate: docs, fmt, tests, every dist target, openspec validate");
    const docs = b.addSystemCommand(&.{ "bash", "scripts/check-docs.sh" });
    check.dependOn(&docs.step);
    check.dependOn(&b.addFmt(.{ .paths = &fmt_lazy, .check = true }).step);
    check.dependOn(test_step);
    check.dependOn(dist_step);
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
) Scratchdb {
    const strip = optimize != .debug;
    const lib = b.createModule(.{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
        .strip = strip,
    });
    const exe = b.addExecutable(.{
        .name = "scratchdb",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .strip = strip,
            .imports = &.{.{ .name = "scratchdb", .module = lib }},
        }),
    });
    return .{ .lib = lib, .exe = exe };
}
