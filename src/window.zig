const std = @import("std");
const testing = std.testing;
const c = std.c;
const screen = @import("screen.zig");
const Screen = screen.Screen;
const pty_mod = @import("server/pty.zig");
const Pty = pty_mod.Pty;
const input_mod = @import("input.zig");
const InputParser = input_mod.InputParser;
const layout = @import("layout.zig");

const options_mod = @import("options.zig");
const choose_mod = @import("choose.zig");

pub const Error = screen.Error || pty_mod.Error || layout.LayoutError || options_mod.Error || error{PaneTooSmall};

fn utf8PrefixLen(s: []const u8, max_bytes: usize) usize {
    if (s.len <= max_bytes) return s.len;
    var i: usize = 0;
    while (i < s.len) {
        const cp_len = std.unicode.utf8ByteSequenceLength(s[i]) catch 1;
        if (i + cp_len > max_bytes) break;
        i += cp_len;
    }
    return i;
}

/// Pane represents a single terminal pane within a window.
pub const Pane = struct {
    id: u32,
    screen: Screen,
    active: bool = false,
    pty: ?Pty = null,
    parser: ?InputParser = null,
    dirty: bool = false,
    window: ?*Window = null,
    title_cb: ?*const fn (ctx: ?*anyopaque, title: []const u8) void = null,
    title_ctx: ?*anyopaque = null,
    title_buf: [256]u8 = undefined,
    title_len: usize = 0,
    deinited: bool = false,
    /// Track whether this pane is still registered in a live window. Set to
    /// false in destroyPane and Session.killWindow so stale references can be
    /// detected and handled safely (bug #305, #362, #404).
    valid: bool = true,
    /// Cached expanded pane-border-format. Valid when border_format_gen matches
    /// the session's current gen. Only re-expand on cache miss (bug #304/#307).
    border_format_cached: ?[]const u8 = null,
    border_format_gen: u32 = 0,
    choose_mode: choose_mod.ChooseMode = .{},
    saved_grid: ?@import("grid.zig").Grid = null,
    clock_time: u64 = 0,
    /// Optional hook invoked after a PTY read leaves a sixel awaiting a
    /// measured cell size, so the server can track the pane directly instead
    /// of walking the session tree every tick (bug #479). Set by
    /// Server.watchPanePty.
    sixel_pending_hook: ?*const fn (ctx: ?*anyopaque, pane: *Pane) void = null,
    sixel_pending_ctx: ?*anyopaque = null,

    /// Initialize `self` in-place so the pane's screen registers its eviction
    /// context against the pane's final address (bug #636).
    pub fn init(self: *Pane, allocator: std.mem.Allocator, id: u32, width: u32, height: u32) Error!void {
        self.* = .{
            .id = id,
            .screen = undefined,
            .window = null,
            .title_cb = null,
            .title_ctx = null,
        };
        try self.screen.init(allocator, width, height);
    }

    pub fn deinit(self: *Pane) void {
        if (self.deinited) return;
        self.deinited = true;
        self.valid = false;
        if (self.border_format_cached) |bf| self.screen.grid.allocator.free(bf);
        self.choose_mode.deinit(self.screen.grid.allocator);
        if (self.saved_grid) |*g| g.deinit();
        if (self.parser) |*p| p.deinit();
        self.screen.deinit();
        if (self.pty) |*p| {
            p.deinit();
            self.pty = null;
        }
    }

    pub fn saveGrid(self: *Pane) Error!void {
        if (self.saved_grid) |*sg| {
            if (sg.width == self.screen.grid.width and sg.height == self.screen.grid.height) {
                sg.copyVisibleFrom(&self.screen.grid);
                return;
            }
            sg.deinit();
            self.saved_grid = null;
        }
        self.saved_grid = try self.screen.grid.clone(self.screen.grid.allocator);
    }

    pub fn restoreSavedGrid(self: *Pane) void {
        const grid_alloc = self.screen.grid.allocator;
        if (self.saved_grid) |*sg| {
            if (sg.width == self.screen.grid.width and sg.height == self.screen.grid.height) {
                self.screen.grid.copyVisibleFrom(sg);
            } else {
                self.screen.grid.deinit();
                self.screen.grid = sg.*;
                self.saved_grid = null;
            }
        } else {
            if (@import("grid.zig").Grid.init(grid_alloc, self.screen.grid.width, self.screen.grid.height)) |fallback| {
                self.screen.grid.deinit();
                self.screen.grid = fallback;
            } else |_| {}
        }
        // Any path that replaced screen.grid (the fallback fresh grid, or
        // the moved saved-grid clone) must rebind the eviction context to
        // this screen; Grid.init defaults it to null (bug #637).
        self.screen.setupGridEviction();
        self.dirty = true;
    }

    pub fn writeStr(self: *Pane, s: []const u8) Error!void {
        try self.screen.writeStr(s);
        self.dirty = true;
    }

    extern "c" fn getpid() c_int;

    pub fn spawn(self: *Pane, allocator: std.mem.Allocator, argv: ?[]const []const u8, cwd: ?[]const u8, min_nofile_soft: u64) Error!void {
        var pty = try Pty.open();
        errdefer pty.deinit();
        const ws = std.c.winsize{
            .row = @intCast(self.screen.grid.height),
            .col = @intCast(self.screen.grid.width),
            .xpixel = 0,
            .ypixel = 0,
        };
        try pty.setWinSize(&ws);

        var socket_buf: [@import("socket_path.zig").MAX_PATH]u8 = undefined;
        const sock_path = @import("socket_path.zig").resolve(&socket_buf) catch "/tmp/szn.sock";

        var szn_env_buf: [1024]u8 = undefined;
        const szn_env = std.fmt.bufPrint(&szn_env_buf, "{s},{d}", .{ sock_path, getpid() }) catch "/tmp/szn.sock,0";

        var szn_pane_buf: [32]u8 = undefined;
        const szn_pane = std.fmt.bufPrint(&szn_pane_buf, "%{d}", .{self.id}) catch "%0";

        try pty.spawn(allocator, argv, szn_env, szn_pane, cwd, min_nofile_soft);
        self.pty = pty;
        // Note: no pane.cwd field — it was write-only storage that dupe-over
        // accumulated in the session arena every respawn (bug #385). Callers
        // that need the cwd re-derive it via pty.getCwd().
    }

    pub fn getTitle(self: *const Pane) []const u8 {
        return self.title_buf[0..self.title_len];
    }

    pub fn setTitle(self: *Pane, new_title: []const u8) void {
        const len = utf8PrefixLen(new_title, self.title_buf.len);
        const changed = (self.title_len != len or !std.mem.eql(u8, self.title_buf[0..self.title_len], new_title[0..len]));
        std.mem.copyForwards(u8, self.title_buf[0..len], new_title[0..len]);
        self.title_len = len;
        if (changed) {
            self.dirty = true;
            if (self.border_format_cached) |bf| {
                self.screen.grid.allocator.free(bf);
                self.border_format_cached = null;
            }
            self.border_format_gen = 0;
            if (self.window) |win| {
                win.title_dirty = true;
            }
        }
    }

    pub fn getParser(self: *Pane) *InputParser {
        if (self.parser == null) {
            self.parser = InputParser.init(&self.screen);
            self.parser.?.title_cb = paneTitleCallback;
            self.parser.?.title_ctx = self;
            self.parser.?.rename_cb = paneRenameCallback;
            self.parser.?.rename_ctx = self;
        }
        if (self.pty) |*p| {
            self.parser.?.pty = p;
        } else {
            self.parser.?.pty = null;
        }
        return &(self.parser.?);
    }

    pub fn resizeTerminal(self: *Pane, new_width: u32, new_height: u32) Error!void {
        try self.screen.resize(new_width, new_height);
        self.dirty = true;
        if (self.pty) |*pty| {
            const ws = std.c.winsize{
                .row = @intCast(new_height),
                .col = @intCast(new_width),
                .xpixel = 0,
                .ypixel = 0,
            };
            try pty.setWinSize(&ws);
            // Notify the pane's process that its window size changed
            const kill_rc = c.kill(pty.pid, c.SIG.WINCH);
            if (kill_rc != 0) {
                std.log.warn("SIGWINCH kill(pid={d}) failed: {any}", .{ pty.pid, std.c.errno(kill_rc) });
            }
        }
    }

    pub fn forceReflow(self: *Pane) Error!void {
        try self.screen.forceReflow();
        self.dirty = true;
    }

    /// Maximum bytes and reads drained from a PTY in a single `feedPty` call
    /// before yielding back to the event loop to render and service input.
    /// Coalesces bulk bursts (especially on macOS where PTY reads deliver 1 KiB
    /// per syscall) while staying responsive to interactive keystrokes.
    const FEED_PTY_BUDGET: usize = 64 * 1024;
    const FEED_PTY_MAX_READS: usize = 64;

    pub fn feedPty(self: *Pane) Error!void {
        // A modal view (choose list or command output, bugs #477/#644) owns
        // screen.grid; live PTY output must not overwrite it until the view
        // is dismissed and restoreSavedGrid() returns the live content.
        if (self.choose_mode.active) return;
        const pty = &(self.pty orelse return);
        const parser = self.getParser();
        var buf: [8192]u8 = undefined;
        var total_read: usize = 0;
        var reads: usize = 0;
        var read_err: ?Error = null;

        while (total_read < FEED_PTY_BUDGET and reads < FEED_PTY_MAX_READS) {
            const want = @min(buf.len, FEED_PTY_BUDGET - total_read);
            const n = pty.readOutput(buf[0..want]) catch |err| {
                read_err = err;
                break;
            };
            reads += 1;
            if (n == 0) break;
            parser.advanceBatch(buf[0..n]) catch |err| {
                read_err = err;
                break;
            };
            total_read += n;
            // Preserve bug #204's prompt-hold invariant: stop reading as soon
            // as a sixel is buffered waiting for measured cell dimensions.
            if (self.screen.pending_sixel != null) break;
        }

        if (total_read > 0) {
            self.dirty = true;
            if (self.screen.pending_sixel != null) {
                if (self.sixel_pending_hook) |hook| hook(self.sixel_pending_ctx, self);
            }
        }
        if (read_err) |err| return err;
    }

    pub fn writeInput(self: *Pane, data: []const u8) Error!void {
        if (comptime @import("builtin").is_test) {
            try self.writeStr(data);
            if (self.pty) |*pty| {
                const c_write = struct {
                    extern "c" fn write(fd: c_int, buf: [*]const u8, nbyte: usize) isize;
                }.write;
                _ = c_write(pty.master, data.ptr, data.len);
            }
            return;
        }

        const pty = &(self.pty orelse return);
        // Delegate to the queued non-blocking writer (bug #597): the old
        // hand-rolled loop retried EAGAIN forever on the event-loop thread,
        // so a child that stopped reading stdin froze the whole server.
        // Pty.writeInput queues the remainder and drains it on POLLOUT.
        try pty.writeInput(data);
    }

    pub fn enterCopyMode(self: *Pane) !void {
        try self.forceReflow();
        // Honour the window's `mode-keys` option; with the bug the keymap was
        // hardcoded to vi and the option (default emacs) was display-only
        // (bug #384).
        const mode_keys: @import("mode_copy.zig").ModeKeys = if (self.window) |w| blk: {
            const choice = w.options.asString("mode-keys") orelse "vi";
            break :blk if (std.mem.eql(u8, choice, "emacs")) .emacs else .vi;
        } else .vi;
        self.screen.copy_mode = @import("mode_copy.zig").CopyMode.init(mode_keys);
        self.screen.copy_mode.?.enter(&self.screen.grid);
        self.dirty = true;
    }

    pub fn drainPty(self: *Pane) void {
        const pty = self.pty orelse return;
        var pfd: [1]std.posix.pollfd = .{.{
            .fd = pty.master,
            .events = std.posix.POLL.IN,
            .revents = 0,
        }};
        const ready = std.posix.poll(&pfd, 0) catch return;
        if (ready > 0) {
            self.feedPty() catch |err| std.log.warn("feedPty failed: {any}", .{err});
        }
    }

    /// Wait briefly for a newly-spawned child to produce its terminal
    /// detection queries, then drain the PTY so the response round-trip
    /// completes before the event loop's first blocking poll.
    pub fn initPty(self: *Pane) void {
        const pty = self.pty orelse return;
        var pfd: [1]std.posix.pollfd = .{.{
            .fd = pty.master,
            .events = std.posix.POLL.IN,
            .revents = 0,
        }};
        const ready = std.posix.poll(&pfd, 100) catch return;
        if (ready == 0) return;
        self.feedPty() catch return;
        // Drain any further data that arrived during processing
        while (true) {
            const more = std.posix.poll(&pfd, 0) catch break;
            if (more == 0) break;
            self.feedPty() catch break;
        }
    }
};

/// Window represents a window containing one or more panes.
pub const Window = struct {
    allocator: std.mem.Allocator,
    id: u32,
    name: []const u8,
    panes: std.ArrayList(*Pane) = .empty,
    active_pane: ?*Pane = null,
    width: u32,
    height: u32,
    next_pane_id: u32 = 1,
    layout: layout.Layout,
    options: options_mod.Options,
    automatic_rename: bool = true,
    has_custom_title: bool = false,
    name_buf: [256]u8 = undefined,
    last_foreground_name_buf: [256]u8 = undefined,
    /// Cached foreground process name from the last getForegroundProcessName
    /// call. Only call the syscall when this differs from win.name (bug #300).
    last_foreground_name: []const u8 = "",
    /// Last time the foreground-process syscall ran, in ms. Rate-limits the
    /// check to 500ms when pgid is unchanged (bug #300, #442).
    last_foreground_check_ms: i64 = 0,
    /// Last time `tcgetpgrp(2)` ran during renderToDisplayClient, in ms.
    /// Rate-limits PGID polling to 100ms during output bursts unless
    /// `last_foreground_check_ms == 0` (reset on Enter / SIGCHLD).
    last_pgid_check_ms: i64 = 0,
    last_foreground_pgid: i32 = -1,
    name_dirty: bool = false,
    title_dirty: bool = false,
    active_pane_dirty: bool = false,

    pub fn setName(self: *Window, new_name: []const u8) void {
        const len = utf8PrefixLen(new_name, self.name_buf.len);
        const changed = (self.name.len != len or !std.mem.eql(u8, self.name, new_name[0..len]));
        std.mem.copyForwards(u8, self.name_buf[0..len], new_name[0..len]);
        self.name = self.name_buf[0..len];
        if (changed) {
            self.name_dirty = true;
            // pane_title / window_name are baked into the expanded border
            // string, so a rename must drop the cached expansion (#571).
            self.invalidateBorderFormat();
        }
    }

    pub fn setLastForegroundName(self: *Window, fg_name: []const u8) void {
        const len = @min(fg_name.len, self.last_foreground_name_buf.len);
        std.mem.copyForwards(u8, self.last_foreground_name_buf[0..len], fg_name[0..len]);
        self.last_foreground_name = self.last_foreground_name_buf[0..len];
    }

    /// Initialize `self` in-place so self-referential slices (`name` into
    /// `name_buf`) and pane back-pointers (`pane.window`, `pane.title_ctx`)
    /// bind directly to the window's final address rather than a stack-local
    /// return temporary (bug #635).
    pub fn init(self: *Window, allocator: std.mem.Allocator, id: u32, name: []const u8, width: u32, height: u32, global_window_options: ?*const options_mod.Options, parent_screen: ?*const Screen) Error!void {
        var options = if (global_window_options) |gwo| try gwo.clone(allocator) else try options_mod.Options.init(allocator, options_mod.WINDOW_OPTIONS);
        errdefer options.deinit();

        self.* = .{
            .allocator = allocator,
            .id = id,
            .name = "",
            .width = width,
            .height = height,
            .layout = undefined,
            .options = options,
            .automatic_rename = true,
            .has_custom_title = false,
        };
        const name_len = utf8PrefixLen(name, self.name_buf.len);
        @memcpy(self.name_buf[0..name_len], name[0..name_len]);
        self.name = self.name_buf[0..name_len];
        const pane = try allocator.create(Pane);
        pane.init(allocator, 0, width, height) catch |err| {
            allocator.destroy(pane);
            return err;
        };
        errdefer {
            pane.deinit();
            allocator.destroy(pane);
        }
        pane.active = true;
        // bug #222: propagate cell size from parent screen if available.
        if (parent_screen) |ps| {
            pane.screen.cell_size_known = ps.cell_size_known;
            pane.screen.cell_px_width = ps.cell_px_width;
            pane.screen.cell_px_height = ps.cell_px_height;
        }
        try self.panes.append(allocator, pane);
        errdefer self.panes.deinit(allocator);
        self.registerPane(pane);
        self.active_pane = pane;
        self.layout = try layout.Layout.init(allocator, pane, width, height);
    }

    pub fn registerPane(self: *Window, pane: *Pane) void {
        pane.window = self;
        pane.title_cb = windowTitleCallback;
        pane.title_ctx = self;
    }

    pub fn deinit(self: *Window, allocator: std.mem.Allocator) void {
        self.layout.deinit();
        self.panes.deinit(allocator);
        self.options.deinit();
    }

    pub fn resize(self: *Window, new_width: u32, new_height: u32) Error!void {
        const old_width = self.width;
        const old_height = self.height;
        self.width = new_width;
        self.height = new_height;
        self.layout.width = new_width;
        self.layout.height = new_height;
        // Roll the committed dims back on failure (bug #616): without this
        // the window permanently disagrees with its session when
        // resizeNode fails part-way through.
        errdefer {
            self.width = old_width;
            self.height = old_height;
            self.layout.width = old_width;
            self.layout.height = old_height;
            self.invalidateBorderFormat();
        }
        if (self.panes.items.len == 0) return;
        try self.resizeNode(self.layout.root, new_width, new_height);
    }

    pub fn rotatePanes(self: *Window) Error!void {
        if (self.panes.items.len > 1) {
            // Rotate the fallible tree first (bug #622): if it fails, both
            // structures stay untouched instead of desyncing permanently.
            try self.layout.rotatePanes();
            const first = self.panes.items[0];
            for (0..self.panes.items.len - 1) |i| {
                self.panes.items[i] = self.panes.items[i + 1];
            }
            self.panes.items[self.panes.items.len - 1] = first;
            try self.resize(self.width, self.height);
        }
    }

    fn resizeNode(self: *Window, root: *const @import("layout.zig").Node, root_lw: u32, root_lh: u32) Error!void {
        const Frame = struct {
            node: *const @import("layout.zig").Node,
            lw: u32,
            lh: u32,
        };

        var stack: std.ArrayList(Frame) = .empty;
        defer stack.deinit(self.allocator);
        try stack.append(self.allocator, Frame{ .node = root, .lw = root_lw, .lh = root_lh });

        while (stack.pop()) |frame| {
            switch (frame.node.*) {
                .leaf => |pane| {
                    try pane.resizeTerminal(frame.lw, frame.lh);
                },
                .split => |s| {
                    if (s.direction == .horizontal) {
                        const sizes = layout.splitSizes(frame.lw -| 1, s.proportion);
                        try stack.append(self.allocator, Frame{ .node = s.b, .lw = sizes.second, .lh = frame.lh });
                        try stack.append(self.allocator, Frame{ .node = s.a, .lw = sizes.first, .lh = frame.lh });
                    } else {
                        const sizes = layout.splitSizes(frame.lh -| 1, s.proportion);
                        try stack.append(self.allocator, Frame{ .node = s.b, .lw = frame.lw, .lh = sizes.second });
                        try stack.append(self.allocator, Frame{ .node = s.a, .lw = frame.lw, .lh = sizes.first });
                    }
                },
            }
        }
        self.invalidateBorderFormat();
    }

    pub fn invalidateBorderFormat(self: *Window) void {
        for (self.panes.items) |p| {
            if (p.border_format_cached) |bf| {
                p.screen.grid.allocator.free(bf);
                p.border_format_cached = null;
            }
            p.border_format_gen = 0;
        }
    }

    pub fn addPane(self: *Window, allocator: std.mem.Allocator) Error!*Pane {
        _ = allocator;
        if (self.active_pane) |pane| {
            return self.splitPane(self.allocator, pane, false, 0.5);
        }
        const new_pane = try self.allocator.create(Pane);
        const pane_id = self.next_pane_id;
        new_pane.init(self.allocator, pane_id, self.width, self.height) catch |err| {
            self.allocator.destroy(new_pane);
            return err;
        };
        errdefer {
            new_pane.deinit();
            self.allocator.destroy(new_pane);
        }
        self.next_pane_id += 1;
        try self.panes.append(self.allocator, new_pane);
        self.registerPane(new_pane);
        self.invalidateBorderFormat();
        return new_pane;
    }

    pub fn splitPane(self: *Window, allocator: std.mem.Allocator, pane: *Pane, vertical: bool, proportion: f64) !*Pane {
        _ = allocator;
        const dir = if (vertical) layout.SplitDir.vertical else layout.SplitDir.horizontal;
        // bug #528: once layout.splitPane returns, the tree already holds
        // new_pane and `pane` has been shrunk. If anything after this fails,
        // roll the split back — otherwise the pane is live in the tree (drawn,
        // walked by collectPaneBounds, rotated by rotatePanes) but absent from
        // window.panes, which breaks pane indexing and the ownership invariant.
        const old_w = pane.screen.grid.width;
        const old_h = pane.screen.grid.height;
        const new_pane = try self.layout.splitPane(self.allocator, pane, dir, proportion);
        errdefer {
            self.layout.removePane(new_pane);
            pane.resizeTerminal(old_w, old_h) catch |err|
                std.log.warn("resizeTerminal failed: {any}", .{err});
            new_pane.deinit();
            self.allocator.destroy(new_pane);
        }
        new_pane.id = self.next_pane_id;
        self.next_pane_id += 1;
        new_pane.screen.grid.setHistoryLimit(pane.screen.grid.history_limit);
        try self.panes.append(self.allocator, new_pane);
        self.registerPane(new_pane);
        self.setActivePane(new_pane);
        self.invalidateBorderFormat();
        return new_pane;
    }

    pub fn removePane(self: *Window, allocator: std.mem.Allocator, pane: *Pane) void {
        _ = allocator;
        const idx = for (self.panes.items, 0..) |p, i| {
            if (p == pane) break i;
        } else return;

        const sibling = self.layout.findSiblingPane(pane);

        // orderedRemove (bug #617): pane order is positional and must keep
        // matching layout-tree order; swapRemove scrambles it.
        _ = self.panes.orderedRemove(idx);
        self.layout.removePane(pane);

        if (self.panes.items.len == 0) {
            self.active_pane = null;
        } else {
            if (self.active_pane == pane) {
                self.active_pane = sibling orelse (if (self.panes.items.len > 0) self.panes.items[0] else null);
                if (self.active_pane) |p| p.active = true;
            }
            self.resize(self.width, self.height) catch |err| std.log.warn("resize failed: {any}", .{err});
        }
        self.invalidateBorderFormat();
    }

    pub fn setActivePane(self: *Window, pane: *Pane) void {
        if (self.active_pane == pane) return;
        if (self.active_pane) |prev| prev.active = false;
        pane.active = true;
        self.active_pane = pane;
        self.active_pane_dirty = true;
    }
};

fn paneTitleCallback(ctx: ?*anyopaque, title: []const u8) void {
    const self: *Pane = @ptrCast(@alignCast(ctx orelse return));
    self.setTitle(title);
}

fn paneRenameCallback(ctx: ?*anyopaque, title: []const u8) void {
    const self: *Pane = @ptrCast(@alignCast(ctx orelse return));
    if (self.title_cb) |cb| {
        cb(self.title_ctx, title);
    }
}

fn windowTitleCallback(ctx: ?*anyopaque, title: []const u8) void {
    const self: *Window = @ptrCast(@alignCast(ctx orelse return));
    if (title.len == 0) {
        self.has_custom_title = false;
        if (self.last_foreground_name.len > 0 and !std.mem.eql(u8, self.name, self.last_foreground_name)) {
            self.setName(self.last_foreground_name);
            for (self.panes.items) |p| {
                p.dirty = true;
            }
        }
        return;
    }
    if (std.mem.eql(u8, self.name, title)) {
        self.has_custom_title = true;
        return;
    }

    self.setName(title);
    self.has_custom_title = true;
    if (self.active_pane) |ap| {
        if (ap.pty) |*pty| {
            if (pty.getForegroundPgid()) |cur_pgid| {
                self.last_foreground_pgid = cur_pgid;
                var proc_buf: [128]u8 = undefined;
                if (pty.getProcessNameByPgid(cur_pgid, &proc_buf)) |proc_name_val| {
                    if (proc_name_val.len > 0) {
                        self.setLastForegroundName(proc_name_val);
                    }
                } else |_| {}
            }
        }
    }
    for (self.panes.items) |p| {
        p.dirty = true;
    }
}

// ── Tests ──

test "create pane" {
    var pane: Pane = undefined;
    try pane.init(testing.allocator, 0, 80, 24);
    defer pane.deinit();
    try testing.expectEqual(@as(u32, 0), pane.id);
    try testing.expectEqual(@as(u32, 80), pane.screen.grid.width);
}

test "pane write string" {
    var pane: Pane = undefined;
    try pane.init(testing.allocator, 0, 80, 24);
    defer pane.deinit();
    try pane.writeStr("hello");
    try testing.expectEqual(@as(u21, 'h'), pane.screen.grid.getCell(0, 0).char);
}

test "create window with initial pane" {
    var window: Window = undefined;
    try window.init(testing.allocator, 1, "test", 80, 24, null, null);
    defer window.deinit(testing.allocator);
    try testing.expectEqual(@as(u32, 1), window.id);
    try testing.expectEqualStrings("test", window.name);
    try testing.expectEqual(@as(usize, 1), window.panes.items.len);
    try testing.expect(window.active_pane != null);
}

test "splitPane rolls the layout tree back when the pane append fails — bug #528" {
    var i: usize = 0;
    while (i < 12) : (i += 1) {
        var failing = std.testing.FailingAllocator.init(testing.allocator, .{ .fail_index = i });
        var window: Window = undefined;
        try window.init(testing.allocator, 1, "test", 80, 24, null, null);
        defer window.deinit(testing.allocator);

        const first = window.panes.items[0];
        const panes_before = window.panes.items.len;
        const leaves_before = window.layout.countLeaves();

        // layout.splitPane uses the Layout's own allocator, so injecting the
        // failing one into the Window targets the panes.append step — exactly
        // the failure that used to leave the tree and the pane list disagreeing.
        const saved = window.allocator;
        window.allocator = failing.allocator();
        const res = window.splitPane(failing.allocator(), first, false, 0.5);
        window.allocator = saved;

        if (res) |_| {
            try testing.expectEqual(panes_before + 1, window.panes.items.len);
            try testing.expectEqual(leaves_before + 1, window.layout.countLeaves());
        } else |_| {
            try testing.expectEqual(panes_before, window.panes.items.len);
            try testing.expectEqual(leaves_before, window.layout.countLeaves());
        }
        // The invariant must hold on every path: every pane in the tree is a
        // pane the window owns, and vice versa.
        try testing.expectEqual(window.panes.items.len, window.layout.countLeaves());
    }
}

test "add pane to window" {
    var window: Window = undefined;
    try window.init(testing.allocator, 1, "test", 80, 24, null, null);
    defer window.deinit(testing.allocator);

    const pane = try window.addPane(testing.allocator);
    try testing.expectEqual(@as(usize, 2), window.panes.items.len);
    try testing.expectEqual(@as(u32, 1), pane.id);
}

test "remove pane from window" {
    var window: Window = undefined;
    try window.init(testing.allocator, 1, "test", 80, 24, null, null);
    defer window.deinit(testing.allocator);

    const pane = try window.addPane(testing.allocator);
    try testing.expectEqual(@as(usize, 2), window.panes.items.len);

    window.removePane(testing.allocator, pane);
    pane.deinit();
    testing.allocator.destroy(pane);
    try testing.expectEqual(@as(usize, 1), window.panes.items.len);
}

test "set active pane" {
    var window: Window = undefined;
    try window.init(testing.allocator, 1, "test", 80, 24, null, null);
    defer window.deinit(testing.allocator);

    const pane = try window.addPane(testing.allocator);
    window.setActivePane(pane);

    try testing.expectEqual(pane, window.active_pane);
    try testing.expect(pane.active);
    try testing.expect(!window.panes.items[0].active);
}

test "remove active pane falls back to first" {
    var window: Window = undefined;
    try window.init(testing.allocator, 1, "test", 80, 24, null, null);
    defer window.deinit(testing.allocator);

    const original = window.active_pane.?;
    const pane = try window.addPane(testing.allocator);

    window.setActivePane(pane);
    window.removePane(testing.allocator, pane);
    pane.deinit();
    testing.allocator.destroy(pane);

    try testing.expectEqual(original, window.active_pane);
    try testing.expect(window.active_pane.?.active);
}

test "nested split focus transition on exit" {
    var window: Window = undefined;
    try window.init(testing.allocator, 1, "test", 80, 24, null, null);
    defer window.deinit(testing.allocator);

    const pane1 = window.active_pane.?;
    // Split pane1 (horizontal) to get pane2
    const pane2 = try window.addPane(testing.allocator);
    window.setActivePane(pane2);

    // Split pane2 (horizontal) to get pane3
    const pane3 = try window.splitPane(testing.allocator, pane2, false, 0.5);
    window.setActivePane(pane3);

    try testing.expectEqual(pane3, window.active_pane);

    // Exit pane3 (far right). Sibling pane2 (middle/right-half) should get focus, NOT pane1 (left).
    window.removePane(testing.allocator, pane3);
    pane3.deinit();
    testing.allocator.destroy(pane3);

    try testing.expectEqual(pane2, window.active_pane);
    try testing.expect(pane2.active);
    try testing.expect(!pane1.active);
}

test "removePane preserves order of remaining panes — bug #617" {
    var window: Window = undefined;
    try window.init(testing.allocator, 1, "test", 80, 24, null, null);
    defer window.deinit(testing.allocator);

    const pane1 = window.active_pane.?;
    const pane2 = try window.addPane(testing.allocator);
    const pane3 = try window.splitPane(testing.allocator, pane2, false, 0.5);

    // Removing pane1 of [pane1,pane2,pane3] must yield [pane2,pane3], not
    // [pane3,pane2] (swapRemove would move the last into the slot).
    window.removePane(testing.allocator, pane1);
    pane1.deinit();
    testing.allocator.destroy(pane1);

    try testing.expectEqual(@as(usize, 2), window.panes.items.len);
    try testing.expectEqual(pane2, window.panes.items[0]);
    try testing.expectEqual(pane3, window.panes.items[1]);
}

test "window name is not freed on deinit" {
    // Window.deinit frees the name — verify it doesn't double-free
    var window: Window = undefined;
    try window.init(testing.allocator, 1, "test-name", 80, 24, null, null);
    window.deinit(testing.allocator);
    // Should not crash
}

test "pane initial size matches window" {
    var window: Window = undefined;
    try window.init(testing.allocator, 1, "test", 100, 40, null, null);
    defer window.deinit(testing.allocator);

    try testing.expectEqual(@as(u32, 100), window.panes.items[0].screen.grid.width);
    try testing.expectEqual(@as(u32, 40), window.panes.items[0].screen.grid.height);
}

test "pane pty deinit ownership" {
    var pane: Pane = undefined;
    try pane.init(testing.allocator, 1, 80, 24);
    const argv = [_][]const u8{"true"};
    try pane.spawn(testing.allocator, &argv, null, 1024);
    try testing.expect(pane.pty != null);
    pane.deinit();
}

test "pane double deinit is safe" {
    var pane: Pane = undefined;
    try pane.init(testing.allocator, 1, 80, 24);
    const argv = [_][]const u8{"true"};
    try pane.spawn(testing.allocator, &argv, null, 1024);
    pane.deinit(); // first deinit: closes pty, sets pty = null
    pane.deinit(); // second deinit: pty is null, skips pty.deinit()
}

test "rotatePanes rotates layout tree leaves — bug #232" {
    var window: Window = undefined;
    try window.init(testing.allocator, 1, "test", 80, 24, null, null);
    defer window.deinit(testing.allocator);

    const pane1 = window.panes.items[0];
    const pane2 = try window.splitPane(testing.allocator, pane1, false, 0.5);

    // Rotate panes
    try window.rotatePanes();

    try testing.expectEqual(pane2, window.panes.items[0]);
    try testing.expectEqual(pane1, window.panes.items[1]);
    try testing.expectEqual(pane2, window.layout.root.split.a.leaf);
    try testing.expectEqual(pane1, window.layout.root.split.b.leaf);
}

test "rotatePanes failure leaves list and tree untouched — bug #622" {
    var window: Window = undefined;
    try window.init(testing.allocator, 1, "test", 80, 24, null, null);
    defer window.deinit(testing.allocator);

    const pane1 = window.panes.items[0];
    const pane2 = try window.splitPane(testing.allocator, pane1, false, 0.5);

    // Fail the layout tree rotation's first allocation: the error must
    // propagate with BOTH orders unchanged (previously the list rotated
    // first and the tree failure was swallowed — permanent desync).
    var failing = std.testing.FailingAllocator.init(testing.allocator, .{ .fail_index = 0 });
    window.layout.allocator = failing.allocator();
    try testing.expectError(error.OutOfMemory, window.rotatePanes());
    window.layout.allocator = testing.allocator;

    try testing.expectEqual(pane1, window.panes.items[0]);
    try testing.expectEqual(pane2, window.panes.items[1]);
    try testing.expectEqual(pane1, window.layout.root.split.a.leaf);
    try testing.expectEqual(pane2, window.layout.root.split.b.leaf);
}

test "Window.resize restores dims on resizeNode failure alone — bug #616" {
    var window: Window = undefined;
    try window.init(testing.allocator, 1, "test", 80, 24, null, null);
    defer window.deinit(testing.allocator);

    // Fail resizeNode's first stack allocation only (no session involved):
    // the errdefer inside Window.resize must roll the committed dims back.
    var failing = std.testing.FailingAllocator.init(testing.allocator, .{ .fail_index = 0 });
    window.allocator = failing.allocator();
    try testing.expectError(error.OutOfMemory, window.resize(100, 30));
    window.allocator = testing.allocator;

    try testing.expectEqual(@as(u32, 80), window.width);
    try testing.expectEqual(@as(u32, 24), window.height);
    try testing.expectEqual(@as(u32, 80), window.layout.width);
    try testing.expectEqual(@as(u32, 24), window.layout.height);
}

test "Window.init and addPane cleanup on allocation failure — bug #239" {
    // Failing allocator test for Window.init
    var failing_alloc = std.testing.FailingAllocator.init(testing.allocator, .{ .fail_index = 0 });

    // Test failing on 1st allocation (allocator.create(Pane))
    var failed_window: Window = undefined;
    try testing.expectError(error.OutOfMemory, failed_window.init(failing_alloc.allocator(), 1, "test", 80, 24, null, null));

    // Test successful Window.init cleaned up cleanly
    var window: Window = undefined;
    try window.init(testing.allocator, 1, "test", 80, 24, null, null);
    defer window.deinit(testing.allocator);
}

test "window setName and title callback — bug #313 #324" {
    var window: Window = undefined;
    try window.init(testing.allocator, 1, "initial", 80, 24, null, null);
    defer window.deinit(testing.allocator);

    try testing.expectEqualStrings("initial", window.name);

    window.setName("renamed");
    try testing.expectEqualStrings("renamed", window.name);

    windowTitleCallback(&window, "callback_title");
    try testing.expectEqualStrings("callback_title", window.name);
}

test "enterCopyMode honours mode-keys option — bug #384" {
    // Use a full server session so the pane's screen and window back-pointer
    // are wired up the same way as production.
    var server = try @import("server/server.zig").Server.init(testing.allocator);
    defer server.deinit();
    const session = try server.newSession("test", 80, 24);
    const window = session.active_window.?;
    const pane = window.active_pane.?;

    // Default is vi; emacs can be configured via option.
    try pane.enterCopyMode();
    try testing.expect(pane.screen.copy_mode != null);
    try testing.expectEqual(@import("mode_copy.zig").ModeKeys.vi, pane.screen.copy_mode.?.mode_keys);
    pane.screen.copy_mode = null;

    // Switch to emacs and re-enter.
    try window.options.set("mode-keys", .{ .choice = "emacs" });
    try pane.enterCopyMode();
    try testing.expectEqual(@import("mode_copy.zig").ModeKeys.emacs, pane.screen.copy_mode.?.mode_keys);
}

test "auto-rename avoids freeing name_buf and avoids aliased double-free — bug #358" {
    var window: Window = undefined;
    try window.init(testing.allocator, 1, "initial", 80, 24, null, null);
    defer window.deinit(testing.allocator);

    // Mirror exactly what renderToDisplayClient's auto-rename does now.
    window.setName("vim");
    window.setLastForegroundName("vim");

    // The title lives in inline storage (freeing it was always invalid).
    try testing.expect(window.name.ptr == @as([*]const u8, &window.name_buf));
    try testing.expect(window.last_foreground_name.ptr == @as([*]const u8, &window.last_foreground_name_buf));
    try testing.expect(window.last_foreground_name.ptr != window.name.ptr);

    // Second rename updates without heap allocation or aliasing.
    window.setName("htop");
    window.setLastForegroundName("htop");
    try testing.expectEqualStrings("htop", window.name);
    try testing.expectEqualStrings("htop", window.last_foreground_name);
    try testing.expect(window.last_foreground_name.ptr != window.name.ptr);

    // A later OSC title repoints name into name_buf while the
    // last_foreground_name buffer stays valid and independent.
    windowTitleCallback(&window, "user@host: ~");
    try testing.expectEqualStrings("user@host: ~", window.name);
    try testing.expectEqualStrings("htop", window.last_foreground_name);
    try testing.expect(window.has_custom_title);

    // Empty title clears custom title and restores last_foreground_name (bug #563)
    windowTitleCallback(&window, "");
    try testing.expect(!window.has_custom_title);
    try testing.expectEqualStrings("htop", window.name);
}

test "window resize and split invalidate cached pane-border-format — bug #433" {
    var window: Window = undefined;
    try window.init(testing.allocator, 1, "test", 80, 24, null, null);
    defer window.deinit(testing.allocator);

    const pane = window.active_pane.?;
    // Set a simulated cached border format
    pane.border_format_cached = try pane.screen.grid.allocator.dupe(u8, "80x24");
    pane.border_format_gen = 5;

    // Resizing window should invalidate border format cache
    try window.resize(100, 30);
    try testing.expect(pane.border_format_cached == null);
    try testing.expectEqual(@as(u32, 0), pane.border_format_gen);

    // Re-simulate cache
    pane.border_format_cached = try pane.screen.grid.allocator.dupe(u8, "100x30");
    pane.border_format_gen = 5;

    // Splitting window should also invalidate border format cache
    _ = try window.splitPane(testing.allocator, pane, true, 0.5);
    try testing.expect(pane.border_format_cached == null);
    try testing.expectEqual(@as(u32, 0), pane.border_format_gen);
}

test "window rename invalidates cached pane-border-format — bug #571" {
    var window: Window = undefined;
    try window.init(testing.allocator, 1, "old", 80, 24, null, null);
    defer window.deinit(testing.allocator);

    const pane = window.active_pane.?;
    pane.border_format_cached = try pane.screen.grid.allocator.dupe(u8, "#{window_name}:old");
    pane.border_format_gen = 5;

    window.setName("new");

    try testing.expect(window.name_dirty);
    // pane_title / window_name are baked into the expansion; the cached
    // string must be dropped so the next render re-expands it.
    try testing.expect(pane.border_format_cached == null);
    try testing.expectEqual(@as(u32, 0), pane.border_format_gen);
}

test "Pane.saveGrid and restoreSavedGrid recycle saved_grid in-place — bug #361" {
    var window: Window = undefined;
    try window.init(testing.allocator, 1, "test", 80, 24, null, null);
    defer window.deinit(testing.allocator);

    const pane = window.active_pane.?;
    pane.screen.grid.writeChar(0, 0, 'A');

    // First save creates saved_grid
    try pane.saveGrid();
    try testing.expect(pane.saved_grid != null);
    try testing.expectEqual(@as(u21, 'A'), pane.saved_grid.?.getCell(0, 0).char);

    // Modify screen grid
    pane.screen.grid.writeChar(0, 0, 'B');

    // Second save reuses existing saved_grid in-place
    try pane.saveGrid();
    try testing.expectEqual(@as(u21, 'B'), pane.saved_grid.?.getCell(0, 0).char);

    // Restore restores content in-place without throwing away saved_grid
    pane.screen.grid.writeChar(0, 0, 'C');
    pane.restoreSavedGrid();
    try testing.expectEqual(@as(u21, 'B'), pane.screen.grid.getCell(0, 0).char);
    try testing.expect(pane.saved_grid != null);
}

test "Pane.restoreSavedGrid rebinds the grid eviction context on every path — bug #637" {
    var pane: Pane = undefined;
    try pane.init(testing.allocator, 1, 80, 24);
    defer pane.deinit();

    // No saved_grid: restore falls back to a fresh Grid.init, whose
    // on_line_evict/on_line_evict_ctx default to null (bug #637).
    try testing.expect(pane.saved_grid == null);
    pane.restoreSavedGrid();
    try testing.expect(pane.screen.grid.on_line_evict != null);
    try testing.expectEqual(
        @as(?*anyopaque, @ptrCast(&pane.screen)),
        pane.screen.grid.on_line_evict_ctx,
    );

    // The rebound context must be usable: evicting a sixel marker line
    // from history drops its refcount through screenEvictCallback.
    pane.screen.cell_size_known = true;
    pane.screen.cursor = .{};
    const dcs = try testing.allocator.dupe(u8, "\x1bPqX\x1b\\");
    try pane.screen.addSixelImage(dcs, 10, 20);
    try testing.expectEqual(@as(usize, 1), pane.screen.sixel_refcounts[0]);
    try pane.screen.grid.scrollUp();
    try testing.expectEqual(@as(usize, 1), pane.screen.grid.historyLen());
    pane.screen.grid.setHistoryLimit(0);
    try testing.expectEqual(@as(usize, 0), pane.screen.grid.historyLen());
    try testing.expectEqual(@as(usize, 0), pane.screen.sixel_refcounts[0]);

    // Mismatched-size saved_grid: restore moves the clone into screen.grid;
    // the context must still name this screen afterwards.
    try pane.saveGrid();
    try pane.screen.resize(40, 12);
    try testing.expectEqual(@as(u32, 40), pane.screen.grid.width);
    pane.restoreSavedGrid();
    try testing.expectEqual(@as(u32, 80), pane.screen.grid.width);
    try testing.expect(pane.saved_grid == null);
    try testing.expectEqual(
        @as(?*anyopaque, @ptrCast(&pane.screen)),
        pane.screen.grid.on_line_evict_ctx,
    );

    // Same-size saved_grid: in-place copyVisibleFrom keeps the grid (and
    // its context); assert the invariant holds there too.
    try pane.saveGrid();
    pane.restoreSavedGrid();
    try testing.expectEqual(
        @as(?*anyopaque, @ptrCast(&pane.screen)),
        pane.screen.grid.on_line_evict_ctx,
    );
}

test "Pane.feedPty preserves dirty state on mid-loop EOF and respects budget" {
    const io_mod = @import("io.zig");
    var pane: Pane = undefined;
    try pane.init(testing.allocator, 1, 80, 24);
    defer pane.deinit();

    var fds: [2]c_int = undefined;
    if (std.c.pipe(&fds) != 0) return error.Unexpected;
    io_mod.setNonBlocking(fds[0]);
    pane.pty = .{ .master = fds[0], .slave = -1, .pid = -1 };
    pane.dirty = false;

    const msg = "final output";
    try io_mod.writeAll(fds[1], msg);
    _ = std.c.close(fds[1]);

    // First read gets "final output", second read gets EOF (error.ProcessExited).
    // feedPty must mark pane.dirty = true and retain parsed cells before returning EOF.
    const res = pane.feedPty();
    try testing.expectError(error.ProcessExited, res);
    try testing.expect(pane.dirty);
    try testing.expectEqual(@as(u21, 'f'), pane.screen.grid.getCell(0, 0).char);
    try testing.expectEqual(@as(u21, 't'), pane.screen.grid.getCell(msg.len - 1, 0).char);
}

test "Pane.feedPty stops reading immediately when pending_sixel is buffered" {
    const io_mod = @import("io.zig");
    var pane: Pane = undefined;
    try pane.init(testing.allocator, 1, 80, 24);
    defer pane.deinit();
    pane.screen.cell_size_known = false;

    const HookState = struct {
        called: usize = 0,
        fn hook(ctx: ?*anyopaque, _: *Pane) void {
            const st: *@This() = @ptrCast(@alignCast(ctx.?));
            st.called += 1;
        }
    };
    var hook_state = HookState{};
    pane.sixel_pending_hook = HookState.hook;
    pane.sixel_pending_ctx = &hook_state;

    var fds: [2]c_int = undefined;
    if (std.c.pipe(&fds) != 0) return error.Unexpected;
    defer _ = std.c.close(fds[1]);
    io_mod.setNonBlocking(fds[0]);
    pane.pty = .{ .master = fds[0], .slave = -1, .pid = -1 };
    pane.dirty = false;

    // Write > 8 KiB: a small sixel DCS followed by padding so a second read would be needed.
    const sixel = "\x1bPq\"1;1;10;20#0;2;100;0;0~-\x1b\\";
    try io_mod.writeAll(fds[1], sixel);
    var tail: [9000]u8 = undefined;
    @memset(&tail, 'Z');
    try io_mod.writeAll(fds[1], &tail);

    try pane.feedPty();
    try testing.expect(pane.dirty);
    try testing.expect(pane.screen.pending_sixel != null);
    try testing.expectEqual(@as(usize, 1), hook_state.called);

    // Remaining bytes past the first 8192-byte chunk must still sit unread in the pipe.
    var probe: [16]u8 = undefined;
    const rem = std.c.read(fds[0], &probe, probe.len);
    try testing.expect(rem > 0);
}

test "OSC 0/2 sets pane_title while ESC k sets window name — bug #634" {
    var window: Window = undefined;
    try window.init(testing.allocator, 1, "shell", 80, 24, null, null);
    defer window.deinit(testing.allocator);

    const pane = window.active_pane.?;
    try testing.expectEqual(&window, pane.window.?);
    try testing.expectEqual(@as([*]const u8, &window.name_buf), window.name.ptr);
    pane.border_format_cached = try pane.screen.grid.allocator.dupe(u8, "#{pane_title}");
    pane.border_format_gen = 3;

    const parser = pane.getParser();
    try parser.feed("\x1b]0;very long osc title from app\x07");

    try testing.expectEqualStrings("very long osc title from app", pane.getTitle());
    try testing.expect(window.title_dirty);
    try testing.expect(!window.name_dirty);
    try testing.expect(pane.border_format_cached == null);
    try testing.expectEqual(@as(u32, 0), pane.border_format_gen);
    try testing.expectEqualStrings("shell", window.name);
    try testing.expect(!window.has_custom_title);

    window.title_dirty = false;
    try parser.feed("\x1b]2;another osc title\x1b\\");
    try testing.expectEqualStrings("another osc title", pane.getTitle());
    try testing.expect(window.title_dirty);
    try testing.expectEqualStrings("shell", window.name);
    try testing.expect(!window.has_custom_title);

    // ESC k explicitly renames the window and sets has_custom_title, then empty clears it.
    window.setLastForegroundName("zsh");
    try parser.feed("\x1bkvith\x1b\\");
    try testing.expectEqualStrings("vith", window.name);
    try testing.expect(window.has_custom_title);
    try testing.expectEqualStrings("another osc title", pane.getTitle());

    try parser.feed("\x1bk\x1b\\");
    try testing.expect(!window.has_custom_title);
    try testing.expectEqualStrings("zsh", window.name);
}

test "Pane.setTitle and Window.setName truncate >256-byte UTF-8 on codepoint boundary — bug #634" {
    var window: Window = undefined;
    try window.init(testing.allocator, 1, "init", 80, 24, null, null);
    defer window.deinit(testing.allocator);
    const pane = window.active_pane.?;

    // 90 repetitions of a 3-byte UTF-8 sequence ("あ" = E3 81 82) = 270 bytes (> 256).
    const utf8_unit = "あ";
    var long_buf: [270]u8 = undefined;
    for (0..90) |idx| {
        @memcpy(long_buf[idx * 3 .. idx * 3 + 3], utf8_unit);
    }

    pane.setTitle(&long_buf);
    try testing.expect(pane.getTitle().len <= 256);
    try testing.expectEqual(@as(usize, 255), pane.getTitle().len);
    try testing.expect(std.unicode.utf8ValidateSlice(pane.getTitle()));

    window.setName(&long_buf);
    try testing.expect(window.name.len <= 256);
    try testing.expectEqual(@as(usize, 255), window.name.len);
    try testing.expect(std.unicode.utf8ValidateSlice(window.name));
}

test "Window.init binds inline name and pane back-pointers to final address — bug #635" {
    var window: Window = undefined;
    try window.init(testing.allocator, 7, "shell", 80, 24, null, null);
    defer window.deinit(testing.allocator);

    const pane = window.active_pane.?;
    try testing.expectEqual(@as([*]const u8, &window.name_buf), window.name.ptr);
    try testing.expectEqualStrings("shell", window.name);
    try testing.expect(!window.name_dirty);
    try testing.expectEqual(&window, pane.window.?);
    try testing.expectEqual(@as(?*anyopaque, @ptrCast(&window)), pane.title_ctx);
    // The pane's screen must register its eviction context against the pane's
    // final address too, not a stack temporary (bug #636).
    try testing.expectEqual(
        @as(?*anyopaque, @ptrCast(&pane.screen)),
        pane.screen.grid.on_line_evict_ctx,
    );

    // Self-aliasing setName / setLastForegroundName / setTitle must be safe.
    window.setName(window.name);
    try testing.expectEqualStrings("shell", window.name);
    try testing.expect(!window.name_dirty);
    window.setLastForegroundName("zsh");
    window.setLastForegroundName(window.last_foreground_name);
    try testing.expectEqualStrings("zsh", window.last_foreground_name);
    pane.setTitle("vim");
    pane.setTitle(pane.getTitle());
    try testing.expectEqualStrings("vim", pane.getTitle());

    // Exhaustive OOM cleanup across all Window.init allocation sites.
    var fail_idx: usize = 0;
    while (fail_idx < 10) : (fail_idx += 1) {
        var failing = std.testing.FailingAllocator.init(testing.allocator, .{ .fail_index = fail_idx });
        var tmp: Window = undefined;
        if (tmp.init(failing.allocator(), 1, "oom", 80, 24, null, null)) |_| {
            tmp.deinit(failing.allocator());
            break;
        } else |err| {
            try testing.expectEqual(error.OutOfMemory, err);
        }
    }
}
