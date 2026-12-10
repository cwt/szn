const std = @import("std");
const testing = std.testing;
const c = std.c;
const socket_path = @import("../socket_path.zig");

pub const Error = error{
    OutOfMemory,
    NoSpaceLeft,
    BufferTooSmall,
    SocketNotFound,
    ConnectionRefused,
    Interrupted,
    WouldBlock,
    ConnectionTimedOut,
    Unexpected,
};

pub fn connectToServer() Error!i32 {
    var path_buf: [socket_path.MAX_PATH]u8 = undefined;
    const path = try socket_path.resolve(&path_buf);
    return connectToServerAt(path);
}

/// Connect to the server socket at an explicit path. ECONNREFUSED is
/// retried briefly (bug #600): a freshly forked daemon creates the socket
/// file at bind(), strictly before listen(), so a client racing startup
/// can connect to a bound-but-not-listening socket and be refused even
/// though the server is alive. Retrying only on ECONNREFUSED keeps the
/// genuinely-absent case (ENOENT → SocketNotFound) immediate.
pub fn connectToServerAt(path: [:0]const u8) Error!i32 {
    const c_usleep = struct {
        extern "c" fn usleep(usec: c_uint) c_int;
    }.usleep;

    var attempt: usize = 0;
    while (true) : (attempt += 1) {
        const sock_rc = c.socket(c.AF.UNIX, c.SOCK.STREAM, 0);
        const fd = try mapErr(sock_rc);

        var addr = std.mem.zeroes(c.sockaddr.un);
        addr.family = c.AF.UNIX;
        if (@hasField(c.sockaddr.un, "len")) {
            addr.len = @intCast(@offsetOf(c.sockaddr.un, "path") + path.len);
        }
        @memcpy(addr.path[0..path.len], path);

        const rc = c.connect(fd, @ptrCast(&addr), @sizeOf(c.sockaddr.un));
        if (rc == 0) {
            // Don't leak the server fd into anything the client spawns (bug #389).
            @import("../server/pty.zig").setCloexec(fd);
            return fd;
        }
        const conn_err = mapErr(rc) catch |e| e;
        _ = c.close(fd);
        if (conn_err == error.ConnectionRefused and attempt < 200) {
            _ = c_usleep(5000); // 5ms × 200 ≈ 1s startup grace window
            continue;
        }
        return conn_err;
    }
}

fn mapErr(rc: c_int) Error!i32 {
    if (rc >= 0) return rc;
    // std.c.errno reads _errno().* when rc == -1, giving the actual error.
    // std.posix.errno(rc) derives errno from -rc which is always 1 for -1.
    return switch (c.errno(rc)) {
        .CONNREFUSED => error.ConnectionRefused,
        .NOENT => error.SocketNotFound,
        .INTR => error.Interrupted,
        .AGAIN => error.WouldBlock,
        .TIMEDOUT => error.ConnectionTimedOut,
        else => error.Unexpected,
    };
}

test "mapErr reads actual errno, not derived from rc" {
    std.c._errno().* = @intCast(@intFromEnum(std.c.E.NOENT));
    try testing.expectEqual(error.SocketNotFound, mapErr(-1));

    std.c._errno().* = @intCast(@intFromEnum(std.c.E.CONNREFUSED));
    try testing.expectEqual(error.ConnectionRefused, mapErr(-1));

    std.c._errno().* = @intCast(@intFromEnum(std.c.E.INTR));
    try testing.expectEqual(error.Interrupted, mapErr(-1));
}

test "connectToServerAt returns SocketNotFound immediately for a missing socket — bug #600" {
    const path = "/tmp/szn-connect-missing-600.sock";
    _ = std.c.unlink(path);
    try testing.expectError(error.SocketNotFound, connectToServerAt(path));
}

test "connectToServerAt retries ECONNREFUSED during daemon startup — bug #600" {
    const path = "/tmp/szn-connect-retry-600.sock";
    _ = std.c.unlink(path);
    defer _ = std.c.unlink(path);

    // Bound but never listened: exactly the startup-race state. The retry
    // window (~1s) expires and ConnectionRefused surfaces, not a hang.
    const fd = std.c.socket(c.AF.UNIX, c.SOCK.STREAM, 0);
    if (fd < 0) return error.Unexpected;
    defer _ = c.close(fd);
    var addr = std.mem.zeroes(c.sockaddr.un);
    addr.family = c.AF.UNIX;
    if (@hasField(c.sockaddr.un, "len")) {
        addr.len = @intCast(@offsetOf(c.sockaddr.un, "path") + path.len);
    }
    @memcpy(addr.path[0..path.len], path);
    if (c.bind(fd, @ptrCast(&addr), @sizeOf(c.sockaddr.un)) != 0) return error.Unexpected;

    try testing.expectError(error.ConnectionRefused, connectToServerAt(path));
}

test "connectToServerAt succeeds when the daemon starts listening mid-window — bug #600" {
    var path_buf: [64]u8 = undefined;
    const path = try std.fmt.bufPrintSentinel(&path_buf, "/tmp/szn-connect-listen-{d}.sock", .{std.c.getpid()}, 0);
    _ = std.c.unlink(path.ptr);
    defer _ = std.c.unlink(path.ptr);

    // Bound but not yet listening — the startup-race state. A worker
    // listens ~100ms in; the retry loop must bridge the gap and connect.
    const listen_fd = std.c.socket(c.AF.UNIX, c.SOCK.STREAM, 0);
    if (listen_fd < 0) return error.Unexpected;
    defer _ = c.close(listen_fd);
    var addr = std.mem.zeroes(c.sockaddr.un);
    addr.family = c.AF.UNIX;
    if (@hasField(c.sockaddr.un, "len")) {
        addr.len = @intCast(@offsetOf(c.sockaddr.un, "path") + path.len);
    }
    @memcpy(addr.path[0..path.len], path);
    if (c.bind(listen_fd, @ptrCast(&addr), @sizeOf(c.sockaddr.un)) != 0) return error.Unexpected;

    const Worker = struct {
        fd: i32,
        fn run(w: @This()) void {
            const usleep = struct {
                extern "c" fn usleep(usec: c_uint) c_int;
            }.usleep;
            _ = usleep(100_000); // 100ms — inside the retry window
            _ = c.listen(w.fd, 128);
        }
    };
    var worker = try std.Thread.spawn(.{}, Worker.run, .{Worker{ .fd = listen_fd }});
    defer worker.join();

    const conn_fd = try connectToServerAt(path);
    defer _ = c.close(conn_fd);
    try testing.expect(conn_fd >= 0);
}

test "connectToServer fails gracefully when no server running" {
    // Unique nonexistent path (bug #581): the default path may be served
    // by a live daemon, which would make the connect succeed.
    var path_buf: [64]u8 = undefined;
    const path = try std.fmt.bufPrintSentinel(&path_buf, "/tmp/szn-connect-test-{d}.sock", .{std.c.getpid()}, 0);
    _ = std.c.unlink(path.ptr);
    const result = connectToServerAt(path);
    try testing.expect(result == error.SocketNotFound or
        result == error.ConnectionRefused or
        result == error.Unexpected);
}
