const std = @import("std");
const c = std.c;
const compat = @import("../compat.zig");

pub const Error = error{
    GetAttrFailed,
    SetRawFailed,
};

const VMIN: u6 = switch (@import("builtin").os.tag) {
    .linux => 6,
    .macos, .ios => 16,
    // FreeBSD uses the traditional BSD termios layout: VMIN 16, VTIME 17
    // (sys/_termios.h). Indices 4 and 5 are VWERASE and VKILL, so the old
    // mapping wrote the wrong control characters and left raw reads able to
    // block (bug #527).
    .freebsd => 16,
    else => 6,
};
const VTIME: u6 = switch (@import("builtin").os.tag) {
    .linux => 5,
    .macos, .ios => 17,
    .freebsd => 17,
    else => 5,
};

pub const RawTerminal = struct {
    fd: i32,
    original: std.posix.termios = undefined,

    pub fn init(fd: i32) Error!RawTerminal {
        // compat, not std.posix: with link_libc, posix.tc* resolve to the
        // real glibc functions, but Zig's linux.termios is 44 bytes
        // (NCCS=19) while glibc's is 60 (NCCS=32), so glibc writes 16 bytes
        // past the buffer and smashes the stack. compat issues raw ioctls.
        const original = compat.tcgetattr(fd) catch return error.GetAttrFailed;
        return RawTerminal{ .fd = fd, .original = original };
    }

    pub fn deinit(self: *RawTerminal) void {
        // TCSANOW, not FLUSH: discarding pending output on restore could eat
        // the tail of whatever was on screen when szn exits (bug #389).
        compat.tcsetattr(self.fd, .NOW, self.original) catch {};
    }

    pub fn setRaw(self: *RawTerminal) Error!void {
        var raw = self.original;
        raw.iflag = .{ .BRKINT = false };
        raw.lflag = .{};
        raw.oflag = .{};
        // cfmakeraw parity rules: 8-bit chars, no parity checking. Without
        // this, a terminal configured for 7-bit/parity mangles UTF-8 input
        // in raw mode (bug #389). CSIZE is an enum on every platform.
        raw.cflag.CSIZE = .CS8;
        raw.cflag.PARENB = false;
        raw.cc[VMIN] = 1;
        raw.cc[VTIME] = 0;
        compat.tcsetattr(self.fd, .NOW, raw) catch return error.SetRawFailed;
    }
};

const testing = @import("std").testing;

test "VMIN and VTIME match the target platform" {
    switch (@import("builtin").os.tag) {
        .linux => {
            try testing.expectEqual(@as(u6, 6), VMIN);
            try testing.expectEqual(@as(u6, 5), VTIME);
        },
        .macos, .ios => {
            try testing.expectEqual(@as(u6, 16), VMIN);
            try testing.expectEqual(@as(u6, 17), VTIME);
        },
        .freebsd => {
            try testing.expectEqual(@as(u6, 16), VMIN);
            try testing.expectEqual(@as(u6, 17), VTIME);
        },
        else => {},
    }
}

test "RawTerminal.setRaw/deinit are analyzable on the native target — bug #389 follow-up" {
    // The exe build path references these but tests never did; Zig's lazy
    // analysis let a platform-specific field error (CS8 vs CSIZE enum)
    // reach `zig build -Doptimize=ReleaseFast` unnoticed. Referencing them
    // here forces full semantic analysis during `zig build test`.
    const fns = .{ &RawTerminal.setRaw, &RawTerminal.deinit };
    _ = fns;
}
