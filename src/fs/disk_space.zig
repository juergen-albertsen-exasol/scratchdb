//! The free disk space of the file system holding an open file (design
//! D3 of temp-file-cap): what a percentage of `max_temp_directory_size`
//! is of. Linux: the `fstatfs` system call (no libc needed), with the
//! kernel's `struct statfs` of 64-bit targets; macOS: libc's `fstatfs`
//! with the 64-bit `struct statfs` of arm64. Other targets report
//! `error.Unsupported`.
const std = @import("std");
const builtin = @import("builtin");

pub const Error = error{ Unsupported, Failed };

/// The kernel's `struct statfs` on 64-bit Linux (`asm-generic/statfs.h`
/// with a 64-bit `__statfs_word`).
const LinuxStatfs = extern struct {
    f_type: i64,
    f_bsize: i64,
    f_blocks: u64,
    f_bfree: u64,
    f_bavail: u64,
    f_files: u64,
    f_ffree: u64,
    f_fsid: [2]i32,
    f_namelen: i64,
    f_frsize: i64,
    f_flags: i64,
    f_spare: [4]i64,
};

/// macOS's `struct statfs` with 64-bit inodes (`sys/mount.h`).
const DarwinStatfs = extern struct {
    f_bsize: u32,
    f_iosize: i32,
    f_blocks: u64,
    f_bfree: u64,
    f_bavail: u64,
    f_files: u64,
    f_ffree: u64,
    f_fsid: [2]i32,
    f_owner: u32,
    f_type: u32,
    f_flags: u32,
    f_fssubtype: u32,
    f_fstypename: [16]u8,
    f_mntonname: [1024]u8,
    f_mntfromname: [1024]u8,
    f_flags_ext: u32,
    f_reserved: [7]u32,
};

extern "c" fn fstatfs(fd: c_int, buf: *DarwinStatfs) c_int;

/// The bytes available to an unprivileged user on the file system of
/// `file`.
pub fn available(file: std.Io.File) Error!u64 {
    switch (builtin.os.tag) {
        .linux => {
            if (@sizeOf(usize) != 8) return error.Unsupported;
            var buf: LinuxStatfs = undefined;
            const rc = std.os.linux.syscall2(.fstatfs, @as(usize, @bitCast(@as(isize, file.handle))), @intFromPtr(&buf));
            if (std.os.linux.errno(rc) != .SUCCESS) return error.Failed;
            const size: u64 = @intCast(if (buf.f_frsize > 0) buf.f_frsize else @max(buf.f_bsize, 0));
            return std.math.mul(u64, buf.f_bavail, size) catch std.math.maxInt(u64);
        },
        .macos => {
            if (builtin.cpu.arch != .aarch64) return error.Unsupported;
            var buf: DarwinStatfs = undefined;
            if (fstatfs(file.handle, &buf) != 0) return error.Failed;
            return std.math.mul(u64, buf.f_bavail, buf.f_bsize) catch std.math.maxInt(u64);
        },
        else => return error.Unsupported,
    }
}

test "the free space of a file's file system" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const f = try tmp.dir.createFile(std.testing.io, "x", .{});
    defer f.close(std.testing.io);
    const free = available(f) catch |err| switch (err) {
        error.Unsupported => return error.SkipZigTest,
        else => return err,
    };
    // A machine that runs the tests has some free space, and less than
    // an exabyte.
    try std.testing.expect(free > 0 and free < 1 << 60);
}
