const std = @import("std");
const testing = std.testing;

pub const Error = error{
    OutOfMemory,
    NetworkDown,
    SystemResources,
    Unexpected,
};

pub const FdEntry = struct {
    fd: i32,
    events: i16,
    udata: ?*anyopaque,
};

pub const PollEvent = struct {
    fd: i32,
    revents: i16,
    udata: ?*anyopaque,
};

pub const Loop = struct {
    fds: std.ArrayList(FdEntry) = .empty,
    running: bool = true,
    event_buf: std.ArrayList(PollEvent) = .empty,
    pollfds: std.ArrayList(std.posix.pollfd) = .empty,
    /// Refcounted set of non-null udata values currently registered on any
    /// fd, keyed by @intFromPtr. Lets a stale pointer be validated without
    /// dereferencing it (bug #479; see isUdataRegistered).
    udata_counts: std.AutoHashMapUnmanaged(usize, u32) = .empty,

    pub fn init() Loop {
        return Loop{};
    }

    pub fn deinit(self: *Loop, allocator: std.mem.Allocator) void {
        self.fds.deinit(allocator);
        self.event_buf.deinit(allocator);
        self.pollfds.deinit(allocator);
        self.udata_counts.deinit(allocator);
    }

    fn trackUdata(self: *Loop, allocator: std.mem.Allocator, udata: ?*anyopaque) Error!void {
        const key = @intFromPtr(udata orelse return);
        const gop = try self.udata_counts.getOrPut(allocator, key);
        if (!gop.found_existing) gop.value_ptr.* = 0;
        gop.value_ptr.* +|= 1;
    }

    fn untrackUdata(self: *Loop, udata: ?*anyopaque) void {
        const key = @intFromPtr(udata orelse return);
        if (self.udata_counts.getPtr(key)) |count| {
            if (count.* > 0) count.* -= 1;
            if (count.* == 0) _ = self.udata_counts.remove(key);
        }
    }

    /// True when this pointer value is registered as some fd's udata right
    /// now. Dereference-free: safe to call with a pointer into freed memory.
    pub fn isUdataRegistered(self: *Loop, udata: usize) bool {
        return self.udata_counts.contains(udata);
    }

    pub fn addFd(self: *Loop, allocator: std.mem.Allocator, fd: i32, events: i16, udata: ?*anyopaque) Error!void {
        for (self.fds.items) |*f| {
            if (f.fd == fd) {
                if (f.udata != udata) {
                    try self.trackUdata(allocator, udata);
                    self.untrackUdata(f.udata);
                }
                f.* = FdEntry{ .fd = fd, .events = events, .udata = udata };
                return;
            }
        }
        try self.trackUdata(allocator, udata);
        errdefer self.untrackUdata(udata);
        try self.fds.append(allocator, FdEntry{
            .fd = fd,
            .events = events,
            .udata = udata,
        });
    }

    pub fn removeFd(self: *Loop, fd: i32) void {
        for (self.fds.items, 0..) |f, i| {
            if (f.fd == fd) {
                self.untrackUdata(f.udata);
                _ = self.fds.swapRemove(i);
                return;
            }
        }
    }

    /// Remove `fd` only if its current registration still carries `udata`.
    /// Poll events are snapshots: by the time a stale event is dispatched,
    /// the fd number may have been recycled for a different owner, and
    /// removing by number alone would evict the new owner's live
    /// registration (bug #582, regression of #400). Returns true if removed.
    pub fn removeFdForUdata(self: *Loop, fd: i32, udata: ?*anyopaque) bool {
        for (self.fds.items, 0..) |f, i| {
            if (f.fd == fd) {
                if (f.udata != udata) return false;
                self.untrackUdata(f.udata);
                _ = self.fds.swapRemove(i);
                return true;
            }
        }
        return false;
    }

    /// True when fd is currently registered in the loop.
    pub fn hasFd(self: *Loop, fd: i32) bool {
        for (self.fds.items) |f| {
            if (f.fd == fd) return true;
        }
        return false;
    }

    /// Add event bits to an already-watched fd without touching udata.
    pub fn addFdEvents(self: *Loop, fd: i32, events: i16) void {
        for (self.fds.items) |*f| {
            if (f.fd == fd) {
                f.events |= events;
                return;
            }
        }
    }

    /// Remove event bits from a watched fd, leaving other bits intact.
    pub fn removeFdEvents(self: *Loop, fd: i32, events: i16) void {
        for (self.fds.items) |*f| {
            if (f.fd == fd) {
                f.events &= ~events;
                return;
            }
        }
    }

    pub fn pollOnce(self: *Loop, allocator: std.mem.Allocator, timeout: i32) Error![]PollEvent {
        // Return the owned (empty) event buffer, never a stack temporary
        // whose address would escape (bug #471).
        if (self.fds.items.len == 0) {
            self.event_buf.clearRetainingCapacity();
            return self.event_buf.items;
        }

        const pollfd_count = self.fds.items.len;
        try self.pollfds.resize(allocator, pollfd_count);

        for (self.fds.items, 0..) |f, i| {
            self.pollfds.items[i] = std.posix.pollfd{
                .fd = f.fd,
                .events = f.events,
                .revents = 0,
            };
        }

        const ready = try std.posix.poll(self.pollfds.items[0..pollfd_count], timeout);
        if (ready == 0) {
            self.event_buf.clearRetainingCapacity();
            return self.event_buf.items;
        }

        self.event_buf.clearRetainingCapacity();
        try self.event_buf.ensureTotalCapacity(allocator, pollfd_count);

        for (self.pollfds.items[0..pollfd_count], 0..) |pfd, i| {
            if (pfd.revents != 0) {
                self.event_buf.appendAssumeCapacity(.{
                    .fd = pfd.fd,
                    .revents = pfd.revents,
                    .udata = self.fds.items[i].udata,
                });
            }
        }

        return self.event_buf.items;
    }

    pub fn stop(self: *Loop) void {
        self.running = false;
    }
};

test "loop init" {
    var loop = Loop.init();
    defer loop.deinit(testing.allocator);
    try testing.expect(loop.running);
}

test "loop handles more than 64 fds without stack overflow" {
    var pipes: std.ArrayList([2]i32) = .empty;
    defer pipes.deinit(testing.allocator);

    var loop = Loop.init();
    defer {
        for (pipes.items) |p| {
            _ = std.c.close(p[0]);
            _ = std.c.close(p[1]);
        }
        loop.deinit(testing.allocator);
    }

    try pipes.ensureTotalCapacity(testing.allocator, 100);
    for (0..100) |i| {
        var p: [2]i32 = undefined;
        if (std.c.pipe(&p) < 0) return error.Unexpected;
        pipes.appendAssumeCapacity(p);
        try loop.addFd(testing.allocator, p[0], @as(i16, @intCast(std.posix.POLL.IN)), @ptrFromInt(i));
    }

    const events = try loop.pollOnce(testing.allocator, 0);
    try testing.expectEqual(@as(usize, 0), events.len);
}

test "addFd updates existing fd events and udata — bug #132" {
    var loop = Loop.init();
    defer loop.deinit(testing.allocator);

    try loop.addFd(testing.allocator, 42, @as(i16, @intCast(std.posix.POLL.IN)), @as(?*anyopaque, @ptrFromInt(@as(usize, 1))));
    try testing.expectEqual(@as(usize, 1), loop.fds.items.len);
    try testing.expectEqual(@as(i32, 42), loop.fds.items[0].fd);

    // Re-add same fd with different events and udata
    try loop.addFd(testing.allocator, 42, @as(i16, @intCast(std.posix.POLL.OUT)), @as(?*anyopaque, @ptrFromInt(@as(usize, 2))));
    try testing.expectEqual(@as(usize, 1), loop.fds.items.len); // no duplicate
    try testing.expectEqual(@as(i16, @intCast(std.posix.POLL.OUT)), loop.fds.items[0].events);
    try testing.expectEqual(@as(?*anyopaque, @ptrFromInt(@as(usize, 2))), loop.fds.items[0].udata);
}

test "addFdEvents / removeFdEvents toggle bits without dropping others — bug #260" {
    var loop = Loop.init();
    defer loop.deinit(testing.allocator);

    try loop.addFd(testing.allocator, 7, @as(i16, @intCast(std.posix.POLL.IN)), null);
    try testing.expectEqual(@as(i16, @intCast(std.posix.POLL.IN)), loop.fds.items[0].events);

    loop.addFdEvents(7, std.posix.POLL.OUT);
    try testing.expectEqual(
        @as(i16, @intCast(std.posix.POLL.IN | std.posix.POLL.OUT)),
        loop.fds.items[0].events,
    );

    // Removing a bit not present is a no-op.
    loop.removeFdEvents(7, std.posix.POLL.HUP);
    try testing.expectEqual(
        @as(i16, @intCast(std.posix.POLL.IN | std.posix.POLL.OUT)),
        loop.fds.items[0].events,
    );

    loop.removeFdEvents(7, std.posix.POLL.OUT);
    try testing.expectEqual(@as(i16, @intCast(std.posix.POLL.IN)), loop.fds.items[0].events);
}

test "pollOnce on an empty loop returns a stable empty slice — bug #471" {
    var loop = Loop.init();
    defer loop.deinit(testing.allocator);
    const e1 = try loop.pollOnce(testing.allocator, 0);
    const e2 = try loop.pollOnce(testing.allocator, 0);
    try testing.expectEqual(@as(usize, 0), e1.len);
    try testing.expectEqual(@as(usize, 0), e2.len);
    // Owned backing, not a stack temporary: stable across calls.
    try testing.expect(e1.ptr == e2.ptr);
}

test "pollOnce reports POLLNVAL for a closed registered fd — bug #364" {
    var pipes: [2]i32 = undefined;
    if (std.c.pipe(&pipes) != 0) return error.Unexpected;
    defer _ = std.c.close(pipes[0]);

    var loop = Loop.init();
    defer loop.deinit(testing.allocator);
    try loop.addFd(testing.allocator, pipes[0], @as(i16, @intCast(std.posix.POLL.IN)), null);

    // Close the watched end without removing it from the loop.
    _ = std.c.close(pipes[0]);

    const events = try loop.pollOnce(testing.allocator, 0);
    try testing.expect(events.len == 1);
    try testing.expect((events[0].revents & @as(i16, @intCast(std.posix.POLL.NVAL))) != 0);
}

test "udata registry validates pointers without dereferencing — bug #479" {
    var loop = Loop.init();
    defer loop.deinit(testing.allocator);

    const p1: usize = @intFromPtr(@as(*anyopaque, @ptrFromInt(0x1000)));
    const p2: usize = @intFromPtr(@as(*anyopaque, @ptrFromInt(0x2000)));

    try loop.addFd(testing.allocator, 1, @as(i16, @intCast(std.posix.POLL.IN)), @ptrFromInt(p1));
    try testing.expect(loop.isUdataRegistered(p1));
    try testing.expect(!loop.isUdataRegistered(p2));

    // Re-adding the same fd with the same udata must not double-count.
    try loop.addFd(testing.allocator, 1, @as(i16, @intCast(std.posix.POLL.IN)), @ptrFromInt(p1));
    loop.removeFd(1);
    try testing.expect(!loop.isUdataRegistered(p1));

    // Re-adding the same fd with a new udata retires the old one.
    try loop.addFd(testing.allocator, 1, @as(i16, @intCast(std.posix.POLL.IN)), @ptrFromInt(p1));
    try loop.addFd(testing.allocator, 1, @as(i16, @intCast(std.posix.POLL.IN)), @ptrFromInt(p2));
    try testing.expect(!loop.isUdataRegistered(p1));
    try testing.expect(loop.isUdataRegistered(p2));

    // Two fds sharing one udata: registered until the last one goes.
    try loop.addFd(testing.allocator, 2, @as(i16, @intCast(std.posix.POLL.IN)), @ptrFromInt(p1));
    loop.removeFd(1);
    try testing.expect(!loop.isUdataRegistered(p2));
    try testing.expect(loop.isUdataRegistered(p1));
    loop.removeFd(2);
    try testing.expect(!loop.isUdataRegistered(p1));
    try testing.expectEqual(@as(u32, 0), loop.udata_counts.count());
}

test "removeFdForUdata does not evict a recycled fd's new owner — bug #582" {
    var loop = Loop.init();
    defer loop.deinit(testing.allocator);

    const old_owner: usize = 0x1000;
    const new_owner: usize = 0x2000;

    // fd 9 currently belongs to the NEW owner (recycled after the snapshot).
    try loop.addFd(testing.allocator, 9, @as(i16, @intCast(std.posix.POLL.IN)), @ptrFromInt(new_owner));
    // A stale snapshot event for the OLD owner must not evict it.
    try testing.expect(!loop.removeFdForUdata(9, @ptrFromInt(old_owner)));
    try testing.expect(loop.hasFd(9));
    try testing.expect(loop.isUdataRegistered(new_owner));
    // The matching owner can still remove it.
    try testing.expect(loop.removeFdForUdata(9, @ptrFromInt(new_owner)));
    try testing.expect(!loop.hasFd(9));
    // Unknown fd is a no-op.
    try testing.expect(!loop.removeFdForUdata(9, @ptrFromInt(new_owner)));
}
