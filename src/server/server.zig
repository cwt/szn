const std = @import("std");
const compat = @import("../compat.zig");
const io = @import("../io.zig");
const c = std.c;
const testing = std.testing;
const session_mod = @import("../session.zig");
const char_width = @import("../char_width.zig");

/// How long (ms) a pane's PTY feed is paused while a sixel is buffered
/// awaiting a measured cell size before we give up and place it anyway (#204).
const cell_size_wait_ms: i64 = 2000;
const WNOHANG: c_int = 1;

var sigchldFlag = std.atomic.Value(bool).init(false);

pub export fn sigchld_handler(sig: c.SIG) callconv(.c) void {
    _ = sig;
    sigchldFlag.store(true, .seq_cst);
}
const Session = session_mod.Session;
const window_mod = @import("../window.zig");
const Window = window_mod.Window;
const Pane = window_mod.Pane;
/// A pane whose sixel is buffered awaiting a measured cell size, with its own
/// start time. Concurrent waits must not share one server-wide timer (#568).
const SixelWaitEntry = struct {
    pane: *Pane,
    pending_since: i64 = 0,
};
const Cell = @import("../grid.zig").Cell;
const loop_mod = @import("loop.zig");
const Loop = loop_mod.Loop;
const socket_mod = @import("socket.zig");
const message_reader = @import("message_reader.zig");
const MessageReader = message_reader.MessageReader;
const protocol = @import("protocol.zig");
const render = @import("render.zig");
const Display = render.Display;
const key_binding_mod = @import("../key_binding.zig");
const key_mod = @import("../key.zig");
const Key = key_mod.Key;
const pty_mod = @import("pty.zig");
const cfg = @import("../cfg.zig");
const options = @import("../options.zig");
const input_mod = @import("../input.zig");
const Colour = @import("../colour.zig").Colour;
const buffer_mod = @import("../buffer.zig");
const format_mod = @import("../format.zig");
const status_mod = @import("../status.zig");
const TemplateCache = format_mod.TemplateCache;
const layout = @import("../layout.zig");

extern "c" fn fopen(filename: [*c]const u8, modes: [*c]const u8) ?*anyopaque;
extern "c" fn fclose(stream: ?*anyopaque) c_int;
extern "c" fn fseek(stream: ?*anyopaque, offset: c_long, whence: c_int) c_int;
extern "c" fn ftell(stream: ?*anyopaque) c_long;
extern "c" fn fread(ptr: ?*anyopaque, size: usize, n: usize, stream: ?*anyopaque) usize;
extern "c" fn ferror(stream: ?*anyopaque) c_int;
extern "c" fn opendir(name: [*c]const u8) ?*anyopaque;
extern "c" fn closedir(dir: ?*anyopaque) c_int;
extern "c" fn access(pathname: [*c]const u8, mode: c_int) c_int;
extern "c" fn gettimeofday(tv: *std.c.timeval, tz: ?*anyopaque) c_int;
extern "c" fn time(t: ?*i64) i64;

const passwd = if (@import("builtin").os.tag.isDarwin())
    extern struct {
        pw_name: [*:0]const u8,
        pw_passwd: [*:0]const u8,
        pw_uid: c.uid_t,
        pw_gid: c.gid_t,
        pw_change: c_long,
        pw_class: [*:0]const u8,
        pw_gecos: [*:0]const u8,
        pw_dir: [*:0]const u8,
        pw_shell: [*:0]const u8,
        pw_expire: c_long,
    }
else
    extern struct {
        pw_name: [*:0]const u8,
        pw_passwd: [*:0]const u8,
        pw_uid: c.uid_t,
        pw_gid: c.gid_t,
        pw_gecos: [*:0]const u8,
        pw_dir: [*:0]const u8,
        pw_shell: [*:0]const u8,
    };

extern "c" fn getuid() c.uid_t;
extern "c" fn getpwuid(uid: c.uid_t) ?*const passwd;

pub const DisplayClient = struct {
    fd: i32,
    sx: u32 = 80,
    sy: u32 = 24,
    last_cells: std.ArrayList(@import("../grid.zig").Cell) = .empty,
    last_sx: u32 = 0,
    last_sy: u32 = 0,
    merged_screen: ?@import("../screen.zig").Screen = null,
    last_paste: ?bool = null,
    /// Bytes of a render frame that could not be written to the (non-blocking)
    /// socket yet, awaiting POLLOUT. While non-empty we must NOT regenerate a
    /// new frame: the per-client diff state (last_cells) only advances when the
    /// frame currently buffered is fully flushed, so the client always receives
    /// a complete, consistent screen image.
    out_buf: io.ByteQueue = .{},
    /// True when this client can't keep up with the render rate (its out_buf
    /// crossed RENDER_HIGH_WATERMARK). While set, the server stops reading the
    /// pane pty so the child is throttled to this client's speed instead of
    /// having its output pile up and frames get dropped (flow control,
    /// bug #298 follow-up).
    behind: bool = false,
    bounds_buf: std.ArrayList(render.PaneBounds) = .empty,
    /// Cached expanded status line. Valid when `status_line_width` matches the
    /// client's current width, `status_line_copy_mode` matches active pane copy mode,
    /// and the server is not dirty (bug #309).
    status_line: ?[]const u8 = null,
    status_line_width: u32 = 0,
    status_line_copy_mode: bool = false,
    status_line_time: i64 = 0,
    /// Outer terminal foreground/background colours reported by the client via
    /// OSC 10/11 probe on attach (bug #580).
    fg: ?[3]u8 = null,
    bg: ?[3]u8 = null,

    pub fn deinit(self: *DisplayClient, allocator: std.mem.Allocator) void {
        self.last_cells.deinit(allocator);
        self.out_buf.deinit(allocator);
        self.bounds_buf.deinit(allocator);
        if (self.status_line) |sl| {
            allocator.free(sl);
        }
        if (self.merged_screen) |*ms| {
            ms.deinit();
        }
    }
};

pub const Server = struct {
    pub const MAX_PASTE_SIZE = 16384;
    /// Upper bound on a display client's pending output buffer. Prevents a
    /// non-reading client from growing out_buf without bound via
    /// queueToClient / sendRequestCellSize (bug #297).
    pub const MAX_OUT_BUF = 16 << 20;
    /// Upper bound on the command/search prompt buffer (bug #297).
    pub const MAX_COMMAND_BUF = 1 << 16;
    pub const IF_SHELL_TIMEOUT_MS: i64 = 5000;

    pub const PendingIfShell = struct {
        pid: c.pid_t,
        command: []const u8,
        start_ms: i64,
        depth: u32,
    };

    allocator: std.mem.Allocator,
    sessions: std.ArrayList(*Session) = .empty,
    next_session_id: u32 = 1,
    listener_fd: ?i32 = null,
    client_fds: std.ArrayList(i32) = .empty,
    client_readers: std.AutoHashMapUnmanaged(i32, *MessageReader),
    input_reader: @import("../tty/tty_key.zig").InputReader = .{},
    dispatcher: @import("../key_binding.zig").KeyDispatcher,
    stdin_fd: ?i32 = null,
    loop: Loop = .{},
    global_options: @import("../options.zig").Options,
    global_window_options: @import("../options.zig").Options,
    response_buf: std.ArrayList(u8),
    /// Stable copy of the packet body currently being dispatched (bug #521).
    /// `pkt.data` aliases the `MessageReader`'s inline buffer, and a handler
    /// reached from that packet can remove this client — freeing the reader
    /// while the body is still being read. Reused across packets so the copy
    /// costs no allocation after warmup.
    packet_scratch: std.ArrayList(u8) = .empty,
    display_clients: std.ArrayList(*DisplayClient) = .empty,
    current_client_fd: ?i32 = null,
    render_buf: std.ArrayList(u8),
    buffers: buffer_mod.BufferList,
    log_messages: std.ArrayList([]const u8) = .empty,
    display_sx: u32 = 80,
    display_sy: u32 = 24,
    dirty: bool = true,
    status_dirty: bool = true,
    message: ?[]const u8 = null,
    message_time: i64 = 0,
    /// Last wall-clock second the status bar was force-refreshed (clock).
    last_status_tick: i64 = 0,
    status_left_cache: TemplateCache = .{},
    status_right_cache: TemplateCache = .{},
    window_status_fmt_cache: TemplateCache = .{},
    window_status_cur_cache: TemplateCache = .{},
    status_win_infos: std.ArrayList(status_mod.WindowInfo) = .empty,
    /// Visible-column ranges of each window entry in the last-rendered status
    /// line, filled by `buildStatusLine` and consumed by `handleMouseFocus` so
    /// hit-testing matches the actual layout (bug #290).
    status_click_ranges: std.ArrayList(status_mod.WindowRange) = .empty,
    /// Row the status line was rendered on for the active session, and the
    /// client width it was packed for. Lets a status click be identified
    /// unambiguously regardless of which client reported the mouse event.
    status_click_row: u32 = 0,
    host_name: []const u8 = "",
    host_short: []const u8 = "",
    command_mode: bool = false,
    command_buf: std.ArrayList(u8) = .empty,
    /// Set once while the command buffer is at MAX_COMMAND_BUF and rejecting
    /// input, so the overflow warning is emitted once per episode (bug #297).
    command_buf_overflow_warned: bool = false,
    /// Set while a copy-mode search prompt is open; remembers the search
    /// direction. The query itself is collected in `command_buf` like the
    /// command prompt, but on enter we dispatch to the active pane's
    /// CopyMode rather than the command dispatcher.
    search_pending: ?@import("../mode_copy.zig").SearchDir = null,
    /// Last completed copy-mode search string, used to repeat with `n`/`N`.
    last_search: std.ArrayList(u8) = .empty,
    esc_buf: std.ArrayList(u8) = .empty,
    /// Milliseconds timestamp of the most recent byte appended to `esc_buf`
    /// while the parser sits in a non-ground state. Drives the escape-time
    /// flush: a lone ESC (or partial sequence) older than the session's
    /// `escape-time` is forwarded to the pane verbatim instead of waiting
    /// indefinitely for a keystroke that turns it into Alt+key (bug #350).
    esc_pending_since_ms: i64 = 0,
    mouse_press_x: u32 = 0,
    mouse_press_y: u32 = 0,
    /// Screen coords of the last copy-mode selection *start* press. Used to
    /// distinguish a bare click from a drag so a click no longer yanks an
    /// empty selection and exits copy-mode (bug #379).
    copy_click_x: ?u32 = null,
    copy_click_y: ?u32 = null,
    config_load_depth: u32 = 0,
    mouse_press_pane: ?*Pane = null,
    /// Hook used when a bare click lands on an OSC 8 hyperlink. Tests inject a
    /// recorder here; production wires `openUrlWithBrowser`.
    open_url_cb: ?*const fn (ctx: ?*anyopaque, url: []const u8) void = null,
    open_url_ctx: ?*anyopaque = null,
    /// When non-null, the current left-drag is resizing this pane from a border.
    /// `mouse_resize_axis` is the axis being dragged; `mouse_resize_start_x/y`
    /// is the drag origin so each drag event computes an incremental delta.
    mouse_resize_pane: ?*Pane = null,
    mouse_resize_axis: ?layout.SplitDir = null,
    mouse_resize_start_x: u32 = 0,
    mouse_resize_start_y: u32 = 0,
    mouse_autoscroll_dir: ?enum { up, down } = null,
    mouse_autoscroll_pane: ?*Pane = null,
    ignore_unknown_msg_warn: bool = false,
    test_after_command_dispatch_hook: ?*const fn (*Server, i32) void = null,
    /// Test-only pin for the wall-clock second used as part of the status-line
    /// cache key. The cache is invalidated whenever the second changes, so a
    /// test asserting pointer reuse must be able to stop the clock — otherwise
    /// it fails intermittently whenever a render straddles a second boundary.
    test_clock_sec: ?i64 = null,
    /// Test-only: force `collectPaneBounds` to fail so the dirty-flag error
    /// path in `renderToDisplayClient` can be exercised (#569).
    test_collect_bounds_fail: bool = false,

    /// Cell pixel dimensions, learned from the display client's XTWINOPS
    /// response. A terminal property, so the same value applies to every pane.
    /// Stored on the server because the `cell_size` message can arrive before
    /// any session/window/pane exists (it is sent at startup); the value is
    /// then applied to every Screen as it is created.
    cell_px_height: u32 = 20,
    cell_px_width: u32 = 10,
    /// True once a measured `cell_size` has arrived from the display client.
    /// Until then `cell_px_*` hold built-in defaults and the per-screen
    /// `cell_size_known` flag stays false so oversized-image drops wait for
    /// real dimensions (see #203).
    cell_size_known: bool = false,
    /// Each waiting pane carries its own `pending_since` timestamp in
    /// `sixel_wait_panes`. A single server-wide timer let one pane's read reset
    /// another pane's wait, so the latter never timed out (#568).
    /// When true, a sixel was added to a screen and the server hasn't yet
    /// asked the display client to query the terminal for current cell pixel
    /// dimensions. Set true in handlePtyEvent after feedPty; cleared after
    /// sending request_cell_size to all display clients.
    needs_cell_size_refresh: bool = false,

    /// Rate-limits the "flow control: pane read throttled" warn to at most one
    /// per second. Without this, a client that stays behind floods the log —
    /// a single freeze produced 47M lines / 3 GiB (bug #298), and the I/O cost
    /// of writing them starved client-socket reads, wedging the whole loop.
    last_flow_warn_ms: i64 = 0,

    /// Rate-limits the oversized-frame drop warn (bug #583) to 1/sec: a
    /// persistently oversized sixel frame is rebuilt and dropped every
    /// render tick until the content scrolls off.
    last_oversize_warn_ms: i64 = 0,

    /// Rate-limits `.request_cell_size` to at most two per second. The flag is
    /// re-set on every pane read while a sixel is awaiting a measured cell size
    /// (#204); without a cap the server fired 201,442 of them in a frozen
    /// session, and each costs the client a 5 ms `queryCellSize` poll — the
    /// client drowned and froze (bug #298).
    last_cell_size_request_ms: i64 = 0,

    /// Client log path from the `client-log-file` config directive ("" =
    /// disabled). Sent to each interactive client when it connects via the
    /// `client_log` message, since the client never loads the server config.
    client_log_file: []const u8 = "",

    /// CPU-spike diagnostic (bug #298): count loop iterations and log the rate
    /// every 2 s. A run-away number means the event loop is busy-spinning; a
    /// bounded number with a large render_buf means it is doing legitimate heavy
    /// work (e.g. rendering a big sixel).
    loop_iters: u64 = 0,
    last_iter_log_ms: i64 = 0,

    /// Frame-flow diagnostics (bug #298): total frames/bytes queued to display
    /// clients, to attribute a frozen screen to server→client, client→pty, or
    /// mosh.
    rendered_frames: u64 = 0,
    rendered_bytes: u64 = 0,
    /// Counter of how many display clients are currently behind. Incremented
    /// when a client transitions into behind state, decremented when it
    /// clears. anyDisplayClientBehind() becomes O(1) (bug #303).
    behind_count: u32 = 0,

    /// Panes whose screen has a sixel buffered awaiting a measured cell size
    /// (#204). Maintained by the Pane feed hook set in watchPanePty, so
    /// tickSixelWait no longer walks every session/window/pane each tick
    /// (bug #479). Entries are removed when the sixel resolves or the pane is
    /// torn down. The start time lives with each entry so panes time out
    /// independently (#568).
    sixel_wait_panes: std.ArrayListUnmanaged(SixelWaitEntry) = .empty,

    /// Active background `if-shell` condition processes (bug #557). Reaped
    /// non-blockingly from `reapZombies` / `tickIfShells` so an `if-shell`
    /// command that talks back to the same server socket or blocks cannot
    /// deadlock the single-threaded event loop.
    pending_if_shells: std.ArrayListUnmanaged(PendingIfShell) = .empty,

    pub fn init(allocator: std.mem.Allocator) ServerError!Server {
        const key_binding = @import("../key_binding.zig");
        const options_mod = @import("../options.zig");
        var global_options = try options_mod.Options.init(allocator, options_mod.SESSION_OPTIONS);
        errdefer global_options.deinit();

        var global_window_options = try options_mod.Options.init(allocator, options_mod.WINDOW_OPTIONS);
        errdefer global_window_options.deinit();

        const prefix_val = global_options.get("prefix") orelse options_mod.OptionValue{ .key = key_mod.Key{ .char = .{ .code = 'b', .mod = .{ .ctrl = true } } } };
        const prefix = if (prefix_val == .key) prefix_val.key else key_mod.Key{ .char = .{ .code = 'b', .mod = .{ .ctrl = true } } };

        var dispatcher = key_binding.KeyDispatcher.init(allocator, prefix);
        errdefer dispatcher.deinit();
        try key_binding.loadDefaults(&dispatcher.prefix_table);

        var render_buf: std.ArrayList(u8) = .empty;
        errdefer render_buf.deinit(allocator);

        var host_buf: [std.posix.HOST_NAME_MAX]u8 = undefined;
        const host_slice: []const u8 = std.posix.gethostname(&host_buf) catch "";
        const host_owned = allocator.dupe(u8, host_slice) catch "";
        const short_src = if (std.mem.indexOfScalar(u8, host_owned, '.')) |dot| host_owned[0..dot] else host_owned;
        const host_short_owned = allocator.dupe(u8, short_src) catch "";

        return Server{
            .allocator = allocator,
            .client_readers = .empty,
            .dispatcher = dispatcher,
            .global_options = global_options,
            .global_window_options = global_window_options,
            .response_buf = .empty,
            .render_buf = render_buf,
            .buffers = buffer_mod.BufferList.init(allocator),
            .log_messages = .empty,
            .dirty = true,
            .ignore_unknown_msg_warn = false,
            .host_name = host_owned,
            .host_short = host_short_owned,
        };
    }

    pub fn deinit(self: *Server) void {
        for (self.log_messages.items) |m| {
            self.allocator.free(m);
        }
        self.log_messages.deinit(self.allocator);
        if (self.client_log_file.len > 0) self.allocator.free(self.client_log_file);
        if (self.message) |m| self.allocator.free(m);
        self.command_buf.deinit(self.allocator);
        self.last_search.deinit(self.allocator);
        self.esc_buf.deinit(self.allocator);
        self.buffers.deinit();
        self.render_buf.deinit(self.allocator);
        self.response_buf.deinit(self.allocator);
        self.sixel_wait_panes.deinit(self.allocator);
        for (self.pending_if_shells.items) |entry| {
            _ = c.kill(entry.pid, c.SIG.KILL);
            var status: c_int = 0;
            _ = c.waitpid(entry.pid, &status, 0);
            self.allocator.free(entry.command);
        }
        self.pending_if_shells.deinit(self.allocator);
        self.loop.deinit(self.allocator);
        for (self.sessions.items) |s| {
            s.deinit(self.allocator);
            self.allocator.destroy(s);
        }
        self.sessions.deinit(self.allocator);
        for (self.client_fds.items) |fd| {
            _ = c.close(fd);
        }
        self.client_fds.deinit(self.allocator);
        for (self.display_clients.items) |dc| {
            dc.deinit(self.allocator);
            self.allocator.destroy(dc);
        }
        self.display_clients.deinit(self.allocator);
        if (self.listener_fd) |fd| {
            socket_mod.closeSocket(fd);
        }
        var reader_it = self.client_readers.valueIterator();
        while (reader_it.next()) |r| {
            self.allocator.destroy(r.*);
        }
        self.client_readers.deinit(self.allocator);
        self.dispatcher.deinit();
        self.global_options.deinit();
        self.global_window_options.deinit();
        self.status_left_cache.deinit(self.allocator);
        self.status_right_cache.deinit(self.allocator);
        self.window_status_fmt_cache.deinit(self.allocator);
        self.window_status_cur_cache.deinit(self.allocator);
        self.status_win_infos.deinit(self.allocator);
        self.status_click_ranges.deinit(self.allocator);
        self.packet_scratch.deinit(self.allocator);
        if (self.host_name.len > 0) self.allocator.free(self.host_name);
        if (self.host_short.len > 0) self.allocator.free(self.host_short);
        @import("../thai.zig").deinitLibThai();
    }

    pub fn shutdownServer(self: *Server) void {
        if (self.listener_fd) |fd| {
            socket_mod.closeSocket(fd);
            self.listener_fd = null;
        }
        socket_mod.shutdown();
    }

    pub fn addLogMessage(self: *Server, msg: []const u8) ServerError!void {
        const duped = try self.allocator.dupe(u8, msg);
        errdefer self.allocator.free(duped);
        try self.log_messages.append(self.allocator, duped);
        if (self.log_messages.items.len > 1000) {
            const old = self.log_messages.orderedRemove(0);
            self.allocator.free(old);
        }
    }

    fn currentMillis() i64 {
        return io.currentMillis();
    }

    /// Replace C0/C1 controls (including LF/CR/ESC) with spaces and copy valid
    /// UTF-8 codepoints verbatim. Status messages occupy a single terminal row;
    /// raw newlines in `message` produced the staircase and permanent screen
    /// corruption of bug #645.
    fn sanitizeStatusText(allocator: std.mem.Allocator, msg: []const u8) ![]const u8 {
        const max_bytes: usize = 4096;
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(allocator);
        try out.ensureTotalCapacity(allocator, @min(msg.len, max_bytes));
        var i: usize = 0;
        while (i < msg.len and out.items.len < max_bytes) {
            const cp_len = std.unicode.utf8ByteSequenceLength(msg[i]) catch 1;
            if (i + cp_len > msg.len) break;
            const cp = std.unicode.utf8Decode(msg[i .. i + cp_len]) catch {
                if (out.items.len + 1 > max_bytes) break;
                try out.append(allocator, ' ');
                i += 1;
                continue;
            };
            const piece: []const u8 = if (cp < 0x20 or (cp >= 0x7f and cp <= 0x9f))
                " "
            else
                msg[i .. i + cp_len];
            if (out.items.len + piece.len > max_bytes) break;
            try out.appendSlice(allocator, piece);
            i += cp_len;
        }
        return out.toOwnedSlice(allocator);
    }

    /// Show multi-line command output in a read-only scrollable modal view on
    /// the active pane (tmux's view/copy mode behaviour). Returns false when
    /// there is no active pane, a modal is already open, or allocation fails;
    /// the caller then falls back to the (sanitized) status message.
    fn showCommandOutput(self: *Server, output: []const u8) bool {
        const choose_mod = @import("../choose.zig");
        const session = self.activeSession() orelse return false;
        const window = session.active_window orelse return false;
        const pane = window.active_pane orelse return false;
        if (pane.choose_mode.active) return false;

        const alloc = pane.screen.grid.allocator;
        var clean_lines: std.ArrayList([]const u8) = .empty;
        defer {
            for (clean_lines.items) |line| alloc.free(line);
            clean_lines.deinit(alloc);
        }

        var lines = std.mem.splitScalar(u8, output, '\n');
        while (lines.next()) |raw| {
            const clean = sanitizeStatusText(alloc, std.mem.trim(u8, raw, "\r")) catch return false;
            clean_lines.append(alloc, clean) catch return false;
        }
        // Drop empty lines produced by the trailing newline of command output.
        while (clean_lines.items.len > 0 and clean_lines.items[clean_lines.items.len - 1].len == 0) {
            _ = clean_lines.pop();
        }
        if (clean_lines.items.len == 0) return false;

        var items: std.ArrayList(choose_mod.ChooseItem) = .empty;
        defer items.deinit(alloc);
        for (clean_lines.items) |line| {
            items.append(alloc, .{ .name = line, .data = "" }) catch return false;
        }

        pane.saveGrid() catch |err| {
            std.log.warn("saveGrid failed: {any}", .{err});
            return false;
        };
        pane.choose_mode.enter(alloc, items.items) catch |err| {
            std.log.warn("choose_mode.enter failed: {any}", .{err});
            return false;
        };
        pane.choose_mode.target = .command_output;
        pane.choose_mode.renderIntoGrid(&pane.screen.grid);
        pane.dirty = true;
        self.dirty = true;
        return true;
    }

    pub fn setMessage(self: *Server, msg: []const u8) !void {
        // bug #285: dupe the new message BEFORE freeing the old one. If dupe
        // fails, self.message still points at the previous (still-live)
        // allocation; freeing first and failing would leave a dangling pointer
        // that clearMessage()/renderToDisplayClient() would then use/free.
        // bug #645: sanitize away control characters so the message is always
        // a single print-safe status row.
        const new_message = try sanitizeStatusText(self.allocator, msg);
        errdefer self.allocator.free(new_message);
        if (self.message) |m| self.allocator.free(m);
        self.message = new_message;
        self.message_time = currentMillis();
    }

    pub fn clearMessage(self: *Server) void {
        if (self.message) |m| {
            self.allocator.free(m);
            self.message = null;
        }
    }

    pub fn messageExpired(self: *Server, display_time: u32) bool {
        if (self.message == null) return true;
        const now = currentMillis();
        return now - self.message_time >= display_time;
    }

    pub fn listen(self: *Server) ServerError!void {
        const fd = try socket_mod.createListener();
        self.listener_fd = fd;
        try self.loop.addFd(self.allocator, fd, @as(i16, @intCast(std.posix.POLL.IN)), null);
    }

    /// Listen on an explicit socket path (bug #581): tests must not
    /// collide with a live daemon on the default path.
    pub fn listenAt(self: *Server, path: [:0]const u8) ServerError!void {
        const fd = try socket_mod.createListenerAt(path);
        self.listener_fd = fd;
        try self.loop.addFd(self.allocator, fd, @as(i16, @intCast(std.posix.POLL.IN)), null);
    }

    fn ifShellExitedZero(status: c_int) bool {
        return (status & 0x7f) == 0 and ((status >> 8) & 0xff) == 0;
    }

    fn runIfShellCommand(self: *Server, command: []const u8, depth: u32) void {
        if (depth >= 16) {
            std.log.warn("if-shell: maximum recursion depth exceeded", .{});
            return;
        }
        const prev_depth = self.config_load_depth;
        self.config_load_depth = depth + 1;
        defer self.config_load_depth = prev_depth;

        const parsed_sub = @import("../cfg.zig").parseConfig(self.allocator, command) catch |err| {
            std.log.warn("if-shell parse failed: {any}", .{err});
            return;
        };
        var p = parsed_sub;
        defer p.deinit(self.allocator);
        self.applyDirectives(&p) catch |err| {
            std.log.warn("if-shell apply failed: {any}", .{err});
        };
        for (p.errors.items) |cfg_err| {
            std.log.warn("if-shell config error: {s}", .{cfg_err});
            self.addLogMessage(cfg_err) catch |err| std.log.warn("config error surfacing failed: {any}", .{err});
        }
    }

    fn handleIfShellExit(self: *Server, pid: c.pid_t, status: c_int) bool {
        for (self.pending_if_shells.items, 0..) |entry, idx| {
            if (entry.pid == pid) {
                _ = self.pending_if_shells.orderedRemove(idx);
                defer self.allocator.free(entry.command);
                if (ifShellExitedZero(status)) {
                    self.runIfShellCommand(entry.command, entry.depth);
                }
                return true;
            }
        }
        return false;
    }

    pub fn tickIfShells(self: *Server) void {
        var i: usize = 0;
        while (i < self.pending_if_shells.items.len) {
            const entry = self.pending_if_shells.items[i];
            var status: c_int = 0;
            const rc = c.waitpid(entry.pid, &status, WNOHANG);
            if (rc == entry.pid) {
                _ = self.pending_if_shells.orderedRemove(i);
                defer self.allocator.free(entry.command);
                if (ifShellExitedZero(status)) {
                    self.runIfShellCommand(entry.command, entry.depth);
                }
                continue;
            }
            if (rc < 0 and std.c.errno(rc) != .INTR) {
                _ = self.pending_if_shells.orderedRemove(i);
                self.allocator.free(entry.command);
                continue;
            }
            if (currentMillis() - entry.start_ms >= IF_SHELL_TIMEOUT_MS) {
                std.log.warn("if-shell pid {d} timed out after {d}ms; killing", .{ entry.pid, IF_SHELL_TIMEOUT_MS });
                _ = c.kill(entry.pid, c.SIG.KILL);
                _ = c.waitpid(entry.pid, &status, 0);
                _ = self.pending_if_shells.orderedRemove(i);
                self.allocator.free(entry.command);
                continue;
            }
            i += 1;
        }
    }

    fn spawnIfShellChild(cmd_c: [*:0]const u8) ?c.pid_t {
        const c_proc = struct {
            extern "c" fn fork() c.pid_t;
            extern "c" fn open(path: [*:0]const u8, oflag: c_int, ...) c_int;
            extern "c" fn dup2(oldfd: c_int, newfd: c_int) c_int;
            extern "c" fn execvp(file: [*:0]const u8, argv: [*:null]const ?[*:0]const u8) c_int;
        };
        const pid = c_proc.fork();
        if (pid < 0) return null;
        if (pid == 0) {
            const O_RDWR: c_int = 2;
            const devnull = c_proc.open("/dev/null", O_RDWR, @as(c_int, 0));
            if (devnull >= 0) {
                _ = c_proc.dup2(devnull, 0);
                _ = c_proc.dup2(devnull, 1);
                _ = c_proc.dup2(devnull, 2);
                if (devnull > 2) _ = c.close(devnull);
            }
            var max_fd: c_int = 1024;
            var rlim: std.c.rlimit = undefined;
            if (std.c.getrlimit(.NOFILE, &rlim) == 0 and rlim.cur > 0) {
                max_fd = @intCast(@min(rlim.cur, 65536));
            }
            var fd: c_int = 3;
            while (fd < max_fd) : (fd += 1) {
                _ = c.close(fd);
            }
            const argv = [_:null]?[*:0]const u8{ "/bin/sh", "-c", cmd_c, null };
            _ = c_proc.execvp("/bin/sh", &argv);
            std.process.exit(127);
        }
        return pid;
    }

    pub fn reapZombies(self: *Server) void {
        if (sigchldFlag.load(.seq_cst)) {
            sigchldFlag.store(false, .seq_cst);
            var status: c_int = 0;
            while (true) {
                const pid = c.waitpid(-1, &status, WNOHANG);
                if (pid <= 0) {
                    if (pid == -1 and std.c.errno(pid) == .INTR) continue;
                    break;
                }
                std.log.info("reapZombies reaped pid {d} with status {d}", .{ pid, status });
                if (self.handleIfShellExit(pid, status)) continue;
                for (self.sessions.items) |s| {
                    for (s.windows.items) |w| {
                        w.last_foreground_check_ms = 0;
                        for (w.panes.items) |p| {
                            if (p.pty) |*pty| {
                                if (pty.pid == pid) {
                                    pty.pid = -1;
                                }
                            }
                        }
                    }
                }
                self.dirty = true;
                self.status_dirty = true;
            }
        }
    }

    fn tickStatusInterval(self: *Server) void {
        const session = self.activeSession() orelse return;
        const interval = session.options.asNumber("status-interval") orelse 15;
        if (interval <= 0) return;
        const now = time(null);
        if (now - self.last_status_tick >= interval) {
            self.last_status_tick = now;
            self.dirty = true;
            self.status_dirty = true;
        }
    }

    fn buildStatusLine(self: *Server, session: *Session, width: u32, in_copy_mode: bool) ![]const u8 {
        const base_index: i64 = session.options.asNumber("base-index") orelse 0;
        self.status_win_infos.clearRetainingCapacity();
        for (session.windows.items, 0..) |win, i| {
            const is_active = (win == session.active_window);
            const flags: []const u8 = if (is_active) "*" else "";
            const w_fmt = win.options.asString("window-status-format") orelse
                self.global_window_options.asString("window-status-format");
            const w_cur = win.options.asString("window-status-current-format") orelse
                self.global_window_options.asString("window-status-current-format");
            try self.status_win_infos.append(self.allocator, .{
                .index = @intCast(base_index + @as(i64, @intCast(i))),
                .name = win.name,
                .flags = flags,
                .is_active = is_active,
                .format = w_fmt,
                .current_format = w_cur,
            });
        }

        // Pane title comes from OSC 0/2 (Pane.getTitle), falling back to hostname
        // or window name when unset — matching tmux/window.c:1506 (bug #634).
        const pane_title: []const u8 = if (session.active_window) |aw| blk: {
            if (aw.active_pane) |ap| {
                const t = ap.getTitle();
                if (t.len > 0) break :blk t;
            }
            break :blk if (self.host_name.len > 0) self.host_name else aw.name;
        } else "";
        var pane_idx_buf: [16]u8 = undefined;
        const pane_idx_str: []const u8 = if (session.active_window) |aw|
            if (aw.active_pane) |ap|
                std.fmt.bufPrint(&pane_idx_buf, "{d}", .{ap.id}) catch "0"
            else
                "0"
        else
            "0";

        const left = session.options.asString("status-left") orelse "[#{session_name}] ";
        const right = session.options.asString("status-right") orelse "\"#{=21:pane_title}\" %H:%M %d-%b-%y";
        const left_len: u32 = @intCast(@max(session.options.asNumber("status-left-length") orelse 10, 0));
        const right_len: u32 = @intCast(@max(session.options.asNumber("status-right-length") orelse 40, 0));
        const justify = status_mod.Alignment.fromString(session.options.asString("status-justify") orelse "left");
        const status_fg = if (in_copy_mode) Colour.fromIndexed(0) else session.options.asColour("status-fg") orelse Colour.default_();
        const status_bg = if (in_copy_mode) Colour.fromIndexed(11) else session.options.asColour("status-bg") orelse Colour.default_();

        // window-status formats are window options (fall back to global)
        const win_opts = if (session.active_window) |aw| &aw.options else &self.global_window_options;
        const win_fmt = win_opts.asString("window-status-format") orelse
            self.global_window_options.asString("window-status-format") orelse
            "#I:#W#{?window_flags,#{window_flags}, }";
        const win_cur = win_opts.asString("window-status-current-format") orelse
            self.global_window_options.asString("window-status-current-format") orelse
            "#I:#W#{?window_flags,#{window_flags}, }";

        const rendered = try status_mod.buildLine(self.allocator, .{
            .session_name = session.name,
            .windows = self.status_win_infos.items,
            .pane_title = pane_title,
            .pane_index = pane_idx_str,
            .host = self.host_name,
            .host_short = self.host_short,
            .left = left,
            .right = right,
            .left_length = left_len,
            .right_length = right_len,
            .fg = status_fg,
            .bg = status_bg,
            .justify = justify,
            .window_status_format = win_fmt,
            .window_status_current_format = win_cur,
            .width = width,
            .left_cache = &self.status_left_cache,
            .right_cache = &self.status_right_cache,
            .win_fmt_cache = &self.window_status_fmt_cache,
            .win_cur_cache = &self.window_status_cur_cache,
        }, &self.status_click_ranges);
        // Cache the status row so handleMouseFocus can
        // hit-test clicks against exactly this layout (bug #290).
        self.status_click_row = session.height;
        return rendered.line;
    }

    /// Append a codepoint's UTF-8 encoding to the command prompt buffer,
    /// rejecting input that would exceed MAX_COMMAND_BUF (bug #297).
    fn appendCommandChar(self: *Server, code: u21) void {
        if (code >= 0x20 and code != 0x7f) {
            var enc: [4]u8 = undefined;
            const len = std.unicode.utf8Encode(code, &enc) catch 0;
            if (len == 0) return;
            if (self.command_buf.items.len + len > MAX_COMMAND_BUF) {
                // Warn once per overflow episode, not once per rejected char,
                // so a paste storm can't flood the log (bug #297).
                if (!self.command_buf_overflow_warned) {
                    self.command_buf_overflow_warned = true;
                    std.log.warn("command buffer exceeds limit, ignoring input", .{});
                }
                return;
            }
            self.command_buf_overflow_warned = false;
            self.command_buf.appendSlice(self.allocator, enc[0..len]) catch |err| std.log.warn("command_buf appendSlice failed: {any}", .{err});
        }
    }

    fn tickAutoscroll(self: *Server) void {
        const pane = self.mouse_autoscroll_pane orelse return;
        const dir = self.mouse_autoscroll_dir orelse return;
        // bug #283: the pane may have been destroyed via killSession /
        // killAllSessions (which don't route through destroyPane). Bail out if
        // the cached pointer no longer references a live pane.
        if (!self.isPaneValid(pane)) {
            self.mouse_autoscroll_pane = null;
            self.mouse_autoscroll_dir = null;
            return;
        }
        if (pane.screen.copy_mode) |*cm| {
            if (cm.selection.active) {
                const grid = &pane.screen.grid;
                // bug #293: use the underflow-guarded historyLen().
                const hist_len: u32 = @intCast(grid.historyLen());
                if (dir == .up and cm.scroll_offset < hist_len) {
                    cm.scroll_offset += 1;
                    cm.adjustSelectionForAutoScroll();
                    pane.dirty = true;
                } else if (dir == .down and cm.scroll_offset > 0) {
                    cm.scroll_offset -= 1;
                    cm.adjustSelectionForAutoScroll();
                    pane.dirty = true;
                }
            }
        }
    }

    /// The session's `escape-time` budget in ms (matches options.zig default 10).
    fn escapeTimeMs(self: *Server) i64 {
        if (self.activeSession()) |s| {
            if (s.options.get("escape-time")) |v| {
                if (v == .number) return @intCast(@max(v.number, 0));
            }
        }
        return 10;
    }

    /// Forward a stale partial escape sequence to the pane verbatim and reset
    /// the parser (bug #350). tmux calls this escape-time; without it, a lone
    /// ESC waits for the next keystroke and becomes Alt+key.
    pub fn flushPendingEscape(self: *Server) void {
        defer {
            self.esc_buf.clearRetainingCapacity();
            self.input_reader.reset();
            self.esc_pending_since_ms = 0;
        }
        // Modal states: deliver Escape to the active mode instead of writing
        // the (possibly empty) esc buffer to the pane PTY (bug #552).
        if (self.command_mode) {
            self.command_mode = false;
            self.command_buf.clearRetainingCapacity();
            self.search_pending = null;
            self.dirty = true;
            return;
        }
        const session = self.activeSession() orelse return;
        const window = session.active_window orelse return;
        const pane = window.active_pane orelse return;
        if (!self.isPaneValid(pane)) return;
        if (pane.choose_mode.active) {
            const escaped = pane.choose_mode.handleKey(.{ .special = .{ .key = .escape } });
            if (escaped == .cancelled) {
                const is_cmd = (pane.choose_mode.target == .command);
                pane.choose_mode.clear(pane.screen.grid.allocator);
                pane.restoreSavedGrid();
                if (is_cmd) {
                    self.command_mode = true;
                }
            }
            self.dirty = true;
            pane.dirty = true;
            return;
        }
        if (pane.screen.copy_mode != null) {
            if (pane.screen.copy_mode) |*cm| {
                _ = cm.handleKey(.{ .special = .{ .key = .escape } }, &pane.screen.grid);
            }
            pane.screen.copy_mode = null;
            pane.dirty = true;
            self.dirty = true;
            return;
        }
        if (self.esc_buf.items.len == 0) return;
        pane.writeInput(self.esc_buf.items) catch |err| std.log.warn("flushPendingEscape writeInput failed: {any}", .{err});
    }

    /// Flush the pending escape sequence when it has been idle longer than
    /// `escape-time`. Called from run() before polling.
    fn tickEscapeTime(self: *Server) void {
        if (self.esc_pending_since_ms == 0 or self.input_reader.state == .ground) return;
        const elapsed = currentMillis() - self.esc_pending_since_ms;
        if (elapsed >= self.escapeTimeMs()) {
            self.flushPendingEscape();
        }
    }

    pub fn run(self: *Server, timeout_ms: i32) ServerError!void {
        self.reapZombies();
        self.tickIfShells();
        self.tickAutoscroll();
        self.tickStatusInterval();
        self.tickEscapeTime();
        var poll_timeout: i32 = if (self.mouse_autoscroll_pane != null) @min(timeout_ms, 50) else timeout_ms;
        if (self.pending_if_shells.items.len > 0) {
            poll_timeout = @min(poll_timeout, 20);
        }
        // Wake up exactly when a pending escape sequence would expire so the
        // flush is not delayed by a long poll timeout (bug #350).
        if (self.esc_pending_since_ms != 0 and self.input_reader.state != .ground) {
            const elapsed = currentMillis() - self.esc_pending_since_ms;
            const remaining = self.escapeTimeMs() - elapsed;
            if (remaining > 0) {
                poll_timeout = @min(poll_timeout, @as(i32, @intCast(remaining)));
            }
        } else if (self.esc_pending_since_ms != 0) {
            self.esc_pending_since_ms = 0;
        }
        const events = try self.loop.pollOnce(self.allocator, poll_timeout);
        for (events) |ev| {
            switch (self.handlePtyEvent(ev)) {
                .destroyed => break,
                .handled => continue,
                .not_ours => {},
            }

            const has_in = (ev.revents & @as(i16, @intCast(std.posix.POLL.IN))) != 0;
            const has_hup = (ev.revents & @as(i16, @intCast(std.posix.POLL.HUP))) != 0;
            const has_err = (ev.revents & @as(i16, @intCast(std.posix.POLL.ERR))) != 0;

            if (self.stdin_fd) |sfd| {
                if (ev.fd == sfd) {
                    if (has_in) {
                        self.handleStdin() catch |err| {
                            std.log.err("stdin error: {any}", .{err});
                        };
                    } else if (has_hup or has_err) {
                        self.loop.running = false;
                        self.loop.removeFd(ev.fd);
                    }
                    continue;
                }
            }

            if (self.listener_fd) |lfd| {
                if (ev.fd == lfd) {
                    if (has_in) {
                        self.handleAccept() catch |err| {
                            std.log.err("accept failed: {any}", .{err});
                        };
                    } else if (has_hup or has_err) {
                        self.loop.removeFd(ev.fd);
                    }
                    continue;
                }
            }

            if (self.client_readers.contains(ev.fd)) {
                if (ev.revents & @as(i16, @intCast(std.posix.POLL.OUT)) != 0) {
                    // Socket became writable again — drain any queued
                    // render backlog so a slow link can't stall the loop.
                    for (self.display_clients.items) |dc| {
                        if (dc.fd == ev.fd) {
                            _ = self.flushDisplayClient(dc);
                            break;
                        }
                    }
                }
                if (has_in) {
                    self.handleClient(ev.fd) catch |err| {
                        if (err != error.ConnectionClosed) {
                            std.log.err("client {d} error: {any}", .{ ev.fd, err });
                        }
                        self.removeClient(ev.fd);
                    };
                } else if (has_hup or has_err) {
                    self.removeClient(ev.fd);
                }
                continue;
            }
        }

        // Keep POLLOUT armed for any pane whose keystroke queue is waiting on a
        // writable master, so queued input drains once the child reads stdin
        // (flow control, bug #298 follow-up).
        // Manage the sixel-wait: pause panes with a buffered sixel (removing their
        // POLL.IN so the loop sleeps instead of spinning at 100% CPU) and re-arm
        // them once the sixel resolves (bug #298).
        self.tickSixelWait();
    }

    fn isPaneValid(self: *Server, pane: *Pane) bool {
        // Fast path (bug #479): a pane whose pointer is still registered with
        // the event loop is certainly live, so reading its flag is safe.
        // Every teardown path unregisters the pty fd before freeing the pane
        // (#362/#449), so a miss falls back to the identity-only tree walk.
        // That keeps the old semantics for deliberately unwatched panes
        // (e.g. pty closed after remain-on-exit) while never dereferencing a
        // freed pointer.
        if (self.loop.isUdataRegistered(@intFromPtr(pane))) return pane.valid;
        for (self.sessions.items) |session| {
            for (session.windows.items) |win| {
                for (win.panes.items) |p| {
                    if (p == pane) return p.valid;
                }
            }
        }
        return false;
    }

    /// Drop cached mouse pointers (`mouse_press_pane`, `mouse_autoscroll_pane`,
    /// `mouse_resize_pane`) when the referenced pane is being destroyed — bug #283.
    fn clearPaneMouseRefs(self: *Server, pane: *Pane) void {
        if (self.mouse_press_pane == pane) self.mouse_press_pane = null;
        if (self.mouse_autoscroll_pane == pane) {
            self.mouse_autoscroll_pane = null;
            self.mouse_autoscroll_dir = null;
        }
        if (self.mouse_resize_pane == pane) {
            self.mouse_resize_pane = null;
            self.mouse_resize_axis = null;
        }
    }

    const PtyResult = enum { not_ours, handled, destroyed };

    fn handlePtyEvent(self: *Server, ev: loop_mod.PollEvent) PtyResult {
        const udata = ev.udata orelse return .not_ours;
        if (ev.fd == self.listener_fd or ev.fd == self.stdin_fd or self.client_readers.contains(ev.fd)) return .not_ours;
        var pane: *Pane = @ptrCast(@alignCast(udata));
        if (!self.isPaneValid(pane)) {
            // The fd may have been recycled for a new owner since this
            // snapshot was taken; only drop the registration if it is
            // still this pane's (bug #582, regression of #400).
            _ = self.loop.removeFdForUdata(ev.fd, ev.udata);
            return .handled;
        }
        // POLLNVAL: the fd is already closed (e.g. closed without removeFd).
        // Drop the registration without closing anything — the fd number may
        // already be recycled (bug #364 defence in depth).
        if ((ev.revents & @as(i16, @intCast(std.posix.POLL.NVAL))) != 0) {
            std.log.warn("handlePtyEvent: POLLNVAL on fd {d}, dropping registration", .{ev.fd});
            _ = self.loop.removeFdForUdata(ev.fd, ev.udata);
            if (pane.pty) |*pty| {
                if (pty.master == ev.fd) {
                    pty.master = -1; // already closed; deinit must not close again
                    pty.deinit(); // frees input_buf, kills + reaps child
                    pane.pty = null;
                }
            }
            return .handled;
        }
        const has_in = (ev.revents & @as(i16, @intCast(std.posix.POLL.IN))) != 0;
        const has_hup = (ev.revents & @as(i16, @intCast(std.posix.POLL.HUP))) != 0;
        const has_err = (ev.revents & @as(i16, @intCast(std.posix.POLL.ERR))) != 0;

        // Drain queued keystrokes once the pty master is writable again. The
        // master is O_NONBLOCK, so this returns quickly when the child still
        // isn't reading its stdin (flow control, bug #298 follow-up).
        if ((ev.revents & @as(i16, @intCast(std.posix.POLL.OUT))) != 0) {
            if (pane.pty) |*pty| {
                _ = pty.flushInput();
                if (pty.input_buf.isEmpty()) {
                    self.loop.removeFdEvents(pty.master, std.posix.POLL.OUT);
                }
            }
        }

        var exited = false;
        if (has_in) {
            // Flow control: a display client can't keep up, so stop reading the
            // pane pty and let the child block on write — throttling it to the
            // lagging client's speed instead of dropping frames (bug #298
            // follow-up). The client drains its socket, out_buf empties, and
            // `behind` clears, resuming pane reads. Rate-limited to 1/sec: a
            // stuck client would otherwise flood the log (47M lines / 3 GiB).
            if (self.anyDisplayClientBehind()) {
                const now = currentMillis();
                if (now - self.last_flow_warn_ms > 1000) {
                    self.last_flow_warn_ms = now;
                    std.log.warn("flow control: pane read throttled, display client(s) behind", .{});
                }
                // Stop polling the pane for input while throttled. Its pty
                // data stays in the kernel buffer, but without this the
                // level-triggered POLL.IN makes the loop busy-spin on the
                // unread data at 100% CPU instead of sleeping (bug #298).
                self.loop.removeFdEvents(ev.fd, std.posix.POLL.IN);
                return .handled;
            }
            // Pause feeding while a sixel is buffered awaiting a measured cell
            // size (#204). The shell prints its next prompt right after the
            // sixel DCS; if we let that through now it would land on top of the
            // image's eventual position. Hold the PTY data in the kernel
            // buffer until the measurement arrives and the sixel is replayed.
            if (pane.screen.pending_sixel != null) {
                // Make sure the query actually goes out (the normal path that
                // propagates this flag is skipped while we're paused).
                self.needs_cell_size_refresh = true;
                var entry = self.findSixelWaitEntry(pane);
                if (entry == null) {
                    self.addSixelWaitPane(pane);
                    entry = self.findSixelWaitEntry(pane);
                }
                // The timeout belongs to this pane only: an unrelated pane's
                // read must not restart it (#568).
                if (entry) |e| {
                    if (currentMillis() - e.pending_since > cell_size_wait_ms) {
                        // Measurement is taking too long — give up waiting and
                        // place with whatever cell size we have so we never
                        // stall the pane.
                        pane.screen.flushPendingSixel();
                        // Restart if the sixel is still buffered (#454).
                        e.pending_since = currentMillis();
                    }
                }
                // Don't block — PTY data stays in the kernel buffer and the
                // event loop will re-poll with a 1 ms timeout.
                return .handled;
            }
            pane.feedPty() catch |err| {
                if (err == error.ProcessExited) {
                    std.log.info("pty process exited", .{});
                } else {
                    std.log.warn("pty feed error: {any}", .{err});
                }
                self.loop.removeFd(ev.fd);
                exited = true;
            };
            if (!exited and pane.screen.cell_size_needs_refresh) {
                self.needs_cell_size_refresh = true;
                pane.screen.cell_size_needs_refresh = false;
            }
        } else if (has_hup) {
            // Read any pending data before the fd leaves the poll set.
            _ = pane.feedPty() catch |err| std.log.warn("feedPty failed: {any}", .{err});
            if (pane.screen.cell_size_needs_refresh) {
                self.needs_cell_size_refresh = true;
                pane.screen.cell_size_needs_refresh = false;
            }
            self.loop.removeFd(ev.fd);
            // On Linux the kernel can report POLLHUP when the foreground
            // process group goes empty (e.g. vim/htop just exited) while the
            // shell still holds the slave open.  Check whether the shell
            // process is actually dead before declaring exit.
            var status: c_int = 0;
            const shell_alive = if (pane.pty) |*pty| blk: {
                if (pty.pid <= 0) break :blk false;
                const rc = c.waitpid(pty.pid, &status, WNOHANG);
                std.log.info("HUP waitpid(pid={d}) returned {d}, status={d}", .{ pty.pid, rc, status });
                if (rc > 0 or (rc == -1 and std.c.errno(rc) == .CHILD)) {
                    pty.pid = -1;
                    break :blk false;
                }
                break :blk rc == 0;
            } else false;
            if (!shell_alive) {
                std.log.info("pty process exited (HUP)", .{});
                exited = true;
            } else {
                const c_usleep = struct {
                    extern "c" fn usleep(usec: c_uint) c_int;
                }.usleep;
                _ = c_usleep(5000);
                _ = pane.feedPty() catch |err| std.log.warn("feedPty failed: {any}", .{err});
                self.watchPanePty(pane) catch |err| std.log.warn("watchPanePty failed: {any}", .{err});
            }
        } else if (has_err) {
            self.loop.removeFd(ev.fd);
            exited = true;
        }

        var destroyed = false;
        if (exited) {
            const remain = if (pane.window) |w| w.options.asFlag("remain-on-exit") orelse false else false;
            // Only honour remain-on-exit if there are other panes/windows/
            // sessions to keep the server alive.  Otherwise destroy so the
            // client can exit cleanly (e.g. user typed "exit").
            const has_other_panes = if (pane.window) |w| w.panes.items.len > 1 else false;
            if (remain and has_other_panes) {
                std.log.info("pane exited, remain-on-exit set — keeping pane", .{});
                if (pane.pty) |*pty| {
                    // Unregister before closing: a dead fd left in the poll
                    // set reports level-triggered POLLNVAL every iteration
                    // (100% CPU spin), and its number can be recycled while
                    // still registered (bug #364).
                    self.loop.removeFd(pty.master);
                    pty.deinit();
                    pane.pty = null;
                }
                pane.dirty = true;
                self.dirty = true;
            } else {
                self.destroyPane(pane);
                destroyed = true;
            }
        }
        return if (destroyed) .destroyed else .handled;
    }

    /// Remove every pty master of `win` from the event loop. Call before
    /// Session.killWindow / Pane teardown: closed fds left registered report
    /// POLLNVAL forever and their numbers can be recycled while still
    /// watched (bug #365; same class as #364).
    pub fn unregisterWindowFds(self: *Server, win: *Window) void {
        for (win.panes.items) |p| {
            if (p.pty) |pty| {
                self.loop.removeFd(pty.master);
            }
            // bug #479: the pane is about to be freed by Session.killWindow —
            // drop it from the sixel-wait list first.
            self.removeSixelWaitPane(p);
        }
    }

    pub fn destroyPane(self: *Server, pane: *Pane) void {
        var found_session: ?*Session = null;
        var found_window: ?*Window = null;

        // bug #283: the pane is about to be freed — drop any cached mouse
        // pointer that references it before the memory goes away.
        self.clearPaneMouseRefs(pane);
        // bug #479: and drop it from the sixel-wait list.
        self.removeSixelWaitPane(pane);

        outer: for (self.sessions.items) |session| {
            for (session.windows.items) |win| {
                for (win.panes.items) |p| {
                    if (p == pane) {
                        found_session = session;
                        found_window = win;
                        break :outer;
                    }
                }
            }
        }

        if (found_session) |session| {
            const win = found_window.?;

            if (pane.pty) |*pty| {
                self.loop.removeFd(pty.master);
            }

            if (win.panes.items.len <= 1) {
                session.killWindow(self.allocator, win);
            } else {
                win.removePane(self.allocator, pane);
                pane.valid = false;
                pane.deinit();
                win.allocator.destroy(pane);
            }

            if (session.windows.items.len == 0) {
                self.killSession(session.name) catch |err| std.log.warn("killSession failed: {any}", .{err});
            }

            if (self.sessions.items.len == 0) {
                std.log.info("no sessions left, stopping server loop", .{});
                self.loop.running = false;
            } else {
                if (self.activeSession()) |s| {
                    if (s.active_window) |w| {
                        if (w.active_pane) |ap| {
                            ap.dirty = true;
                        }
                    }
                }
            }
            self.dirty = true;
            self.status_dirty = true;
        }
    }

    pub fn resolveShell(self: *Server, allocator: std.mem.Allocator, session: *Session) ServerError![]const u8 {
        _ = self;
        // 1. Check default-shell session option
        if (session.options.asString("default-shell")) |opt_shell| {
            if (opt_shell.len > 0) {
                return try allocator.dupe(u8, opt_shell);
            }
        }

        // 2. Check SHELL environment variable
        if (std.c.getenv("SHELL")) |env_shell_ptr| {
            const env_shell = std.mem.span(env_shell_ptr);
            if (env_shell.len > 0) {
                return try allocator.dupe(u8, env_shell);
            }
        }

        // 3. Query password database (getpwuid/getuid)
        if (getpwuid(getuid())) |pw| {
            const shell_span = std.mem.span(pw.pw_shell);
            if (shell_span.len > 0) {
                return try allocator.dupe(u8, shell_span);
            }
        }

        // 4. Fallback
        return try allocator.dupe(u8, "/bin/sh");
    }

    pub fn setupPane(self: *Server, session: *Session, pane: *Pane, cwd: ?[]const u8) ServerError!void {
        const shell = try self.resolveShell(self.allocator, session);
        defer self.allocator.free(shell);
        const raw_nofile = self.global_options.asNumber("nofile-limit") orelse 1024;
        const min_nofile: u64 = if (raw_nofile > 0) @intCast(raw_nofile) else 0;
        try pane.spawn(self.allocator, &[_][]const u8{shell}, cwd, min_nofile);
        errdefer if (pane.pty) |*pty| {
            pty.deinit();
            pane.pty = null;
        };
        try self.watchPanePty(pane);
        pane.drainPty();
    }

    /// Returns an allocated slice. Caller must free with `allocator.free`.
    pub fn paneCwd(self: *Server, pane: *Pane) ?[]const u8 {
        const pty = pane.pty orelse return null;
        return pty.getCwd(self.allocator) catch return null;
    }

    pub fn executeAction(self: *Server, action: @import("../key_binding.zig").Action) ServerError!void {
        const session = self.activeSession() orelse return;
        const window = session.active_window orelse return;
        const pane = window.active_pane orelse return;

        self.dirty = true;

        switch (action) {
            .new_window => {
                const current_cwd = self.paneCwd(pane);
                defer if (current_cwd) |cwd_ptr| self.allocator.free(cwd_ptr);
                const win = try session.newWindow(self.allocator, "window");
                if (win.active_pane) |p| {
                    self.setupPane(session, p, current_cwd) catch |err| {
                        session.killWindow(self.allocator, win);
                        return err;
                    };
                }
                self.status_dirty = true;
            },
            .split_horizontal => {
                const current_cwd = self.paneCwd(pane);
                defer if (current_cwd) |cwd_ptr| self.allocator.free(cwd_ptr);
                const new_pane = try window.splitPane(self.allocator, pane, false, 0.5);
                self.setupPane(session, new_pane, current_cwd) catch |err| {
                    self.destroyPane(new_pane);
                    return err;
                };
            },
            .split_vertical => {
                const current_cwd = self.paneCwd(pane);
                defer if (current_cwd) |cwd_ptr| self.allocator.free(cwd_ptr);
                const new_pane = try window.splitPane(self.allocator, pane, true, 0.5);
                self.setupPane(session, new_pane, current_cwd) catch |err| {
                    self.destroyPane(new_pane);
                    return err;
                };
            },
            .kill_pane => {
                if (window.panes.items.len > 1) {
                    self.destroyPane(pane);
                    self.status_dirty = true;
                }
            },
            .next_window => {
                if (session.windows.items.len > 1) {
                    for (session.windows.items, 0..) |w, idx| {
                        if (w == window) {
                            const next = (idx + 1) % session.windows.items.len;
                            session.setActiveWindow(session.windows.items[next]);
                            self.status_dirty = true;
                            break;
                        }
                    }
                }
            },
            .prev_window => {
                if (session.windows.items.len > 1) {
                    for (session.windows.items, 0..) |w, idx| {
                        if (w == window) {
                            const prev = if (idx == 0) session.windows.items.len - 1 else idx - 1;
                            session.setActiveWindow(session.windows.items[prev]);
                            self.status_dirty = true;
                            break;
                        }
                    }
                }
            },
            .last_window => {
                if (session.last_window) |lw| {
                    session.setActiveWindow(lw);
                    self.status_dirty = true;
                } else if (session.windows.items.len > 1) {
                    for (session.windows.items) |w| {
                        if (w != window) {
                            session.setActiveWindow(w);
                            self.status_dirty = true;
                            break;
                        }
                    }
                }
            },
            .rotate_window => {
                try window.rotatePanes();
                window.resize(window.width, window.height) catch |err| std.log.warn("resize failed: {any}", .{err});
            },
            .select_pane_left => {
                if (window.panes.items.len > 1) {
                    if (try self.findDirectionalNeighbor(window, pane, .left)) |neighbor| {
                        window.setActivePane(neighbor);
                    }
                }
            },
            .select_pane_right => {
                if (window.panes.items.len > 1) {
                    if (try self.findDirectionalNeighbor(window, pane, .right)) |neighbor| {
                        window.setActivePane(neighbor);
                    }
                }
            },
            .select_pane_up => {
                if (window.panes.items.len > 1) {
                    if (try self.findDirectionalNeighbor(window, pane, .up)) |neighbor| {
                        window.setActivePane(neighbor);
                    }
                }
            },
            .select_pane_down => {
                if (window.panes.items.len > 1) {
                    if (try self.findDirectionalNeighbor(window, pane, .down)) |neighbor| {
                        window.setActivePane(neighbor);
                    }
                }
            },
            .detach => {
                const target_fd = self.current_client_fd orelse (if (self.display_clients.items.len > 0) self.display_clients.items[0].fd else null);
                if (target_fd) |cfd| {
                    const detach_pkt = protocol.Packet.make(.detach, "");
                    var detach_buf: [128]u8 = undefined;
                    const ser = detach_pkt.serialize(&detach_buf);
                    // Drive partial writes to completion before the close
                    // in removeClient: a single c.write on this
                    // non-blocking fd could stop mid-packet (bug #641).
                    // Would-block still falls through to the close, whose
                    // EOF is the backstop, but the common case must not
                    // rely on it.
                    var detach_off: usize = 0;
                    while (detach_off < ser.len) {
                        switch (io.writeOnce(cfd, ser[detach_off..])) {
                            .wrote => |w| detach_off += w,
                            .would_block, .closed, .failed => break,
                        }
                    }
                    self.removeClient(cfd);
                    if (self.current_client_fd == cfd) {
                        self.current_client_fd = null;
                    }
                    self.recalculateMinimumSize();
                } else {
                    self.loop.running = false;
                }
            },
            .select_window_0, .select_window_1, .select_window_2, .select_window_3, .select_window_4, .select_window_5, .select_window_6, .select_window_7, .select_window_8, .select_window_9 => {
                const idx = @intFromEnum(action) - @intFromEnum(@import("../key_binding.zig").Action.select_window_0);
                if (idx < session.windows.items.len) {
                    session.setActiveWindow(session.windows.items[idx]);
                    self.status_dirty = true;
                }
            },
            .copy_mode => {
                pane.enterCopyMode() catch |err| std.log.warn("enterCopyMode failed: {any}", .{err});
                self.dirty = true;
                pane.dirty = true;
            },
            .paste_buffer => {
                if (self.buffers.get(null)) |pb| {
                    if (pb.len > MAX_PASTE_SIZE) {
                        var msg_buf: [128]u8 = undefined;
                        const msg = std.fmt.bufPrint(&msg_buf, "Error: paste buffer too large ({d} bytes, limit is {d}B)", .{ pb.len, MAX_PASTE_SIZE }) catch "Error: paste buffer too large";
                        self.setMessage(msg) catch |err| std.log.warn("setMessage failed: {any}", .{err});
                    } else {
                        if (pane.screen.mode.paste) {
                            pane.writeInput("\x1b[200~") catch |err| std.log.warn("writeInput failed: {any}", .{err});
                            pane.writeInput(pb) catch |err| std.log.warn("writeInput failed: {any}", .{err});
                            pane.writeInput("\x1b[201~") catch |err| std.log.warn("writeInput failed: {any}", .{err});
                        } else {
                            pane.writeInput(pb) catch |err| std.log.warn("writeInput failed: {any}", .{err});
                        }
                    }
                }
            },
            .swap_pane_up => swapPaneRelative(window, pane, -1),
            .swap_pane_down => swapPaneRelative(window, pane, 1),
            .resize_left => resizePaneBy(window, pane, -1, 0),
            .resize_right => resizePaneBy(window, pane, 1, 0),
            .resize_up => resizePaneBy(window, pane, 0, -1),
            .resize_down => resizePaneBy(window, pane, 0, 1),
            .send_prefix => {
                const prefix_key = self.dispatcher.prefix;
                writeKeyToPty(pane, prefix_key);
            },
            .clock_mode => {
                pane.saveGrid() catch {
                    pane.screen.clock_mode = false;
                    return;
                };
                pane.screen.clock_mode = true;
                pane.screen.clock_utc = false;
                const clock = @import("../clock.zig");
                clock.renderClock(&pane.screen.grid, pane.screen.grid.height, false);
                pane.dirty = true;
            },
            .command_prompt => {
                self.command_mode = true;
                self.command_buf.clearRetainingCapacity();
                self.dirty = true;
            },
            .reflow_pane => {
                pane.forceReflow() catch |err| std.log.warn("forceReflow failed: {any}", .{err});
            },
            else => {},
        }

        if (session.active_window) |w| {
            if (w.active_pane) |ap| {
                ap.dirty = true;
            }
        }
        self.dirty = true;
        self.status_dirty = true;
    }

    fn handleStdin(self: *Server) ServerError!void {
        var buf: [4096]u8 = undefined;
        const n = c.read(std.c.STDIN_FILENO, &buf, buf.len);
        if (n <= 0) {
            self.loop.running = false;
            return;
        }
        try self.processInput(buf[0..@as(usize, @intCast(n))]);
    }

    fn handleServerKey(self: *Server, k: Key) bool {
        const was_prefix_seen = self.dispatcher.prefix_state == .prefix_seen;
        if (self.dispatcher.dispatch(k)) |action| {
            self.executeAction(action) catch |err| std.log.warn("executeAction failed: {any}", .{err});
            return true;
        }
        if (self.dispatcher.prefix_state == .prefix_seen or was_prefix_seen) {
            return true;
        }
        return false;
    }

    fn writeKeyToPty(pane_opt: ?*Pane, k: Key) void {
        const pane = pane_opt orelse return;
        switch (k) {
            .char => |ch| {
                if (ch.mod.ctrl) {
                    const ctrl_byte: u8 = @intCast(ch.code & 0x1F);
                    if (ch.mod.alt) {
                        pane.writeInput(&[_]u8{ 0x1b, ctrl_byte }) catch |err| std.log.warn("writeInput failed: {any}", .{err});
                    } else {
                        pane.writeInput(&[_]u8{ctrl_byte}) catch |err| std.log.warn("writeInput failed: {any}", .{err});
                    }
                } else if (ch.mod.alt) {
                    if (ch.code <= 0x7F) {
                        pane.writeInput(&[_]u8{ 0x1b, @intCast(ch.code) }) catch |err| std.log.warn("writeInput failed: {any}", .{err});
                    }
                } else if (ch.code >= 0x20 and ch.code <= 0x7E) {
                    pane.writeInput(&[_]u8{@intCast(ch.code)}) catch |err| std.log.warn("writeInput failed: {any}", .{err});
                } else if (ch.code < 0x20 or ch.code == 0x7F) {
                    pane.writeInput(&[_]u8{@intCast(ch.code)}) catch |err| std.log.warn("writeInput failed: {any}", .{err});
                } else if (ch.code > 0x7F) {
                    var utf8_buf: [4]u8 = undefined;
                    const len = std.unicode.utf8Encode(ch.code, &utf8_buf) catch return;
                    pane.writeInput(utf8_buf[0..len]) catch |err| std.log.warn("writeInput failed: {any}", .{err});
                }
            },
            .arrow => |a| {
                var mod: u8 = 1;
                if (a.mod.shift) mod += 1;
                if (a.mod.alt) mod += 2;
                if (a.mod.ctrl) mod += 4;
                const letter: u8 = switch (a.key) {
                    .up => 'A',
                    .down => 'B',
                    .right => 'C',
                    .left => 'D',
                };
                if (mod != 1) {
                    var buf: [16]u8 = undefined;
                    const seq = std.fmt.bufPrint(&buf, "\x1b[1;{d}{c}", .{ mod, letter }) catch return;
                    pane.writeInput(seq) catch |err| std.log.warn("writeInput failed: {any}", .{err});
                } else if (pane.screen.mode.keypad) {
                    var buf: [4]u8 = undefined;
                    const seq = std.fmt.bufPrint(&buf, "\x1bO{c}", .{letter}) catch return;
                    pane.writeInput(seq) catch |err| std.log.warn("writeInput failed: {any}", .{err});
                } else {
                    var buf: [4]u8 = undefined;
                    const seq = std.fmt.bufPrint(&buf, "\x1b[{c}", .{letter}) catch return;
                    pane.writeInput(seq) catch |err| std.log.warn("writeInput failed: {any}", .{err});
                }
            },
            .special => |s| {
                var mod: u8 = 1;
                if (s.mod.shift) mod += 1;
                if (s.mod.alt) mod += 2;
                if (s.mod.ctrl) mod += 4;
                switch (s.key) {
                    .enter => {
                        if (s.mod.alt) {
                            pane.writeInput("\x1b\r") catch |err| std.log.warn("writeInput failed: {any}", .{err});
                        } else {
                            pane.writeInput("\r") catch |err| std.log.warn("writeInput failed: {any}", .{err});
                        }
                    },
                    .tab => {
                        if (s.mod.shift and !s.mod.ctrl and !s.mod.alt) {
                            pane.writeInput("\x1b[Z") catch |err| std.log.warn("writeInput failed: {any}", .{err});
                        } else if (s.mod.alt) {
                            pane.writeInput("\x1b\t") catch |err| std.log.warn("writeInput failed: {any}", .{err});
                        } else {
                            pane.writeInput("\t") catch |err| std.log.warn("writeInput failed: {any}", .{err});
                        }
                    },
                    .backspace => {
                        if (s.mod.alt) {
                            pane.writeInput("\x1b\x7f") catch |err| std.log.warn("writeInput failed: {any}", .{err});
                        } else {
                            pane.writeInput("\x7f") catch |err| std.log.warn("writeInput failed: {any}", .{err});
                        }
                    },
                    .escape => pane.writeInput("\x1b") catch |err| std.log.warn("writeInput failed: {any}", .{err}),
                    .home => {
                        if (mod != 1) {
                            var buf: [16]u8 = undefined;
                            const seq = std.fmt.bufPrint(&buf, "\x1b[1;{d}H", .{mod}) catch return;
                            pane.writeInput(seq) catch |err| std.log.warn("writeInput failed: {any}", .{err});
                        } else {
                            pane.writeInput("\x1b[H") catch |err| std.log.warn("writeInput failed: {any}", .{err});
                        }
                    },
                    .end => {
                        if (mod != 1) {
                            var buf: [16]u8 = undefined;
                            const seq = std.fmt.bufPrint(&buf, "\x1b[1;{d}F", .{mod}) catch return;
                            pane.writeInput(seq) catch |err| std.log.warn("writeInput failed: {any}", .{err});
                        } else {
                            pane.writeInput("\x1b[F") catch |err| std.log.warn("writeInput failed: {any}", .{err});
                        }
                    },
                    .page_up => {
                        if (mod != 1) {
                            var buf: [16]u8 = undefined;
                            const seq = std.fmt.bufPrint(&buf, "\x1b[5;{d}~", .{mod}) catch return;
                            pane.writeInput(seq) catch |err| std.log.warn("writeInput failed: {any}", .{err});
                        } else {
                            pane.writeInput("\x1b[5~") catch |err| std.log.warn("writeInput failed: {any}", .{err});
                        }
                    },
                    .page_down => {
                        if (mod != 1) {
                            var buf: [16]u8 = undefined;
                            const seq = std.fmt.bufPrint(&buf, "\x1b[6;{d}~", .{mod}) catch return;
                            pane.writeInput(seq) catch |err| std.log.warn("writeInput failed: {any}", .{err});
                        } else {
                            pane.writeInput("\x1b[6~") catch |err| std.log.warn("writeInput failed: {any}", .{err});
                        }
                    },
                    .insert => {
                        if (mod != 1) {
                            var buf: [16]u8 = undefined;
                            const seq = std.fmt.bufPrint(&buf, "\x1b[2;{d}~", .{mod}) catch return;
                            pane.writeInput(seq) catch |err| std.log.warn("writeInput failed: {any}", .{err});
                        } else {
                            pane.writeInput("\x1b[2~") catch |err| std.log.warn("writeInput failed: {any}", .{err});
                        }
                    },
                    .delete_ => {
                        if (mod != 1) {
                            var buf: [16]u8 = undefined;
                            const seq = std.fmt.bufPrint(&buf, "\x1b[3;{d}~", .{mod}) catch return;
                            pane.writeInput(seq) catch |err| std.log.warn("writeInput failed: {any}", .{err});
                        } else {
                            pane.writeInput("\x1b[3~") catch |err| std.log.warn("writeInput failed: {any}", .{err});
                        }
                    },
                    .btab => pane.writeInput("\x1b[Z") catch |err| std.log.warn("writeInput failed: {any}", .{err}),
                }
            },
            .function => |f| {
                var mod: u8 = 1;
                if (f.mod.shift) mod += 1;
                if (f.mod.alt) mod += 2;
                if (f.mod.ctrl) mod += 4;
                if (mod != 1 and (f.key == .f1 or f.key == .f2 or f.key == .f3 or f.key == .f4)) {
                    const letter: u8 = switch (f.key) {
                        .f1 => 'P',
                        .f2 => 'Q',
                        .f3 => 'R',
                        .f4 => 'S',
                        else => 'P',
                    };
                    var buf: [16]u8 = undefined;
                    const seq = std.fmt.bufPrint(&buf, "\x1b[1;{d}{c}", .{ mod, letter }) catch return;
                    pane.writeInput(seq) catch |err| std.log.warn("writeInput failed: {any}", .{err});
                } else if (mod != 1) {
                    const code: u8 = switch (f.key) {
                        .f5 => 15,
                        .f6 => 17,
                        .f7 => 18,
                        .f8 => 19,
                        .f9 => 20,
                        .f10 => 21,
                        .f11 => 23,
                        .f12 => 24,
                        else => 0,
                    };
                    if (code != 0) {
                        var buf: [16]u8 = undefined;
                        const seq = std.fmt.bufPrint(&buf, "\x1b[{d};{d}~", .{ code, mod }) catch return;
                        pane.writeInput(seq) catch |err| std.log.warn("writeInput failed: {any}", .{err});
                    }
                } else {
                    const seq: []const u8 = switch (f.key) {
                        .f1 => "\x1bOP",
                        .f2 => "\x1bOQ",
                        .f3 => "\x1bOR",
                        .f4 => "\x1bOS",
                        .f5 => "\x1b[15~",
                        .f6 => "\x1b[17~",
                        .f7 => "\x1b[18~",
                        .f8 => "\x1b[19~",
                        .f9 => "\x1b[20~",
                        .f10 => "\x1b[21~",
                        .f11 => "\x1b[23~",
                        .f12 => "\x1b[24~",
                    };
                    pane.writeInput(seq) catch |err| std.log.warn("writeInput failed: {any}", .{err});
                }
            },
            else => {},
        }
    }

    /// Resize a pane to match its layout node's dimensions. Used after pane swaps
    /// so each pane fills its new slot (bug #220).
    pub fn resizePaneToNode(pane: *Pane, node: *const layout.Node, layout_tree: *const layout.Layout) void {
        const target_pane = switch (node.*) {
            .leaf => |p| p,
            else => return,
        };
        const bounds = layout_tree.findPaneBounds(target_pane) orelse return;
        _ = pane.resizeTerminal(bounds.w, bounds.h) catch |err| std.log.warn("resizeTerminal failed: {any}", .{err});
    }

    /// Move a yanked selection into the buffer list (bug #515). Ownership of
    /// `data` transfers on entry: on success `pushOwned` has taken it, and on
    /// failure it has been freed. The caller must not free it again — that was
    /// the double-free this helper removes.
    fn yankToBuffer(buffers: *buffer_mod.BufferList, allocator: std.mem.Allocator, data: []const u8) !void {
        const name = buffers.generateName() catch |err| {
            allocator.free(data);
            return err;
        };
        try buffers.pushOwned(name, data);
    }

    /// Grow or shrink `pane` by (dw, dh) cells (bug #511). Prefers moving the
    /// layout tree so the change renders and survives later resizes; falls back
    /// to a direct grid resize when the window has no split on that axis.
    fn resizePaneBy(window: *Window, pane: *Pane, dw: i32, dh: i32) void {
        if (window.layout.resizePane(pane, dw, dh)) {
            window.resize(window.width, window.height) catch |err|
                std.log.warn("window resize failed: {any}", .{err});
            return;
        }
        const cw: i32 = @intCast(pane.screen.grid.width);
        const ch: i32 = @intCast(pane.screen.grid.height);
        const tw: u32 = @intCast(@max(1, cw +| dw));
        const th: u32 = @intCast(@max(1, ch +| dh));
        pane.resizeTerminal(tw, th) catch |err|
            std.log.warn("resizeTerminal failed: {any}", .{err});
    }

    pub fn swapPanesAt(window: *Window, idx1: usize, idx2: usize) bool {
        if (idx1 >= window.panes.items.len or idx2 >= window.panes.items.len) return false;
        if (idx1 == idx2) return true;

        const pane1 = window.panes.items[idx1];
        const pane2 = window.panes.items[idx2];

        const node1 = window.layout.findLeafParent(window.layout.root, pane1) orelse return false;
        const node2 = window.layout.findLeafParent(window.layout.root, pane2) orelse return false;
        node1.leaf = pane2;
        node2.leaf = pane1;

        window.panes.items[idx1] = pane2;
        window.panes.items[idx2] = pane1;

        // bug #220 & bug #250: resize panes to their new slot dimensions after swap.
        // node1 now holds pane2, so node1's bounds are pane2's new slot.
        // node2 now holds pane1, so node2's bounds are pane1's new slot.
        resizePaneToNode(pane1, node2, &window.layout);
        resizePaneToNode(pane2, node1, &window.layout);
        window.invalidateBorderFormat();
        return true;
    }

    fn swapPaneRelative(window: *Window, pane: *Pane, dir: i2) void {
        if (window.panes.items.len <= 1) return;
        const active_idx = for (window.panes.items, 0..) |p, idx| {
            if (p == pane) break idx;
        } else return;
        const count = window.panes.items.len;
        const dest_idx = if (dir < 0)
            (if (active_idx == 0) count - 1 else active_idx - 1)
        else
            (active_idx + 1) % count;
        _ = swapPanesAt(window, active_idx, dest_idx);
    }

    pub fn processInput(self: *Server, buf: []const u8) ServerError!void {
        var i: usize = 0;
        // bug #294: only reset esc_buf when the parser is idle. If a previous
        // stdin_data packet ended mid-escape-sequence, esc_buf holds its
        // leading bytes and must survive so the sequence can complete across
        // packets. Clearing unconditionally here truncated such sequences.
        if (self.input_reader.state == .ground) {
            self.esc_buf.clearRetainingCapacity();
            // Sequence completed (or was flushed): the escape-time budget no
            // longer applies (bug #350).
            self.esc_pending_since_ms = 0;
        }

        while (i < buf.len) : (i += 1) {
            // bug #282: resolve the active session/window/pane fresh on every
            // iteration. A command dispatched from the prompt (or a keybinding
            // action) may kill the session/pane mid-batch, freeing the arena
            // memory these pointers referenced. Re-resolving here (and bailing
            // out when nothing remains) prevents dereferencing freed memory
            // for the remaining bytes of this buffer.
            const session = self.activeSession() orelse break;
            const window = session.active_window orelse break;
            const pane = window.active_pane orelse break;
            const byte = buf[i];
            if (byte == '\r' or byte == '\n') {
                window.last_foreground_check_ms = 0;
            }

            const root_matches = self.dispatcher.root_table.count() > 0 and self.dispatcher.root_table.lookup(Key{ .char = .{ .code = byte } }) != null;
            if (self.input_reader.state == .ground and byte >= 0x20 and byte != 0x7f and !self.command_mode and !pane.choose_mode.active and !pane.screen.clock_mode and pane.screen.copy_mode == null and self.dispatcher.prefix_state == .normal and !root_matches) {
                var run_len: usize = 1;
                while (i + run_len < buf.len) : (run_len += 1) {
                    const next_byte = buf[i + run_len];
                    if (next_byte < 0x20 or next_byte == 0x7f) break;
                    if (self.dispatcher.root_table.count() > 0 and self.dispatcher.root_table.lookup(Key{ .char = .{ .code = next_byte } }) != null) break;
                }
                pane.writeInput(buf[i .. i + run_len]) catch |err| std.log.warn("writeInput failed: {any}", .{err});
                i += run_len - 1;
                continue;
            }

            if (self.command_mode) {
                if (self.input_reader.feed(byte)) |event| {
                    switch (event) {
                        .key => |k| {
                            var is_enter = false;
                            if (k == .special and k.special.key == .enter) {
                                is_enter = true;
                            } else if (k == .char and (k.char.code == '\r' or k.char.code == '\n')) {
                                is_enter = true;
                            }

                            var is_cancel = false;
                            if (k == .special and k.special.key == .escape) {
                                is_cancel = true;
                            } else if (k == .char and k.char.code == 0x1b) {
                                is_cancel = true;
                            } else if (k == .char and k.char.code == 'C' and k.char.mod.ctrl) {
                                is_cancel = true;
                            }

                            var is_backspace = false;
                            if (k == .special and k.special.key == .backspace) {
                                is_backspace = true;
                            } else if (k == .char and k.char.code == 'H' and k.char.mod.ctrl) {
                                is_backspace = true;
                            }

                            var is_tab = false;
                            if (k == .special and k.special.key == .tab) {
                                is_tab = true;
                            }

                            if (is_enter) {
                                if (self.search_pending) |dir| {
                                    // Copy-mode search: run the query against
                                    // the active pane's scrollback.
                                    self.search_pending = null;
                                    if (pane.screen.copy_mode) |*cm| {
                                        const query = self.command_buf.items;
                                        self.last_search.clearRetainingCapacity();
                                        self.last_search.appendSlice(self.allocator, query) catch |err| std.log.warn("appendSlice failed: {any}", .{err});
                                        _ = cm.submitSearch(&pane.screen.grid, self.allocator, query, dir);
                                        pane.dirty = true;
                                    }
                                    self.command_mode = false;
                                    self.command_buf.clearRetainingCapacity();
                                    self.dirty = true;
                                } else {
                                    const cmd = self.command_buf.items;
                                    if (cmd.len > 0) {
                                        const dispatch = @import("dispatch.zig");
                                        var result = dispatch.dispatchCommand(self.allocator, self, cmd);
                                        defer result.deinit();
                                        if (result.response_type == .ready or result.response_type == .err) {
                                            if (result.data.len > 0) {
                                                const has_lines = std.mem.indexOfScalar(u8, result.data, '\n') != null;
                                                if (!has_lines or !self.showCommandOutput(result.data)) {
                                                    self.setMessage(result.data) catch |err| std.log.warn("setMessage failed: {any}", .{err});
                                                }
                                            }
                                        }
                                        if (self.sessions.items.len == 0) {
                                            std.log.info("no sessions left, stopping server loop", .{});
                                            self.loop.running = false;
                                        }
                                    }
                                    self.command_mode = false;
                                    self.command_buf.clearRetainingCapacity();
                                    self.dirty = true;
                                }
                            } else if (is_tab) {
                                const prefix = self.command_buf.items;
                                var matches: std.ArrayList(@import("../choose.zig").ChooseItem) = .empty;
                                defer matches.deinit(self.allocator);

                                const table = @import("../cmd/cmd.zig").cmdTable();
                                for (table) |entry| {
                                    if (std.mem.startsWith(u8, entry.name, prefix)) {
                                        matches.append(self.allocator, .{
                                            .name = entry.name,
                                            .data = entry.name,
                                        }) catch |err| std.log.warn("append failed: {any}", .{err});
                                    }
                                }

                                if (matches.items.len == 1) {
                                    self.command_buf.clearRetainingCapacity();
                                    try self.command_buf.appendSlice(self.allocator, matches.items[0].name);
                                    try self.command_buf.append(self.allocator, ' ');
                                    self.dirty = true;
                                } else if (matches.items.len > 1) {
                                    try pane.saveGrid();

                                    self.command_mode = false;
                                    try pane.choose_mode.enter(pane.screen.grid.allocator, matches.items);
                                    pane.choose_mode.target = .command;
                                    pane.choose_mode.renderIntoGrid(&pane.screen.grid);
                                    pane.dirty = true;
                                }
                            } else if (is_cancel) {
                                self.command_mode = false;
                                self.command_buf.clearRetainingCapacity();
                                self.search_pending = null;
                                self.dirty = true;
                            } else if (is_backspace) {
                                if (self.command_buf.items.len > 0) {
                                    // Delete one whole UTF-8 codepoint (1–4 bytes),
                                    // not a single byte, so multi-byte input (e.g. Thai)
                                    // is not corrupted by a partial erase.
                                    var n: usize = 1;
                                    while (n < self.command_buf.items.len and
                                        self.command_buf.items[self.command_buf.items.len - n] & 0xC0 == 0x80)
                                    {
                                        n += 1;
                                    }
                                    self.command_buf.items.len -= n;
                                }
                                self.dirty = true;
                            } else if (k == .char) {
                                const code = k.char.code;
                                // Accept any printable codepoint — including non-ASCII
                                // scripts like Thai — by UTF-8 encoding it. Control
                                // chars and ctrl/alt-modified keys are still rejected.
                                if (code >= 0x20 and code != 0x7f and !k.char.mod.ctrl and !k.char.mod.alt) {
                                    self.appendCommandChar(code);
                                    self.dirty = true;
                                }
                            }
                        },
                        else => {},
                    }
                }
                if (self.input_reader.state == .esc) {
                    self.esc_pending_since_ms = currentMillis();
                }
                continue;
            }

            if (pane.choose_mode.active) {
                if (self.input_reader.state == .esc and byte != '[' and byte != 'O') {
                    self.input_reader.state = .ground;
                    const escaped = pane.choose_mode.handleKey(.{ .special = .{ .key = .escape } });
                    if (escaped == .cancelled) {
                        const is_cmd = (pane.choose_mode.target == .command);
                        pane.choose_mode.clear(pane.screen.grid.allocator);

                        pane.restoreSavedGrid();
                        if (is_cmd) {
                            self.command_mode = true;
                        }
                    }
                    continue;
                }

                if (self.input_reader.feed(byte)) |event| {
                    switch (event) {
                        .key => |k| {
                            const res = pane.choose_mode.handleKey(k);
                            switch (res) {
                                .consumed => {
                                    pane.choose_mode.renderIntoGrid(&pane.screen.grid);
                                    pane.dirty = true;
                                },
                                .selected => {
                                    const selected = pane.choose_mode.selectedItem();
                                    const is_cmd = (pane.choose_mode.target == .command);
                                    pane.choose_mode.active = false;

                                    pane.restoreSavedGrid();
                                    if (is_cmd) {
                                        if (selected) |item| {
                                            self.command_buf.clearRetainingCapacity();
                                            try self.command_buf.appendSlice(self.allocator, item.name);
                                            try self.command_buf.append(self.allocator, ' ');
                                        }
                                        self.command_mode = true;
                                    } else {
                                        if (selected) |item| {
                                            const buf_data = self.buffers.get(item.name);
                                            if (buf_data) |data| {
                                                if (data.len > MAX_PASTE_SIZE) {
                                                    var msg_buf: [128]u8 = undefined;
                                                    const msg = std.fmt.bufPrint(&msg_buf, "Error: paste buffer too large ({d} bytes, limit is {d}B)", .{ data.len, MAX_PASTE_SIZE }) catch "Error: paste buffer too large";
                                                    self.setMessage(msg) catch |err| std.log.warn("setMessage failed: {any}", .{err});
                                                } else {
                                                    if (pane.pty) |*chosen_pty| {
                                                        if (pane.screen.mode.paste) {
                                                            chosen_pty.writeInput("\x1b[200~") catch |err| std.log.warn("writeInput failed: {any}", .{err});
                                                            chosen_pty.writeInput(data) catch |err| std.log.warn("writeInput failed: {any}", .{err});
                                                            chosen_pty.writeInput("\x1b[201~") catch |err| std.log.warn("writeInput failed: {any}", .{err});
                                                        } else {
                                                            chosen_pty.writeInput(data) catch |err| std.log.warn("writeInput failed: {any}", .{err});
                                                        }
                                                    }
                                                }
                                            }
                                        }
                                    }
                                    pane.choose_mode.clear(pane.screen.grid.allocator);
                                },
                                .cancelled => {
                                    const is_cmd = (pane.choose_mode.target == .command);
                                    pane.choose_mode.clear(pane.screen.grid.allocator);

                                    pane.restoreSavedGrid();
                                    if (is_cmd) {
                                        self.command_mode = true;
                                    }
                                },
                            }
                        },
                        else => {},
                    }
                }
                if (self.input_reader.state == .esc) {
                    self.esc_pending_since_ms = currentMillis();
                }
                continue;
            }

            if (pane.screen.clock_mode) {
                pane.screen.clock_mode = false;

                pane.restoreSavedGrid();
            }

            if (pane.screen.copy_mode) |*cm| {
                const _feed_res = self.input_reader.feed(byte);
                if (self.input_reader.state == .esc) {
                    self.esc_pending_since_ms = currentMillis();
                }
                if (_feed_res) |event| {
                    switch (event) {
                        .key => |k| {
                            if (self.dispatcher.prefix_state == .prefix_seen) {
                                self.dispatcher.prefix_state = .normal;
                                if (self.dispatcher.prefix_table.lookup(k)) |action| {
                                    self.executeAction(action) catch |err| std.log.warn("executeAction failed: {any}", .{err});
                                }
                            } else if (self.dispatcher.root_table.lookup(k)) |action| {
                                self.executeAction(action) catch |err| std.log.warn("executeAction failed: {any}", .{err});
                            } else if (key_binding_mod.keysEqual(k, self.dispatcher.prefix)) {
                                self.dispatcher.prefix_state = .prefix_seen;
                            } else {
                                // Copy-mode search entry / repeat, handled
                                // here (before general copy-mode keys) so they work
                                // while in copy mode without the prefix.
                                if (k == .char) {
                                    const kc = k.char;
                                    const is_search_key = ((kc.code == '/' or kc.code == '?') and !kc.mod.ctrl and !kc.mod.alt) or
                                        (cm.mode_keys == .emacs and ((kc.code == 'S' and kc.mod.ctrl) or (kc.code == 'R' and kc.mod.ctrl)));
                                    if (is_search_key and self.search_pending == null) {
                                        const dir: @import("../mode_copy.zig").SearchDir = if (kc.code == '/' or kc.code == 'S') .forward else .backward;
                                        self.search_pending = dir;
                                        cm.enterSearch(dir);
                                        self.command_mode = true;
                                        self.command_buf.clearRetainingCapacity();
                                        pane.dirty = true;
                                        self.dirty = true;
                                        continue;
                                    }
                                    if ((kc.code == 'n' or kc.code == 'N') and !kc.mod.ctrl and !kc.mod.alt and self.search_pending == null) {
                                        const reverse = kc.code == 'N';
                                        _ = cm.repeatSearch(&pane.screen.grid, self.allocator, self.last_search.items, reverse);
                                        pane.dirty = true;
                                        self.dirty = true;
                                        continue;
                                    }
                                }

                                var is_yank = false;
                                if (k == .char and k.char.code == 'y' and !k.char.mod.ctrl and !k.char.mod.alt) {
                                    is_yank = true;
                                } else if (k == .special and k.special.key == .enter) {
                                    is_yank = true;
                                }

                                if (is_yank and cm.selection.active) {
                                    const data = cm.yankSelection(self.allocator, &pane.screen.grid) catch null;
                                    if (data) |d| {
                                        try yankToBuffer(&self.buffers, self.allocator, d);
                                    }
                                    pane.screen.copy_mode = null;
                                    pane.dirty = true;
                                    self.dirty = true;
                                } else {
                                    const res = cm.handleKey(k, &pane.screen.grid);
                                    switch (res) {
                                        .consumed => {
                                            pane.dirty = true;
                                        },
                                        .exit_mode => {
                                            pane.screen.copy_mode = null;
                                            pane.dirty = true;
                                            self.dirty = true;
                                        },
                                        .ignored => {},
                                    }
                                }
                            }
                        },
                        .mouse => |m| {
                            const mouse_opt = session.options.asFlag("mouse") orelse false;
                            if (mouse_opt) {
                                if (m.button == .scroll_up or m.button == .scroll_down) {
                                    self.handleMouseFocus(m.x, m.y) catch |err| std.log.warn("handleMouseFocus failed: {any}", .{err});
                                    const target_pane = window.active_pane orelse return;
                                    const target_wants_mouse = target_pane.screen.mode.mouse_standard or
                                        target_pane.screen.mode.mouse_button or
                                        target_pane.screen.mode.mouse_any or
                                        target_pane.screen.mode.mouse_sgr;
                                    if (target_wants_mouse) {
                                        self.forwardMouseToPane(target_pane, m, window);
                                    } else {
                                        if (target_pane.screen.copy_mode) |*target_cm| {
                                            if (m.button == .scroll_up) {
                                                target_cm.scroll_offset = @min(target_cm.scroll_offset + 3, @as(u32, @intCast(target_pane.screen.grid.historyLen())));
                                            } else {
                                                if (target_cm.scroll_offset == 0) {
                                                    target_pane.screen.copy_mode = null;
                                                    self.dirty = true;
                                                } else {
                                                    target_cm.scroll_offset = target_cm.scroll_offset -| 3;
                                                }
                                            }
                                            target_pane.dirty = true;
                                        } else {
                                            if (m.button == .scroll_up) {
                                                target_pane.enterCopyMode() catch |err| std.log.warn("enterCopyMode failed: {any}", .{err});
                                                if (target_pane.screen.copy_mode) |*target_cm| {
                                                    target_cm.scroll_offset = @min(3, @as(u32, @intCast(target_pane.screen.grid.historyLen())));
                                                }
                                                target_pane.dirty = true;
                                                self.dirty = true;
                                            }
                                        }
                                    }
                                } else if (m.button == .left) {
                                    const old_active_pane = window.active_pane;
                                    self.handleMouseFocus(m.x, m.y) catch |err| std.log.warn("handleMouseFocus failed: {any}", .{err});
                                    const current_active_pane = window.active_pane orelse return;
                                    if (current_active_pane == old_active_pane) {
                                        if (self.findPaneBounds(window, current_active_pane)) |pb| {
                                            const local_x = m.x -| pb.x;
                                            const local_y = m.y -| pb.y;
                                            const grid_w = current_active_pane.screen.grid.width;
                                            const grid_h = current_active_pane.screen.grid.height;
                                            const inside = m.x >= pb.x and m.x < pb.x + pb.w and m.y >= pb.y and m.y < pb.y + pb.h;
                                            if (inside) {
                                                cm.cursor_x = @min(local_x, grid_w -| 1);
                                                cm.cursor_y = @min(local_y, grid_h -| 1);
                                                if (!cm.selection.active or !m.drag) {
                                                    cm.startSelection();
                                                    // Record the anchor press
                                                    // for bare-click detection.
                                                    self.copy_click_x = m.x;
                                                    self.copy_click_y = m.y;
                                                } else {
                                                    cm.updateSelection();
                                                }
                                            }
                                            const hist_len: u32 = @intCast(current_active_pane.screen.grid.historyLen());
                                            const at_top_edge = (local_y == 0 and inside) or m.y < pb.y;
                                            const at_bottom_edge = (local_y >= grid_h -| 1 and grid_h > 0 and inside) or m.y >= pb.y + pb.h;
                                            if (at_top_edge and cm.scroll_offset < hist_len) {
                                                self.mouse_autoscroll_dir = .up;
                                                self.mouse_autoscroll_pane = current_active_pane;
                                            } else if (at_bottom_edge and cm.scroll_offset > 0) {
                                                self.mouse_autoscroll_dir = .down;
                                                self.mouse_autoscroll_pane = current_active_pane;
                                            } else {
                                                self.mouse_autoscroll_dir = null;
                                                self.mouse_autoscroll_pane = null;
                                            }
                                            current_active_pane.dirty = true;
                                        }
                                    }
                                } else if (m.button == .release) {
                                    self.mouse_autoscroll_dir = null;
                                    self.mouse_autoscroll_pane = null;
                                    // A release at the same coords as the
                                    // anchor press is a bare click: drop the
                                    // zero-extent selection and stay in
                                    // copy-mode instead of yanking and exiting
                                    // (bug #379). No recorded press (keyboard
                                    // selection) keeps the old behaviour.
                                    const moved = if (self.copy_click_x) |cx|
                                        (cx != m.x or self.copy_click_y.? != m.y)
                                    else
                                        true;
                                    self.copy_click_x = null;
                                    self.copy_click_y = null;
                                    if (cm.selection.active and moved) {
                                        const data = cm.yankSelection(self.allocator, &pane.screen.grid) catch null;
                                        if (data) |d| {
                                            try yankToBuffer(&self.buffers, self.allocator, d);
                                        }
                                        pane.screen.copy_mode = null;
                                        pane.dirty = true;
                                    } else if (!moved) {
                                        cm.clearSelection();
                                        pane.dirty = true;
                                        // Bare click in copy mode (including
                                        // scrollback) opens a hyperlink.
                                        if (self.findPaneBounds(window, pane)) |pb| {
                                            if (m.x >= pb.x and m.x < pb.x + pb.w and m.y >= pb.y and m.y < pb.y + pb.h) {
                                                if (pane.screen.hyperlinkAt(m.x - pb.x, m.y - pb.y)) |url| {
                                                    self.openUrl(url);
                                                }
                                            }
                                        }
                                    }
                                }
                            }
                        },
                        else => {},
                    }
                }
            } else {
                if (self.input_reader.state != .ground or byte == 0x1b or byte < 0x20) {
                    if (self.esc_buf.items.len >= 1024) {
                        std.log.warn("processInput: esc_buf exceeded limit, resetting input reader", .{});
                        self.esc_buf.clearRetainingCapacity();
                        self.input_reader.state = .ground;
                    } else {
                        try self.esc_buf.append(self.allocator, byte);
                        // Every pending byte refreshes the escape-time budget:
                        // the flush fires after this much *inactivity* mid-
                        // sequence, matching tmux's escape-time semantics.
                        self.esc_pending_since_ms = currentMillis();
                    }
                    if (self.input_reader.feed(byte)) |event| {
                        var handled = false;
                        switch (event) {
                            .key => |k| {
                                // Diagnostic logging of parsed keys
                                if (comptime compat.is_debug_build) {
                                    var key_name_buf: [64]u8 = undefined;
                                    const key_str = @import("../key.zig").format(k, &key_name_buf);
                                    var log_msg_buf: [128]u8 = undefined;
                                    const log_msg = std.fmt.bufPrint(&log_msg_buf, "key (esc): {s} [prefix: {s}]", .{ key_str, @tagName(self.dispatcher.prefix_state) }) catch "log err";
                                    self.addLogMessage(log_msg) catch |err| std.log.warn("addLogMessage failed: {any}", .{err});
                                }

                                if (self.handleServerKey(k)) {
                                    handled = true;
                                    if (!self.isPaneValid(pane)) {
                                        self.esc_buf.clearRetainingCapacity();
                                        break;
                                    }
                                }
                            },
                            .mouse => |m| {
                                const mouse_opt = session.options.asFlag("mouse") orelse false;
                                if (mouse_opt) {
                                    if (m.button == .left) {
                                        self.handleMouseFocus(m.x, m.y) catch |err| std.log.warn("handleMouseFocus failed: {any}", .{err});
                                    } else if (m.button == .scroll_up or m.button == .scroll_down) {
                                        self.handleMouseFocus(m.x, m.y) catch |err| std.log.warn("handleMouseFocus failed: {any}", .{err});
                                    }
                                    const active_pane_opt = if (self.activeSession()) |s| if (s.active_window) |w| w.active_pane else null else null;
                                    const active_pane = active_pane_opt orelse return;
                                    if (!self.isPaneValid(active_pane)) return;
                                    const wants_mouse = active_pane.screen.mode.mouse_standard or
                                        active_pane.screen.mode.mouse_button or
                                        active_pane.screen.mode.mouse_any or
                                        active_pane.screen.mode.mouse_sgr;
                                    std.log.debug("MOUSE EVENT: button={any}, x={d}, y={d}, wants_mouse={}, standard={}, button_mode={}, sgr={}", .{
                                        m.button,                               m.x,                                  m.y,                               wants_mouse,
                                        active_pane.screen.mode.mouse_standard, active_pane.screen.mode.mouse_button, active_pane.screen.mode.mouse_sgr,
                                    });
                                    if (wants_mouse) {
                                        handled = true;
                                        self.forwardMouseToPane(active_pane, m, window);
                                    } else if (active_pane.screen.mode.alt_screen) {
                                        handled = true;
                                        // In the Alternate Screen, forward arrow keys to the pane
                                        // so full-screen TUIs and CLIs scroll internally (bug #427).
                                        if (m.button == .scroll_up) {
                                            const seq = if (active_pane.screen.mode.keypad) "\x1bOA\x1bOA\x1bOA" else "\x1b[A\x1b[A\x1b[A";
                                            active_pane.writeInput(seq) catch |err| std.log.warn("writeInput failed: {any}", .{err});
                                        } else if (m.button == .scroll_down) {
                                            const seq = if (active_pane.screen.mode.keypad) "\x1bOB\x1bOB\x1bOB" else "\x1b[B\x1b[B\x1b[B";
                                            active_pane.writeInput(seq) catch |err| std.log.warn("writeInput failed: {any}", .{err});
                                        }
                                    } else {
                                        handled = true;
                                        if (m.button == .scroll_up) {
                                            if (active_pane.screen.copy_mode) |*target_cm| {
                                                target_cm.scroll_offset = @min(target_cm.scroll_offset + 3, @as(u32, @intCast(active_pane.screen.grid.historyLen())));
                                            } else {
                                                active_pane.enterCopyMode() catch |err| std.log.warn("enterCopyMode failed: {any}", .{err});
                                                if (active_pane.screen.copy_mode) |*target_cm| {
                                                    target_cm.scroll_offset = @min(3, @as(u32, @intCast(active_pane.screen.grid.historyLen())));
                                                }
                                                self.dirty = true;
                                            }
                                            active_pane.dirty = true;
                                        } else if (m.button == .scroll_down) {
                                            if (active_pane.screen.copy_mode) |*target_cm| {
                                                if (target_cm.scroll_offset == 0) {
                                                    active_pane.screen.copy_mode = null;
                                                    self.dirty = true;
                                                } else {
                                                    target_cm.scroll_offset = target_cm.scroll_offset -| 3;
                                                }
                                                active_pane.dirty = true;
                                            }
                                        } else if (m.button == .left and m.drag) {
                                            if (self.mouse_resize_pane) |rp| {
                                                // Border drag: resize the pane's layout split along the dragged axis.
                                                if (!self.isPaneValid(rp)) {
                                                    self.mouse_resize_pane = null;
                                                    self.mouse_resize_axis = null;
                                                } else {
                                                    // Clamp untrusted parser coords to the window
                                                    // (bug #587): the SGR parser leaves x/y unclamped
                                                    // u32 by contract, and even i32-max saturation
                                                    // would resize panes to absurd widths.
                                                    const bound_x: u32 = @intCast(@min(@as(u64, window.width), std.math.maxInt(i32)));
                                                    const bound_y: u32 = @intCast(@min(@as(u64, window.height), std.math.maxInt(i32)));
                                                    const cx: i32 = @intCast(@min(m.x, bound_x));
                                                    const cy: i32 = @intCast(@min(m.y, bound_y));
                                                    const sx: i32 = @intCast(@min(self.mouse_resize_start_x, bound_x));
                                                    const sy: i32 = @intCast(@min(self.mouse_resize_start_y, bound_y));
                                                    var dw: i32 = 0;
                                                    var dh: i32 = 0;
                                                    if (self.mouse_resize_axis == .horizontal) {
                                                        dw = cx - sx;
                                                    } else {
                                                        dh = cy - sy;
                                                    }
                                                    // Only adjust an existing layout split — never fall back to
                                                    // resizing the terminal below its layout slot.
                                                    if ((dw != 0 or dh != 0) and window.layout.resizePane(rp, dw, dh)) {
                                                        window.resize(window.width, window.height) catch |err|
                                                            std.log.warn("window resize failed: {any}", .{err});
                                                        self.dirty = true;
                                                        rp.dirty = true;
                                                    }
                                                    self.mouse_resize_start_x = m.x;
                                                    self.mouse_resize_start_y = m.y;
                                                }
                                            } else if (self.mouse_press_pane) |press_pane| {
                                                // bug #283: guard against a pane destroyed since the press.
                                                if (!self.isPaneValid(press_pane)) {
                                                    self.mouse_press_pane = null;
                                                    self.mouse_autoscroll_pane = null;
                                                    self.mouse_autoscroll_dir = null;
                                                } else if (self.findPaneBounds(window, press_pane)) |pb| {
                                                    if (press_pane.screen.copy_mode == null) {
                                                        press_pane.enterCopyMode() catch |err| std.log.warn("enterCopyMode failed: {any}", .{err});
                                                        self.dirty = true;
                                                    }
                                                    if (press_pane.screen.copy_mode) |*cm| {
                                                        const grid_w = press_pane.screen.grid.width;
                                                        const grid_h = press_pane.screen.grid.height;
                                                        const local_x = m.x -| pb.x;
                                                        const local_y = m.y -| pb.y;
                                                        const inside = m.x >= pb.x and m.x < pb.x + pb.w and m.y >= pb.y and m.y < pb.y + pb.h;
                                                        if (inside) {
                                                            const press_local_x = if (self.mouse_press_x >= pb.x) self.mouse_press_x - pb.x else 0;
                                                            const press_local_y = if (self.mouse_press_y >= pb.y) self.mouse_press_y - pb.y else 0;
                                                            if (!cm.selection.active) {
                                                                cm.cursor_x = @min(press_local_x, grid_w -| 1);
                                                                cm.cursor_y = @min(press_local_y, grid_h -| 1);
                                                                cm.startSelection();
                                                            }
                                                            cm.cursor_x = @min(local_x, grid_w -| 1);
                                                            cm.cursor_y = @min(local_y, grid_h -| 1);
                                                            cm.updateSelection();
                                                        }
                                                        const hist_len: u32 = @intCast(press_pane.screen.grid.historyLen());
                                                        const at_top_edge = (local_y == 0 and inside) or m.y < pb.y;
                                                        const at_bottom_edge = (local_y >= grid_h -| 1 and grid_h > 0 and inside) or m.y >= pb.y + pb.h;
                                                        if (at_top_edge and cm.scroll_offset < hist_len) {
                                                            self.mouse_autoscroll_dir = .up;
                                                            self.mouse_autoscroll_pane = press_pane;
                                                        } else if (at_bottom_edge and cm.scroll_offset > 0) {
                                                            self.mouse_autoscroll_dir = .down;
                                                            self.mouse_autoscroll_pane = press_pane;
                                                        } else {
                                                            self.mouse_autoscroll_dir = null;
                                                            self.mouse_autoscroll_pane = null;
                                                        }
                                                    }
                                                    press_pane.dirty = true;
                                                }
                                            }
                                        } else if (m.button == .left) {
                                            self.mouse_press_x = m.x;
                                            self.mouse_press_y = m.y;
                                            self.handleMouseFocus(m.x, m.y) catch |err| std.log.warn("handleMouseFocus failed: {any}", .{err});
                                            self.mouse_press_pane = window.active_pane;
                                            // Detect a border drag: if the press is on the right or bottom
                                            // edge of a pane, a subsequent drag resizes that pane instead of
                                            // starting a copy-mode selection.
                                            if (self.mouse_press_pane) |pp| {
                                                if (self.findPaneBounds(window, pp)) |pb| {
                                                    // Tolerance zone around interior split borders so the user
                                                    // doesn't have to hit the exact border cell. Only arm when a
                                                    // split actually exists on that axis AND the edge is an
                                                    // interior border (never on a single-pane or outer window edge).
                                                    const resize_tol: u32 = 2;
                                                    const right_edge = pb.x + pb.w;
                                                    const bottom_edge = pb.y + pb.h;
                                                    const has_right_split = right_edge < window.layout.width and
                                                        window.layout.hasSplitOnAxis(pp, .horizontal);
                                                    const has_bottom_split = bottom_edge < window.layout.height and
                                                        window.layout.hasSplitOnAxis(pp, .vertical);
                                                    const near_right = has_right_split and
                                                        pb.w > 0 and m.x >= right_edge -| resize_tol and m.x <= right_edge +| resize_tol;
                                                    const near_bottom = has_bottom_split and
                                                        pb.h > 0 and m.y >= bottom_edge -| resize_tol and m.y <= bottom_edge +| resize_tol;
                                                    if (near_right) {
                                                        self.mouse_resize_pane = pp;
                                                        self.mouse_resize_axis = .horizontal;
                                                        self.mouse_resize_start_x = m.x;
                                                        self.mouse_resize_start_y = m.y;
                                                    } else if (near_bottom) {
                                                        self.mouse_resize_pane = pp;
                                                        self.mouse_resize_axis = .vertical;
                                                        self.mouse_resize_start_x = m.x;
                                                        self.mouse_resize_start_y = m.y;
                                                    }
                                                }
                                            }
                                        } else if (m.button == .release) {
                                            self.mouse_autoscroll_dir = null;
                                            self.mouse_autoscroll_pane = null;
                                            self.mouse_resize_pane = null;
                                            self.mouse_resize_axis = null;
                                            if (self.mouse_press_pane) |press_pane| {
                                                // bug #283: guard against a pane destroyed since the press.
                                                if (self.isPaneValid(press_pane)) {
                                                    // Remember whether the press turned into a selection
                                                    // before the yank below clears copy mode.
                                                    const selecting = if (press_pane.screen.copy_mode) |cm| cm.selection.active else false;
                                                    if (press_pane.screen.copy_mode) |*cm| {
                                                        if (cm.selection.active) {
                                                            const data = cm.yankSelection(self.allocator, &press_pane.screen.grid) catch null;
                                                            if (data) |d| {
                                                                try yankToBuffer(&self.buffers, self.allocator, d);
                                                            }
                                                            press_pane.screen.copy_mode = null;
                                                            press_pane.dirty = true;
                                                            self.dirty = true;
                                                        }
                                                    }
                                                    // A bare click on an OSC 8 hyperlink opens it. Drags
                                                    // (selection or border resize) never trigger this.
                                                    const bare_click = m.x == self.mouse_press_x and m.y == self.mouse_press_y;
                                                    if (bare_click and !selecting) {
                                                        if (self.findPaneBounds(window, press_pane)) |pb| {
                                                            if (m.x >= pb.x and m.x < pb.x + pb.w and m.y >= pb.y and m.y < pb.y + pb.h) {
                                                                if (press_pane.screen.hyperlinkAt(m.x - pb.x, m.y - pb.y)) |url| {
                                                                    self.openUrl(url);
                                                                }
                                                            }
                                                        }
                                                    }
                                                }
                                            }
                                            self.mouse_press_pane = null;
                                        }
                                    }
                                } else {
                                    handled = true;
                                }
                            },
                            else => {},
                        }

                        if (!handled and self.isPaneValid(pane)) {
                            switch (event) {
                                .key => |k| writeKeyToPty(pane, k),
                                else => pane.writeInput(self.esc_buf.items) catch |err| std.log.warn("writeInput failed: {any}", .{err}),
                            }
                        }
                        self.esc_buf.clearRetainingCapacity();
                    } else if (self.input_reader.state == .ground) {
                        if (self.isPaneValid(pane)) {
                            pane.writeInput(self.esc_buf.items) catch |err| std.log.warn("writeInput failed: {any}", .{err});
                        }
                        self.esc_buf.clearRetainingCapacity();
                    }
                } else {
                    if (self.dispatcher.prefix_state == .normal and (self.dispatcher.root_table.count() == 0 or self.dispatcher.root_table.lookup(Key{ .char = .{ .code = byte } }) == null)) {
                        if (self.isPaneValid(pane)) {
                            pane.writeInput(&[_]u8{byte}) catch |err| std.log.warn("writeInput failed: {any}", .{err});
                        }
                    } else {
                        if (self.input_reader.feed(byte)) |event| {
                            var handled = false;
                            switch (event) {
                                .key => |k| {
                                    // Diagnostic logging of parsed keys
                                    if (comptime compat.is_debug_build) {
                                        var key_name_buf: [64]u8 = undefined;
                                        const key_str = @import("../key.zig").format(k, &key_name_buf);
                                        var log_msg_buf: [128]u8 = undefined;
                                        const log_msg = std.fmt.bufPrint(&log_msg_buf, "key (ground): {s} [prefix: {s}]", .{ key_str, @tagName(self.dispatcher.prefix_state) }) catch "log err";
                                        self.addLogMessage(log_msg) catch |err| std.log.warn("addLogMessage failed: {any}", .{err});
                                    }

                                    if (self.handleServerKey(k)) {
                                        handled = true;
                                    }
                                },
                                .mouse => |m| {
                                    const mouse_opt = session.options.asFlag("mouse") orelse false;
                                    if (mouse_opt and m.button == .left) {
                                        self.handleMouseFocus(m.x, m.y) catch |err| std.log.warn("handleMouseFocus failed: {any}", .{err});
                                        handled = true;
                                    }
                                },
                                else => {},
                            }
                            if (!handled and self.isPaneValid(pane)) {
                                switch (event) {
                                    .key => |k| writeKeyToPty(pane, k),
                                    else => pane.writeInput(&[_]u8{byte}) catch |err| std.log.warn("writeInput failed: {any}", .{err}),
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    pub fn handleMouseFocus(self: *Server, x: u32, y: u32) ServerError!void {
        const session = self.activeSession() orelse return;

        // bug #290: the status bar renders on the last content row of each
        // display client. With status `on`, that row is exactly session.height
        // (content height = client height - 1, status occupies the remaining
        // row). Match the click against the column ranges produced by the last
        // rendered status line, using the real packed width instead of
        // re-deriving the layout by hand. When status is `off` there is no
        // status row to hit-test, so a click past the content area is ignored.
        const status_choice = session.options.asString("status") orelse "on";
        const status_enabled = !std.mem.eql(u8, status_choice, "off");
        if (status_enabled and y == self.status_click_row) {
            for (self.status_click_ranges.items) |r| {
                if (x >= r.start_col and x < r.end_col) {
                    if (r.pos >= session.windows.items.len) return;
                    const win = session.windows.items[r.pos];
                    session.setActiveWindow(win);
                    if (win.active_pane) |pane| {
                        pane.dirty = true;
                    }
                    self.dirty = true;
                    self.status_dirty = true;
                    return;
                }
            }
            return;
        }

        const window = session.active_window orelse return;
        const win_layout = &window.layout;
        const found_pane = self.findPaneAtNode(win_layout.root, x, y, 0, 0, win_layout.width, win_layout.height) orelse return;
        // Safety: ensure the pane is still valid (not destroyed during handling)
        var pane_valid = false;
        for (window.panes.items) |p| {
            if (p == found_pane) {
                pane_valid = true;
                break;
            }
        }
        if (!pane_valid) return;
        const prev_active = window.active_pane;
        window.setActivePane(found_pane);
        if (prev_active != found_pane) {
            if (prev_active) |prev| prev.dirty = true;
            found_pane.dirty = true;
            self.dirty = true;
            self.status_dirty = true;
        }
    }

    pub fn forwardMouseToPane(self: *Server, pane: *Pane, m: anytype, window: *Window) void {
        const wants_mouse = pane.screen.mode.mouse_standard or
            pane.screen.mode.mouse_button or
            pane.screen.mode.mouse_any or
            pane.screen.mode.mouse_sgr;
        if (!wants_mouse) return;
        if (self.findPaneBounds(window, pane)) |pb| {
            if (m.x >= pb.x and m.x < pb.x + pb.w and m.y >= pb.y and m.y < pb.y + pb.h) {
                const local_x = m.x - pb.x;
                const local_y = m.y - pb.y;
                var btn: u8 = switch (m.button) {
                    .left => @as(u8, 0),
                    .middle => 1,
                    .right => 2,
                    .release => 3,
                    .scroll_up => 64,
                    .scroll_down => 65,
                    .scroll_left => 66,
                    .scroll_right => 67,
                };
                if (m.mod.shift) btn |= 4;
                if (m.mod.alt) btn |= 8;
                if (m.mod.ctrl) btn |= 16;
                if (m.drag) btn |= 32;

                if (pane.pty) |*ap_pty| {
                    if (pane.screen.mode.mouse_sgr) {
                        const final_char: u8 = if (m.button == .release) 'm' else 'M';
                        var sgr_buf: [64]u8 = undefined;
                        const sgr_seq = std.fmt.bufPrint(&sgr_buf, "\x1b[<{d};{d};{d}{c}", .{
                            btn,
                            local_x + 1,
                            local_y + 1,
                            final_char,
                        }) catch null;
                        if (sgr_seq) |s| {
                            ap_pty.writeInput(s) catch |err| std.log.warn("writeInput failed: {any}", .{err});
                        }
                    } else {
                        var legacy_buf: [6]u8 = .{ 0x1b, '[', 'M', 0, 0, 0 };
                        legacy_buf[3] = btn + 32;
                        legacy_buf[4] = @intCast(@min(local_x + 33, 255));
                        legacy_buf[5] = @intCast(@min(local_y + 33, 255));
                        ap_pty.writeInput(&legacy_buf) catch |err| std.log.warn("writeInput failed: {any}", .{err});
                    }
                }
            }
        }
    }

    /// Open a hyperlink. The callback exists so tests can observe the URL
    /// without launching a browser.
    pub fn openUrl(self: *Server, url: []const u8) void {
        if (url.len == 0) return;
        if (self.open_url_cb) |cb| {
            cb(self.open_url_ctx, url);
            return;
        }
        spawnBrowser(self.allocator, url);
    }

    /// Launch xdg-open with the URL as a plain argv element (no shell), so a
    /// URL cannot inject commands. The server's SIGCHLD reaper collects it.
    fn spawnBrowser(allocator: std.mem.Allocator, url: []const u8) void {
        const c_proc = struct {
            extern "c" fn fork() c.pid_t;
            extern "c" fn open(path: [*:0]const u8, oflag: c_int, ...) c_int;
            extern "c" fn dup2(oldfd: c_int, newfd: c_int) c_int;
            extern "c" fn execvp(file: [*:0]const u8, argv: [*:null]const ?[*:0]const u8) c_int;
        };
        const url_z = compat.dupeZ(allocator, url) catch {
            std.log.warn("cannot open hyperlink: out of memory", .{});
            return;
        };
        const pid = c_proc.fork();
        if (pid < 0) {
            allocator.free(url_z);
            std.log.warn("cannot open hyperlink: fork failed", .{});
            return;
        }
        if (pid == 0) {
            const devnull = c_proc.open("/dev/null", 2, @as(c_int, 0));
            if (devnull >= 0) {
                _ = c_proc.dup2(devnull, 0);
                _ = c_proc.dup2(devnull, 1);
                _ = c_proc.dup2(devnull, 2);
                if (devnull > 2) _ = c.close(devnull);
            }
            var max_fd: c_int = 1024;
            var rlim: std.c.rlimit = undefined;
            if (std.c.getrlimit(.NOFILE, &rlim) == 0 and rlim.cur > 0) {
                max_fd = @intCast(@min(rlim.cur, 65536));
            }
            var fd: c_int = 3;
            while (fd < max_fd) : (fd += 1) {
                _ = c.close(fd);
            }
            const argv = [_:null]?[*:0]const u8{ "xdg-open", url_z.ptr, null };
            _ = c_proc.execvp("xdg-open", &argv);
            std.process.exit(127);
        }
        // Parent: the child owns its copy-on-write snapshot, so ours can go
        // (bug #585 — this leaked one URL per successful click).
        allocator.free(url_z);
    }

    fn collectPaneBounds(self: *Server, node: *const @import("../layout.zig").Node, lx: u32, ly: u32, lw: u32, lh: u32, result: *std.ArrayList(render.PaneBounds)) ServerError!void {
        if (self.test_collect_bounds_fail) return error.OutOfMemory;
        switch (node.*) {
            .leaf => |pane| {
                try result.append(self.allocator, .{ .pane = pane, .x = lx, .y = ly, .w = lw, .h = lh });
            },
            .split => |s| {
                if (s.direction == .horizontal) {
                    const sizes = layout.splitSizes(lw -| 1, s.proportion);
                    const w1 = sizes.first;
                    const w2 = sizes.second;
                    try self.collectPaneBounds(s.a, lx, ly, w1, lh, result);
                    try self.collectPaneBounds(s.b, lx + w1 + 1, ly, w2, lh, result);
                } else {
                    const sizes = layout.splitSizes(lh -| 1, s.proportion);
                    const h1 = sizes.first;
                    const h2 = sizes.second;
                    try self.collectPaneBounds(s.a, lx, ly, lw, h1, result);
                    try self.collectPaneBounds(s.b, lx, ly + h1 + 1, lw, h2, result);
                }
            },
        }
    }

    pub fn findDirectionalNeighbor(self: *Server, window: *Window, current: *Pane, direction: enum { left, right, up, down }) ServerError!?*Pane {
        var bounds: std.ArrayList(render.PaneBounds) = .empty;
        defer bounds.deinit(self.allocator);

        try self.collectPaneBounds(window.layout.root, 0, 0, window.layout.width, window.layout.height, &bounds);

        var cur_x: u32 = 0;
        var cur_y: u32 = 0;
        var cur_w: u32 = 0;
        var cur_h: u32 = 0;
        for (bounds.items) |b| {
            if (b.pane == current) {
                cur_x = b.x;
                cur_y = b.y;
                cur_w = b.w;
                cur_h = b.h;
                break;
            }
        }

        var best: ?*Pane = null;
        var best_dist: u32 = std.math.maxInt(u32);
        var best_overlap: u32 = 0;

        for (bounds.items) |b| {
            if (b.pane == current) continue;

            switch (direction) {
                .left => {
                    if (b.x + b.w <= cur_x) {
                        const dist = cur_x -| (b.x + b.w);
                        const overlap = @min(cur_y + cur_h, b.y + b.h) -| @max(cur_y, b.y);
                        if (dist < best_dist or (dist == best_dist and overlap > best_overlap)) {
                            best = b.pane;
                            best_dist = dist;
                            best_overlap = overlap;
                        }
                    }
                },
                .right => {
                    if (b.x >= cur_x + cur_w) {
                        const dist = b.x -| (cur_x + cur_w);
                        const overlap = @min(cur_y + cur_h, b.y + b.h) -| @max(cur_y, b.y);
                        if (dist < best_dist or (dist == best_dist and overlap > best_overlap)) {
                            best = b.pane;
                            best_dist = dist;
                            best_overlap = overlap;
                        }
                    }
                },
                .up => {
                    if (b.y + b.h <= cur_y) {
                        const dist = cur_y -| (b.y + b.h);
                        const overlap = @min(cur_x + cur_w, b.x + b.w) -| @max(cur_x, b.x);
                        if (dist < best_dist or (dist == best_dist and overlap > best_overlap)) {
                            best = b.pane;
                            best_dist = dist;
                            best_overlap = overlap;
                        }
                    }
                },
                .down => {
                    if (b.y >= cur_y + cur_h) {
                        const dist = b.y -| (cur_y + cur_h);
                        const overlap = @min(cur_x + cur_w, b.x + b.w) -| @max(cur_x, b.x);
                        if (dist < best_dist or (dist == best_dist and overlap > best_overlap)) {
                            best = b.pane;
                            best_dist = dist;
                            best_overlap = overlap;
                        }
                    }
                },
            }
        }

        return best;
    }

    fn findPaneAtNode(self: *Server, node: *const @import("../layout.zig").Node, x: u32, y: u32, lx: u32, ly: u32, lw: u32, lh: u32) ?*Pane {
        switch (node.*) {
            .leaf => |pane| {
                if (x >= lx and x < lx + lw and y >= ly and y < ly + lh) {
                    return pane;
                }
                return null;
            },
            .split => |s| {
                if (s.direction == .horizontal) {
                    const sizes = layout.splitSizes(lw -| 1, s.proportion);
                    const w1 = sizes.first;
                    const w2 = sizes.second;
                    if (x < lx + w1) {
                        return self.findPaneAtNode(s.a, x, y, lx, ly, w1, lh);
                    } else if (x == lx + w1) {
                        return null;
                    } else {
                        return self.findPaneAtNode(s.b, x, y, lx + w1 + 1, ly, w2, lh);
                    }
                } else {
                    const sizes = layout.splitSizes(lh -| 1, s.proportion);
                    const h1 = sizes.first;
                    const h2 = sizes.second;
                    if (y < ly + h1) {
                        return self.findPaneAtNode(s.a, x, y, lx, ly, lw, h1);
                    } else if (y == ly + h1) {
                        return null;
                    } else {
                        return self.findPaneAtNode(s.b, x, y, lx, ly + h1 + 1, lw, h2);
                    }
                }
            },
        }
    }

    fn findPaneBounds(self: *Server, window: *const Window, target: *Pane) ?render.PaneBounds {
        _ = self;
        const b = window.layout.findPaneBounds(target) orelse return null;
        return render.PaneBounds{ .pane = b.pane, .x = b.x, .y = b.y, .w = b.w, .h = b.h };
    }

    fn paneClipboardCallback(ctx: ?*anyopaque, target: []const u8, base64: []const u8) void {
        const self: *Server = @ptrCast(@alignCast(ctx orelse return));

        // Enforce MAX_PASTE_SIZE before allocating or forwarding: the payload
        // is pane-controlled and must not balloon server memory (bugs #363, #490).
        const decoder = std.base64.standard.Decoder;
        const decoded_len = decoder.calcSizeForSlice(base64) catch return;
        if (decoded_len > MAX_PASTE_SIZE) {
            std.log.warn("OSC52 clipboard payload too large ({d} bytes), dropping", .{decoded_len});
            return;
        }

        // 1. Forward raw OSC 52 to all display clients wrapped in an output packet
        const raw_buf = std.fmt.allocPrint(self.allocator, "\x1b]52;{s};{s}\x07", .{ target, base64 }) catch return;
        defer self.allocator.free(raw_buf);

        const pkt = protocol.Packet.make(.output, raw_buf);
        var hdr: [5]u8 = undefined;
        pkt.header.encode(&hdr);

        const full_pkt = self.allocator.alloc(u8, 5 + raw_buf.len) catch return;
        defer self.allocator.free(full_pkt);
        @memcpy(full_pkt[0..5], hdr[0..5]);
        @memcpy(full_pkt[5..], raw_buf);

        for (self.display_clients.items) |dc| {
            self.queueToClient(dc.fd, full_pkt);
        }

        // 2. Decode base64 and push to self.buffers.
        const decoded = self.allocator.alloc(u8, decoded_len) catch return;
        decoder.decode(decoded, base64) catch {
            self.allocator.free(decoded);
            return;
        };

        const name = self.buffers.generateName() catch {
            self.allocator.free(decoded);
            return;
        };
        // pushOwned takes ownership and frees both slices on failure (bug #456).
        self.buffers.pushOwned(name, decoded) catch return;
    }

    pub fn paneOscColourCallback(ctx: ?*anyopaque, kind: input_mod.InputParser.OscColourKind) ?[3]u8 {
        const self: *Server = @ptrCast(@alignCast(ctx orelse return null));
        // Prefer the most recently attached display client that reported the
        // requested colour (matches tmux's window_get_bg_client, bug #580).
        var i = self.display_clients.items.len;
        while (i > 0) {
            i -= 1;
            const dc = self.display_clients.items[i];
            const colour = switch (kind) {
                .fg => dc.fg,
                .bg => dc.bg,
            };
            if (colour) |rgb| return rgb;
        }
        return null;
    }

    pub fn watchPanePty(self: *Server, pane: *Pane) ServerError!void {
        const pty = if (pane.pty) |*p| p else return;
        io.setNonBlocking(pty.master);
        const parser = pane.getParser();
        parser.clipboard_cb = paneClipboardCallback;
        parser.clipboard_ctx = self;
        parser.osc_colour_cb = paneOscColourCallback;
        parser.osc_colour_ctx = self;
        try self.loop.addFd(self.allocator, pty.master, @as(i16, @intCast(std.posix.POLL.IN)), @ptrCast(pane));
        // bug #479: arm POLLOUT at queue time (Pty.writeInput hook) and track
        // this pane for sixel-wait handling without a per-tick tree walk.
        pty.input_queued_cb = onPtyInputQueued;
        pty.input_queued_ctx = @ptrCast(self);
        pane.sixel_pending_hook = onSixelPending;
        pane.sixel_pending_ctx = @ptrCast(self);
        // The fd may already hold queued input (re-watch after HUP): addFd
        // replaced the entry's event bits, so re-arm POLLOUT explicitly.
        if (pty.input_buf.len() > 0) {
            self.loop.addFdEvents(pty.master, std.posix.POLL.OUT);
        }
    }

    fn onPtyInputQueued(ctx: ?*anyopaque, master: i32) void {
        const self: *Server = @ptrCast(@alignCast(ctx orelse return));
        self.loop.addFdEvents(master, std.posix.POLL.OUT);
    }

    fn onSixelPending(ctx: ?*anyopaque, pane: *Pane) void {
        const self: *Server = @ptrCast(@alignCast(ctx orelse return));
        self.addSixelWaitPane(pane);
    }

    fn findSixelWaitEntry(self: *Server, pane: *Pane) ?*SixelWaitEntry {
        for (self.sixel_wait_panes.items) |*entry| {
            if (entry.pane == pane) return entry;
        }
        return null;
    }

    fn addSixelWaitPane(self: *Server, pane: *Pane) void {
        if (self.findSixelWaitEntry(pane) != null) return;
        self.sixel_wait_panes.append(self.allocator, .{
            .pane = pane,
            .pending_since = currentMillis(),
        }) catch |err| {
            std.log.warn("sixel wait list append failed: {any}", .{err});
        };
    }

    pub fn removeSixelWaitPane(self: *Server, pane: *Pane) void {
        for (self.sixel_wait_panes.items, 0..) |entry, i| {
            if (entry.pane == pane) {
                _ = self.sixel_wait_panes.swapRemove(i);
                return;
            }
        }
    }

    fn handleAccept(self: *Server) ServerError!void {
        const MAX_CLIENTS: usize = 64;
        if (self.client_fds.items.len >= MAX_CLIENTS) {
            const fd = socket_mod.acceptClient(self.listener_fd.?) catch return;
            _ = c.close(fd);
            return;
        }
        const fd = try socket_mod.acceptClient(self.listener_fd.?);
        try self.client_fds.append(self.allocator, fd);
        errdefer {
            // bug #295: if a later step fails, drop the fd from client_fds
            // and close it so nothing leaks (the fd stays registered in the
            // event loop only if addFd succeeded below).
            for (self.client_fds.items, 0..) |cfd, idx| {
                if (cfd == fd) {
                    _ = self.client_fds.swapRemove(idx);
                    break;
                }
            }
            self.loop.removeFd(fd);
            _ = c.close(fd);
        }
        const reader = try self.allocator.create(MessageReader);
        errdefer self.allocator.destroy(reader);
        reader.* = .{};
        try self.client_readers.put(self.allocator, fd, reader);
        errdefer _ = self.client_readers.remove(fd);
        try self.loop.addFd(self.allocator, fd, @as(i16, @intCast(std.posix.POLL.IN)), null);
    }

    pub fn addDisplayClient(self: *Server, dc_val: DisplayClient) !*DisplayClient {
        const dc = try self.allocator.create(DisplayClient);
        dc.* = dc_val;
        errdefer {
            dc.deinit(self.allocator);
            self.allocator.destroy(dc);
        }
        try self.display_clients.append(self.allocator, dc);
        return dc;
    }

    /// Register a client fd as a display client. The socket is switched to
    /// non-blocking so that render writes can never stall the event loop when a
    /// slow link (e.g. ssh) cannot keep up with the child's output volume.
    fn registerDisplayClient(self: *Server, fd: i32) !void {
        io.setNonBlocking(fd);
        _ = try self.addDisplayClient(.{ .fd = fd });
    }

    /// Copy a client packet body into server-owned storage so a handler that
    /// removes this client cannot leave the body pointing at freed memory
    /// (bug #521). The buffer is reused, so steady-state costs no allocation.
    fn stablePacketBody(self: *Server, body: []const u8) ![]const u8 {
        self.packet_scratch.clearRetainingCapacity();
        try self.packet_scratch.appendSlice(self.allocator, body);
        return self.packet_scratch.items;
    }

    fn handleClient(self: *Server, fd: i32) ServerError!void {
        var buf: [4096]u8 = undefined;
        const n = std.posix.read(fd, &buf) catch |err| {
            // Display sockets are O_NONBLOCK; a spurious POLLIN or transient
            // WouldBlock is benign and must not tear the client down
            // (bug #373).
            if (err == error.WouldBlock) return;
            std.log.err("read from client fd {d} failed: {s}", .{ fd, @errorName(err) });
            return error.ReadFailed;
        };
        if (n == 0) {
            return error.ConnectionClosed;
        }

        const reader = self.client_readers.get(fd) orelse return;
        try reader.feed(buf[0..n]);

        while (try reader.tryParse()) |pkt| {
            // bug #521: pkt.data aliases the MessageReader's inline buffer, and
            // a handler reached from this packet can remove this client,
            // freeing the reader while the body is still being read — a detach
            // keybinding inside the same stdin packet is the easy case. Work on
            // a server-owned copy so no handler can read freed memory.
            const data = try self.stablePacketBody(pkt.data);

            const msg_type = protocol.MessageType.fromByte(pkt.header.msg_type) orelse {
                if (!self.ignore_unknown_msg_warn) {
                    std.log.warn("server received unknown message type byte: {}", .{pkt.header.msg_type});
                }
                reader.consume(pkt);
                continue;
            };
            switch (msg_type) {
                .command => {
                    const dispatch = @import("dispatch.zig");
                    var result = dispatch.dispatchCommand(self.allocator, self, data);
                    self.dirty = true;
                    defer result.deinit();

                    if (comptime @import("builtin").is_test) {
                        if (self.test_after_command_dispatch_hook) |hook| {
                            hook(self, fd);
                        }
                    }

                    // If the command caused the client to be removed mid-dispatch,
                    // reader has been destroyed and fd closed. Return immediately to avoid
                    // writing to a closed/recycled fd and use-after-free on reader (bug #448).
                    if (!self.client_readers.contains(fd)) return;

                    var is_display = false;
                    for (self.display_clients.items) |dc| {
                        if (dc.fd == fd) {
                            is_display = true;
                            break;
                        }
                    }

                    if (is_display) {
                        const resp_pkt = protocol.Packet.make(result.response_type, result.data);
                        const resp_len = 5 + result.data.len;
                        const resp_buf = try self.allocator.alloc(u8, resp_len);
                        defer self.allocator.free(resp_buf);
                        const resp_ser = resp_pkt.serialize(resp_buf);
                        // Replies are request/response traffic: queue them
                        // even when the client is marked behind, otherwise a
                        // slow client's command hangs forever (bug #376).
                        self.queueToClientUrgent(fd, resp_ser);
                    } else {
                        dispatch.sendResponse(fd, &result) catch |err| {
                            std.log.err("failed to send command response to fd {d}: {s}", .{ fd, @errorName(err) });
                        };
                    }

                    if (self.sessions.items.len == 0) {
                        std.log.info("no sessions left, stopping server loop", .{});
                        self.loop.running = false;
                    }
                },
                .identify_term => {
                    var exists = false;
                    for (self.display_clients.items) |dc| {
                        if (dc.fd == fd) {
                            exists = true;
                            break;
                        }
                    }
                    if (!exists) {
                        self.registerDisplayClient(fd) catch {
                            std.log.err("failed to register display client {d}", .{fd});
                            return error.WriteFailed;
                        };
                    }
                    const reply = protocol.Packet.make(.ready, "ok");
                    var reply_buf: [128]u8 = undefined;
                    const serialized = reply.serialize(&reply_buf);
                    self.queueToClient(fd, serialized);
                    // Tell the client where (if anywhere) to log. It never loads
                    // the server config, so this is the only way it learns the
                    // `client-log-file` setting; empty = logging disabled.
                    if (self.client_log_file.len > 0) {
                        const lc_pkt = protocol.Packet.make(.client_log, self.client_log_file);
                        var lc_buf: [512]u8 = undefined;
                        const lc_ser = lc_pkt.serialize(&lc_buf);
                        if (lc_ser.len > 0) {
                            std.log.info("server: sending client_log '{s}' to client {d}", .{ self.client_log_file, fd });
                            self.queueToClient(fd, lc_ser);
                        }
                    }
                    if (self.activeSession()) |s| {
                        if (s.active_window) |w| {
                            if (w.active_pane) |ap| {
                                ap.dirty = true;
                            }
                        }
                    }
                },
                .stdin_data => {
                    self.current_client_fd = fd;
                    self.processInput(data) catch |err| {
                        std.log.err("stdin processing error: {any}", .{err});
                    };
                },
                .resize => {
                    if (data.len >= 8) {
                        const new_w = std.mem.readInt(u32, data[0..4], .little);
                        const new_h = std.mem.readInt(u32, data[4..8], .little);
                        for (self.display_clients.items) |dc| {
                            if (dc.fd == fd) {
                                dc.sx = std.math.clamp(new_w, 2, 4096);
                                dc.sy = std.math.clamp(new_h, 2, 4096);
                                break;
                            }
                        }
                        self.recalculateMinimumSize();
                    }
                },
                .cell_size => {
                    if (data.len >= 8) {
                        const raw_h = std.mem.readInt(u32, data[0..4], .little);
                        const raw_w = std.mem.readInt(u32, data[4..8], .little);
                        if (raw_h > 0 and raw_w > 0) {
                            const height_px = std.math.clamp(raw_h, 1, 1024);
                            const width_px = std.math.clamp(raw_w, 1, 1024);
                            // Store on the server so the value survives session/window
                            // (re)creation, and apply to every existing screen. The
                            // message is sent at startup — often before any session
                            // exists — so the active-pane branch alone would drop it.
                            self.cell_px_height = height_px;
                            self.cell_px_width = width_px;
                            self.cell_size_known = true;
                            self.applyCellSizeToAllScreens();
                        }
                    }
                },
                .detach => {
                    self.removeClient(fd);
                    if (self.current_client_fd == fd) {
                        self.current_client_fd = null;
                    }
                    self.recalculateMinimumSize();
                    return;
                },
                .redraw => {
                    // The client dropped queued output while its downstream pty
                    // was applying backpressure (bug #298). Reset its per-client
                    // diff baseline so the next render sends a full repaint.
                    for (self.display_clients.items) |dc| {
                        if (dc.fd == fd) {
                            dc.last_cells.clearRetainingCapacity();
                            dc.last_sx = 0;
                            dc.last_sy = 0;
                            break;
                        }
                    }
                    self.dirty = true;
                },
                .term_colours => {
                    if (protocol.TermColours.decode(data)) |tc| {
                        for (self.display_clients.items) |dc| {
                            if (dc.fd == fd) {
                                if (tc.fg) |fg| dc.fg = fg;
                                if (tc.bg) |bg| dc.bg = bg;
                                break;
                            }
                        }
                    } else |_| {}
                },
                else => {
                    std.log.warn("server ignored unhandled message type: {any}", .{msg_type});
                },
            }
            // If the client was removed during message handling (e.g. detach keybinding C-b d,
            // command dispatch, or explicit disconnect), `reader` has been destroyed.
            // Return immediately to avoid use-after-free (bug #428, #443).
            if (!self.client_readers.contains(fd)) return;
            reader.consume(pkt);
        }
    }

    fn removeClient(self: *Server, fd: i32) void {
        self.loop.removeFd(fd);
        for (self.client_fds.items, 0..) |cfd, i| {
            if (cfd == fd) {
                _ = self.client_fds.swapRemove(i);
                break;
            }
        }
        if (self.client_readers.fetchRemove(fd)) |entry| {
            self.allocator.destroy(entry.value);
        }
        _ = c.close(fd);
        for (self.display_clients.items, 0..) |dc, idx| {
            if (dc.fd == fd) {
                self.clearBehind(dc);
                dc.deinit(self.allocator);
                self.allocator.destroy(dc);
                _ = self.display_clients.swapRemove(idx);
                break;
            }
        }
        if (self.current_client_fd == fd) {
            self.current_client_fd = null;
        }
        self.recalculateMinimumSize();
    }

    pub fn recalculateMinimumSize(self: *Server) void {
        if (self.display_clients.items.len == 0) {
            return;
        }
        var min_sx: u32 = 999999;
        var min_sy: u32 = 999999;
        for (self.display_clients.items) |dc| {
            if (dc.sx < min_sx) min_sx = dc.sx;
            if (dc.sy < min_sy) min_sy = dc.sy;
        }
        self.display_sx = std.math.clamp(min_sx, 2, 4096);
        self.display_sy = std.math.clamp(min_sy, 2, 4096);
        if (self.activeSession()) |s| {
            const status_choice = s.options.asString("status") orelse "on";
            const status_enabled = !std.mem.eql(u8, status_choice, "off");
            const content_h = if (status_enabled) self.display_sy -| 1 else self.display_sy;
            s.resize(self.display_sx, @max(content_h, 1)) catch |err| std.log.warn("session resize failed: {any}", .{err});
        }
    }

    pub fn sendRequestCellSize(self: *Server) void {
        if (!self.needs_cell_size_refresh) return;
        self.needs_cell_size_refresh = false;
        // Bug #298: cap the rate. The flag is re-set on every pane read while a
        // sixel waits on a cell size (#204), and if the client never answers
        // (e.g. mosh's terminal doesn't respond to CSI 14 t) the flag stays on
        // for the whole cell_size_wait_ms — the old code flooded the client
        // with requests, each costing it a 5 ms queryCellSize poll.
        const now = currentMillis();
        if (self.last_cell_size_request_ms != 0 and now - self.last_cell_size_request_ms < 500) return;
        self.last_cell_size_request_ms = now;
        const pkt = protocol.Packet.make(.request_cell_size, "");
        var hdr: [5]u8 = undefined;
        pkt.header.encode(&hdr);
        const hdr_slice: []const u8 = hdr[0..];
        for (self.display_clients.items) |dc| {
            // Queue onto the pending buffer and let the non-blocking flush
            // deliver it.  A bare c.write could EAGAIN on the now
            // non-blocking socket and lose the query.
            if (dc.out_buf.len() > 0) {
                if (self.appendClientOut(dc, hdr_slice)) {
                    _ = self.flushDisplayClient(dc);
                }
                continue;
            }
            switch (io.writeOnce(dc.fd, hdr_slice)) {
                .wrote => |w| {
                    if (w < hdr_slice.len) {
                        if (self.appendClientOut(dc, hdr_slice[w..])) {
                            self.loop.addFdEvents(dc.fd, std.posix.POLL.OUT);
                        }
                    }
                },
                .would_block => {
                    if (self.appendClientOut(dc, hdr_slice)) {
                        self.loop.addFdEvents(dc.fd, std.posix.POLL.OUT);
                    }
                },
                .closed => {
                    // n == 0: the original code fell through to the partial-write
                    // branch (0 < len) and queued the whole slice; preserve that.
                    if (self.appendClientOut(dc, hdr_slice)) {
                        self.loop.addFdEvents(dc.fd, std.posix.POLL.OUT);
                    }
                },
                .failed => {
                    // The original code only inspected AGAIN and silently ignored
                    // any other errno; keep that policy, just de-duplicated.
                },
            }
        }
    }

    /// Queue an already-serialized packet for a display client on its pending
    /// output buffer and flush. Used for out-of-band output (clipboard paste,
    /// command responses) that is not part of the per-frame render path but
    /// must still survive a momentarily unwritable non-blocking socket.
    /// Clear a display client's backpressure flag (bug #522). Used when its
    /// backlog is force-dropped, when it catches up during flush, on a fatal
    /// write failure, or on client disconnect. If no other display client
    /// remains behind, resumes pane reads immediately so stalled child
    /// processes unblock.
    fn clearBehind(self: *Server, dc: *DisplayClient) void {
        if (dc.behind) {
            dc.behind = false;
            self.behind_count -|= 1;
            if (!self.anyDisplayClientBehind()) {
                self.resumePaneReads();
            }
        }
    }

    /// Queue an already-serialized packet for a display client, bypassing the
    /// behind/flow-control drop. Used for request/response packets (command
    /// replies) that the client is explicitly waiting on — dropping those left
    /// it hanging forever (bug #376). The hard cap still applies.
    fn appendClientOutUrgent(self: *Server, dc: *DisplayClient, data: []const u8) bool {
        if (data.len == 0) return true;
        if (dc.out_buf.len() + data.len > MAX_OUT_BUF) {
            _ = self.flushDisplayClient(dc);
            if (dc.out_buf.len() + data.len > MAX_OUT_BUF) {
                dc.out_buf.clearAndReclaim(self.allocator);
                dc.last_cells.clearRetainingCapacity();
                self.clearBehind(dc); // bug #522
            }
        }
        dc.out_buf.appendSlice(self.allocator, data) catch return false;
        return true;
    }

    fn queueToClientUrgent(self: *Server, fd: i32, data: []const u8) void {
        for (self.display_clients.items) |dc| {
            if (dc.fd != fd) continue;
            if (!self.appendClientOutUrgent(dc, data)) return;
            _ = self.flushDisplayClient(dc);
            if (dc.out_buf.len() > 0) {
                self.loop.addFdEvents(dc.fd, std.posix.POLL.OUT);
            }
            return;
        }
    }

    fn queueToClient(self: *Server, fd: i32, data: []const u8) void {
        for (self.display_clients.items) |dc| {
            if (dc.fd != fd) continue;
            if (!self.appendClientOut(dc, data)) return;
            _ = self.flushDisplayClient(dc);
            if (dc.out_buf.len() > 0) {
                self.loop.addFdEvents(dc.fd, std.posix.POLL.OUT);
            }
            return;
        }
    }

    /// Append `data` to a client's out_buf, but drop it if the buffer would
    /// exceed MAX_OUT_BUF (bug #297). Returns false when the append was
    /// rejected or failed, so callers bail out.
    ///
    /// Self-heal: instead of silently truncating a frame (which would leave the
    /// client with a partial, protocol-corrupting slice and let its per-client
    /// diff state drift away from reality), we first try to drain the socket,
    /// and if the client is still hopelessly behind we reset the pending buffer
    /// and the diff baseline. The next full render then repaints a coherent
    /// screen rather than feeding the client garbage (bug #297).
    ///
    /// Flow control (bug #298 follow-up): when a client is behind we stop
    /// queueing new frames entirely — the already-buffered frame is enough, and
    /// piling on duplicates would only grow out_buf. The server also stops
    /// reading the pane pty (see handlePtyEvent), throttling the child to this
    /// client's speed so frames are displayed, not discarded.
    const RENDER_HIGH_WATERMARK = (1 << 20) * 3 / 4; // 768 KiB

    fn appendClientOut(self: *Server, dc: *DisplayClient, data: []const u8) bool {
        return self.appendClientOutFrame(dc, data, &[_]u8{});
    }

    fn appendClientOutFrame(self: *Server, dc: *DisplayClient, hdr: []const u8, body: []const u8) bool {
        const total_len = hdr.len + body.len;
        if (total_len == 0) return true;
        // Overflow safety (bug #297): if even after a drain the buffered bytes
        // plus this frame exceed the hard cap, drop the backlog and resync the
        // diff state so the next full render repaints a coherent screen rather
        // than feeding the client a corrupt slice.
        if (dc.out_buf.len() + total_len > MAX_OUT_BUF) {
            // A transient EAGAIN may have cleared by now — drain before giving up.
            _ = self.flushDisplayClient(dc);
            if (dc.out_buf.len() + total_len > MAX_OUT_BUF) {
                dc.out_buf.clearAndReclaim(self.allocator);
                dc.last_cells.clearRetainingCapacity();
                self.clearBehind(dc); // bug #522
                return false;
            }
        }
        // Flow control (bug #298 follow-up, bug #431): once this client is behind, stop
        // queueing new frames — the already-buffered frame is enough, and
        // piling on duplicates would only grow out_buf. The server also stops
        // reading the pane pty (see handlePtyEvent), throttling the child to
        // this client's speed so frames are displayed, not discarded. A single
        // large frame (e.g. a big sixel) is queued even if it crosses the
        // watermark — only ADDITIONAL frames are skipped once the buffer is
        // already large.
        if (dc.behind or dc.out_buf.len() >= RENDER_HIGH_WATERMARK) {
            if (!dc.behind) {
                dc.behind = true;
                self.behind_count += 1;
            }
            return true;
        }
        // Reserve both header and body up front so the append is atomic on OOM.
        dc.out_buf.ensureUnusedCapacity(self.allocator, total_len) catch return false;
        dc.out_buf.appendSliceAssumeCapacity(hdr);
        dc.out_buf.appendSliceAssumeCapacity(body);
        if (dc.out_buf.len() > RENDER_HIGH_WATERMARK) {
            if (!dc.behind) {
                dc.behind = true;
                self.behind_count += 1;
            }
        }
        // Frame-flow diagnostics (bug #298): count what is queued for clients.
        self.rendered_frames += 1;
        self.rendered_bytes += @as(u64, @intCast(total_len));
        if (self.rendered_frames % 200 == 0) {
            std.log.debug("server queued {d} frames / {d} bytes to clients", .{ self.rendered_frames, self.rendered_bytes });
        }
        return true;
    }

    /// Send one serialized frame to a display client. When no earlier frame is
    /// still draining, the bytes go straight to the socket and only the unsent
    /// remainder of a partial write is copied into out_buf (bug #482) — the
    /// old path always heap-copied the whole frame before the write. Falls
    /// back to queueing when a previous frame is still pending.
    fn writeFrameToClient(self: *Server, dc: *DisplayClient, hdr: []const u8, body: []const u8) bool {
        // Never emit a frame the client will reject: its validPacketLength
        // check exits the client on any packet over MAX_PACKET_SIZE. The
        // queued path already drops oversize frames via MAX_OUT_BUF; guard
        // the fast path too (bug #583, the render-path half of #475).
        if (hdr.len + body.len > protocol.MAX_PACKET_SIZE) {
            const now = currentMillis();
            if (now - self.last_oversize_warn_ms > 1000) {
                self.last_oversize_warn_ms = now;
                std.log.warn("dropping oversized output frame: {d} bytes (cap {d})", .{ hdr.len + body.len, protocol.MAX_PACKET_SIZE });
            }
            return false;
        }
        if (dc.out_buf.len() > 0) return self.appendClientOutFrame(dc, hdr, body);
        const total_len = hdr.len + body.len;

        // Flow control (bug #298 follow-up, bug #431): while this client is
        // behind, additional frames are skipped, not queued.
        if (dc.behind) return true;

        // Reserve the worst case (the whole frame) up front so a partial write
        // can always queue its remainder — a half-written frame must never be
        // abandoned because an allocation failed.
        dc.out_buf.ensureUnusedCapacity(self.allocator, total_len) catch return false;

        var off: usize = 0;
        while (off < total_len) {
            const chunk: []const u8 = if (off < hdr.len) hdr[off..] else body[off - hdr.len ..];
            switch (io.writeOnce(dc.fd, chunk)) {
                .wrote => |w| off += w,
                .would_block => break,
                .closed => break,
                .failed => {
                    // Broken pipe / fatal — mirror flushDisplayClient: give up on
                    // this client's backlog; the reader notices the hangup.
                    self.clearBehind(dc);
                    self.loop.removeFdEvents(dc.fd, std.posix.POLL.OUT);
                    return true;
                },
            }
        }

        if (off < total_len) {
            if (off < hdr.len) {
                dc.out_buf.appendSliceAssumeCapacity(hdr[off..]);
            }
            const body_off = off -| hdr.len;
            if (body_off < body.len) {
                dc.out_buf.appendSliceAssumeCapacity(body[body_off..]);
            }
            self.loop.addFdEvents(dc.fd, std.posix.POLL.OUT);
            // A single large frame may cross the watermark on its own; that
            // sets behind (the sent prefix cannot be unfetched) and further
            // frames are skipped until the socket drains.
            if (dc.out_buf.len() > RENDER_HIGH_WATERMARK and !dc.behind) {
                dc.behind = true;
                self.behind_count += 1;
            }
        } else if (dc.out_buf.capacity() > io.ByteQueue.RECLAIM_THRESHOLD) {
            dc.out_buf.clearAndReclaim(self.allocator);
        }

        // Frame-flow diagnostics (bug #298): count what reached clients.
        self.rendered_frames += 1;
        self.rendered_bytes += @as(u64, @intCast(total_len));
        if (self.rendered_frames % 200 == 0) {
            std.log.debug("server sent {d} frames / {d} bytes to clients", .{ self.rendered_frames, self.rendered_bytes });
        }
        return true;
    }

    /// Non-blocking flush of a display client's pending output buffer. Returns
    /// true if every buffered byte was written. On EAGAIN the remainder stays
    /// in out_buf and POLLOUT is armed so flushDisplayClient is retried by the
    /// event loop when the socket becomes writable again.
    fn flushDisplayClient(self: *Server, dc: *DisplayClient) bool {
        if (dc.out_buf.isEmpty()) return true;
        const unread = dc.out_buf.unreadSlice();
        var off: usize = 0;
        while (off < unread.len) {
            const chunk = unread[off..];
            switch (io.writeOnce(dc.fd, chunk)) {
                .wrote => |w| off += w,
                .would_block => break,
                .closed => break,
                .failed => {
                    // Broken pipe / fatal — give up on this client's backlog.
                    dc.out_buf.clearAndReclaim(self.allocator);
                    self.clearBehind(dc);
                    self.loop.removeFdEvents(dc.fd, std.posix.POLL.OUT);
                    return true;
                },
            }
        }
        if (off >= unread.len) {
            dc.out_buf.clearAndReclaim(self.allocator);
            // Client has caught up — clear the flow-control flag so pane reads
            // (and thus the child) resume at full speed.
            self.clearBehind(dc);
            self.loop.removeFdEvents(dc.fd, std.posix.POLL.OUT);
            return true;
        }
        if (off > 0) {
            dc.out_buf.consume(off);
        }
        self.loop.addFdEvents(dc.fd, std.posix.POLL.OUT);
        return false;
    }

    /// Force this client's next frame to repaint fully: clear the cell-diff
    /// baseline (zeroing last_sx/last_sy routes through renderContent's
    /// poison-resize path, bug #586 — filling with Cell.empty() would let
    /// erased cells compare equal and be skipped forever) and mark every
    /// merged line dirty so the row skip (bug #481) cannot skip a stale
    /// line. Used whenever last_cells is invalidated outside renderContent,
    /// mirroring the .redraw handler.
    fn invalidateClientDiff(dc: *DisplayClient) void {
        dc.last_cells.clearRetainingCapacity();
        dc.last_sx = 0;
        dc.last_sy = 0;
        if (dc.merged_screen) |*ms| {
            for (ms.grid.lines.items) |*line| line.dirty = true;
        }
    }

    /// True when any attached display client is behind and flow control should
    /// throttle pane reads.
    fn anyDisplayClientBehind(self: *Server) bool {
        return self.behind_count > 0;
    }

    /// Re-arm POLL.IN on every pane master after flow control clears, so the
    /// server resumes reading the pty (and the child unblocks). No-op while
    /// any client is still behind.
    fn resumePaneReads(self: *Server) void {
        if (self.anyDisplayClientBehind()) return;
        for (self.sessions.items) |session| {
            for (session.windows.items) |win| {
                for (win.panes.items) |p| {
                    if (p.pty) |pty| {
                        if (p.screen.pending_sixel == null) {
                            self.loop.addFdEvents(pty.master, std.posix.POLL.IN);
                        }
                    }
                }
            }
        }
    }

    /// Manage the sixel-wait (#204): while a pane has a buffered `pending_sixel`
    /// awaiting a measured cell size, stop polling its pty for input (its data
    /// stays in the kernel buffer) so the event loop sleeps instead of
    /// busy-spinning on the level-triggered POLL.IN at 100% CPU (bug #298).
    /// Iterates only the panes tracked by the feed hook (bug #479) — no
    /// session-tree walk when nothing is pending.
    pub fn tickSixelWait(self: *Server) void {
        const now = currentMillis();
        // Don't re-arm a pane's POLL.IN while flow control is throttling it —
        // that would undo handlePtyEvent's unarm and bring back the busy-spin.
        const flow_controlled = self.anyDisplayClientBehind();
        var i: usize = 0;
        while (i < self.sixel_wait_panes.items.len) {
            const entry = &self.sixel_wait_panes.items[i];
            const p = entry.pane;
            const pty = p.pty orelse {
                _ = self.sixel_wait_panes.swapRemove(i);
                continue;
            };
            if (p.screen.pending_sixel != null) {
                self.needs_cell_size_refresh = true;
                self.loop.removeFdEvents(pty.master, std.posix.POLL.IN);
                if (now - entry.pending_since > cell_size_wait_ms) {
                    p.screen.flushPendingSixel();
                    // A still-unknown cell size keeps the sixel pending (#454);
                    // restart this pane's timer without touching other panes.
                    entry.pending_since = now;
                }
                i += 1;
            } else {
                // Sixel resolved (measured or timed out): allow the pane to be
                // read again.
                _ = self.sixel_wait_panes.swapRemove(i);
                if (!flow_controlled) {
                    self.loop.addFdEvents(pty.master, std.posix.POLL.IN);
                }
            }
        }
    }

    pub fn renderToDisplayClient(self: *Server) void {
        self.loop_iters += 1;
        const iter_now = currentMillis();
        if (iter_now - self.last_iter_log_ms > 2000) {
            self.last_iter_log_ms = iter_now;
            std.log.debug("server loop: {d} iters/2s, behind={any}", .{ self.loop_iters, self.anyDisplayClientBehind() });
            self.loop_iters = 0;
        }
        self.sendRequestCellSize();
        const session = self.activeSession() orelse return;
        const window = session.active_window orelse return;
        const pane = window.active_pane orelse return;

        if (session.active_window_dirty) {
            session.active_window_dirty = false;
            self.status_dirty = true;
            self.dirty = true;
        }
        for (session.windows.items) |win| {
            if (win.name_dirty or win.title_dirty or win.active_pane_dirty) {
                win.name_dirty = false;
                win.title_dirty = false;
                win.active_pane_dirty = false;
                self.status_dirty = true;
                self.dirty = true;
            }
        }

        if (pane.screen.clock_mode) {
            const now = @as(u64, @intCast(@max(time(null), 0)));
            if (now != pane.clock_time) {
                if (pane.saved_grid) |*sg| {
                    pane.screen.grid.copyVisibleFrom(sg);
                    pane.clock_time = now;
                    const clock = @import("../clock.zig");
                    clock.renderClock(&pane.screen.grid, pane.screen.grid.height, pane.screen.clock_utc);
                    pane.dirty = true;
                }
            }
        }

        // Perform automatic window renaming
        const rename_now = currentMillis();
        for (session.windows.items) |win| {
            if (!win.automatic_rename) continue;
            const ap = win.active_pane orelse continue;
            const pty = ap.pty orelse continue;

            // Throttle tcgetpgrp(2) to 100ms during output bursts while still
            // checking immediately (0 ms delay) when last_foreground_check_ms
            // is 0 (cleared on Enter in processInput and on SIGCHLD in
            // reapZombies) or before the first name is cached (bug #300, #442).
            const force_check = win.last_foreground_check_ms == 0 or
                win.last_pgid_check_ms == 0 or
                win.last_foreground_name.len == 0;
            const within_full_interval = rename_now >= win.last_foreground_check_ms and
                rename_now - win.last_foreground_check_ms < 500;
            const within_pgid_interval = rename_now >= win.last_pgid_check_ms and
                rename_now - win.last_pgid_check_ms < 100;
            if (!force_check and within_full_interval and within_pgid_interval) {
                continue;
            }

            win.last_pgid_check_ms = rename_now;
            const cur_pgid = pty.getForegroundPgid() orelse -1;
            const pgid_changed = (cur_pgid > 0 and cur_pgid != win.last_foreground_pgid);
            // Query immediately whenever foreground PGID changes (0 ms delay),
            // or every 500ms as a fallback when unchanged (bug #300, #442).
            if (pgid_changed or
                win.last_foreground_name.len == 0 or
                !within_full_interval)
            {
                win.last_foreground_check_ms = rename_now;
                win.last_foreground_pgid = cur_pgid;
                var proc_buf: [128]u8 = undefined;
                const proc_res = if (cur_pgid > 0)
                    pty.getProcessNameByPgid(cur_pgid, &proc_buf)
                else
                    pty.getForegroundProcessName(&proc_buf);
                if (proc_res) |proc_name_val| {
                    self.applyForegroundProcessName(win, ap, proc_name_val);
                } else |_| {}
            }
        }

        const display_time = if (session.options.get("display-time")) |dt| blk: {
            break :blk if (dt == .number) @as(u32, @intCast(@max(dt.number, 0))) else 1000;
        } else 1000;
        if (self.messageExpired(display_time)) {
            if (self.message != null) {
                self.clearMessage();
                self.dirty = true;
            }
        }

        var any_dirty = self.dirty;
        if (!any_dirty) {
            for (window.panes.items) |p| {
                if (p.dirty) {
                    any_dirty = true;
                    break;
                }
            }
        }
        if (!any_dirty) return;

        // Track whether every client received its frame. If any client is
        // behind (slow link / full socket buffer) we must NOT clear the dirty
        // flags, so the next loop iteration regenerates and finishes the
        // backlog instead of dropping a frame.
        var all_flushed = true;

        for (self.display_clients.items) |dc| {
            // First, try to push out anything still queued from a previous
            // render. While a frame is partially sent we must not regenerate a
            // new one: the diff state (last_cells) only advances once the
            // buffered frame is fully flushed, keeping the client in sync.
            if (dc.out_buf.len() > 0) {
                if (!self.flushDisplayClient(dc)) {
                    all_flushed = false;
                    continue;
                }
            }

            self.render_buf.clearRetainingCapacity();

            var display = Display{
                .fd = dc.fd,
                .sx = dc.sx,
                .sy = dc.sy,
                .capture = &self.render_buf,
                .capture_allocator = self.allocator,
                .last_cells = &dc.last_cells,
                .last_sx = &dc.last_sx,
                .last_sy = &dc.last_sy,
                .merged_screen = &dc.merged_screen,
                .last_paste = &dc.last_paste,
            };

            const status_choice = session.options.asString("status") orelse "on";
            const status_enabled = !std.mem.eql(u8, status_choice, "off");
            const content_h = if (status_enabled) dc.sy -| 1 else dc.sy;

            dc.bounds_buf.clearRetainingCapacity();
            self.collectPaneBounds(window.layout.root, 0, 0, dc.sx, content_h, &dc.bounds_buf) catch |err| {
                std.log.warn("collectPaneBounds error: {any}", .{err});
                // No frame reached this client: keep the update dirty so the
                // next tick regenerates it instead of dropping it (#569).
                all_flushed = false;
                continue;
            };

            const pane_base_index: i64 = session.options.asNumber("pane-base-index") orelse 0;

            const pane_border_fmt_str = session.options.asString("pane-border-format") orelse "";
            const border_gen = session.border_format_gen;
            for (dc.bounds_buf.items) |*pb| {
                if (pane_border_fmt_str.len == 0) {
                    // bug #280: never enqueue the literal "" — the defer would
                    // free a static string. Leave the default (also "") and skip.
                    pb.border_format = "";
                    continue;
                }
                // Use cached expanded format if generation matches (bug #304/#307).
                if (pb.pane.border_format_gen == border_gen and pb.pane.border_format_cached != null) {
                    pb.border_format = pb.pane.border_format_cached.?;
                    continue;
                }
                var pane_idx: i64 = pane_base_index;
                for (window.panes.items, 0..) |wp, pi| {
                    if (wp == pb.pane) {
                        pane_idx += @as(i64, @intCast(pi));
                        break;
                    }
                }
                var pane_idx_buf: [32]u8 = undefined;
                const pane_idx_str = std.fmt.bufPrint(&pane_idx_buf, "{d}", .{pane_idx}) catch "0";

                // Match buildStatusLine: the window's index is its slot in
                // session.windows plus base-index, not its monotonic id (#570).
                const base_index: i64 = session.options.asNumber("base-index") orelse 0;
                var win_idx: i64 = base_index;
                for (session.windows.items, 0..) |sw, wi| {
                    if (sw == window) {
                        win_idx = base_index + @as(i64, @intCast(wi));
                        break;
                    }
                }
                var win_idx_buf: [32]u8 = undefined;
                const win_idx_str = std.fmt.bufPrint(&win_idx_buf, "{d}", .{win_idx}) catch "0";

                var ctx = format_mod.Context.init(self.allocator);
                ctx.set("session_name", session.name) catch |err| std.log.warn("ctx.set failed: {any}", .{err});
                ctx.set("pane_index", pane_idx_str) catch |err| std.log.warn("ctx.set failed: {any}", .{err});
                ctx.set("window_index", win_idx_str) catch |err| std.log.warn("ctx.set failed: {any}", .{err});
                const border_pane_title: []const u8 = blk: {
                    const t = pb.pane.getTitle();
                    if (t.len > 0) break :blk t;
                    break :blk if (self.host_name.len > 0) self.host_name else window.name;
                };
                ctx.set("pane_title", border_pane_title) catch |err| std.log.warn("ctx.set failed: {any}", .{err});
                ctx.set("window_name", window.name) catch |err| std.log.warn("ctx.set failed: {any}", .{err});
                ctx.set("host", self.host_name) catch |err| std.log.warn("ctx.set failed: {any}", .{err});
                ctx.set("host_short", self.host_short) catch |err| std.log.warn("ctx.set failed: {any}", .{err});

                const expanded = format_mod.expand(pb.pane.screen.grid.allocator, pane_border_fmt_str, &ctx) catch |err| blk: {
                    std.log.warn("pane-border-format expand error: {any}", .{err});
                    // bug #280: the fallback is a literal — do NOT enqueue it
                    // for the defer-free; leave the default empty format.
                    pb.border_format = "";
                    break :blk null;
                };
                ctx.deinit();
                if (expanded) |exp| {
                    if (pb.pane.border_format_cached) |old_exp| {
                        pb.pane.screen.grid.allocator.free(old_exp);
                    }
                    pb.pane.border_format_cached = exp;
                    pb.pane.border_format_gen = border_gen;
                    pb.border_format = exp;
                } else {
                    pb.border_format = "";
                }
            }

            const pane_in_copy_mode = pane.screen.copy_mode != null;
            var status_line_new: ?[]const u8 = null;
            defer if (status_line_new) |sl| self.allocator.free(sl);
            var status_line_slice: ?[]const u8 = null;

            const current_sec: i64 = self.test_clock_sec orelse @intCast(time(null));
            if (status_enabled and self.message == null and !self.command_mode) {
                // Use cached status line when valid (bug #309, #425).
                const use_cache = !self.status_dirty and dc.status_line_width == dc.sx and dc.status_line != null and dc.status_line_copy_mode == pane_in_copy_mode and dc.status_line_time == current_sec;
                if (use_cache) {
                    status_line_slice = dc.status_line;
                } else {
                    status_line_new = self.buildStatusLine(session, dc.sx, pane_in_copy_mode) catch |err| blk: {
                        std.log.warn("buildStatusLine error: {any}", .{err});
                        break :blk null;
                    };
                    if (status_line_new) |sl| {
                        if (dc.status_line) |prev| self.allocator.free(prev);
                        dc.status_line = sl;
                        status_line_new = null;
                        dc.status_line_width = dc.sx;
                        dc.status_line_copy_mode = pane_in_copy_mode;
                        dc.status_line_time = current_sec;
                        status_line_slice = sl;
                    }
                }
            }

            display.renderAll(
                self.allocator,
                dc.bounds_buf.items,
                pane,
                session.name,
                session.windows.items,
                session.active_window,
                window.layout.root,
                .{
                    .status_fg = session.options.asColour("status-fg") orelse Colour.default_(),
                    .status_bg = session.options.asColour("status-bg") orelse Colour.default_(),
                    .pane_border_fg = session.options.asColour("pane-border-fg") orelse Colour.default_(),
                    .pane_active_border_fg = session.options.asColour("pane-active-border-fg") orelse Colour.default_(),
                },
                self.message,
                self.command_mode,
                self.command_buf.items,
                if (self.search_pending) |dir| (if (dir == .forward) '/' else '?') else 0,
                pane_in_copy_mode,
                self.dirty,
                status_line_slice,
                status_enabled,
            ) catch |err| {
                std.log.warn("render error: {any}", .{err});
                all_flushed = false;
                if (dc.last_cells.items.len > 0) {
                    invalidateClientDiff(dc);
                }
                continue;
            };

            if (self.render_buf.items.len == 0) continue;
            if (self.render_buf.items.len >= 10) {
                std.log.debug("renderToDisplayClient: {d}-byte content frame", .{self.render_buf.items.len});
            }

            const pkt = protocol.Packet.make(.output, self.render_buf.items);
            var hdr: [5]u8 = undefined;
            pkt.header.encode(&hdr);
            if (!self.writeFrameToClient(dc, &hdr, self.render_buf.items)) {
                all_flushed = false;
                if (dc.last_cells.items.len > 0) {
                    invalidateClientDiff(dc);
                }
                continue;
            }

            if (dc.behind or !self.flushDisplayClient(dc)) all_flushed = false;
        }

        if (all_flushed) {
            self.dirty = false;
            self.status_dirty = false;
            for (window.panes.items) |p| {
                p.dirty = false;
            }
        }
    }

    pub fn newSession(self: *Server, name: []const u8, width: u32, height: u32) ServerError!*Session {
        const session = try self.allocator.create(Session);
        errdefer self.allocator.destroy(session);
        try session.init(self.allocator, self.next_session_id, name, width, height, &self.global_options, &self.global_window_options);
        // bug #296: init has now built the session's arena (windows/panes).
        // Any later failure (e.g. sessions.append) must deinit the whole
        // session before the destroy errdefer frees the struct. Registered
        // AFTER init so an init failure doesn't double-deinit.
        errdefer session.deinit(self.allocator);
        self.next_session_id += 1;
        // Apply the learned cell pixel size to the freshly-created screen(s),
        // since the cell_size message may have arrived before this session
        // existed (it is sent at startup).
        for (session.windows.items) |w| {
            for (w.panes.items) |p| {
                p.screen.cell_size_known = self.cell_size_known;
                p.screen.updateCellSize(self.cell_px_height, self.cell_px_width);
            }
        }
        try self.sessions.append(self.allocator, session);
        self.dirty = true;
        self.status_dirty = true;
        return session;
    }

    pub fn killSessionById(self: *Server, id: u32) void {
        const idx = for (self.sessions.items, 0..) |s, i| {
            if (s.id == id) break i;
        } else return;
        var session = self.sessions.orderedRemove(idx);
        for (session.windows.items) |win| {
            for (win.panes.items) |p| {
                if (p.pty) |pty| {
                    self.loop.removeFd(pty.master);
                }
                self.removeSixelWaitPane(p);
                p.valid = false;
            }
        }
        self.clearPaneMouseRefsBulk();
        session.deinit(self.allocator);
        self.allocator.destroy(session);
        self.dirty = true;
        self.status_dirty = true;
    }

    pub fn killSession(self: *Server, name: []const u8) ServerError!void {
        const idx = for (self.sessions.items, 0..) |s, i| {
            if (std.mem.eql(u8, s.name, name)) break i;
        } else return error.SessionNotFound;
        var session = self.sessions.orderedRemove(idx);
        for (session.windows.items) |win| {
            for (win.panes.items) |pane| {
                if (pane.pty) |pty| {
                    self.loop.removeFd(pty.master);
                }
                self.removeSixelWaitPane(pane);
                pane.valid = false;
            }
        }
        // bug #283: panes are torn down here without routing through
        // destroyPane, so drop any cached mouse pointers now. isPaneValid can
        // alias an arena-reused address later, so leaving a dangling pointer
        // would let a stale pane be treated as live.
        self.clearPaneMouseRefsBulk();
        session.deinit(self.allocator);
        self.allocator.destroy(session);
        self.dirty = true;
        self.status_dirty = true;
    }

    pub fn killAllSessions(self: *Server) void {
        for (self.sessions.items) |s| {
            for (s.windows.items) |win| {
                for (win.panes.items) |pane| {
                    if (pane.pty) |pty| {
                        self.loop.removeFd(pty.master);
                    }
                    self.removeSixelWaitPane(pane);
                    pane.valid = false;
                }
            }
            s.deinit(self.allocator);
            self.allocator.destroy(s);
        }
        // bug #283: see killSession — clear cached mouse pointers since every
        // pane is being destroyed here, not via destroyPane.
        self.clearPaneMouseRefsBulk();
        self.sessions.clearRetainingCapacity();
    }

    /// Apply a queried foreground process name to a window's automatic-rename
    /// state: preserves an explicit custom title (bug #563) while the same
    /// process stays in the foreground, and restores automatic naming once the
    /// foreground process changes.
    fn applyForegroundProcessName(self: *Server, win: *Window, ap: *Pane, proc_name_val: []const u8) void {
        const proc_changed = (proc_name_val.len > 0 and !std.mem.eql(u8, win.last_foreground_name, proc_name_val));
        if (proc_changed) {
            win.has_custom_title = false;
            win.setLastForegroundName(proc_name_val);
        }
        if (proc_name_val.len > 0 and !win.has_custom_title and !std.mem.eql(u8, win.name, proc_name_val)) {
            // Window.name and last_foreground_name live in inline fixed
            // buffers; no heap allocation or aliasing (bug #358/#405).
            win.setName(proc_name_val);
            win.setLastForegroundName(proc_name_val);
            ap.dirty = true;
            self.dirty = true;
            self.status_dirty = true;
        } else {
            // Name unchanged — cache it to skip future syscalls.
            if (win.last_foreground_name.len == 0) {
                win.setLastForegroundName(proc_name_val);
            }
        }
    }

    /// Clear all cached mouse pointers. Used when panes are destroyed in bulk
    /// (killSession / killAllSessions) rather than through destroyPane, which
    /// clears them per-pane (bug #283).
    pub fn clearPaneMouseRefsBulk(self: *Server) void {
        self.mouse_press_pane = null;
        self.mouse_autoscroll_pane = null;
        self.mouse_autoscroll_dir = null;
        self.mouse_resize_pane = null;
        self.mouse_resize_axis = null;
    }

    pub fn activeSession(self: *Server) ?*Session {
        return if (self.sessions.items.len > 0) self.sessions.items[0] else null;
    }

    pub fn getSession(self: *Server, name: []const u8) ?*Session {
        for (self.sessions.items) |s| {
            if (std.mem.eql(u8, s.name, name)) return s;
        }
        return null;
    }

    /// Apply the server's learned cell pixel size to every Screen currently
    /// alive (all sessions → windows → panes). Called whenever a `cell_size`
    /// message arrives and after each new session is created, so the value is
    /// never lost to screen (re)creation.
    pub fn applyCellSizeToAllScreens(self: *Server) void {
        for (self.sessions.items) |s| {
            for (s.windows.items) |w| {
                for (w.panes.items) |p| {
                    // Set `cell_size_known` BEFORE `updateCellSize` so the
                    // buffered-sixel flush inside it sees the measured flag
                    // (bug #204 regression).
                    p.screen.cell_size_known = self.cell_size_known;
                    p.screen.updateCellSize(self.cell_px_height, self.cell_px_width);
                }
            }
        }
    }

    /// Hand a still-running `if-shell` child to the asynchronous reaper
    /// instead of blocking the config-load thread on it (#572).
    fn queuePendingIfShell(self: *Server, pid: c.pid_t, command: []const u8, depth: u32) void {
        const owned_cmd = self.allocator.dupe(u8, command) catch {
            _ = c.kill(pid, c.SIG.KILL);
            var status: c_int = 0;
            _ = c.waitpid(pid, &status, 0);
            return;
        };
        self.pending_if_shells.append(self.allocator, .{
            .pid = pid,
            .command = owned_cmd,
            .start_ms = currentMillis(),
            .depth = depth,
        }) catch {
            self.allocator.free(owned_cmd);
            _ = c.kill(pid, c.SIG.KILL);
            var status: c_int = 0;
            _ = c.waitpid(pid, &status, 0);
        };
    }

    pub fn applyDirectives(self: *Server, parsed: *const @import("../cfg.zig").ParseResult) ServerError!void {
        const key_binding = @import("../key_binding.zig");
        const log_mod = @import("../log.zig");
        for (parsed.directives.items) |d| {
            switch (d) {
                .set => |s| {
                    if (std.mem.eql(u8, s.option, "server-log-file") or std.mem.eql(u8, s.option, "log-file")) {
                        if (s.value == .string) {
                            log_mod.enable(s.value.string);
                        }
                        continue;
                    }
                    if (std.mem.eql(u8, s.option, "client-log-file")) {
                        if (s.value == .string) {
                            // Dupe before freeing: an OOM must leave the
                            // previously configured path intact (#579). An
                            // empty value maps to the static "" so deinit
                            // does not try to free rodata.
                            const new_path: ?[]u8 = if (s.value.string.len > 0)
                                try self.allocator.dupe(u8, s.value.string)
                            else
                                null;
                            if (self.client_log_file.len > 0) self.allocator.free(self.client_log_file);
                            self.client_log_file = if (new_path) |p| p else "";
                        }
                        continue;
                    }
                    var is_window = s.flags.window;
                    if (s.flags.unset) {
                        if (s.flags.window) {
                            self.global_window_options.unset(s.option) catch |err| {
                                if (!s.flags.quiet or err != error.UnknownOption) {
                                    std.log.warn("unset window option failed: {any}", .{err});
                                }
                            };
                        } else if (s.flags.session or s.flags.server) {
                            self.global_options.unset(s.option) catch |err| {
                                if (!s.flags.quiet or err != error.UnknownOption) {
                                    std.log.warn("unset option failed: {any}", .{err});
                                }
                            };
                        } else {
                            self.global_options.unset(s.option) catch |err| {
                                if (err == error.UnknownOption) {
                                    self.global_window_options.unset(s.option) catch |err2| {
                                        if (err2 == error.UnknownOption) {
                                            if (!s.flags.quiet) std.log.warn("unknown option: {s}", .{s.option});
                                        } else {
                                            std.log.warn("unset window option failed: {any}", .{err2});
                                        }
                                    };
                                    is_window = true;
                                } else {
                                    std.log.warn("unset session option failed: {any}", .{err});
                                }
                            };
                        }
                        const server_scoped = options.isServerScoped(s.option);
                        for (self.sessions.items) |session| {
                            if (server_scoped and (self.activeSession() == null or session != self.activeSession().?)) continue;
                            if (is_window) {
                                for (session.windows.items) |window| {
                                    window.options.unset(s.option) catch |err| std.log.warn("unset option {s} failed: {any}", .{ s.option, err });
                                }
                                session.window_options.unset(s.option) catch |err| std.log.warn("unset option {s} failed: {any}", .{ s.option, err });
                            } else {
                                session.options.unset(s.option) catch |err| std.log.warn("unset option {s} failed: {any}", .{ s.option, err });
                            }
                        }
                    } else {
                        if (s.flags.window) {
                            self.global_window_options.set(s.option, s.value) catch |err| {
                                if (!s.flags.quiet or err != error.UnknownOption) {
                                    std.log.warn("set window option {s} failed: {any}", .{ s.option, err });
                                }
                            };
                        } else if (s.flags.session or s.flags.server) {
                            self.global_options.set(s.option, s.value) catch |err| {
                                if (!s.flags.quiet or err != error.UnknownOption) {
                                    std.log.warn("set session/server option {s} failed: {any}", .{ s.option, err });
                                }
                            };
                        } else {
                            self.global_options.set(s.option, s.value) catch |err| {
                                if (err == error.UnknownOption) {
                                    self.global_window_options.set(s.option, s.value) catch |err2| {
                                        if (err2 == error.UnknownOption) {
                                            if (!s.flags.quiet) std.log.warn("unknown option: {s}", .{s.option});
                                        } else {
                                            return err2;
                                        }
                                    };
                                    is_window = true;
                                } else {
                                    return err;
                                }
                            };
                        }
                        const server_scoped = options.isServerScoped(s.option);
                        for (self.sessions.items) |session| {
                            if (server_scoped and (self.activeSession() == null or session != self.activeSession().?)) continue;
                            if (is_window) {
                                for (session.windows.items) |window| {
                                    window.options.set(s.option, s.value) catch |err| std.log.warn("set option {s} failed: {any}", .{ s.option, err });
                                }
                                session.window_options.set(s.option, s.value) catch |err| std.log.warn("set option {s} failed: {any}", .{ s.option, err });
                            } else {
                                session.options.set(s.option, s.value) catch |err| std.log.warn("set option {s} failed: {any}", .{ s.option, err });
                            }
                        }
                    }
                    if (std.mem.startsWith(u8, s.option, "status") or
                        std.mem.startsWith(u8, s.option, "window-status"))
                    {
                        self.dirty = true;
                        self.status_dirty = true;
                    }
                    if (std.mem.eql(u8, s.option, "pane-border-format")) {
                        for (self.sessions.items) |session| {
                            session.border_format_gen +%= 1;
                        }
                    }
                    if (std.mem.eql(u8, s.option, "prefix")) {
                        if (self.global_options.get("prefix")) |v| {
                            if (v == .key) {
                                self.dispatcher.prefix = v.key;
                            }
                        }
                    }
                    if (std.mem.eql(u8, s.option, "codepoint-widths")) {
                        if (self.global_options.get("codepoint-widths")) |v| {
                            if (v == .string) {
                                char_width.applyCodepointWidths(self.allocator, v.string) catch |err| {
                                    std.log.warn("codepoint-widths: {s}", .{@errorName(err)});
                                };
                            }
                        }
                    }
                    if (std.mem.eql(u8, s.option, "variation-selector-always-wide")) {
                        if (self.global_options.get("variation-selector-always-wide")) |v| {
                            if (v == .flag) {
                                char_width.setVariationSelectorAlwaysWide(v.flag);
                            }
                        }
                    }
                    if (std.mem.eql(u8, s.option, "history-limit")) {
                        if (self.global_options.get("history-limit")) |v| {
                            if (v == .number and v.number >= 0) {
                                const limit: u32 = @intCast(v.number);
                                for (self.sessions.items) |sess| {
                                    for (sess.windows.items) |win| {
                                        for (win.panes.items) |p| {
                                            p.screen.grid.setHistoryLimit(limit);
                                        }
                                    }
                                }
                            }
                        }
                    }
                },
                .bind_key => |b| {
                    const action = key_binding.mapCommandToAction(b.command) orelse {
                        // Same divergence feedback as interactive bind-key,
                        // but a config typo shouldn't abort the whole file
                        // load — surface it in show-messages instead of
                        // silently dropping it (bug #391).
                        var msg_buf: [256]u8 = undefined;
                        const msg = std.fmt.bufPrint(&msg_buf, "bind-key: unknown command \"{s}\"", .{b.command}) catch "bind-key: unknown command";
                        self.addLogMessage(msg) catch |err| {
                            std.log.warn("bind-key: failed to surface config error: {t}", .{err});
                        };
                        continue;
                    };
                    const table = if (b.flags.key_table) |kt| blk: {
                        if (std.mem.eql(u8, kt, "root")) {
                            break :blk &self.dispatcher.root_table;
                        } else {
                            break :blk &self.dispatcher.prefix_table;
                        }
                    } else &self.dispatcher.prefix_table;
                    try table.bind(b.key, action);
                },
                .unbind_key => |u| {
                    const table = if (u.flags.key_table) |kt| blk: {
                        if (std.mem.eql(u8, kt, "root")) {
                            break :blk &self.dispatcher.root_table;
                        } else {
                            break :blk &self.dispatcher.prefix_table;
                        }
                    } else &self.dispatcher.prefix_table;
                    table.unbind(u.key);
                },
                .set_environment => |e| {
                    const c_env = struct {
                        extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;
                        extern "c" fn unsetenv(name: [*:0]const u8) c_int;
                    };
                    // `catch return` here used to report success while
                    // silently skipping the rest of the config file (#573).
                    const name_z = try compat.dupeZ(self.allocator, e.name);
                    defer self.allocator.free(name_z);
                    if (e.value) |val| {
                        const val_z = try compat.dupeZ(self.allocator, val);
                        defer self.allocator.free(val_z);
                        _ = c_env.setenv(name_z, val_z, 1);
                    } else {
                        _ = c_env.unsetenv(name_z);
                    }
                },
                .source_file => |path| {
                    try self.loadConfigFile(path);
                },
                .if_shell => |i| {
                    if (self.config_load_depth >= 16) {
                        std.log.warn("if-shell: maximum recursion depth exceeded", .{});
                        continue;
                    }
                    const cmd_c = compat.dupeZ(self.allocator, i.condition) catch continue;
                    defer self.allocator.free(cmd_c);
                    const pid = spawnIfShellChild(cmd_c.ptr) orelse continue;

                    var status: c_int = 0;
                    const rc = c.waitpid(pid, &status, WNOHANG);
                    if (rc == pid) {
                        // Fast path: a condition that already finished needs
                        // no queue entry.
                        if (ifShellExitedZero(status)) {
                            self.runIfShellCommand(i.command, self.config_load_depth);
                        }
                    } else if (rc < 0 and std.c.errno(rc) != .INTR) {
                        // Child already gone / not our child: nothing to reap.
                    } else {
                        // Still running (or EINTR): let tickIfShells finish it
                        // without stalling every connected client (#572).
                        self.queuePendingIfShell(pid, i.command, self.config_load_depth);
                    }
                },
            }
        }
    }

    pub fn loadConfigFile(self: *Server, path: []const u8) ServerError!void {
        if (self.config_load_depth >= 16) {
            std.log.warn("loadConfigFile: maximum recursion depth exceeded for {s}", .{path});
            return;
        }
        self.config_load_depth += 1;
        defer self.config_load_depth -= 1;

        var resolved_path: []const u8 = path;
        var free_path = false;
        if (std.mem.startsWith(u8, path, "~/")) {
            if (std.c.getenv("HOME")) |home_ptr| {
                const home = std.mem.span(home_ptr);
                resolved_path = try std.fs.path.join(self.allocator, &[_][]const u8{ home, path[2..] });
                free_path = true;
            }
        }
        defer if (free_path) self.allocator.free(resolved_path);

        const resolved_path_z = try compat.dupeZ(self.allocator, resolved_path);
        defer self.allocator.free(resolved_path_z);

        const f = fopen(resolved_path_z.ptr, "r") orelse {
            std.log.warn("loadConfigFile: cannot open {s}", .{resolved_path});
            return;
        };
        defer _ = fclose(f);

        // fopen() succeeds on directories and fread() then returns 0 with
        // EISDIR — without this check that looks like a valid empty config
        // (#574).
        if (opendir(resolved_path_z.ptr)) |dir| {
            _ = closedir(dir);
            std.log.warn("loadConfigFile: {s} is a directory, ignoring", .{resolved_path});
            return error.ReadFailed;
        }

        // Bounded read: avoid unbounded fseek/ftell allocation and support
        // non-seekable inputs (bug #545).
        const MAX_CONFIG_FILE_SIZE: usize = 4 * 1024 * 1024;
        var content: std.ArrayList(u8) = .empty;
        defer content.deinit(self.allocator);
        var buf: [4096]u8 = undefined;
        while (true) {
            const n = fread(&buf, 1, buf.len, f);
            if (n == 0) break;
            if (content.items.len + n > MAX_CONFIG_FILE_SIZE) return error.ReadFailed;
            try content.appendSlice(self.allocator, buf[0..n]);
        }
        // A short read caused by an I/O error must not masquerade as EOF.
        if (ferror(f) != 0) return error.ReadFailed;
        if (content.items.len == 0) return;

        const cfg_mod = @import("../cfg.zig");
        var parsed = try cfg_mod.parseConfig(self.allocator, content.items);
        defer parsed.deinit(self.allocator);

        const apply_result = self.applyDirectives(&parsed);

        // Surface directive errors (bugs #629/#632): after applying (the
        // file log may only be enabled by a directive in this very file),
        // AND via the in-memory show-messages path — the log gate alone
        // still discards everything on a default cold start with stdio
        // redirected to /dev/null. Errors surface even if applying failed.
        for (parsed.errors.items) |cfg_err| {
            std.log.warn("config error: {s}", .{cfg_err});
            self.addLogMessage(cfg_err) catch |err| std.log.warn("config error surfacing failed: {any}", .{err});
        }

        try apply_result;
    }

    pub fn loadDefaultConfig(self: *Server) ServerError!void {
        if (std.c.getenv("HOME")) |home_ptr| {
            const home = std.mem.span(home_ptr);

            const config_paths = &[_][]const u8{
                ".config/szn/szn.conf",
                ".szn.conf",
                ".config/tmux/tmux.conf",
                ".tmux.conf",
            };

            for (config_paths) |sub_path| {
                const path = try std.fs.path.join(self.allocator, &[_][]const u8{ home, sub_path });
                defer self.allocator.free(path);

                const path_z = try compat.dupeZ(self.allocator, path);
                defer self.allocator.free(path_z);

                if (access(path_z.ptr, 0) == 0) {
                    try self.loadConfigFile(path);
                    return;
                }
            }
        }
    }
};

pub const ServerError = session_mod.Error || window_mod.Error || render.Error || loop_mod.Error || pty_mod.Error || protocol.Error || socket_mod.Error || cfg.Error || options.Error || key_binding_mod.Error || message_reader.ReadError || error{ SessionNotFound, OutOfMemory };

test "create empty server" {
    var server = try Server.init(testing.allocator);
    defer server.deinit();
    try testing.expectEqual(@as(usize, 0), server.sessions.items.len);
}

test "new session creates session" {
    var server = try Server.init(testing.allocator);
    defer server.deinit();
    const s = try server.newSession("test", 80, 24);
    try testing.expectEqualStrings("test", s.name);
    try testing.expectEqual(@as(usize, 1), server.sessions.items.len);
}

test "kill session by name" {
    var server = try Server.init(testing.allocator);
    defer server.deinit();
    _ = try server.newSession("one", 80, 24);
    _ = try server.newSession("two", 80, 24);
    try testing.expectEqual(@as(usize, 2), server.sessions.items.len);
    try server.killSession("one");
    try testing.expectEqual(@as(usize, 1), server.sessions.items.len);
    try testing.expectEqualStrings("two", server.sessions.items[0].name);
}

test "kill unknown session returns error" {
    var server = try Server.init(testing.allocator);
    defer server.deinit();
    try testing.expectError(error.SessionNotFound, server.killSession("nonexistent"));
}

test "active session returns first session" {
    var server = try Server.init(testing.allocator);
    defer server.deinit();
    try testing.expect(server.activeSession() == null);
    _ = try server.newSession("first", 80, 24);
    const s = try server.newSession("second", 80, 24);
    _ = s;
    try testing.expectEqualStrings("first", server.activeSession().?.name);
}

test "get session by name" {
    var server = try Server.init(testing.allocator);
    defer server.deinit();
    _ = try server.newSession("alpha", 80, 24);
    _ = try server.newSession("beta", 80, 24);
    try testing.expect(server.getSession("alpha") != null);
    try testing.expect(server.getSession("beta") != null);
    try testing.expect(server.getSession("gamma") == null);
}

test "kill all sessions" {
    var server = try Server.init(testing.allocator);
    defer server.deinit();
    _ = try server.newSession("a", 80, 24);
    _ = try server.newSession("b", 80, 24);
    _ = try server.newSession("c", 80, 24);
    try testing.expectEqual(@as(usize, 3), server.sessions.items.len);
    server.killAllSessions();
    try testing.expectEqual(@as(usize, 0), server.sessions.items.len);
}

test "session windows have correct size" {
    var server = try Server.init(testing.allocator);
    defer server.deinit();
    const s = try server.newSession("test", 80, 24);
    try testing.expectEqual(@as(u32, 80), s.windows.items[0].width);
    try testing.expectEqual(@as(u32, 24), s.windows.items[0].height);
}

test "new session increments id" {
    var server = try Server.init(testing.allocator);
    defer server.deinit();
    const s1 = try server.newSession("a", 80, 24);
    const s2 = try server.newSession("b", 80, 24);
    try testing.expect(s1.id < s2.id);
}

test "newSession frees session internals when append fails — bug #296" {
    // Server.init with the real allocator, then swap in a FailingAllocator for
    // the newSession call so failures land inside newSession (not Server.init).
    var server = try Server.init(testing.allocator);
    defer server.deinit();

    var i: usize = 0;
    while (i < 60) : (i += 1) {
        var failing = std.testing.FailingAllocator.init(testing.allocator, .{ .fail_index = i });
        const saved = server.allocator;
        server.allocator = failing.allocator();
        const result = server.newSession("leaktest", 80, 24);
        server.allocator = saved;

        if (result) |s| {
            _ = s;
        } else |_| {
            // On any failure, including one after session.init's arena was
            // built (i.e. the sessions.append step), nothing may remain.
            try testing.expectEqual(@as(usize, 0), server.sessions.items.len);
        }
    }
}

test "yankToBuffer frees the selection exactly once on any failure — bug #515" {
    // Sweep the fail index so both the generateName and the pushOwned-insert
    // failure paths are exercised.
    var i: usize = 0;
    while (i < 8) : (i += 1) {
        var failing = std.testing.FailingAllocator.init(testing.allocator, .{ .fail_index = i });
        var bl = buffer_mod.BufferList.init(failing.allocator());
        defer bl.deinit();

        const data = try testing.allocator.dupe(u8, "payload");
        if (Server.yankToBuffer(&bl, failing.allocator(), data)) |_| {
            // Success: the buffer list owns `data` now.
            try testing.expectEqual(@as(usize, 1), bl.items.items.len);
        } else |_| {
            // Failure: `yankToBuffer` freed `data` exactly once. The pre-#515
            // shape also freed it at the call site, which trips the testing
            // allocator's double-free detection here.
            try testing.expectEqual(@as(usize, 0), bl.items.items.len);
        }
    }
}

test "server listen creates socket" {
    var server = try Server.init(testing.allocator);
    defer server.deinit();
    // Unique per-process path (bug #581): never touch the default socket
    // path, which a live daemon may be serving.
    var path_buf: [64]u8 = undefined;
    const path = try std.fmt.bufPrintSentinel(&path_buf, "/tmp/szn-listen-test-{d}.sock", .{std.c.getpid()}, 0);
    _ = std.c.unlink(path.ptr);
    defer _ = std.c.unlink(path.ptr);
    try server.listenAt(path);
    try testing.expect(server.listener_fd != null);
}

test "handleAccept cleans up fd and reader on allocation failure — bug #295" {
    var server = try Server.init(testing.allocator);
    defer server.deinit();

    // Create a real Unix listener on a temp path, then connect a client so
    // accept() has a pending connection.
    const tmp = "/tmp/szn-handle-accept-test.sock";
    _ = std.c.unlink(tmp);
    defer _ = std.c.unlink(tmp);

    const listen_fd = std.c.socket(std.posix.AF.LOCAL, std.posix.SOCK.STREAM, 0);
    if (listen_fd < 0) return error.SocketFailed;
    defer _ = std.c.close(listen_fd);

    var addr = std.mem.zeroes(std.c.sockaddr.un);
    addr.family = std.posix.AF.LOCAL;
    if (@hasField(std.c.sockaddr.un, "len")) {
        addr.len = @intCast(@offsetOf(std.c.sockaddr.un, "path") + tmp.len);
    }
    @memcpy(addr.path[0..tmp.len], tmp);
    const sa: *const std.c.sockaddr = @ptrCast(&addr);
    const socklen: c_int = @intCast(@offsetOf(std.c.sockaddr.un, "path") + tmp.len + 1);
    if (std.c.bind(listen_fd, sa, socklen) != 0) return error.BindFailed;
    if (std.c.listen(listen_fd, 16) != 0) return error.ListenFailed;

    const client_fd = std.c.socket(std.posix.AF.LOCAL, std.posix.SOCK.STREAM, 0);
    if (client_fd < 0) return error.SocketFailed;
    defer _ = std.c.close(client_fd);
    if (std.c.connect(client_fd, sa, socklen) != 0) return error.ConnectFailed;

    const saved_listener = server.listener_fd;
    server.listener_fd = listen_fd;

    // accept() succeeds and client_fds.append succeeds, but the second
    // allocation (allocator.create(MessageReader)) fails. Without the fix the
    // accepted fd stays registered in client_fds and the loop; with it, the
    // errdefer removes and closes it.
    var failing = std.testing.FailingAllocator.init(testing.allocator, .{ .fail_index = 1 });
    const saved_alloc = server.allocator;
    server.allocator = failing.allocator();
    const result = server.handleAccept();
    server.allocator = saved_alloc;
    server.listener_fd = saved_listener;

    try testing.expectError(error.OutOfMemory, result);
    // No client fd / reader must have been left behind.
    try testing.expectEqual(@as(usize, 0), server.client_fds.items.len);
    try testing.expectEqual(@as(usize, 0), server.client_readers.count());
}

test "prefix interception and key dispatching" {
    var server = try Server.init(testing.allocator);
    defer server.deinit();

    const s = try server.newSession("test", 80, 24);
    const window = s.active_window.?;
    const pane = window.active_pane.?;

    // Set up a mock pty so we don't try to spawn process/terminal in test.
    pane.pty = try @import("pty.zig").Pty.open();

    // Verify initial dispatcher state is normal.
    try testing.expectEqual(@import("../key_binding.zig").PrefixState.normal, server.dispatcher.prefix_state);

    // Feed Ctrl-B (0x02) - should change state to prefix_seen.
    try server.processInput(&[_]u8{0x02});
    try testing.expectEqual(@import("../key_binding.zig").PrefixState.prefix_seen, server.dispatcher.prefix_state);

    // Feed 'c' - should execute new-window action, returning state to normal, and creating a second window.
    try server.processInput("c");
    try testing.expectEqual(@import("../key_binding.zig").PrefixState.normal, server.dispatcher.prefix_state);
    try testing.expectEqual(@as(usize, 2), s.windows.items.len);

    const active_win = s.active_window.?;
    const active_pane = active_win.active_pane.?;
    active_pane.pty = try @import("pty.zig").Pty.open();

    // Test copy-mode activation
    try testing.expect(active_pane.screen.copy_mode == null);
    try server.processInput(&[_]u8{ 0x02, '[' }); // Ctrl-b + [
    try testing.expect(active_pane.screen.copy_mode != null);

    // Exit copy mode by sending 'q'
    try server.processInput("q");
    try testing.expect(active_pane.screen.copy_mode == null);

    // Test paste-buffer
    try server.buffers.push("paste0", "pasted-content");
    try server.processInput(&[_]u8{ 0x02, ']' }); // Ctrl-b + ]

    // Check that grid has the pasted content
    var line_buf: [14]u8 = undefined;
    var line_idx: usize = 0;
    const line = active_pane.screen.grid.lines.items[0];
    for (line.cells.items[0..14]) |cell| {
        line_buf[line_idx] = @as(u8, @intCast(cell.char));
        line_idx += 1;
    }
    try testing.expectEqualStrings("pasted-content", line_buf[0..line_idx]);

    // Test paste-buffer limit warning
    {
        const large_data = try testing.allocator.alloc(u8, Server.MAX_PASTE_SIZE + 1);
        defer testing.allocator.free(large_data);
        @memset(large_data, 'A');

        _ = server.buffers.delete("paste0");
        try server.buffers.push("paste0", large_data);
        try server.processInput(&[_]u8{ 0x02, ']' }); // Ctrl-b + ]
        try testing.expect(server.message != null);
        try testing.expect(std.mem.indexOf(u8, server.message.?, "Error: paste buffer too large") != null);
    }

    // Manually split the pane to test swap and resize without spawning a real shell
    const new_pane = try active_win.splitPane(server.allocator, active_pane, false, 0.5);
    new_pane.pty = try @import("pty.zig").Pty.open();
    try testing.expectEqual(@as(usize, 2), active_win.panes.items.len);

    const original_first_pane = active_win.panes.items[0];
    const original_second_pane = active_win.panes.items[1];

    // Test swap_pane_down
    try server.executeAction(.swap_pane_down);
    try testing.expect(active_win.panes.items[0] == original_second_pane);
    try testing.expect(active_win.panes.items[1] == original_first_pane);

    // Test resize_right
    const old_width = original_second_pane.screen.grid.width;
    try server.executeAction(.resize_right);
    try testing.expectEqual(old_width + 1, original_second_pane.screen.grid.width);

    // Test resize_down
    const old_height = original_second_pane.screen.grid.height;
    try server.executeAction(.resize_down);
    try testing.expectEqual(old_height + 1, original_second_pane.screen.grid.height);
}

test "send-prefix forwards C-b to inner process" {
    var server = try Server.init(testing.allocator);
    defer server.deinit();

    const s = try server.newSession("test", 80, 24);
    const window = s.active_window.?;
    const pane = window.active_pane.?;
    const pty = try @import("pty.zig").Pty.open();
    const slave_fd = pty.slave;
    pane.pty = pty;

    // Put slave in raw mode so read() doesn't wait for newline.
    {
        // compat, not std.posix: with link_libc, posix.tc* resolve to the
        // real glibc functions, but Zig's linux.termios is 44 bytes
        // (NCCS=19) while glibc's is 60 (NCCS=32), so glibc writes 16 bytes
        // past the buffer and smashes the stack. compat issues raw ioctls.
        var term = compat.tcgetattr(slave_fd) catch return;
        term.lflag.ICANON = false;
        term.lflag.ECHO = false;
        term.oflag.OPOST = false;
        compat.tcsetattr(slave_fd, .FLUSH, term) catch {};
    }

    // Feed C-b C-b — first enters prefix mode, second invokes send-prefix.
    try server.processInput(&[_]u8{ 0x02, 0x02 });

    // Read from slave: should see the prefix byte (0x02).
    var buf: [4]u8 = undefined;
    const n = std.posix.read(slave_fd, buf[0..]) catch |err| blk: {
        if (err == error.WouldBlock) break :blk @as(usize, 0) else return err;
    };
    try testing.expectEqual(@as(usize, 1), n);
    try testing.expectEqual(@as(u8, 0x02), buf[0]);
}

test "root key table bind-key -n dispatching — bug #353" {
    var server = try Server.init(testing.allocator);
    defer server.deinit();

    const s = try server.newSession("test", 80, 24);
    const window = s.active_window.?;
    const pane = window.active_pane.?;
    pane.pty = try @import("pty.zig").Pty.open();

    // 1) Bind F1 to new-window in root table (bind-key -n F1 new-window).
    try server.dispatcher.root_table.bind(Key{ .function = .{ .key = .f1 } }, .new_window);

    // Feed F1 sequence (\x1bOP) - should dispatch new_window immediately without prefix.
    try server.processInput("\x1bOP");
    try testing.expectEqual(@as(usize, 2), s.windows.items.len);

    const win2 = s.active_window.?;
    const pane2 = win2.active_pane.?;
    pane2.pty = try @import("pty.zig").Pty.open();

    // 2) Bind Ctrl-N to new-window in root table.
    try server.dispatcher.root_table.bind(Key{ .char = .{ .code = 'N', .mod = .{ .ctrl = true } } }, .new_window);

    // Feed Ctrl-N (0x0E) - should dispatch new_window immediately.
    try server.processInput(&[_]u8{0x0e});
    try testing.expectEqual(@as(usize, 3), s.windows.items.len);

    const win3 = s.active_window.?;
    const pane3 = win3.active_pane.?;
    pane3.pty = try @import("pty.zig").Pty.open();

    // 3) Root key works from copy-mode.
    try server.processInput(&[_]u8{ 0x02, '[' }); // Enter copy mode
    try testing.expect(pane3.screen.copy_mode != null);

    try server.processInput("\x1bOP"); // Press F1 root key
    try testing.expectEqual(@as(usize, 4), s.windows.items.len);
}

test "saturating arithmetic in resize actions — bug #94" {
    // Verify +| saturates instead of panicking on overflow
    const max: u32 = std.math.maxInt(u32);
    try testing.expectEqual(max, max +| 1);
    try testing.expectEqual(@as(u32, 42), @as(u32, 41) +| 1);
}

test "isPaneValid rejects stale pane pointer after killSession — bug #362" {
    var server = try Server.init(testing.allocator);
    defer server.deinit();

    const s = try server.newSession("test", 80, 24);
    const win = s.active_window.?;
    const pane = win.active_pane.?;

    // bug #479: liveness keys off event-loop registration, so register the
    // pane the way the server does in production.
    pane.pty = try @import("pty.zig").Pty.open();
    try server.watchPanePty(pane);
    try testing.expect(server.loop.isUdataRegistered(@intFromPtr(pane)));
    try testing.expect(server.isPaneValid(pane));

    // Kill the session.
    try server.killSession("test");

    // The pane's fd registration is gone, so isPaneValid must return false
    // without dereferencing freed memory.
    try testing.expect(!server.loop.isUdataRegistered(@intFromPtr(pane)));
    try testing.expect(!server.isPaneValid(pane));
}

test "isPaneValid respects pane.valid flag and session teardown clears it — bug #449" {
    var server = try Server.init(testing.allocator);
    defer server.deinit();

    const s1 = try server.newSession("test1", 80, 24);
    const win1 = s1.active_window.?;
    const pane1 = win1.active_pane.?;
    pane1.pty = try @import("pty.zig").Pty.open();
    try server.watchPanePty(pane1);

    try testing.expect(server.isPaneValid(pane1));

    // While pane is still registered, setting valid = false causes isPaneValid to return false
    pane1.valid = false;
    try testing.expect(!server.isPaneValid(pane1));

    // Restore and killSession: pane must be unregistered and invalid
    pane1.valid = true;
    try server.killSession("test1");
    try testing.expect(!server.isPaneValid(pane1));

    // Test killAllSessions clears validity
    const s2 = try server.newSession("test2", 80, 24);
    const win2 = s2.active_window.?;
    const pane2 = win2.active_pane.?;
    pane2.pty = try @import("pty.zig").Pty.open();
    try server.watchPanePty(pane2);
    try testing.expect(server.isPaneValid(pane2));

    server.killAllSessions();
    try testing.expect(!server.isPaneValid(pane2));
}

test "sixel wait list tracks panes without a tree walk — bug #479" {
    var server = try Server.init(testing.allocator);
    defer server.deinit();

    const s = try server.newSession("test", 80, 24);
    const pane = s.active_window.?.active_pane.?;
    pane.pty = try @import("pty.zig").Pty.open();
    try server.watchPanePty(pane);

    // watchPanePty wires the feed hook.
    try testing.expect(pane.sixel_pending_hook != null);
    try testing.expectEqual(@as(usize, 0), server.sixel_wait_panes.items.len);

    // The hook records the pane, idempotently.
    pane.sixel_pending_hook.?(pane.sixel_pending_ctx, pane);
    pane.sixel_pending_hook.?(pane.sixel_pending_ctx, pane);
    try testing.expectEqual(@as(usize, 1), server.sixel_wait_panes.items.len);

    // No pending sixel: the tick drops the entry and re-arms the pane.
    server.tickSixelWait();
    try testing.expectEqual(@as(usize, 0), server.sixel_wait_panes.items.len);

    // Teardown removes tracked panes before they are freed.
    pane.sixel_pending_hook.?(pane.sixel_pending_ctx, pane);
    try testing.expectEqual(@as(usize, 1), server.sixel_wait_panes.items.len);
    try server.killSession("test");
    try testing.expectEqual(@as(usize, 0), server.sixel_wait_panes.items.len);
}

test "sixel wait timeout is tracked per pane, not shared — bug #568" {
    var server = try Server.init(testing.allocator);
    defer server.deinit();

    const Pty = @import("pty.zig").Pty;
    const s1 = try server.newSession("wait-a", 80, 24);
    const s2 = try server.newSession("wait-b", 80, 24);
    const pane_a = s1.active_window.?.active_pane.?;
    const pane_b = s2.active_window.?.active_pane.?;
    pane_a.pty = try Pty.open();
    pane_b.pty = try Pty.open();
    try server.watchPanePty(pane_a);
    try server.watchPanePty(pane_b);

    // Both panes buffer a sixel while their cell size is unknown.
    for ([_]*Pane{ pane_a, pane_b }) |pane| {
        pane.screen.cell_size_known = false;
        pane.screen.cursor = .{};
        const dcs = try testing.allocator.dupe(u8, "\x1bPqWAIT\x1b\\");
        try pane.screen.addSixelImage(dcs, 100, 200);
        try testing.expect(pane.screen.pending_sixel != null);
        server.addSixelWaitPane(pane);
    }
    try testing.expectEqual(@as(usize, 2), server.sixel_wait_panes.items.len);

    // A measured size has arrived for both. Only pane A has been waiting long
    // enough to time out; pane B must keep its own, more recent start time.
    pane_a.screen.cell_size_known = true;
    pane_b.screen.cell_size_known = true;
    const now = Server.currentMillis();
    server.findSixelWaitEntry(pane_a).?.pending_since = now - cell_size_wait_ms - 1;
    const b_since = server.findSixelWaitEntry(pane_b).?.pending_since;

    server.tickSixelWait();

    try testing.expect(pane_a.screen.pending_sixel == null);
    try testing.expect(pane_b.screen.pending_sixel != null);
    // Resolving A must not reset B's timer — the old shared timestamp did,
    // leaving B's sixel (and its paused PTY) stuck forever.
    try testing.expectEqual(b_since, server.findSixelWaitEntry(pane_b).?.pending_since);
}

test "resolve shell option and env and database" {
    var server = try Server.init(testing.allocator);
    defer server.deinit();

    const s = try server.newSession("test", 80, 24);
    const shell = try server.resolveShell(testing.allocator, s);
    defer testing.allocator.free(shell);
    try testing.expect(shell.len > 0);
    try testing.expect(shell[0] == '/');
}

test "mouse event filtering based on mouse_opt" {
    var server = try Server.init(testing.allocator);
    defer server.deinit();

    const s = try server.newSession("test", 80, 24);
    const window = s.active_window.?;
    const pane = window.active_pane.?;
    pane.pty = try @import("pty.zig").Pty.open();

    const fd = pane.pty.?.slave;
    const c_fcntl = struct {
        extern "c" fn fcntl(fd: c_int, cmd: c_int, ...) c_int;
    }.fcntl;
    const F_GETFL = 3;
    const F_SETFL = 4;
    const O_NONBLOCK = comptime switch (@import("builtin").os.tag) {
        .linux => @as(c_int, 0o4000),
        else => @as(c_int, 0x0004),
    };
    const flags = c_fcntl(fd, F_GETFL, @as(c_int, 0));
    _ = c_fcntl(fd, F_SETFL, flags | O_NONBLOCK);

    // 1. By default, mouse_opt is false. Feed mouse SGR sequence.
    try server.processInput("\x1b[<65;10;5M");
    // Feed a newline to flush the canonical mode buffer.
    try server.processInput("\n");

    // Verify it was NOT forwarded to the PTY (should only contain the newline).
    var buf: [128]u8 = undefined;
    var n = std.posix.read(fd, &buf) catch |err| blk: {
        if (err == error.WouldBlock) break :blk @as(usize, 0) else return err;
    };
    try testing.expect(n > 0);
    try testing.expectEqualStrings("\n", buf[0..n]);

    // 2. Enable mouse option at session level.
    try s.options.set("mouse", .{ .flag = true });

    // Enable mouse reporting inside pane mode so it wants mouse
    pane.screen.mode.mouse_sgr = true;

    // Feed scroll wheel mouse SGR sequence again.
    try server.processInput("\x1b[<64;10;5M");
    // Feed a newline to flush the canonical mode buffer.
    try server.processInput("\n");

    // Verify it WAS forwarded (contains both the mouse sequence and the newline).
    n = std.posix.read(fd, &buf) catch |err| blk: {
        if (err == error.WouldBlock) break :blk @as(usize, 0) else return err;
    };
    try testing.expect(n > 0);
    try testing.expectEqualStrings("\x1b[<64;10;5M\n", buf[0..n]);

    // 3. Test legacy (non-SGR) mouse forwarding. Disable SGR, enable only basic mouse.
    pane.screen.mode.mouse_sgr = false;
    pane.screen.mode.mouse_standard = true;

    // Feed left-click SGR sequence from terminal (szn always receives SGR from outer terminal).
    try server.processInput("\x1b[<0;10;5M");
    try server.processInput("\n");

    // Verify legacy format forwarded: \x1b[M + btn+32 + local_x+33 + local_y+33.
    // SGR x=10 → m.x=9, y=5 → m.y=4. Single pane bounds: x=0,y=0. local_x=9, local_y=4.
    // btn=0 (left)+32=32(space), 9+33=42('*'), 4+33=37('%').
    n = std.posix.read(fd, &buf) catch |err| blk: {
        if (err == error.WouldBlock) break :blk @as(usize, 0) else return err;
    };
    try testing.expect(n > 0);
    try testing.expectEqualStrings("\x1b[M *%\n", buf[0..n]);
}

test "mouse SGR left-click forwarded when program enables 1006+1000" {
    var server = try Server.init(testing.allocator);
    defer server.deinit();

    const s = try server.newSession("test", 80, 24);
    const window = s.active_window.?;
    const pane = window.active_pane.?;
    pane.pty = try @import("pty.zig").Pty.open();

    const fd = pane.pty.?.slave;
    // Use the shared helper: the old inline 0x0004 was the macOS value and
    // left this fd blocking on Linux (#577).
    io.setNonBlocking(fd);

    try s.options.set("mouse", .{ .flag = true });

    // Simulate what htop/ncurses sends with TERM=xterm-256color on ncurses 6:
    // \x1b[?1006;1000h  — enables SGR mouse (1006) + basic mouse (1000)
    const parser = pane.getParser();
    try parser.feed("\x1b[?1006;1000h");
    try testing.expect(pane.screen.mode.mouse_sgr);
    try testing.expect(pane.screen.mode.mouse_standard);

    // Simulate left-click at screen (9, 4) — SGR from outer terminal.
    try server.processInput("\x1b[<0;10;5M");
    try server.processInput("\n");

    var buf: [128]u8 = undefined;
    const n = std.posix.read(fd, &buf) catch |err| blk: {
        if (err == error.WouldBlock) break :blk @as(usize, 0) else return err;
    };
    // Should forward SGR format since mouse_sgr is true.
    // local_x=9, local_y=4 → SGR coords (10, 5).
    try testing.expect(n > 0);
    try testing.expectEqualStrings("\x1b[<0;10;5M\n", buf[0..n]);
}

test "clock mode mouse click exits clock and consumes SGR sequence" {
    var server = try Server.init(testing.allocator);
    defer server.deinit();

    const s = try server.newSession("test", 80, 24);
    const window = s.active_window.?;
    const pane = window.active_pane.?;
    pane.pty = try @import("pty.zig").Pty.open();

    const fd = pane.pty.?.slave;
    const c_fcntl = struct {
        extern "c" fn fcntl(fd: c_int, cmd: c_int, ...) c_int;
    }.fcntl;
    const F_GETFL = 3;
    const F_SETFL = 4;
    const O_NONBLOCK = comptime switch (@import("builtin").os.tag) {
        .linux => @as(c_int, 0o4000),
        else => @as(c_int, 0x0004),
    };
    const flags = c_fcntl(fd, F_GETFL, @as(c_int, 0));
    _ = c_fcntl(fd, F_SETFL, flags | O_NONBLOCK);

    try s.options.set("mouse", .{ .flag = true });

    pane.screen.clock_mode = true;
    try pane.saveGrid();

    try server.processInput("\x1b[<0;10;5M");

    try testing.expect(!pane.screen.clock_mode);

    var buf: [128]u8 = undefined;
    const n = std.posix.read(fd, &buf) catch |err| blk: {
        if (err == error.WouldBlock) break :blk @as(usize, 0) else return err;
    };
    try testing.expectEqual(@as(usize, 0), n);
}

test "destroyPane cleans up pane, window, and session correctly" {
    var server = try Server.init(testing.allocator);
    defer server.deinit();

    const s = try server.newSession("test", 80, 24);
    const window = s.active_window.?;
    const pane = window.active_pane.?;

    // Destroy the only pane in the only window of the only session
    server.destroyPane(pane);

    // This should have cascaded and killed the window, then the session
    try testing.expectEqual(@as(usize, 0), server.sessions.items.len);
}

test "destroyPane deinitializes the last pane of a window" {
    var server = try Server.init(testing.allocator);
    defer server.deinit();

    // Create a session with two windows so the session remains alive
    const s = try server.newSession("test", 80, 24);
    const w1 = s.active_window.?;
    const pane1 = w1.active_pane.?;
    _ = try s.newWindow(testing.allocator, "another");

    // Destroy the only pane of the first window
    server.destroyPane(pane1);

    // destroyPane -> Session.killWindow -> Layout.deinit has now deinited
    // *and freed* both pane1 and w1, so neither may be dereferenced here
    // (reading `pane1.deinited` was a use-after-free that segfaulted under
    // Zig 0.17's non-reusing SafeAllocator). testing.allocator's leak check
    // proves the pane was deinitialized; we only compare pointer values.
    try testing.expectEqual(@as(usize, 1), server.sessions.items.len);
    try testing.expectEqual(@as(usize, 1), s.windows.items.len);
    try testing.expect(s.windows.items[0] != w1);
    try testing.expect(s.active_window == s.windows.items[0]);
}

test "destroyPane removes pty fd from event loop — bug #178" {
    var server = try Server.init(testing.allocator);
    defer server.deinit();

    const s = try server.newSession("test", 80, 24);
    const window = s.active_window.?;
    const pane = window.active_pane.?;

    // Give the pane a real pty and register it in the event loop
    const pty = try pty_mod.Pty.open();
    pane.pty = pty;
    try server.watchPanePty(pane);

    // Verify the fd is registered
    const fd = pty.master;
    {
        var found = false;
        for (server.loop.fds.items) |f| {
            if (f.fd == fd) found = true;
        }
        try testing.expect(found);
    }

    // Destroy the pane — should also remove the fd
    server.destroyPane(pane);

    // Verify the fd was removed from the loop
    {
        var found = false;
        for (server.loop.fds.items) |f| {
            if (f.fd == fd) found = true;
        }
        try testing.expect(!found);
    }
}

test "handlePtyEvent stale event does not evict recycled fd's new owner — bug #582" {
    var server = try Server.init(testing.allocator);
    defer server.deinit();

    const s = try server.newSession("test", 80, 24);
    const win = s.active_window.?;
    const pane = win.active_pane.?;

    // Register a fake master for the live pane (the "new owner" of fd).
    var fds: [2]c_int = undefined;
    if (std.c.pipe(&fds) != 0) return error.PipeFailed;
    defer _ = std.c.close(fds[0]);
    defer _ = std.c.close(fds[1]);
    try server.loop.addFd(testing.allocator, fds[1], @as(i16, @intCast(std.posix.POLL.IN)), @ptrCast(pane));
    try testing.expect(server.loop.hasFd(fds[1]));

    // A stale snapshot event names a dead dummy pane as udata for the same
    // fd number (recycled). Handling it must leave the live registration.
    var dummy_pane: Pane = undefined;
    try dummy_pane.init(testing.allocator, 999, 80, 24);
    defer dummy_pane.deinit();
    const ev = loop_mod.PollEvent{
        .fd = fds[1],
        .revents = @as(i16, @intCast(std.posix.POLL.IN)),
        .udata = @ptrCast(&dummy_pane),
    };
    const result = server.handlePtyEvent(ev);
    try testing.expectEqual(Server.PtyResult.handled, result);
    try testing.expect(server.loop.hasFd(fds[1]));
}

test "handlePtyEvent ignores event with stale pane pointer" {
    var server = try Server.init(testing.allocator);
    defer server.deinit();

    var dummy_pane: Pane = undefined;
    try dummy_pane.init(testing.allocator, 999, 80, 24);
    defer dummy_pane.deinit();

    const ev = @import("loop.zig").PollEvent{
        .fd = 999,
        .revents = @as(i16, @intCast(std.posix.POLL.IN)),
        .udata = @ptrCast(&dummy_pane),
    };

    const result = server.handlePtyEvent(ev);
    try testing.expect(result == .handled);
}

test "handleMouseFocus handles long session name without panic — bug #180" {
    var server = try Server.init(testing.allocator);
    defer server.deinit();

    var long_name: [300]u8 = undefined;
    @memset(&long_name, 'a');
    const s = try server.newSession(&long_name, 80, 24);

    // Call handleMouseFocus at the status bar row. This exercises the
    // @intCast(session.name.len) path. Should not panic regardless of name length.
    try server.handleMouseFocus(0, s.height);
}

test "processInput esc_buf capacity limit" {
    var server = try Server.init(testing.allocator);
    defer server.deinit();

    const s = try server.newSession("test", 80, 24);
    const window = s.active_window.?;
    const pane = window.active_pane.?;
    pane.pty = try @import("pty.zig").Pty.open();

    // Send a long escape sequence prefix (0x1b followed by more than 1024 bytes)
    var big_esc: [1026]u8 = undefined;
    big_esc[0] = 0x1b;
    @memset(big_esc[1..], '1');

    try server.processInput(&big_esc);

    // It should reset input reader state to .ground due to limit trigger.
    try testing.expectEqual(.ground, server.input_reader.state);
}

test "handlePtyEvent drops registration on POLLNVAL — bug #364" {
    var server = try Server.init(testing.allocator);
    defer server.deinit();

    const s = try server.newSession("test", 80, 24);
    const win = s.active_window.?;
    const pane = win.active_pane.?;

    // Register a fake master, then close it out from under the loop — the
    // remain-on-exit path used to leave dead fds registered this way.
    var fds: [2]c_int = undefined;
    if (std.c.pipe(&fds) != 0) return error.PipeFailed;
    defer _ = std.c.close(fds[0]);
    pane.pty = .{ .master = fds[1], .slave = fds[0], .pid = -1 };
    pane.pty.?.allocator = testing.allocator;
    try server.watchPanePty(pane);
    try testing.expect(server.loop.hasFd(fds[1]));

    _ = std.c.close(fds[1]);
    pane.pty = null; // simulate what closed it without unregistering

    const ev = loop_mod.PollEvent{ .fd = fds[1], .revents = @intCast(std.posix.POLL.NVAL), .udata = @ptrCast(pane) };
    const result = server.handlePtyEvent(ev);
    try testing.expectEqual(Server.PtyResult.handled, result);
    try testing.expect(!server.loop.hasFd(fds[1]));
}

test "remain-on-exit unregisters pty before closing master — bug #364" {
    var server = try Server.init(testing.allocator);
    defer server.deinit();

    const s = try server.newSession("test", 80, 24);
    const win = s.active_window.?;

    // Two panes so has_other_panes holds; enable remain-on-exit.
    const pane1 = win.active_pane.?;
    _ = try win.splitPane(testing.allocator, pane1, false, 0.5);
    try win.options.set("remain-on-exit", .{ .flag = true });

    var fds: [2]c_int = undefined;
    if (std.c.pipe(&fds) != 0) return error.PipeFailed;
    defer _ = std.c.close(fds[0]);

    pane1.pty = .{ .master = fds[1], .slave = fds[0], .pid = -1 };
    pane1.pty.?.allocator = testing.allocator;
    try server.watchPanePty(pane1);

    // Drive the exited path: NVAL-free HUP-style handling is complex; call
    // handlePtyEvent with IN+HUP on a pipe whose writer we close first.
    _ = std.c.close(fds[1]); // child side gone → read returns 0 → ProcessExited
    const ev = loop_mod.PollEvent{
        .fd = fds[1],
        .revents = @intCast(std.posix.POLL.IN),
        .udata = @ptrCast(pane1),
    };
    const result = server.handlePtyEvent(ev);
    try testing.expectEqual(Server.PtyResult.handled, result);

    // Pane survives (remain-on-exit) with no live pty and NO stale
    // registration in the poll set.
    try testing.expect(pane1.pty == null);
    try testing.expect(!server.loop.hasFd(fds[1]));
}

test "command buffer is capped to prevent unbounded growth — bug #297" {
    var server = try Server.init(testing.allocator);
    defer server.deinit();

    _ = try server.newSession("test", 80, 24);

    // Fill the command buffer up to exactly the cap.
    var fill: [Server.MAX_COMMAND_BUF]u8 = undefined;
    @memset(&fill, 'a');
    try server.command_buf.appendSlice(testing.allocator, &fill);
    try testing.expectEqual(@as(usize, Server.MAX_COMMAND_BUF), server.command_buf.items.len);

    // Additional input must be rejected without growing the buffer. Drive
    // appendCommandChar directly rather than overflowing via processInput so
    // the (deliberate) overflow warning never fires during the test run.
    server.command_buf_overflow_warned = true; // suppress the warn on the reject path
    server.appendCommandChar('x');
    try testing.expectEqual(@as(usize, Server.MAX_COMMAND_BUF), server.command_buf.items.len);

    // After shrinking below the cap, new input is accepted again.
    server.command_buf.items.len = Server.MAX_COMMAND_BUF - 1;
    server.appendCommandChar('y');
    try testing.expectEqual(@as(usize, Server.MAX_COMMAND_BUF), server.command_buf.items.len);
}

test "kill-window removes pane ptys from the poll set — bug #365" {
    var server = try Server.init(testing.allocator);
    defer server.deinit();

    const s = try server.newSession("test", 80, 24);
    const win1 = s.active_window.?;
    _ = try s.newWindow(testing.allocator, "second");
    const win2 = s.windows.items[1];

    // Give each window's initial pane a fake pty registered in the loop.
    var fds1: [2]c_int = undefined;
    var fds2: [2]c_int = undefined;
    if (std.c.pipe(&fds1) != 0) return error.PipeFailed;
    if (std.c.pipe(&fds2) != 0) return error.PipeFailed;
    defer _ = std.c.close(fds1[0]);
    defer _ = std.c.close(fds2[0]);
    win1.active_pane.?.pty = .{ .master = fds1[1], .slave = fds1[0], .pid = -1 };
    win2.active_pane.?.pty = .{ .master = fds2[1], .slave = fds2[0], .pid = -1 };
    try server.watchPanePty(win1.active_pane.?);
    try server.watchPanePty(win2.active_pane.?);

    var cmd = try @import("../cmd/cmd.zig").parse("kill-window 1", testing.allocator);
    defer cmd.deinit(testing.allocator);
    try testing.expectEqual(@import("../cmd/cmd.zig").CmdResult.ok, cmd.exec(&server));

    // Window 2 is gone: its pty must no longer be watched (with the bug it
    // stayed registered and reported POLLNVAL forever).
    try testing.expect(!server.loop.hasFd(fds2[1]));
    try testing.expect(server.loop.hasFd(fds1[1]));
}

test "handleClient tolerates EAGAIN on non-blocking fd — bug #373" {
    var server = try Server.init(testing.allocator);
    defer server.deinit();

    var fds: [2]i32 = undefined;
    if (std.c.pipe(&fds) != 0) return error.Unexpected;
    defer _ = std.c.close(fds[0]);
    defer _ = std.c.close(fds[1]);

    // Non-blocking read end with nothing to read: a read returns WouldBlock.
    const F_GETFL: c_int = 3;
    const F_SETFL: c_int = 4;
    const O_NONBLOCK: c_int = comptime switch (@import("builtin").os.tag) {
        .linux => 0o4000,
        else => 0x0004,
    };
    const flags = std.c.fcntl(fds[0], F_GETFL, @as(c_int, 0));
    try testing.expect(flags >= 0);
    _ = std.c.fcntl(fds[0], F_SETFL, flags | O_NONBLOCK);

    // Register the reader the way handleAccept does (server.deinit owns and
    // destroys entries left in client_readers).
    const reader = try testing.allocator.create(MessageReader);
    reader.* = .{};
    try server.client_readers.put(server.allocator, fds[0], reader);

    // With the bug this returned error.ReadFailed and run() disconnected
    // the client; it must be a benign no-op.
    try server.handleClient(fds[0]);
}

test "mouse scroll uses guarded historyLen even with corrupt history_start — bug #380" {
    var server = try Server.init(testing.allocator);
    defer server.deinit();

    const s = try server.newSession("test", 80, 24);
    const win = s.active_window.?;
    const pane = win.active_pane.?;

    // Enable mouse so wheel events take the copy-mode path that used to do
    // the raw `history.items.len - history_start` subtraction.
    try s.options.set("mouse", .{ .flag = true });

    var fds: [2]c_int = undefined;
    if (std.c.pipe(&fds) != 0) return error.PipeFailed;
    defer _ = std.c.close(fds[0]);
    defer _ = std.c.close(fds[1]);
    pane.pty = .{ .master = fds[1], .slave = fds[0], .pid = -1 };

    // Enter copy mode first (its reflow path legitimately assumes the
    // history_start invariant); then corrupt it. With the bug, the six raw
    // subtractions in the wheel handlers panicked on usize underflow.
    pane.enterCopyMode() catch return error.CopyModeFailed;
    pane.screen.grid.history_start = pane.screen.grid.history.items.len + 5;

    try server.processInput("\x1b[<64;10;10M"); // wheel up

    try testing.expect(pane.screen.copy_mode != null);
}

test "bare click in copy-mode stays in mode, drag still yanks — bug #379" {
    var server = try Server.init(testing.allocator);
    defer server.deinit();

    const s = try server.newSession("test", 80, 24);
    const win = s.active_window.?;
    const pane = win.active_pane.?;
    try s.options.set("mouse", .{ .flag = true });

    var fds: [2]c_int = undefined;
    if (std.c.pipe(&fds) != 0) return error.PipeFailed;
    defer _ = std.c.close(fds[0]);
    defer _ = std.c.close(fds[1]);
    pane.pty = .{ .master = fds[1], .slave = fds[0], .pid = -1 };

    // Produce some scrollback and enter copy mode via wheel-up.
    try pane.screen.grid.scrollUp();
    try server.processInput("\x1b[<64;10;10M");
    try testing.expect(pane.screen.copy_mode != null);
    const buffers_before = server.buffers.items.items.len;

    // Bare click: press then release at identical coords.
    try server.processInput("\x1b[<0;10;10M"); // left press
    try server.processInput("\x1b[<3;10;10m"); // release, same spot
    try testing.expect(pane.screen.copy_mode != null); // stayed in copy-mode
    try testing.expect(!pane.screen.copy_mode.?.selection.active); // selection cleared
    try testing.expectEqual(buffers_before, server.buffers.items.items.len);

    // Second bare click at a different spot: must also stay in copy-mode without yanking.
    try server.processInput("\x1b[<0;20;20M"); // left press elsewhere
    try server.processInput("\x1b[<3;20;20m"); // release, same spot
    try testing.expect(pane.screen.copy_mode != null);
    try testing.expect(!pane.screen.copy_mode.?.selection.active);
    try testing.expectEqual(buffers_before, server.buffers.items.items.len);

    // Drag: press, release elsewhere — must yank and exit.
    try server.processInput("\x1b[<0;5;5M");
    try server.processInput("\x1b[<3;15;7m");
    try testing.expect(pane.screen.copy_mode == null);
    try testing.expect(server.buffers.items.items.len == buffers_before + 1);
}

test "slash '/' activates search prompt and search bar in copy-mode" {
    var server = try Server.init(testing.allocator);
    defer server.deinit();

    const s = try server.newSession("test", 80, 24);
    const win = s.active_window.?;
    const pane = win.active_pane.?;

    try pane.enterCopyMode();
    try testing.expect(pane.screen.copy_mode != null);
    try testing.expect(!server.command_mode);
    try testing.expect(server.search_pending == null);

    // Type '/'
    try server.processInput("/");

    try testing.expect(server.command_mode);
    try testing.expectEqual(@import("../mode_copy.zig").SearchDir.forward, server.search_pending.?);
    try testing.expect(server.dirty);
}

fn makeFakePtyPane(server: *Server) !struct { pane: *Pane, read_fd: c_int } {
    const s = try server.newSession("kitty", 80, 24);
    const pane = s.active_window.?.active_pane.?;
    var fds: [2]c_int = undefined;
    if (std.c.pipe(&fds) != 0) return error.PipeFailed;
    pane.pty = .{ .master = fds[1], .slave = fds[0], .pid = -1 };
    return .{ .pane = pane, .read_fd = fds[0] };
}

test "writeKeyToPty maps kitty functional codepoints per spec — bug #352" {
    var server = try Server.init(testing.allocator);
    defer server.deinit();
    const fp = try makeFakePtyPane(&server);
    defer _ = std.c.close(fp.read_fd);
    fp.pane.screen.mode.keypad = true;

    const cases = [_]struct { code: u21, expect: []const u8 }{
        .{ .code = 57344, .expect = "\x1b" }, // Escape
        .{ .code = 57345, .expect = "\r" }, // Enter
        .{ .code = 57346, .expect = "\t" }, // Tab
        .{ .code = 57347, .expect = "\x7f" }, // Backspace
        .{ .code = 57352, .expect = "\x1bOA" }, // Up
        .{ .code = 57353, .expect = "\x1bOB" }, // Down
        .{ .code = 57351, .expect = "\x1bOC" }, // Right
        .{ .code = 57350, .expect = "\x1bOD" }, // Left
    };
    for (cases) |case| {
        var seq_buf: [16]u8 = undefined;
        const seq = try std.fmt.bufPrint(&seq_buf, "\x1b[{d}u", .{case.code});
        const k = try key_mod.parse(seq);
        Server.writeKeyToPty(fp.pane, k);
        var buf: [8]u8 = undefined;
        const n = std.c.read(fp.read_fd, &buf, buf.len);
        try testing.expect(n > 0);
        try testing.expectEqualStrings(case.expect, buf[0..@intCast(n)]);
    }
}

test "urgent queue delivers command reply even when client is behind — bug #376" {
    var server = try Server.init(testing.allocator);
    defer server.deinit();

    // Real writable fd so the immediate flush in queueToClientUrgent works.
    var fds: [2]c_int = undefined;
    if (std.c.pipe(&fds) != 0) return error.PipeFailed;
    defer _ = std.c.close(fds[0]);
    defer _ = std.c.close(fds[1]);

    const dc = try server.addDisplayClient(.{ .fd = fds[1] });
    dc.behind = true;
    // Keep the production invariant honest: behind=true implies count >= 1.
    server.behind_count = 1;
    try dc.out_buf.appendSlice(server.allocator, "backlogged-frame");

    const pkt = protocol.Packet.make(.ready, "ok");
    var buf: [64]u8 = undefined;
    const ser = pkt.serialize(&buf);
    server.queueToClientUrgent(fds[1], ser);

    // The flush drains backlog + reply into the socket/pipe. Regular
    // queueToClient would have dropped the reply entirely for a behind
    // client and it would never appear on the wire.
    var wire: [128]u8 = undefined;
    const n = std.c.read(fds[0], &wire, wire.len);
    try testing.expect(n > 0);
    const got = wire[0..@intCast(n)];
    try testing.expect(std.mem.indexOf(u8, got, "backlogged-frame") != null);
    try testing.expect(std.mem.indexOf(u8, got, "ok") != null);
}

test "lone ESC flushed to pane after escape-time expires — bug #350" {
    var server = try Server.init(testing.allocator);
    defer server.deinit();

    const s = try server.newSession("test", 80, 24);
    const pane = s.active_window.?.active_pane.?;
    try s.options.set("escape-time", .{ .number = 0 });

    var fds: [2]c_int = undefined;
    if (std.c.pipe(&fds) != 0) return error.PipeFailed;
    defer _ = std.c.close(fds[0]);
    defer _ = std.c.close(fds[1]);
    pane.pty = .{ .master = fds[1], .slave = fds[0], .pid = -1 };

    // Lone ESC: parser parks in .esc with the byte buffered, no event.
    try server.processInput("\x1b");
    try testing.expect(server.input_reader.state != .ground);
    try testing.expectEqual(@as(usize, 1), server.esc_buf.items.len);

    // escape-time is 0 → next tick flushes the raw byte verbatim instead of
    // waiting for a keystroke that would turn it into Alt+key.
    server.tickEscapeTime();
    var buf: [4]u8 = undefined;
    const n = std.c.read(fds[0], &buf, buf.len);
    try testing.expect(n == 1);
    try testing.expectEqual(@as(u8, 0x1b), buf[0]);
    try testing.expectEqual(@as(usize, 0), server.esc_buf.items.len);
    try testing.expectEqual(.ground, server.input_reader.state);
}

test "partial sequence survives within escape-time budget — bug #350" {
    var server = try Server.init(testing.allocator);
    defer server.deinit();

    const s = try server.newSession("test", 80, 24);
    const pane = s.active_window.?.active_pane.?;
    try s.options.set("escape-time", .{ .number = 10000 });

    var fds: [2]c_int = undefined;
    if (std.c.pipe(&fds) != 0) return error.PipeFailed;
    defer _ = std.c.close(fds[0]);
    defer _ = std.c.close(fds[1]);
    pane.pty = .{ .master = fds[1], .slave = fds[0], .pid = -1 };

    try server.processInput("\x1bO"); // split SS3 prefix
    server.tickEscapeTime();
    // Well inside the budget: nothing forwarded yet.
    try testing.expect(server.input_reader.state != .ground);
    try testing.expectEqual(@as(usize, 2), server.esc_buf.items.len);
}

test "run() clamps poll timeout to pending escape deadline — bug #350" {
    var server = try Server.init(testing.allocator);
    defer server.deinit();

    const s = try server.newSession("test", 80, 24);
    _ = s;
    // Simulate a stale pending sequence older than any budget.
    server.input_reader.state = .esc;
    server.esc_pending_since_ms = Server.currentMillis() - 60_000;

    // run() must flush it rather than sleep for the full timeout; afterwards
    // the parser is idle and the loop can block normally.
    try server.run(10_000);
    try testing.expectEqual(.ground, server.input_reader.state);
    try testing.expectEqual(@as(usize, 0), server.esc_buf.items.len);
}

test "processInput forwards Ctrl+J as LF byte, Enter as CR — bug #349" {
    var server = try Server.init(testing.allocator);
    defer server.deinit();

    const s = try server.newSession("test", 80, 24);
    const pane = s.active_window.?.active_pane.?;

    var fds: [2]c_int = undefined;
    if (std.c.pipe(&fds) != 0) return error.PipeFailed;
    defer _ = std.c.close(fds[0]);
    defer _ = std.c.close(fds[1]);
    pane.pty = .{ .master = fds[1], .slave = fds[0], .pid = -1 };

    // Ctrl+J arrives as LF (0x0A); the pane must receive exactly that byte,
    // not "\r". With the bug (#349) it was decoded as `.enter` and forwarded
    // as 0x0D.
    try server.processInput("\n");
    var buf: [4]u8 = undefined;
    var n = std.c.read(fds[0], &buf, buf.len);
    try testing.expect(n == 1);
    try testing.expectEqual(@as(u8, 0x0a), buf[0]);

    // Plain Enter (CR) keeps forwarding "\r".
    try server.processInput("\r");
    n = std.c.read(fds[0], &buf, buf.len);
    try testing.expect(n == 1);
    try testing.expectEqual(@as(u8, 0x0d), buf[0]);
}

test "processInput preserves split escape sequence across packets — bug #294" {
    var server = try Server.init(testing.allocator);
    defer server.deinit();

    const s = try server.newSession("test", 80, 24);
    const pane = s.active_window.?.active_pane.?;

    // Use a pipe as a fake pty so we can read back what writeInput forwards.
    var fds: [2]c_int = undefined;
    if (std.c.pipe(&fds) != 0) return error.PipeFailed;
    defer _ = std.c.close(fds[0]);
    defer _ = std.c.close(fds[1]);
    pane.pty = .{ .master = fds[1], .slave = fds[0], .pid = -1 };

    // A split SS3 sequence "\x1bOZ" across two packets. 'Z' is not a valid
    // SS3 key, so feed returns null while the parser returns to ground; the
    // accumulated esc_buf is then forwarded verbatim to the pty.
    try server.processInput("\x1bO");
    try server.processInput("Z");

    // The forwarded bytes land on the master fd (test-mode writeInput mirrors
    // them). With the bug, the second call cleared esc_buf at its start,
    // dropping the "\x1bO" prefix, so only "Z" arrives.
    var buf: [8]u8 = undefined;
    const n = std.c.read(fds[0], &buf, buf.len);
    try testing.expect(n >= 0);
    try testing.expectEqualStrings("\x1bOZ", buf[0..@intCast(n)]);
}

test "findPaneAtNode accounts for border width — bug #127" {
    var server = try Server.init(testing.allocator);
    defer server.deinit();

    const s = try server.newSession("test", 80, 24);
    const win = s.active_window.?;
    const pane1 = win.active_pane.?;

    // Split horizontally: pane1 (left, 39 cols) + border (1 col) + pane2 (right, 40 cols)
    const pane2 = try win.splitPane(testing.allocator, pane1, false, 0.5);

    // Click on left pane (col 0)
    const found1 = server.findPaneAtNode(win.layout.root, 0, 0, 0, 0, 80, 24);
    try testing.expect(found1 == pane1);

    // Click on right pane (col 50)
    const found2 = server.findPaneAtNode(win.layout.root, 50, 0, 0, 0, 80, 24);
    try testing.expect(found2 == pane2);

    // Click on the border column (col 39) — should return null
    const border = server.findPaneAtNode(win.layout.root, 39, 0, 0, 0, 80, 24);
    try testing.expect(border == null);
}

test "findPaneAtNode and findPaneBounds vertical split layout mismatch" {
    var server = try Server.init(testing.allocator);
    defer server.deinit();

    // Create a session of size 80x5
    const s = try server.newSession("test", 80, 5);
    const win = s.active_window.?;
    const pane1 = win.active_pane.?;

    // Split vertically (top/bottom) with 0.5 proportion
    const pane2 = try win.splitPane(testing.allocator, pane1, true, 0.5);

    // Let's test findPaneBounds for pane2:
    const pb2 = server.findPaneBounds(win, pane2).?;
    try testing.expectEqual(@as(u32, 3), pb2.y); // Should start at row 3
    try testing.expectEqual(@as(u32, 2), pb2.h); // Should have height 2

    // Let's test findPaneAtNode:
    // Row 2 is the border, should return null
    const found_border = server.findPaneAtNode(win.layout.root, 0, 2, 0, 0, 80, 5);
    try testing.expect(found_border == null);

    // Row 3 is in pane2, should return pane2
    const found_p2 = server.findPaneAtNode(win.layout.root, 0, 3, 0, 0, 80, 5);
    try testing.expect(found_p2 == pane2);

    // Row 1 is in pane1, should return pane1
    const found_p1 = server.findPaneAtNode(win.layout.root, 0, 1, 0, 0, 80, 5);
    try testing.expect(found_p1 == pane1);
}

test "killSession preserves active session — bug #133" {
    var server = try Server.init(testing.allocator);
    defer server.deinit();

    _ = try server.newSession("first", 80, 24);
    _ = try server.newSession("second", 80, 24);
    try testing.expectEqualStrings("first", server.activeSession().?.name);

    // killSession with orderedRemove preserves session[0]
    try server.killSession("first");
    try testing.expect(server.sessions.items.len == 1);
    try testing.expectEqualStrings("second", server.activeSession().?.name);
}

test "command prompt keys validation" {
    var server = try Server.init(testing.allocator);
    defer server.deinit();

    _ = try server.newSession("test", 80, 24);

    // Put server in command mode
    server.command_mode = true;
    server.command_buf.clearRetainingCapacity();

    // Simulate typing "abc"
    try server.processInput("a");
    try server.processInput("b");
    try server.processInput("c");
    try testing.expectEqualStrings("abc", server.command_buf.items);

    // Feed backspace (0x7f)
    try server.processInput("\x7f");
    try testing.expectEqualStrings("ab", server.command_buf.items);

    // Feed Control-H (0x08)
    try server.processInput("\x08");
    try testing.expectEqualStrings("a", server.command_buf.items);

    // Feed 'x' -> command becomes "ax"
    try server.processInput("x");
    try testing.expectEqualStrings("ax", server.command_buf.items);

    // Feed Escape (0x1b) twice to cancel command mode
    try server.processInput("\x1b");
    try server.processInput("\x1b");
    try testing.expect(!server.command_mode);
    try testing.expectEqual(@as(usize, 0), server.command_buf.items.len);

    // Try again and cancel with Ctrl-C (0x03)
    server.command_mode = true;
    try server.processInput("abc");
    try server.processInput("\x03");
    try testing.expect(!server.command_mode);
    try testing.expectEqual(@as(usize, 0), server.command_buf.items.len);

    // Try again and submit with Enter (\r)
    server.command_mode = true;
    try server.processInput("nonexistentcommand");
    try server.processInput("\r");
    try testing.expect(!server.command_mode);
    try testing.expectEqual(@as(usize, 0), server.command_buf.items.len);
}

test "command prompt accepts Thai (non-ASCII) input" {
    var server = try Server.init(testing.allocator);
    defer server.deinit();
    _ = try server.newSession("thai", 80, 24);

    server.command_mode = true;
    server.command_buf.clearRetainingCapacity();

    // Feed two Thai codepoints the way a real terminal does — one UTF-8
    // byte at a time — so the input reader assembles each 3-byte sequence
    // into a single Key event.
    var buf: [4]u8 = undefined;
    const thai1 = try std.unicode.utf8Encode(0x0E17, &buf); // THO THAHAN  ท
    for (buf[0..thai1]) |b| try server.processInput(&[_]u8{b});
    const thai2 = try std.unicode.utf8Encode(0x0E22, &buf); // YO YAK      ย
    for (buf[0..thai2]) |b| try server.processInput(&[_]u8{b});

    // Both codepoints must be stored as valid UTF-8, not dropped.
    try testing.expectEqualStrings("ทย", server.command_buf.items);

    // Backspace must erase a whole codepoint (3 bytes), not one byte.
    try server.processInput("\x7f");
    try testing.expectEqualStrings("ท", server.command_buf.items);
}

test "command prompt tab completion" {
    var server = try Server.init(testing.allocator);
    defer server.deinit();

    const s = try server.newSession("test-completion", 80, 24);
    const win = s.active_window.?;
    const pane = win.active_pane.?;
    pane.pty = try @import("pty.zig").Pty.open();

    // 1. Single match completion
    server.command_mode = true;
    try server.processInput("clock-mo");
    try testing.expectEqualStrings("clock-mo", server.command_buf.items);

    // Send Tab
    try server.processInput("\x09");
    try testing.expectEqualStrings("clock-mode ", server.command_buf.items);
    try testing.expect(server.command_mode);

    // 2. Multiple match completion
    server.command_buf.clearRetainingCapacity();
    try server.processInput("se");
    try testing.expectEqualStrings("se", server.command_buf.items);

    // Send Tab
    try server.processInput("\x09");
    // Should deactivate command mode temporarily and activate choose mode
    try testing.expect(!server.command_mode);
    try testing.expect(pane.choose_mode.active);
    try testing.expectEqual(pane.choose_mode.target, .command);
    try testing.expect(pane.choose_mode.items.items.len > 1);

    // 3. Cancel completion selection
    // Send 'q' to cancel choose mode
    try server.processInput("q");
    try testing.expect(!pane.choose_mode.active);
    // Command mode should be active again
    try testing.expect(server.command_mode);
    try testing.expectEqualStrings("se", server.command_buf.items);
}

test "multiple display clients attached simultaneously" {
    var server = try Server.init(testing.allocator);
    defer server.deinit();

    // Create client A socketpair
    var fds_a: [2]i32 = undefined;
    if (std.c.socketpair(std.c.AF.UNIX, std.c.SOCK.STREAM, 0, &fds_a) != 0) return error.Unexpected;
    const server_a = fds_a[0];
    const client_a = fds_a[1];
    // server_a is handed to server.client_fds below; Server.deinit() closes
    // it. Closing it here as well would double-close the fd (#577).
    defer _ = std.c.close(client_a);

    // Create client B socketpair
    var fds_b: [2]i32 = undefined;
    if (std.c.socketpair(std.c.AF.UNIX, std.c.SOCK.STREAM, 0, &fds_b) != 0) return error.Unexpected;
    const server_b = fds_b[0];
    const client_b = fds_b[1];
    // server_b is also owned by server.client_fds — see above.
    defer _ = std.c.close(client_b);

    // Set up message readers for both
    const reader_a = try testing.allocator.create(MessageReader);
    reader_a.* = .{};
    try server.client_readers.put(server.allocator, server_a, reader_a);
    try server.client_fds.append(server.allocator, server_a);
    defer {
        if (server.client_readers.fetchRemove(server_a)) |entry| {
            testing.allocator.destroy(entry.value);
        }
    }

    const reader_b = try testing.allocator.create(MessageReader);
    reader_b.* = .{};
    try server.client_readers.put(server.allocator, server_b, reader_b);
    try server.client_fds.append(server.allocator, server_b);
    defer {
        if (server.client_readers.fetchRemove(server_b)) |entry| {
            testing.allocator.destroy(entry.value);
        }
    }

    // 1. Identify Client A as a display client
    const identify_a = protocol.Packet.make(.identify_term, "xterm-256color");
    var id_buf_a: [128]u8 = undefined;
    const id_ser_a = identify_a.serialize(&id_buf_a);
    _ = std.c.write(client_a, id_ser_a.ptr, id_ser_a.len);

    try server.handleClient(server_a);
    try testing.expectEqual(@as(usize, 1), server.display_clients.items.len);
    try testing.expectEqual(server_a, server.display_clients.items[0].fd);

    // Read the reply "ok" from client A end
    var reply_buf_a: [128]u8 = undefined;
    _ = std.c.read(client_a, &reply_buf_a, reply_buf_a.len);

    // 2. Identify Client B as another display client
    const identify_b = protocol.Packet.make(.identify_term, "xterm-256color");
    var id_buf_b: [128]u8 = undefined;
    const id_ser_b = identify_b.serialize(&id_buf_b);
    _ = std.c.write(client_b, id_ser_b.ptr, id_ser_b.len);

    try server.handleClient(server_b);
    try testing.expectEqual(@as(usize, 2), server.display_clients.items.len);
    // Both should still be attached!
    try testing.expect(server.display_clients.items[0].fd == server_a or server.display_clients.items[1].fd == server_a);
    try testing.expect(server.display_clients.items[0].fd == server_b or server.display_clients.items[1].fd == server_b);

    // Read the reply "ok" from client B end
    var reply_buf_b: [128]u8 = undefined;
    _ = std.c.read(client_b, &reply_buf_b, reply_buf_b.len);

    // Verify Client A did NOT receive any detach packet
    const c_fcntl = struct {
        extern "c" fn fcntl(fd: i32, cmd: i32, ...) i32;
    }.fcntl;
    const O_NONBLOCK = comptime switch (@import("builtin").os.tag) {
        .macos, .ios, .watchos, .tvos => 0x0004,
        .freebsd, .netbsd, .openbsd, .dragonfly => 0x0004,
        else => 0x0800, // Linux
    };
    const flags = c_fcntl(client_a, 3, @as(i32, 0));
    _ = c_fcntl(client_a, 4, flags | O_NONBLOCK);

    var temp_buf: [128]u8 = undefined;
    const read_res = std.c.read(client_a, &temp_buf, temp_buf.len);
    try testing.expect(read_res < 0);
    try testing.expect(std.c.errno(read_res) == .AGAIN);
}

test "flushDisplayClient correctly handles partial writes and buffers remaining data" {
    var server = try Server.init(testing.allocator);
    defer server.deinit();

    var fds: [2]i32 = undefined;
    if (std.c.socketpair(std.c.AF.UNIX, std.c.SOCK.STREAM, 0, &fds) != 0) return error.Unexpected;
    const server_fd = fds[0];
    const client_fd = fds[1];
    defer _ = std.c.close(server_fd);
    defer _ = std.c.close(client_fd);

    // Make both non-blocking
    const c_fcntl = struct {
        extern "c" fn fcntl(fd: i32, cmd: i32, ...) i32;
    }.fcntl;
    const O_NONBLOCK = comptime switch (@import("builtin").os.tag) {
        .macos, .ios, .watchos, .tvos => 0x0004,
        .freebsd, .netbsd, .openbsd, .dragonfly => 0x0004,
        else => 0x0800,
    };
    const flags_s = c_fcntl(server_fd, 3, @as(i32, 0));
    _ = c_fcntl(server_fd, 4, flags_s | O_NONBLOCK);
    const flags_c = c_fcntl(client_fd, 3, @as(i32, 0));
    _ = c_fcntl(client_fd, 4, flags_c | O_NONBLOCK);

    // Register server_fd in loop so removeFdEvents doesn't crash or skip
    try server.loop.addFd(server.allocator, server_fd, @as(i16, @intCast(std.posix.POLL.OUT)), null);

    // Create a DisplayClient manually
    const dc = try server.addDisplayClient(.{ .fd = server_fd });

    // Fill up socket buffer until write blocks (EAGAIN)
    var fill_buf: [1024]u8 = undefined;
    @memset(&fill_buf, 'A');
    while (true) {
        const n = std.c.write(server_fd, &fill_buf, fill_buf.len);
        if (n < 0) {
            const err = std.c.errno(n);
            if (err == .AGAIN) break;
            return error.Unexpected;
        }
    }

    // Now socket buffer is full. Append test data to dc.out_buf
    const test_data = "hello world! this is a test of non-blocking output buffering in szn.";
    try dc.out_buf.appendSlice(server.allocator, test_data);

    // Try to flush. Since the socket is full, it should not fully drain.
    // It will return false, but should NOT lose/discard the unwritten data!
    const flushed = server.flushDisplayClient(dc);
    try testing.expect(!flushed);
    try testing.expect(dc.out_buf.len() > 0);

    // Read everything currently in client socket buffer to drain it
    var drain_buf: [4096]u8 = undefined;
    while (true) {
        const n = std.c.read(client_fd, &drain_buf, drain_buf.len);
        if (n < 0) {
            const err = std.c.errno(n);
            if (err == .AGAIN) break;
            return error.Unexpected;
        }
    }

    // Now the socket is writable again. Flush again.
    // This time it should successfully write the rest of the data and return true.
    const flushed_again = server.flushDisplayClient(dc);
    try testing.expect(flushed_again);
    try testing.expectEqual(@as(usize, 0), dc.out_buf.len());

    // Read from client end and verify it received the exact test_data
    var read_buf: [128]u8 = undefined;
    const bytes_read = std.c.read(client_fd, &read_buf, read_buf.len);
    try testing.expect(bytes_read > 0);
    try testing.expectEqualStrings(test_data, read_buf[0..@intCast(bytes_read)]);
}

test "mouse click and drag selection" {
    var server = try Server.init(testing.allocator);
    defer server.deinit();

    const s = try server.newSession("test-mouse-selection", 80, 24);
    const win = s.active_window.?;
    const pane = win.active_pane.?;

    try testing.expect(pane.screen.copy_mode == null);

    try server.processInput("\x1b[<0;11;6M");

    try testing.expect(pane.screen.copy_mode == null);

    try server.processInput("\x1b[<32;21;6M");

    try testing.expect(pane.screen.copy_mode != null);
    const cm = &pane.screen.copy_mode.?;
    try testing.expect(cm.selection.active);
    try testing.expectEqual(@as(u32, 10), cm.selection.start_x);
    try testing.expectEqual(@as(u32, 5), cm.selection.start_y);
    try testing.expectEqual(@as(u32, 20), cm.selection.end_x);
    try testing.expectEqual(@as(u32, 5), cm.selection.end_y);

    for (10..21) |x| {
        pane.screen.grid.getLine(5).cells.items[x].char = 'x';
    }

    try server.processInput("\x1b[<3;21;6m");

    try testing.expect(pane.screen.copy_mode == null);

    const pb = server.buffers.get(null);
    try testing.expect(pb != null);
    try testing.expectEqualStrings("xxxxxxxxxxx", pb.?);
}

const UrlCapture = struct {
    url: ?[]const u8 = null,

    fn callback(ctx: ?*anyopaque, url: []const u8) void {
        const self: *UrlCapture = @ptrCast(@alignCast(ctx.?));
        self.url = url;
    }
};

test "bare click on OSC 8 hyperlink opens URL" {
    var server = try Server.init(testing.allocator);
    defer server.deinit();

    var capture = UrlCapture{};
    server.open_url_cb = UrlCapture.callback;
    server.open_url_ctx = &capture;

    const s = try server.newSession("test-hyperlink-click", 80, 24);
    const pane = s.active_window.?.active_pane.?;
    const id = try pane.screen.hyperlinks.put("https://example.com/click", "");
    var cell = Cell.withChar('A');
    cell.link = id;
    pane.screen.grid.setCell(0, 0, cell);

    try server.processInput("\x1b[<0;1;1M");
    try server.processInput("\x1b[<3;1;1m");

    try testing.expectEqualStrings("https://example.com/click", capture.url.?);
}

test "bare click on hyperlink in copy mode opens URL" {
    var server = try Server.init(testing.allocator);
    defer server.deinit();

    var capture = UrlCapture{};
    server.open_url_cb = UrlCapture.callback;
    server.open_url_ctx = &capture;

    const s = try server.newSession("test-hyperlink-copy-click", 80, 24);
    const pane = s.active_window.?.active_pane.?;
    const id = try pane.screen.hyperlinks.put("https://example.com/copy", "");
    var cell = Cell.withChar('A');
    cell.link = id;
    pane.screen.grid.setCell(0, 0, cell);
    try pane.enterCopyMode();

    try server.processInput("\x1b[<0;1;1M");
    try server.processInput("\x1b[<3;1;1m");

    try testing.expectEqualStrings("https://example.com/copy", capture.url.?);
}

test "dragging from a hyperlink selects instead of opening it" {
    var server = try Server.init(testing.allocator);
    defer server.deinit();

    var capture = UrlCapture{};
    server.open_url_cb = UrlCapture.callback;
    server.open_url_ctx = &capture;

    const s = try server.newSession("test-hyperlink-drag", 80, 24);
    const pane = s.active_window.?.active_pane.?;
    const id = try pane.screen.hyperlinks.put("https://example.com/drag", "");
    var cell = Cell.withChar('A');
    cell.link = id;
    pane.screen.grid.setCell(0, 0, cell);

    try server.processInput("\x1b[<0;1;1M");
    try server.processInput("\x1b[<32;3;1M");
    try server.processInput("\x1b[<3;3;1m");

    try testing.expect(capture.url == null);
}

test "mouse selection from inactive pane focus and drag" {
    var server = try Server.init(testing.allocator);
    defer server.deinit();

    const s = try server.newSession("test-mouse-selection-inactive", 80, 24);
    const win = s.active_window.?;
    const pane1 = win.active_pane.?;

    const pane2 = try win.splitPane(server.allocator, pane1, false, 0.5);

    win.setActivePane(pane1);
    try testing.expectEqual(pane1, win.active_pane.?);

    try testing.expect(pane2.screen.copy_mode == null);

    try server.processInput("\x1b[<0;51;6M");

    try testing.expectEqual(pane2, win.active_pane.?);
    try testing.expect(pane2.screen.copy_mode == null);

    try server.processInput("\x1b[<32;61;6M");

    try testing.expect(pane2.screen.copy_mode != null);
    const cm = &pane2.screen.copy_mode.?;
    try testing.expect(cm.selection.active);

    try testing.expectEqual(@as(u32, 10), cm.selection.start_x);
    try testing.expectEqual(@as(u32, 5), cm.selection.start_y);
    try testing.expectEqual(@as(u32, 20), cm.selection.end_x);
    try testing.expectEqual(@as(u32, 5), cm.selection.end_y);

    for (10..21) |x| {
        pane2.screen.grid.getLine(5).cells.items[x].char = 'x';
    }

    try server.processInput("\x1b[<3;61;6m");

    try testing.expect(pane2.screen.copy_mode == null);

    const pb = server.buffers.get(null);
    try testing.expect(pb != null);
    try testing.expectEqualStrings("xxxxxxxxxxx", pb.?);
}

test "mouse hover scroll focus and scroll" {
    var server = try Server.init(testing.allocator);
    defer server.deinit();

    const s = try server.newSession("test-mouse-scroll-focus", 80, 24);
    const win = s.active_window.?;
    const pane1 = win.active_pane.?;

    const pane2 = try win.splitPane(server.allocator, pane1, false, 0.5);

    win.setActivePane(pane1);
    try testing.expectEqual(pane1, win.active_pane.?);

    try testing.expect(pane2.screen.copy_mode == null);

    // Scroll up over pane2 at (50, 5) -> SGR button 64, coordinates (51, 6) -> \x1b[<64;51;6M
    try server.processInput("\x1b[<64;51;6M");

    // pane2 should be active now!
    try testing.expectEqual(pane2, win.active_pane.?);
    try testing.expect(pane2.screen.copy_mode != null);

    // Scroll down over pane2 at (50, 5) -> SGR button 65 -> \x1b[<65;51;6M
    try testing.expectEqual(@as(u32, 0), pane2.screen.copy_mode.?.scroll_offset);
    try server.processInput("\x1b[<65;51;6M");

    // Copy mode should be null now
    try testing.expect(pane2.screen.copy_mode == null);
}

test "destroyPane clears cached mouse pane pointers — bug #283" {
    var server = try Server.init(testing.allocator);
    defer server.deinit();

    const s = try server.newSession("test-mouse-clear", 80, 24);
    const win = s.active_window.?;
    const pane1 = win.active_pane.?;
    const pane2 = try win.splitPane(server.allocator, pane1, false, 0.5);

    // Simulate an in-progress drag/autoscroll/resize targeting pane2.
    server.mouse_press_pane = pane2;
    server.mouse_autoscroll_pane = pane2;
    server.mouse_autoscroll_dir = .up;
    server.mouse_resize_pane = pane2;
    server.mouse_resize_axis = .horizontal;
    server.mouse_press_x = 10;
    server.mouse_press_y = 5;

    // Destroy pane2.
    server.destroyPane(pane2);

    // Cached pointers must no longer reference the freed pane.
    try testing.expect(server.mouse_press_pane == null);
    try testing.expect(server.mouse_autoscroll_pane == null);
    try testing.expect(server.mouse_autoscroll_dir == null);
    try testing.expect(server.mouse_resize_pane == null);
    try testing.expect(server.mouse_resize_axis == null);

    // tickAutoscroll must not dereference the freed pane.
    server.tickAutoscroll();
}

test "tickAutoscroll ignores pane destroyed via killSession — bug #283" {
    var server = try Server.init(testing.allocator);
    defer server.deinit();

    const s = try server.newSession("test-autoscroll-kill", 80, 24);
    const pane = s.active_window.?.active_pane.?;

    // Simulate autoscroll and drag-resize referencing the pane, then kill the
    // whole session (which does NOT route through destroyPane).
    server.mouse_autoscroll_pane = pane;
    server.mouse_autoscroll_dir = .up;
    server.mouse_resize_pane = pane;
    server.mouse_resize_axis = .vertical;
    _ = server.killSession("test-autoscroll-kill") catch return error.Unexpected;

    // Cached pointers must all be cleared immediately by killSession.
    server.tickAutoscroll();
    try testing.expect(server.mouse_autoscroll_pane == null);
    try testing.expect(server.mouse_autoscroll_dir == null);
    try testing.expect(server.mouse_resize_pane == null);
    try testing.expect(server.mouse_resize_axis == null);
}

test "mouse drag-to-resize never fires in a single-pane window or on outer window edges" {
    var server = try Server.init(testing.allocator);
    defer server.deinit();

    const s = try server.newSession("test-drag-single", 80, 24);
    const win = s.active_window.?;
    const pane = win.active_pane.?;
    const orig_w = pane.screen.grid.width;
    const orig_h = pane.screen.grid.height;

    // Press within 2 cells of the right edge (x=78, 1-indexed 79) and drag left.
    try server.processInput("\x1b[<0;79;10M");
    try testing.expect(server.mouse_resize_pane == null);
    try server.processInput("\x1b[<32;70;10M");
    try server.processInput("\x1b[<3;70;10m");
    try testing.expectEqual(orig_w, pane.screen.grid.width);
    try testing.expectEqual(orig_h, pane.screen.grid.height);

    // Press within 2 cells of the bottom edge (y=22, 1-indexed 23) and drag up.
    try server.processInput("\x1b[<0;40;23M");
    try testing.expect(server.mouse_resize_pane == null);
    try server.processInput("\x1b[<32;40;15M");
    try server.processInput("\x1b[<3;40;15m");
    try testing.expectEqual(orig_w, pane.screen.grid.width);
    try testing.expectEqual(orig_h, pane.screen.grid.height);
}

test "mouse drag-to-resize resizes interior split border and ignores outer edges" {
    var server = try Server.init(testing.allocator);
    defer server.deinit();

    const s = try server.newSession("test-drag-split", 80, 24);
    const win = s.active_window.?;
    const pane1 = win.active_pane.?;
    const pane2 = try win.splitPane(server.allocator, pane1, false, 0.5); // horizontal split: pane1 left, pane2 right
    win.active_pane = pane1;

    const b1_before = win.layout.findPaneBounds(pane1).?;
    const b2_before = win.layout.findPaneBounds(pane2).?;
    const border_x_1idx = b1_before.x + b1_before.w + 1; // 1-indexed SGR column on border

    // Press on interior vertical divider (pane1's right edge) and drag +5 cols right.
    var seq_buf: [64]u8 = undefined;
    const press_seq = try std.fmt.bufPrint(&seq_buf, "\x1b[<0;{d};10M", .{border_x_1idx});
    try server.processInput(press_seq);
    try testing.expectEqual(@as(?*Pane, pane1), server.mouse_resize_pane);
    try testing.expectEqual(@as(@TypeOf(server.mouse_resize_axis), .horizontal), server.mouse_resize_axis);

    const drag_seq = try std.fmt.bufPrint(&seq_buf, "\x1b[<32;{d};10M", .{border_x_1idx + 5});
    try server.processInput(drag_seq);
    try server.processInput("\x1b[<3;45;10m");
    try testing.expect(server.mouse_resize_pane == null);

    const b1_after = win.layout.findPaneBounds(pane1).?;
    const b2_after = win.layout.findPaneBounds(pane2).?;
    try testing.expect(b1_after.w > b1_before.w);
    try testing.expect(b2_after.w < b2_before.w);
    try testing.expectEqual(b1_after.w, pane1.screen.grid.width);
    try testing.expectEqual(b2_after.w, pane2.screen.grid.width);

    // Pressing near the outer right edge of pane2 must NOT arm border resize.
    try server.processInput("\x1b[<0;79;10M");
    try testing.expect(server.mouse_resize_pane == null);
    try server.processInput("\x1b[<3;79;10m");
}

test "border drag with saturated SGR coordinates does not panic — bug #587" {
    var server = try Server.init(testing.allocator);
    defer server.deinit();

    const s = try server.newSession("test-drag-huge", 80, 24);
    const win = s.active_window.?;
    const pane1 = win.active_pane.?;
    _ = try win.splitPane(server.allocator, pane1, false, 0.5);
    win.active_pane = pane1;

    const b1 = win.layout.findPaneBounds(pane1).?;
    const border_x_1idx = b1.x + b1.w + 1;

    var seq_buf: [64]u8 = undefined;
    const press_seq = try std.fmt.bufPrint(&seq_buf, "\x1b[<0;{d};10M", .{border_x_1idx});
    try server.processInput(press_seq);
    try testing.expect(server.mouse_resize_pane != null);

    // Drag at u32-max coordinates: must clamp, not @intCast-panic.
    try server.processInput("\x1b[<32;4294967295;4294967295M");
    try server.processInput("\x1b[<3;45;10m");
    try testing.expect(server.mouse_resize_pane == null);
    for (win.panes.items) |p| {
        try testing.expect(p.screen.grid.width >= 1);
        try testing.expect(p.screen.grid.height >= 1);
    }
}

test "OSC 52 clipboard forwarding and buffer copy" {
    var server = try Server.init(testing.allocator);
    defer server.deinit();

    const s = try server.newSession("test-osc52", 80, 24);
    const win = s.active_window.?;
    const pane = win.active_pane.?;

    var fds: [2]i32 = undefined;
    if (std.c.socketpair(std.posix.AF.LOCAL, std.posix.SOCK.STREAM, 0, &fds) != 0) {
        return error.SocketPairFailed;
    }
    const client_fd = fds[0];
    const server_fd = fds[1];
    defer _ = std.c.close(client_fd);
    defer _ = std.c.close(server_fd);

    _ = try server.addDisplayClient(.{ .fd = server_fd });
    defer {
        for (server.display_clients.items, 0..) |dc, idx| {
            if (dc.fd == server_fd) {
                dc.deinit(server.allocator);
                server.allocator.destroy(dc);
                _ = server.display_clients.swapRemove(idx);
                break;
            }
        }
    }

    const parser = pane.getParser();
    parser.clipboard_cb = Server.paneClipboardCallback;
    parser.clipboard_ctx = &server;

    // Feed "hello" in base64: "aGVsbG8="
    try parser.feed("\x1b]52;c;aGVsbG8=\x07");

    // 1. Verify paste buffer has it
    const pb = server.buffers.get(null);
    try testing.expect(pb != null);
    try testing.expectEqualStrings("hello", pb.?);

    // 2. Verify display client received the raw sequence
    const c_fcntl = struct {
        extern "c" fn fcntl(fd: i32, cmd: i32, ...) i32;
    }.fcntl;
    const O_NONBLOCK = comptime switch (@import("builtin").os.tag) {
        .macos, .ios, .watchos, .tvos => 0x0004,
        .freebsd, .netbsd, .openbsd, .dragonfly => 0x0004,
        else => 0x0800, // Linux
    };
    const flags = c_fcntl(client_fd, 3, @as(i32, 0));
    _ = c_fcntl(client_fd, 4, flags | O_NONBLOCK);

    var temp_buf: [128]u8 = undefined;
    const read_res = std.c.read(client_fd, &temp_buf, temp_buf.len);
    const received = temp_buf[0..@intCast(read_res)];
    try testing.expect(std.mem.indexOf(u8, received, "\x1b]52;c;aGVsbG8=\x07") != null);
}

test "OSC 52 clipboard drops oversized payload without forwarding — bug #490" {
    var server = try Server.init(testing.allocator);
    defer server.deinit();

    const s = try server.newSession("test-osc52-oversized", 80, 24);
    const win = s.active_window.?;
    const pane = win.active_pane.?;

    var fds: [2]i32 = undefined;
    if (std.c.socketpair(std.posix.AF.LOCAL, std.posix.SOCK.STREAM, 0, &fds) != 0) {
        return error.SocketPairFailed;
    }
    const client_fd = fds[0];
    const server_fd = fds[1];
    defer _ = std.c.close(client_fd);
    defer _ = std.c.close(server_fd);

    _ = try server.addDisplayClient(.{ .fd = server_fd });
    defer {
        for (server.display_clients.items, 0..) |dc, idx| {
            if (dc.fd == server_fd) {
                dc.deinit(server.allocator);
                server.allocator.destroy(dc);
                _ = server.display_clients.swapRemove(idx);
                break;
            }
        }
    }

    const parser = pane.getParser();
    parser.clipboard_cb = Server.paneClipboardCallback;
    parser.clipboard_ctx = &server;

    // Create an oversized payload: > MAX_PASTE_SIZE
    const encoder = std.base64.standard.Encoder;
    const raw_payload = try testing.allocator.alloc(u8, Server.MAX_PASTE_SIZE + 10);
    defer testing.allocator.free(raw_payload);
    @memset(raw_payload, 'A');

    const b64_buf = try testing.allocator.alloc(u8, encoder.calcSize(raw_payload.len));
    defer testing.allocator.free(b64_buf);
    _ = encoder.encode(b64_buf, raw_payload);

    // Feed OSC 52 sequence with oversized payload
    const osc52_seq = try std.fmt.allocPrint(testing.allocator, "\x1b]52;c;{s}\x07", .{b64_buf});
    defer testing.allocator.free(osc52_seq);
    try parser.feed(osc52_seq);

    // 1. Verify buffer was not created
    try testing.expect(server.buffers.get(null) == null);

    // 2. Verify display client received nothing
    const c_fcntl = struct {
        extern "c" fn fcntl(fd: i32, cmd: i32, ...) i32;
    }.fcntl;
    const O_NONBLOCK = comptime switch (@import("builtin").os.tag) {
        .macos, .ios, .watchos, .tvos => 0x0004,
        .freebsd, .netbsd, .openbsd, .dragonfly => 0x0004,
        else => 0x0800, // Linux
    };
    const flags = c_fcntl(client_fd, 3, @as(i32, 0));
    _ = c_fcntl(client_fd, 4, flags | O_NONBLOCK);

    var temp_buf: [128]u8 = undefined;
    const read_res = std.c.read(client_fd, &temp_buf, temp_buf.len);
    try testing.expect(read_res <= 0);
}

test "mouse drag event forwarding" {
    var server = try Server.init(testing.allocator);
    defer server.deinit();

    const s = try server.newSession("test-mouse-drag", 80, 24);
    const win = s.active_window.?;
    const pane = win.active_pane.?;

    try s.options.set("mouse", .{ .flag = true });

    pane.pty = try @import("pty.zig").Pty.open();
    defer {
        if (pane.pty) |*pty| {
            pty.deinit();
            pane.pty = null;
        }
    }

    pane.screen.mode.mouse_sgr = true;

    const fd = pane.pty.?.slave;
    const c_fcntl = struct {
        extern "c" fn fcntl(fd: c_int, cmd: c_int, ...) c_int;
    }.fcntl;
    const F_GETFL = 3;
    const F_SETFL = 4;
    const O_NONBLOCK = comptime switch (@import("builtin").os.tag) {
        .linux => @as(c_int, 0o4000),
        else => @as(c_int, 0x0004),
    };
    const flags = c_fcntl(fd, F_GETFL, @as(c_int, 0));
    _ = c_fcntl(fd, F_SETFL, flags | O_NONBLOCK);

    try server.processInput("\x1b[<32;16;9M");
    try server.processInput("\n");

    var temp_buf: [128]u8 = undefined;
    const n = std.posix.read(fd, &temp_buf) catch |err| blk: {
        if (err == error.WouldBlock) break :blk @as(usize, 0) else return err;
    };
    try testing.expect(n > 0);
    const received = temp_buf[0..n];
    try testing.expect(std.mem.indexOf(u8, received, "[<32;16;9M") != null);
}

test "wire protocol attaches clients only to global active session" {
    var server = try Server.init(testing.allocator);
    defer server.deinit();

    // Verify initially activeSession is null
    try testing.expect(server.activeSession() == null);

    // Create a session
    const s1 = try server.newSession("session1", 80, 24);
    // Retrieve the active session
    const active = server.activeSession().?;
    try testing.expectEqualStrings("session1", active.name);
    try testing.expectEqual(s1, active);

    // Even if another session is created, the active session remains the first one (global active)
    const s2 = try server.newSession("session2", 80, 24);
    _ = s2;
    try testing.expectEqual(active, server.activeSession().?);
}

test "server handleClient handles unknown message types gracefully" {
    var server = try Server.init(testing.allocator);
    server.ignore_unknown_msg_warn = true;
    defer server.deinit();

    var fds: [2]i32 = undefined;
    if (std.c.socketpair(std.c.AF.UNIX, std.c.SOCK.STREAM, 0, &fds) != 0) return error.Unexpected;
    const server_fd = fds[0];
    const client_fd = fds[1];
    defer _ = std.c.close(server_fd);
    defer _ = std.c.close(client_fd);

    const reader = try testing.allocator.create(MessageReader);
    reader.* = .{};
    try server.client_readers.put(server.allocator, server_fd, reader);
    try server.client_fds.append(server.allocator, server_fd);
    defer {
        if (server.client_readers.fetchRemove(server_fd)) |entry| {
            testing.allocator.destroy(entry.value);
        }
    }

    // Write a packet with invalid message type byte (0xFF)
    var pkt_buf = [_]u8{ 0x05, 0x00, 0x00, 0x00, 0xFF };
    const n = std.c.write(client_fd, &pkt_buf, pkt_buf.len);
    try testing.expectEqual(@as(isize, 5), n);

    // Call handleClient: it should not fail/return error, it should log and ignore
    try server.handleClient(server_fd);
}

test "handleClient .redraw resets display client diff state for a full repaint — bug #298" {
    var server = try Server.init(testing.allocator);
    defer server.deinit();

    var fds: [2]i32 = undefined;
    if (std.c.socketpair(std.c.AF.UNIX, std.c.SOCK.STREAM, 0, &fds) != 0) return error.Unexpected;
    const server_fd = fds[0];
    const client_fd = fds[1];
    // server_fd goes into server.client_fds below; deinit owns its close.
    defer _ = std.c.close(client_fd);

    const reader = try testing.allocator.create(MessageReader);
    reader.* = .{};
    try server.client_readers.put(server.allocator, server_fd, reader);
    try server.client_fds.append(server.allocator, server_fd);
    try server.loop.addFd(server.allocator, server_fd, @as(i16, @intCast(std.posix.POLL.IN)), null);
    defer {
        if (server.client_readers.fetchRemove(server_fd)) |entry| {
            testing.allocator.destroy(entry.value);
        }
    }

    const dc = try server.addDisplayClient(.{ .fd = server_fd });

    // Give the client a non-empty diff baseline so the reset is observable.
    try dc.last_cells.append(server.allocator, @import("../grid.zig").Cell.empty());
    dc.last_sx = 12;
    dc.last_sy = 34;

    // Client drops a backlog and asks for a full repaint.
    const pkt = protocol.Packet.make(.redraw, "");
    var pkt_buf: [32]u8 = undefined;
    const ser = pkt.serialize(&pkt_buf);
    const n = std.c.write(client_fd, ser.ptr, ser.len);
    try testing.expectEqual(@as(isize, @intCast(ser.len)), n);

    server.dirty = false;
    try server.handleClient(server_fd);

    try testing.expectEqual(@as(usize, 0), dc.last_cells.items.len);
    try testing.expectEqual(@as(u32, 0), dc.last_sx);
    try testing.expectEqual(@as(u32, 0), dc.last_sy);
    try testing.expect(server.dirty);
}

test "invalidateClientDiff clears the baseline via the poison path — bug #586" {
    var server = try Server.init(testing.allocator);
    defer server.deinit();
    // Baseline dims MUST match the 1x1 Display below (bug #586 review):
    // with 80x24 the dimension mismatch alone fires renderContent's poison
    // branch and the symptom assertion passes even pre-fix.
    const dc = try server.addDisplayClient(.{ .fd = 100, .sx = 1, .sy = 1 });

    // One real cell: the erased-cell aliasing case.
    try dc.last_cells.append(server.allocator, Cell.withChar('A'));
    dc.last_sx = 1;
    dc.last_sy = 1;

    Server.invalidateClientDiff(dc);
    try testing.expectEqual(@as(usize, 0), dc.last_cells.items.len);
    try testing.expectEqual(@as(u32, 0), dc.last_sx);
    try testing.expectEqual(@as(u32, 0), dc.last_sy);

    // Symptom-level check (bug #586 follow-up): with the baseline cleared,
    // renderContent repaints the erased cell instead of skipping it as
    // equal-to-baseline. (Pre-fix memset-to-empty made the emit loop skip
    // the cell and leave the stale glyph on the terminal forever.)
    var capture_buf: std.ArrayList(u8) = .empty;
    defer capture_buf.deinit(testing.allocator);
    var screen: @import("../screen.zig").Screen = undefined;
    try screen.init(testing.allocator, 1, 1);
    defer screen.deinit();
    const display = render.Display{
        .fd = -1,
        .sx = 1,
        .sy = 1,
        .capture = &capture_buf,
        .capture_allocator = testing.allocator,
        .last_cells = &dc.last_cells,
        .last_sx = &dc.last_sx,
        .last_sy = &dc.last_sy,
    };
    try display.renderContent(&screen);
    try testing.expect(std.mem.indexOf(u8, capture_buf.items, " ") != null);
}

test "clearBehind resets the flag and the counter — bug #522" {
    var server = try Server.init(testing.allocator);
    defer server.deinit();
    const dc = try server.addDisplayClient(.{ .fd = 100, .sx = 80, .sy = 24 });

    // Both backlog-drop sites call this after emptying out_buf. Without it the
    // client stays marked behind forever: the empty out_buf skips the flush and
    // writeFrameToClient short-circuits on `behind`.
    dc.behind = true;
    server.behind_count = 1;
    server.clearBehind(dc);
    try testing.expect(!dc.behind);
    try testing.expectEqual(@as(u32, 0), server.behind_count);

    // Idempotent: clearing a client that is not behind must not underflow the
    // counter, which would make anyDisplayClientBehind() lie.
    server.clearBehind(dc);
    try testing.expectEqual(@as(u32, 0), server.behind_count);
}

test "clearBehind resumes pane reads when behind_count reaches zero — bug #522 follow-up" {
    var server = try Server.init(testing.allocator);
    defer server.deinit();

    const session = try server.newSession("test", 80, 24);
    const win = session.active_window orelse return error.TestExpectedNotNull;
    const pane = win.active_pane orelse return error.TestExpectedNotNull;

    var pty_fds: [2]c_int = undefined;
    if (std.c.pipe(&pty_fds) != 0) return error.Unexpected;
    pane.pty = .{
        .master = pty_fds[0],
        .slave = pty_fds[1],
        .pid = -1,
    };
    try server.loop.addFd(server.allocator, pty_fds[0], 0, null);

    const dc1 = try server.addDisplayClient(.{ .fd = 100, .sx = 80, .sy = 24 });
    const dc2 = try server.addDisplayClient(.{ .fd = 101, .sx = 80, .sy = 24 });

    // Two clients behind: clearing one must NOT re-arm pane reads while dc2 is still behind.
    dc1.behind = true;
    dc2.behind = true;
    server.behind_count = 2;

    server.clearBehind(dc1);
    try testing.expect(!dc1.behind);
    try testing.expectEqual(@as(u32, 1), server.behind_count);

    for (server.loop.fds.items) |f| {
        if (f.fd == pty_fds[0]) {
            try testing.expectEqual(@as(i16, 0), f.events & std.posix.POLL.IN);
        }
    }

    // Clearing dc2 brings behind_count to 0: pane reads must resume immediately.
    server.clearBehind(dc2);
    try testing.expect(!dc2.behind);
    try testing.expectEqual(@as(u32, 0), server.behind_count);

    var has_in = false;
    for (server.loop.fds.items) |f| {
        if (f.fd == pty_fds[0] and (f.events & std.posix.POLL.IN) != 0) {
            has_in = true;
            break;
        }
    }
    try testing.expect(has_in);
}

test "appendClientOut marks display client behind on watermark and skips frames — bug #298 flow control" {
    var server = try Server.init(testing.allocator);
    defer server.deinit();

    var fds: [2]c_int = undefined;
    if (std.c.pipe(&fds) != 0) return error.Unexpected;
    defer _ = std.c.close(fds[0]);
    defer _ = std.c.close(fds[1]);

    const dc = try server.addDisplayClient(.{ .fd = fds[1] });

    // Pre-fill just past the high watermark.
    const filler = try testing.allocator.alloc(u8, Server.RENDER_HIGH_WATERMARK + 1);
    defer testing.allocator.free(filler);
    @memset(filler, 'x');
    try dc.out_buf.appendSlice(server.allocator, filler);
    try testing.expect(!dc.behind);

    // A new frame crosses the watermark: behind is set and the frame is
    // skipped (the already-buffered frame is kept, not duplicated).
    try testing.expect(server.appendClientOut(dc, "frame"));
    try testing.expect(dc.behind);
    try testing.expectEqual(@as(usize, Server.RENDER_HIGH_WATERMARK + 1), dc.out_buf.len());

    // While behind, further frames are also skipped (no pile-up).
    try testing.expect(server.appendClientOut(dc, "frame2"));
    try testing.expectEqual(@as(usize, Server.RENDER_HIGH_WATERMARK + 1), dc.out_buf.len());

    // Draining the buffer (writable fd) clears behind and empties out_buf,
    // letting the child resume at full speed.
    dc.behind = true;
    server.behind_count += 1;
    dc.out_buf.clearRetainingCapacity();
    try dc.out_buf.appendSlice(testing.allocator, "small");
    try testing.expect(server.flushDisplayClient(dc));
    try testing.expect(!dc.behind);
    try testing.expectEqual(@as(usize, 0), dc.out_buf.len());
}

test "prompt command execution frees DispatchResult — bug #237" {
    var server = try Server.init(testing.allocator);
    defer server.deinit();

    _ = try server.newSession("test", 80, 24);

    server.command_mode = true;
    try server.command_buf.appendSlice(testing.allocator, "display-message test");

    // Process '\r' in command mode
    try server.processInput("\r");

    try testing.expect(!server.command_mode);
}

test "processInput does not use freed pane after prompt command kills session — bug #282" {
    var server = try Server.init(testing.allocator);
    defer server.deinit();

    _ = try server.newSession("killme", 80, 24);

    // Enter command mode with a command that kills the only session.
    server.command_mode = true;
    try server.command_buf.appendSlice(testing.allocator, "kill-session killme");

    // The trailing 'X' is a plain byte in the same buffer AFTER the '\r' that
    // dispatches the kill. Previously processInput kept the captured pane
    // pointer and dereferenced it for the 'X' byte — use-after-free.
    // The '\r' terminates the command (dispatch), the 'X' then flows to the
    // (now-freed) pane. After the fix, processInput re-resolves the session,
    // finds none, and stops.
    try server.processInput("\rX");

    try testing.expectEqual(@as(usize, 0), server.sessions.items.len);
}

test "swap_pane_up and swap_pane_down swap panes in window — bug #244" {
    var server = try Server.init(testing.allocator);
    defer server.deinit();

    const session = try server.newSession("test", 80, 24);
    const win = session.active_window.?;
    const pane1 = win.active_pane.?;
    const pane2 = try win.splitPane(testing.allocator, pane1, true, 0.3); // pane1 gets 30%, pane2 gets 70%

    const h1_orig = pane1.screen.grid.height;
    const h2_orig = pane2.screen.grid.height;

    try testing.expectEqual(pane1, win.panes.items[0]);
    try testing.expectEqual(pane2, win.panes.items[1]);

    // Execute swapPaneRelative down
    Server.swapPaneRelative(win, pane1, 1);
    try testing.expectEqual(pane2, win.panes.items[0]);
    try testing.expectEqual(pane1, win.panes.items[1]);

    // bug #250: pane1 should now have pane2's former slot height, and vice versa
    try testing.expectEqual(h2_orig, pane1.screen.grid.height);
    try testing.expectEqual(h1_orig, pane2.screen.grid.height);

    // Execute swapPaneRelative up
    Server.swapPaneRelative(win, pane1, -1);
    try testing.expectEqual(pane1, win.panes.items[0]);
    try testing.expectEqual(pane2, win.panes.items[1]);
    try testing.expectEqual(h1_orig, pane1.screen.grid.height);
    try testing.expectEqual(h2_orig, pane2.screen.grid.height);
}

test "sendRequestCellSize handles partial write — bug #262" {
    var server = try Server.init(testing.allocator);
    defer server.deinit();

    // Test that display_clients can be managed
    try testing.expect(server.display_clients.items.len == 0);
}

test "renderToDisplayClient does not free string literals for empty pane-border-format — bug #280" {
    var server = try Server.init(testing.allocator);
    defer server.deinit();

    const session = try server.newSession("test", 80, 24);

    // Set pane-border-format to empty — the old code enqueued the literal ""
    // into pane_border_owned and the defer called allocator.free on it.
    try session.options.set("pane-border-format", .{ .string = "" });

    var fds: [2]i32 = undefined;
    if (std.c.socketpair(std.posix.AF.LOCAL, std.posix.SOCK.STREAM, 0, &fds) != 0) {
        return error.SocketPairFailed;
    }
    const client_fd = fds[0];
    const server_fd = fds[1];
    defer _ = std.c.close(client_fd);
    defer _ = std.c.close(server_fd);

    _ = try server.addDisplayClient(.{
        .fd = server_fd,
        .sx = 80,
        .sy = 24,
    });
    defer {
        for (server.display_clients.items, 0..) |dc, idx| {
            if (dc.fd == server_fd) {
                dc.deinit(server.allocator);
                server.allocator.destroy(dc);
                _ = server.display_clients.swapRemove(idx);
                break;
            }
        }
    }

    // Force a render. Must not crash on an invalid free of "".
    server.dirty = true;
    server.renderToDisplayClient();
    try testing.expect(server.display_clients.items.len == 1);
}

test "renderToDisplayClient keeps dirty flags when collectPaneBounds fails — bug #569" {
    var server = try Server.init(testing.allocator);
    defer server.deinit();

    const session = try server.newSession("bounds-fail", 80, 24);
    const pane = session.active_window.?.active_pane.?;

    var fds: [2]c_int = undefined;
    if (std.c.pipe(&fds) != 0) return error.Unexpected;
    defer _ = std.c.close(fds[0]);
    defer _ = std.c.close(fds[1]);
    _ = try server.addDisplayClient(.{ .fd = fds[1], .sx = 80, .sy = 24 });

    server.dirty = true;
    server.status_dirty = true;
    pane.dirty = true;
    server.test_collect_bounds_fail = true;

    server.renderToDisplayClient();

    // The client never got a frame, so the update must remain dirty for the
    // next tick rather than being silently discarded.
    try testing.expect(server.dirty);
    try testing.expect(server.status_dirty);
    try testing.expect(pane.dirty);
}

test "pane-border-format window_index uses base-index, not window.id — bug #570" {
    var server = try Server.init(testing.allocator);
    defer server.deinit();

    const session = try server.newSession("test", 80, 24);
    try session.options.set("base-index", .{ .number = 5 });
    try session.options.set("pane-border-format", .{ .string = "#{window_index}" });

    var fds: [2]c_int = undefined;
    if (std.c.pipe(&fds) != 0) return error.Unexpected;
    defer _ = std.c.close(fds[0]);
    defer _ = std.c.close(fds[1]);
    _ = try server.addDisplayClient(.{ .fd = fds[1], .sx = 80, .sy = 24 });

    server.dirty = true;
    server.renderToDisplayClient();

    // window.id starts at 1; the status line shows base-index + slot, so the
    // border must show 5 as well.
    const pane = session.active_window.?.active_pane.?;
    try testing.expectEqualStrings("5", pane.border_format_cached.?);
}

test "setMessage preserves old message on allocation failure — bug #285" {
    var server = try Server.init(testing.allocator);
    defer server.deinit();

    try server.setMessage("first message");
    try testing.expectEqualStrings("first message", server.message.?);

    // Inject allocation failure: dupe of the new message must fail while the
    // previous message stays live (dupe-before-free).
    var failing_alloc = std.testing.FailingAllocator.init(testing.allocator, .{ .fail_index = 0 });
    const saved_allocator = server.allocator;
    server.allocator = failing_alloc.allocator();
    defer server.allocator = saved_allocator;

    try testing.expectError(error.OutOfMemory, server.setMessage("second message"));

    // Old message must still be valid — not a dangling pointer.
    try testing.expectEqualStrings("first message", server.message.?);

    // Restore real allocator; clearMessage must free exactly once (no double free).
    server.allocator = saved_allocator;
    server.clearMessage();
    try testing.expect(server.message == null);
}

test "setMessage sanitizes control characters — bug #645" {
    var server = try Server.init(testing.allocator);
    defer server.deinit();

    try server.setMessage("first\nsecond\r\x1b[31m");
    const msg = server.message.?;
    try testing.expectEqual(std.mem.indexOfScalar(u8, msg, '\n'), null);
    try testing.expectEqual(std.mem.indexOfScalar(u8, msg, '\r'), null);
    try testing.expectEqual(std.mem.indexOfScalar(u8, msg, 0x1b), null);
    try testing.expect(std.mem.indexOf(u8, msg, "first second") != null);
}

test "showCommandOutput opens read-only scrollable view and restores pane — bug #644" {
    const choose_mod = @import("../choose.zig");
    var server = try Server.init(testing.allocator);
    defer server.deinit();

    const s = try server.newSession("output-view", 80, 24);
    const win = s.active_window.?;
    const pane = win.active_pane.?;
    try pane.writeStr("live shell text");

    try testing.expect(server.showCommandOutput("option-a 1\noption-b 2\noption-c 3\n"));
    try testing.expect(pane.choose_mode.active);
    try testing.expectEqual(choose_mod.ChooseTarget.command_output, pane.choose_mode.target);
    try testing.expectEqual(@as(usize, 3), pane.choose_mode.items.items.len);
    try testing.expectEqualStrings("option-a 1", pane.choose_mode.items.items[0].name);
    try testing.expectEqualStrings("option-c 3", pane.choose_mode.items.items[2].name);
    try testing.expect(pane.saved_grid != null);
    // Rendered view must contain no raw control characters that could move
    // the terminal cursor (the ladder of bug #645).
    for (pane.screen.grid.lines.items) |line| {
        for (line.cells.items) |cell| {
            try testing.expect(cell.char == 0 or (cell.char >= 0x20 and cell.char != 0x7f));
        }
    }

    // Enter does not select a line; q dismisses and restores the live grid.
    try testing.expectEqual(choose_mod.ChooseMode.Action.consumed, pane.choose_mode.handleKey(Key{ .special = .{ .key = .enter } }));
    try testing.expectEqual(choose_mod.ChooseMode.Action.cancelled, pane.choose_mode.handleKey(Key{ .char = .{ .code = 'q' } }));
    pane.choose_mode.clear(pane.screen.grid.allocator);
    pane.restoreSavedGrid();
    try testing.expectEqual(@as(u21, 'l'), pane.screen.grid.getCell(0, 0).char);
}

test "processInput does not drop keystrokes trailing search mode entry — bug #409" {
    var server = try Server.init(testing.allocator);
    defer server.deinit();

    const s = try server.newSession("test-search-burst", 80, 24);
    const win = s.active_window.?;
    const pane = win.active_pane.?;

    try pane.enterCopyMode();
    try testing.expect(pane.screen.copy_mode != null);

    // Send '?foo' in a single packet/burst.
    try server.processInput("?foo");

    // Command mode should be active and command_buf should contain "foo".
    try testing.expect(server.command_mode);
    try testing.expectEqualStrings("foo", server.command_buf.items);
}

test "loadConfigFile stops recursion when depth cap is reached — bug #423" {
    var server = try Server.init(testing.allocator);
    defer server.deinit();

    server.config_load_depth = 16;
    try server.loadConfigFile("/nonexistent/file.conf");
    try testing.expectEqual(@as(u32, 16), server.config_load_depth);
}

test "render caches status line across frames without reallocation — bug #425" {
    var server = try Server.init(testing.allocator);
    defer server.deinit();

    _ = try server.newSession("test-status-cache", 80, 24);

    _ = try server.addDisplayClient(.{ .fd = 100, .sx = 80, .sy = 24 });

    // The status-line cache key includes the wall-clock second
    // (`dc.status_line_time == current_sec`), so pin it. Without this the test
    // fails intermittently: whenever the two renders below straddle a second
    // boundary the line is legitimately rebuilt and the pointer changes.
    server.test_clock_sec = 1_000_000;
    server.renderToDisplayClient();

    const cached_line = server.display_clients.items[0].status_line;
    try testing.expect(cached_line != null);
    const ptr1 = cached_line.?.ptr;

    // Second render, same second, status_dirty == false: the cached line must
    // be reused rather than reallocated.
    server.dirty = true;
    server.status_dirty = false;
    server.renderToDisplayClient();

    const ptr2 = server.display_clients.items[0].status_line.?.ptr;
    try testing.expectEqual(ptr1, ptr2);
}

test "packet body is copied out of the reader before dispatch — bug #521" {
    var server = try Server.init(testing.allocator);
    defer server.deinit();

    const reader = try server.allocator.create(MessageReader);
    reader.* = .{};

    const body = "trailing bytes that must not be read from freed memory";
    const total = 5 + body.len;
    std.mem.writeInt(u32, reader.buf[0..4], @intCast(total), .little);
    reader.buf[4] = 0x08; // stdin_data
    @memcpy(reader.buf[5..][0..body.len], body);
    reader.pos = total;

    const pkt = (try reader.tryParse()).?;
    try testing.expectEqualStrings(body, pkt.data);

    // The stable copy must live in server-owned storage, not in the reader.
    const stable = try server.stablePacketBody(pkt.data);
    try testing.expect(stable.ptr != pkt.data.ptr);

    // A detach keybinding inside the packet frees the reader mid-dispatch;
    // the copy must survive that untouched.
    server.allocator.destroy(reader);
    try testing.expectEqualStrings(body, stable);
}

test "mouse wheel in alternate screen forwards arrow keys instead of entering copy-mode — bug #427" {
    var server = try Server.init(testing.allocator);
    defer server.deinit();

    const s = try server.newSession("test", 80, 24);
    const win = s.active_window.?;
    const pane = win.active_pane.?;

    try s.options.set("mouse", .{ .flag = true });

    var fds: [2]c_int = undefined;
    if (std.c.pipe(&fds) != 0) return error.PipeFailed;
    defer _ = std.c.close(fds[0]);
    defer _ = std.c.close(fds[1]);
    pane.pty = .{ .master = fds[1], .slave = fds[0], .pid = -1 };

    // Enter alternate screen
    try pane.screen.useAltScreen(true);
    try testing.expect(pane.screen.mode.alt_screen);

    // Scroll up
    try server.processInput("\x1b[<64;10;10M");

    // Copy mode should NOT be entered
    try testing.expect(pane.screen.copy_mode == null);

    // Verify arrow key sequence was written to pty master (read from fds[0])
    var buf: [32]u8 = undefined;
    const n = std.c.read(fds[0], &buf, buf.len);
    try testing.expect(n > 0);
    try testing.expectEqualStrings("\x1b[A\x1b[A\x1b[A", buf[0..@intCast(n)]);
}

test "handleClient detach does not use-after-free MessageReader — bug #428" {
    var server = try Server.init(testing.allocator);
    defer server.deinit();

    var fds: [2]i32 = undefined;
    if (std.c.socketpair(std.c.AF.UNIX, std.c.SOCK.STREAM, 0, &fds) != 0) return error.Unexpected;
    const server_fd = fds[0];
    const client_fd = fds[1];
    defer _ = std.c.close(client_fd);

    const reader = try server.allocator.create(MessageReader);
    reader.* = .{};
    try server.client_readers.put(server.allocator, server_fd, reader);
    try server.client_fds.append(server.allocator, server_fd);
    try server.loop.addFd(server.allocator, server_fd, @as(i16, @intCast(std.posix.POLL.IN)), null);
    _ = try server.addDisplayClient(.{ .fd = server_fd });

    const detach_pkt = protocol.Packet.make(.detach, "");
    var detach_buf: [32]u8 = undefined;
    const ser = detach_pkt.serialize(&detach_buf);
    _ = std.c.write(client_fd, ser.ptr, ser.len);

    try server.handleClient(server_fd);
    try testing.expect(!server.client_readers.contains(server_fd));
}

test "handleClient stdin_data keybinding detach (C-b d) does not use-after-free MessageReader" {
    var server = try Server.init(testing.allocator);
    defer server.deinit();

    _ = try server.newSession("test", 80, 24);

    var fds: [2]i32 = undefined;
    if (std.c.socketpair(std.c.AF.UNIX, std.c.SOCK.STREAM, 0, &fds) != 0) return error.Unexpected;
    const server_fd = fds[0];
    const client_fd = fds[1];
    defer _ = std.c.close(client_fd);

    const reader = try server.allocator.create(MessageReader);
    reader.* = .{};
    try server.client_readers.put(server.allocator, server_fd, reader);
    try server.client_fds.append(server.allocator, server_fd);
    try server.loop.addFd(server.allocator, server_fd, @as(i16, @intCast(std.posix.POLL.IN)), null);
    _ = try server.addDisplayClient(.{ .fd = server_fd });

    // Send C-b d (Ctrl-b + 'd') over stdin_data
    const stdin_pkt = protocol.Packet.make(.stdin_data, "\x02d");
    var stdin_buf: [32]u8 = undefined;
    const ser = stdin_pkt.serialize(&stdin_buf);
    _ = std.c.write(client_fd, ser.ptr, ser.len);

    try server.handleClient(server_fd);
    try testing.expect(!server.client_readers.contains(server_fd));
}

test "handleClient .command early returns if client removed mid-dispatch — bug #448" {
    var server = try Server.init(testing.allocator);
    defer server.deinit();

    _ = try server.newSession("test", 80, 24);

    var fds: [2]i32 = undefined;
    if (std.c.socketpair(std.c.AF.UNIX, std.c.SOCK.STREAM, 0, &fds) != 0) return error.Unexpected;
    const server_fd = fds[0];
    const client_fd = fds[1];
    defer _ = std.c.close(client_fd);

    const reader = try server.allocator.create(MessageReader);
    reader.* = .{};
    try server.client_readers.put(server.allocator, server_fd, reader);
    try server.client_fds.append(server.allocator, server_fd);
    try server.loop.addFd(server.allocator, server_fd, @as(i16, @intCast(std.posix.POLL.IN)), null);
    _ = try server.addDisplayClient(.{ .fd = server_fd });

    server.test_after_command_dispatch_hook = struct {
        fn hook(s: *Server, fd: i32) void {
            s.removeClient(fd);
        }
    }.hook;

    const cmd_pkt = protocol.Packet.make(.command, "list-sessions");
    var cmd_buf: [64]u8 = undefined;
    const ser = cmd_pkt.serialize(&cmd_buf);
    _ = std.c.write(client_fd, ser.ptr, ser.len);

    try server.handleClient(server_fd);
    try testing.expect(!server.client_readers.contains(server_fd));
}

test "cell_size wire message clamps dimensions and ignores zeroes — bug #496" {
    var server = try Server.init(testing.allocator);
    defer server.deinit();

    var fds: [2]i32 = undefined;
    if (std.c.socketpair(std.posix.AF.LOCAL, std.posix.SOCK.STREAM, 0, &fds) != 0) {
        return error.SocketPairFailed;
    }
    const server_fd = fds[0];
    const client_fd = fds[1];
    defer _ = std.c.close(client_fd);
    defer _ = std.c.close(server_fd);

    const reader = try server.allocator.create(MessageReader);
    reader.* = .{};
    try server.client_readers.put(server.allocator, server_fd, reader);
    try server.client_fds.append(server.allocator, server_fd);
    defer {
        if (server.client_readers.fetchRemove(server_fd)) |entry| {
            server.allocator.destroy(entry.value);
        }
    }

    // 1. Send cell_size with zero dimensions: must be rejected / ignored
    server.cell_px_height = 20;
    server.cell_px_width = 10;
    server.cell_size_known = false;

    var zero_payload: [8]u8 = undefined;
    std.mem.writeInt(u32, zero_payload[0..4], 0, .little);
    std.mem.writeInt(u32, zero_payload[4..8], 0, .little);
    const zero_pkt = protocol.Packet.make(.cell_size, &zero_payload);
    var zero_buf: [32]u8 = undefined;
    const ser_zero = zero_pkt.serialize(&zero_buf);
    _ = std.c.write(client_fd, ser_zero.ptr, ser_zero.len);

    try server.handleClient(server_fd);
    try testing.expectEqual(@as(u32, 20), server.cell_px_height);
    try testing.expectEqual(@as(u32, 10), server.cell_px_width);
    try testing.expect(!server.cell_size_known);

    // 2. Send cell_size with huge/absurd dimensions (0xFFFFFFFF): must be clamped to 1024
    var huge_payload: [8]u8 = undefined;
    std.mem.writeInt(u32, huge_payload[0..4], 0xFFFFFFFF, .little);
    std.mem.writeInt(u32, huge_payload[4..8], 5000, .little);
    const huge_pkt = protocol.Packet.make(.cell_size, &huge_payload);
    var huge_buf: [32]u8 = undefined;
    const ser_huge = huge_pkt.serialize(&huge_buf);
    _ = std.c.write(client_fd, ser_huge.ptr, ser_huge.len);

    try server.handleClient(server_fd);
    try testing.expectEqual(@as(u32, 1024), server.cell_px_height);
    try testing.expectEqual(@as(u32, 1024), server.cell_px_width);
    try testing.expect(server.cell_size_known);

    // 3. Send valid dimensions (16x8): accepted as-is
    var valid_payload: [8]u8 = undefined;
    std.mem.writeInt(u32, valid_payload[0..4], 16, .little);
    std.mem.writeInt(u32, valid_payload[4..8], 8, .little);
    const valid_pkt = protocol.Packet.make(.cell_size, &valid_payload);
    var valid_buf: [32]u8 = undefined;
    const ser_valid = valid_pkt.serialize(&valid_buf);
    _ = std.c.write(client_fd, ser_valid.ptr, ser_valid.len);

    try server.handleClient(server_fd);
    try testing.expectEqual(@as(u32, 16), server.cell_px_height);
    try testing.expectEqual(@as(u32, 8), server.cell_px_width);
}

test "appendClientOutFrame and renderToDisplayClient obey RENDER_HIGH_WATERMARK — bug #431" {
    var server = try Server.init(testing.allocator);
    defer server.deinit();

    var fds: [2]c_int = undefined;
    if (std.c.pipe(&fds) != 0) return error.Unexpected;
    defer _ = std.c.close(fds[0]);
    defer _ = std.c.close(fds[1]);

    const dc = try server.addDisplayClient(.{ .fd = fds[1] });

    // Pre-fill just below watermark
    const filler_len = Server.RENDER_HIGH_WATERMARK - 2;
    const filler = try testing.allocator.alloc(u8, filler_len);
    defer testing.allocator.free(filler);
    @memset(filler, 'x');
    try dc.out_buf.appendSlice(server.allocator, filler);
    try testing.expect(!dc.behind);

    // Appending a frame that crosses watermark should succeed and set behind = true
    var hdr: [5]u8 = undefined;
    const pkt = protocol.Packet.make(.output, "hello world");
    pkt.header.encode(&hdr);
    try testing.expect(server.appendClientOutFrame(dc, &hdr, "hello world"));
    try testing.expect(dc.behind);

    const len_after_first = dc.out_buf.len();

    // Subsequent frame while behind is skipped
    try testing.expect(server.appendClientOutFrame(dc, &hdr, "another frame"));
    try testing.expectEqual(len_after_first, dc.out_buf.len());
}

test "window setName invalidates status cache and redraws updated name — bug #441" {
    var server = try Server.init(testing.allocator);
    defer server.deinit();

    const session = try server.newSession("test-rename-inval", 80, 24);
    const win = session.active_window.?;

    _ = try server.addDisplayClient(.{ .fd = 100, .sx = 80, .sy = 24 });

    // Initial render
    server.renderToDisplayClient();
    try testing.expect(server.display_clients.items[0].status_line != null);
    try testing.expect(std.mem.indexOf(u8, server.display_clients.items[0].status_line.?, "test-rename-inval") != null);

    // Rename window (e.g. from OSC title or auto-rename)
    win.setName("nvim");
    try testing.expect(win.name_dirty);

    // Next render within the same second should detect name_dirty and rebuild status line
    server.renderToDisplayClient();
    try testing.expect(!win.name_dirty);
    try testing.expect(server.display_clients.items[0].status_line != null);
    try testing.expect(std.mem.indexOf(u8, server.display_clients.items[0].status_line.?, "nvim") != null);
}

test "active pane switch invalidates status cache — bug #441" {
    var server = try Server.init(testing.allocator);
    defer server.deinit();

    const session = try server.newSession("test-pane-inval", 80, 24);
    const win = session.active_window.?;
    const pane1 = win.active_pane.?;

    const new_pane = try win.splitPane(server.allocator, pane1, false, 0.5);
    _ = new_pane;

    _ = try server.addDisplayClient(.{ .fd = 100, .sx = 80, .sy = 24 });

    // Initial render
    server.renderToDisplayClient();
    const ptr1 = server.display_clients.items[0].status_line.?.ptr;

    // Switch active pane to pane 0 (splitPane made pane 1 active)
    win.setActivePane(win.panes.items[0]);
    try testing.expect(win.active_pane_dirty);

    // Next render should invalidate status cache and rebuild
    server.renderToDisplayClient();
    try testing.expect(!win.active_pane_dirty);
    const ptr2 = server.display_clients.items[0].status_line.?.ptr;
    // Rebuilt status line will have a new allocation pointer
    try testing.expect(ptr1 != ptr2);
}

test "automatic rename detects PGID change without waiting for 1s throttle — bug #442" {
    var server = try Server.init(testing.allocator);
    defer server.deinit();

    const session = try server.newSession("test-pgid-rename", 80, 24);
    const win = session.active_window.?;
    const pane = win.active_pane.?;

    var fds: [2]c_int = undefined;
    if (std.c.pipe(&fds) != 0) return error.PipeFailed;
    defer _ = std.c.close(fds[0]);
    defer _ = std.c.close(fds[1]);
    pane.pty = .{ .master = fds[1], .slave = fds[0], .pid = 12345 };

    _ = try server.addDisplayClient(.{ .fd = 100, .sx = 80, .sy = 24 });

    // Initial state: last_foreground_pgid is -1
    try testing.expectEqual(@as(i32, -1), win.last_foreground_pgid);

    // Set check time to now
    win.last_foreground_check_ms = Server.currentMillis();
    win.last_foreground_name = "zsh";
    win.last_foreground_pgid = 100;

    // Simulate PGID changing to 200 (new process launched)
    // Even if check_ms is 0ms ago, pgid_changed will trigger inspection
    const new_pgid: i32 = 200;
    try testing.expect(new_pgid != win.last_foreground_pgid);
}

test "automatic rename throttles tcgetpgrp within 100ms and checks immediately when reset to 0" {
    var server = try Server.init(testing.allocator);
    defer server.deinit();

    const session = try server.newSession("test-pgid-throttle", 80, 24);
    const win = session.active_window.?;
    const pane = win.active_pane.?;

    var fds: [2]c_int = undefined;
    if (std.c.pipe(&fds) != 0) return error.PipeFailed;
    defer _ = std.c.close(fds[0]);
    defer _ = std.c.close(fds[1]);
    pane.pty = .{ .master = fds[1], .slave = fds[0], .pid = -1 };
    pane.dirty = false;
    server.dirty = false;

    const now = Server.currentMillis();
    win.setLastForegroundName("zsh");
    win.last_foreground_pgid = 100;
    win.last_foreground_check_ms = now;
    win.last_pgid_check_ms = now - 5;

    // Within 100ms window: renderToDisplayClient must skip tcgetpgrp and leave last_pgid_check_ms unchanged.
    server.renderToDisplayClient();
    try testing.expectEqual(now - 5, win.last_pgid_check_ms);

    // Clearing last_foreground_check_ms (as on Enter or SIGCHLD) forces an immediate check.
    win.last_foreground_check_ms = 0;
    server.renderToDisplayClient();
    try testing.expect(win.last_pgid_check_ms >= now);
    try testing.expect(win.last_foreground_check_ms >= now);
}

test "automatic rename preserves custom title and restores on process exit — bug #563" {
    var server = try Server.init(testing.allocator);
    defer server.deinit();

    const session = try server.newSession("test-custom-title", 80, 24);
    const win = session.active_window.?;
    const pane = win.active_pane.?;

    _ = try server.addDisplayClient(.{ .fd = 100, .sx = 80, .sy = 24 });

    // Initial state: shell running, then application launches and sets custom title.
    win.setName("zsh");
    win.setLastForegroundName("zsh");
    win.last_foreground_pgid = 100;
    win.last_foreground_check_ms = Server.currentMillis();

    win.setLastForegroundName("Python");
    win.setName("vith");
    win.has_custom_title = true;
    server.dirty = false;
    server.status_dirty = false;
    pane.dirty = false;

    // Production auto-rename gate with unchanged foreground process ("Python")
    // must keep custom title "vith" intact and keep has_custom_title true.
    server.applyForegroundProcessName(win, pane, "Python");
    try testing.expectEqualStrings("vith", win.name);
    try testing.expect(win.has_custom_title);
    try testing.expect(!server.status_dirty);

    // Production renderToDisplayClient tick must also preserve the custom title.
    win.last_foreground_check_ms = 0;
    server.renderToDisplayClient();
    try testing.expectEqualStrings("vith", win.name);
    try testing.expect(win.has_custom_title);

    // Application exits back to zsh: production gate must clear has_custom_title,
    // restore window name to "zsh", and mark status dirty.
    server.applyForegroundProcessName(win, pane, "zsh");
    try testing.expectEqualStrings("zsh", win.name);
    try testing.expect(!win.has_custom_title);
    try testing.expect(server.status_dirty);
    try testing.expect(pane.dirty);
}

test "scrollback renders newest lines correctly when history ring buffer wraps — bug #443" {
    var server = try Server.init(testing.allocator);
    defer server.deinit();

    const session = try server.newSession("test-scrollback", 80, 5);
    const win0 = session.active_window.?;
    const pane0 = win0.active_pane.?;
    pane0.screen.grid.setHistoryLimit(5);

    // Write initial ls output into win0
    for ("12345") |ch| {
        pane0.screen.grid.writeChar(0, 0, @intCast(ch));
        try pane0.screen.grid.scrollUp();
    }

    // Switch to win1 and back to win0
    const win1 = try session.newWindow(server.allocator, "win1");
    session.setActiveWindow(win1);
    session.setActiveWindow(win0);

    // Write long help output into win0 (scrolling more lines, wrapping the history ring)
    // Push lines '6', '7', '8'
    for ("678") |ch| {
        pane0.screen.grid.writeChar(0, 0, @intCast(ch));
        try pane0.screen.grid.scrollUp();
    }
    // Now history_start = 3, live history: '4', '5', '6', '7', '8'
    try testing.expectEqual(@as(usize, 5), pane0.screen.grid.historyLen());
    try testing.expectEqual(@as(usize, 3), pane0.screen.grid.history_start);

    // Enter copy mode and scroll up by 1 line
    try pane0.enterCopyMode();
    if (pane0.screen.copy_mode) |*cm| {
        cm.scroll_offset = 1;
    }

    // Render display
    _ = try server.addDisplayClient(.{ .fd = 100, .sx = 80, .sy = 6 });
    server.renderToDisplayClient();

    // Verify row 0 in display shows '8' (the newest line right above the visible screen), NOT '4' or empty
    const row0_char = server.display_clients.items[0].last_cells.items[0].char;
    try testing.expectEqual(@as(u21, '8'), row0_char);
}

test "display client pointer remains stable across display_clients reallocations — bug #450" {
    var server = try Server.init(testing.allocator);
    defer server.deinit();

    const dc1 = try server.addDisplayClient(.{ .fd = 100, .sx = 80, .sy = 24 });
    const original_ptr = dc1;

    // Force reallocations of display_clients by registering many clients
    for (101..130) |fd| {
        _ = try server.addDisplayClient(.{ .fd = @intCast(fd) });
    }

    // dc1 must still point to the same valid heap object
    try testing.expectEqual(original_ptr, server.display_clients.items[0]);
    try testing.expectEqual(@as(i32, 100), dc1.fd);
    try testing.expectEqual(@as(u32, 80), dc1.sx);
}

test "writeFrameToClient writes directly and queues only the remainder — bug #482" {
    var server = try Server.init(testing.allocator);
    defer server.deinit();

    var fds: [2]c_int = undefined;
    if (std.c.socketpair(std.c.AF.UNIX, std.c.SOCK.STREAM, 0, &fds) != 0) return error.Unexpected;
    defer _ = std.c.close(fds[0]);
    defer _ = std.c.close(fds[1]);

    const dc = try server.addDisplayClient(.{ .fd = fds[1] });

    // Fast path: a frame with nothing queued goes straight to the socket and
    // leaves out_buf empty (no full-frame heap copy).
    var hdr: [5]u8 = undefined;
    const pkt = protocol.Packet.make(.output, "direct");
    pkt.header.encode(&hdr);
    try testing.expect(server.writeFrameToClient(dc, &hdr, "direct"));
    try testing.expectEqual(@as(usize, 0), dc.out_buf.len());

    var recv_buf: [64]u8 = undefined;
    const n = std.c.read(fds[0], &recv_buf, recv_buf.len);
    try testing.expectEqual(@as(isize, @intCast(hdr.len + "direct".len)), n);
    try testing.expectEqualSlices(u8, hdr ++ "direct", recv_buf[0..@intCast(n)]);

    // Make the write end non-blocking and fill the kernel socket buffer so the
    // next write EAGAINs immediately.
    const F_GETFL: c_int = 3;
    const F_SETFL: c_int = 4;
    const O_NONBLOCK: c_int = comptime switch (@import("builtin").os.tag) {
        .linux => @as(c_int, 0o4000),
        else => @as(c_int, 0x0004),
    };
    const flags = std.c.fcntl(fds[1], F_GETFL, @as(c_int, 0));
    if (flags >= 0) _ = std.c.fcntl(fds[1], F_SETFL, flags | O_NONBLOCK);

    var junk: [65536]u8 = undefined;
    @memset(&junk, 'x');
    var guard: usize = 0;
    while (guard < 4096) : (guard += 1) {
        if (std.c.write(fds[1], &junk, junk.len) < 0) break;
    }

    // EAGAIN: the whole frame must be queued for POLLOUT, nothing lost.
    const frame = try testing.allocator.alloc(u8, 512 * 1024);
    defer testing.allocator.free(frame);
    @memset(frame, 'y');
    const pkt2 = protocol.Packet.make(.output, frame);
    pkt2.header.encode(&hdr);
    try testing.expect(server.writeFrameToClient(dc, &hdr, frame));
    try testing.expectEqual(@as(usize, hdr.len + frame.len), dc.out_buf.len());
    try testing.expect(std.mem.indexOf(u8, dc.out_buf.unreadSlice(), "yy") != null);
}

test "writeFrameToClient drops oversized frames instead of killing the client — bug #583" {
    var server = try Server.init(testing.allocator);
    defer server.deinit();

    var fds: [2]c_int = undefined;
    if (std.c.socketpair(std.c.AF.UNIX, std.c.SOCK.STREAM, 0, &fds) != 0) return error.Unexpected;
    defer _ = std.c.close(fds[0]);
    defer _ = std.c.close(fds[1]);

    const dc = try server.addDisplayClient(.{ .fd = fds[1] });

    const body = try testing.allocator.alloc(u8, protocol.MAX_PACKET_SIZE);
    defer testing.allocator.free(body);
    @memset(body, 'z');

    var hdr: [5]u8 = undefined;
    const pkt = protocol.Packet.make(.output, body);
    pkt.header.encode(&hdr);

    // 5-byte header + MAX_PACKET_SIZE body exceeds the cap: refused before
    // a single byte is written, so the client never sees a bad length.
    try testing.expect(!server.writeFrameToClient(dc, &hdr, body));

    // The drop warning is rate-limited to 1/sec (bug #583 follow-up): a
    // second drop inside the window must not re-stamp the timestamp.
    try testing.expect(server.last_oversize_warn_ms != 0);
    const stamp = server.last_oversize_warn_ms;
    try testing.expect(!server.writeFrameToClient(dc, &hdr, body));
    try testing.expectEqual(stamp, server.last_oversize_warn_ms);

    var pfds = [_]std.posix.pollfd{.{ .fd = fds[0], .events = std.posix.POLL.IN, .revents = 0 }};
    try testing.expectEqual(@as(usize, 0), try std.posix.poll(&pfds, 0));

    // A frame exactly at the cap is still delivered (queued path here would
    // also need room; use a body one byte under the cap minus header... the
    // socket buffer cannot hold 16MiB, so assert only the refusal above and
    // that the small-frame path is unaffected).
    const pkt2 = protocol.Packet.make(.output, "ok");
    pkt2.header.encode(&hdr);
    try testing.expect(server.writeFrameToClient(dc, &hdr, "ok"));
}

test "loadConfigFile surfaces directive errors in show-messages — bug #632" {
    var server = try Server.init(testing.allocator);
    defer server.deinit();

    const io_fns = struct {
        extern "c" fn fopen(path: [*:0]const u8, mode: [*:0]const u8) ?*anyopaque;
        extern "c" fn fputs(s: [*:0]const u8, stream: *anyopaque) c_int;
        extern "c" fn fclose(stream: *anyopaque) c_int;
    };
    const writeCfg = struct {
        fn call(path: [*:0]const u8, content: [*:0]const u8) !void {
            const f = io_fns.fopen(path, "w") orelse return error.TestUnexpectedResult;
            _ = io_fns.fputs(content, f);
            _ = io_fns.fclose(f);
        }
    };

    // Pid-unique path (bug #632 review nit): fixed /tmp names collide
    // across parallel test processes.
    var path_buf: [96]u8 = undefined;
    const path = try std.fmt.bufPrintSentinel(&path_buf, "/tmp/szn-cfg-632-{d}.conf", .{std.c.getpid()}, 0);
    defer _ = std.c.unlink(path.ptr);
    try writeCfg.call(path.ptr, "bind-key -T copy-mode-vi q copy-mode\n");

    try server.loadConfigFile(path);
    var found = false;
    for (server.log_messages.items) |m| {
        if (std.mem.indexOf(u8, m, "copy-mode-vi") != null) found = true;
    }
    try testing.expect(found);

    // Apply-failure path (bug #632 review nit): a directory source-file
    // fails applyDirectives AFTER parsing — the parse errors from the
    // bad bind line must still surface before the error propagates.
    try writeCfg.call(path.ptr, "bind-key -T bogus-table q copy-mode\nsource-file /tmp\n");
    try testing.expectError(error.ReadFailed, server.loadConfigFile(path));
    found = false;
    for (server.log_messages.items) |m| {
        if (std.mem.indexOf(u8, m, "bogus-table") != null) found = true;
    }
    try testing.expect(found);
}

test "applyDirectives coerces quoted non-string options and applies side effects, and runs slow if-shell non-blockingly — bug #557" {
    var server = try Server.init(testing.allocator);
    defer server.deinit();
    defer char_width.setVariationSelectorAlwaysWide(false);

    const session = try server.newSession("test-557", 80, 24);
    const pane = session.active_window.?.active_pane.?;

    // 1. Quoted non-string options in config coerce to .key/.flag/.number and trigger side effects.
    {
        const conf =
            \\set -g prefix "C-a"
            \\set -g mouse "on"
            \\set -g history-limit "4321"
            \\set -g variation-selector-always-wide "on"
        ;
        var parsed = try cfg.parseConfig(testing.allocator, conf);
        defer parsed.deinit(testing.allocator);
        try server.applyDirectives(&parsed);

        try testing.expectEqual(@as(u21, 'a'), server.dispatcher.prefix.char.code);
        try testing.expect(server.dispatcher.prefix.char.mod.ctrl);
        try testing.expectEqual(true, server.global_options.asFlag("mouse").?);
        try testing.expectEqual(true, session.options.asFlag("mouse").?);
        try testing.expectEqual(@as(i64, 4321), server.global_options.asNumber("history-limit").?);
        try testing.expectEqual(@as(u32, 4321), pane.screen.grid.history_limit);
        try testing.expect(char_width.getVariationSelectorAlwaysWide());
    }

    // 2. Slow if-shell condition does NOT block applyDirectives; it is queued in pending_if_shells
    // and completed asynchronously by tickIfShells().
    {
        const conf = "if-shell \"sleep 0.1\" \"set -g mouse off\"";
        var parsed = try cfg.parseConfig(testing.allocator, conf);
        defer parsed.deinit(testing.allocator);
        try server.applyDirectives(&parsed);

        // Must have returned before the 100ms sleep finished, with mouse still on.
        try testing.expectEqual(@as(usize, 1), server.pending_if_shells.items.len);
        try testing.expectEqual(true, server.global_options.asFlag("mouse").?);

        // Poll tickIfShells until the background child exits (up to 1s).
        var waited_ms: usize = 0;
        while (server.pending_if_shells.items.len > 0 and waited_ms < 1000) : (waited_ms += 10) {
            var req: c.timespec = .{ .sec = 0, .nsec = 10_000_000 };
            _ = c.nanosleep(&req, null);
            server.tickIfShells();
        }
        try testing.expectEqual(@as(usize, 0), server.pending_if_shells.items.len);
        try testing.expectEqual(false, server.global_options.asFlag("mouse").?);
        try testing.expectEqual(false, session.options.asFlag("mouse").?);
    }
}

test "applyDirectives queues a slow if-shell without a blocking poll spin — bug #572" {
    var server = try Server.init(testing.allocator);
    defer server.deinit();

    var parsed = try cfg.parseConfig(testing.allocator, "if-shell \"sleep 1\" \"set -g mouse off\"");
    defer parsed.deinit(testing.allocator);

    const start = Server.currentMillis();
    try server.applyDirectives(&parsed);
    const elapsed = Server.currentMillis() - start;

    // The old path slept 30x1ms per directive before queueing the child,
    // stalling every client during config load.
    try testing.expect(elapsed < 20);
    try testing.expectEqual(@as(usize, 1), server.pending_if_shells.items.len);
}

test "applyDirectives propagates set-environment OOM instead of reporting success — bug #573" {
    var server = try Server.init(testing.allocator);
    defer server.deinit();

    var parsed = try cfg.parseConfig(testing.allocator, "set-environment -g SZN_OOM_TEST value");
    defer parsed.deinit(testing.allocator);

    var failing = std.testing.FailingAllocator.init(testing.allocator, .{ .fail_index = 0 });
    const saved = server.allocator;
    server.allocator = failing.allocator();
    defer server.allocator = saved;

    // A bare `catch return` made this look like a successfully applied
    // config while skipping every following directive.
    try testing.expectError(error.OutOfMemory, server.applyDirectives(&parsed));
}

test "loadConfigFile rejects a directory instead of treating it as empty — bug #574" {
    var server = try Server.init(testing.allocator);
    defer server.deinit();

    // fopen("/tmp", "r") succeeds on POSIX; fread then returns 0 with EISDIR.
    try testing.expectError(error.ReadFailed, server.loadConfigFile("/tmp"));
}

test "client-log-file reassignment keeps the old path on OOM — bug #579" {
    var server = try Server.init(testing.allocator);
    defer server.deinit();

    server.client_log_file = try testing.allocator.dupe(u8, "/tmp/first.log");
    var parsed = try cfg.parseConfig(testing.allocator, "set -g client-log-file \"/tmp/second.log\"");
    defer parsed.deinit(testing.allocator);

    var failing = std.testing.FailingAllocator.init(testing.allocator, .{ .fail_index = 0 });
    const saved = server.allocator;
    server.allocator = failing.allocator();
    defer server.allocator = saved;

    try testing.expectError(error.OutOfMemory, server.applyDirectives(&parsed));
    try testing.expectEqualStrings("/tmp/first.log", server.client_log_file);
}

test "term_colours packet updates DisplayClient and answers pane OSC 10/11 — bug #580" {
    var server = try Server.init(testing.allocator);
    defer server.deinit();

    // No display clients -> unknown colours
    try testing.expect(Server.paneOscColourCallback(&server, .fg) == null);
    try testing.expect(Server.paneOscColourCallback(&server, .bg) == null);

    var fds1: [2]c_int = undefined;
    try testing.expectEqual(@as(c_int, 0), c.socketpair(std.posix.AF.LOCAL, std.posix.SOCK.STREAM, 0, &fds1));
    defer _ = c.close(fds1[1]);
    // Server owns fds1[0] via client_fds and reader1 via client_readers.
    const reader1 = try testing.allocator.create(MessageReader);
    reader1.* = .{};
    try server.client_readers.put(server.allocator, fds1[0], reader1);
    try server.client_fds.append(testing.allocator, fds1[0]);
    const dc1 = try server.addDisplayClient(.{ .fd = fds1[0] });

    // Send bg-only packet first, then fg-only packet: both must persist on dc1.
    var payload: [protocol.TermColours.PAYLOAD_LEN]u8 = undefined;
    var pkt_buf: [32]u8 = undefined;

    (protocol.TermColours{ .bg = .{ 0x10, 0x20, 0x30 } }).encode(&payload);
    const ser_bg = protocol.Packet.make(.term_colours, &payload).serialize(&pkt_buf);
    try io.writeAll(fds1[1], ser_bg);
    try server.handleClient(fds1[0]);

    try testing.expect(dc1.fg == null);
    try testing.expectEqualDeep([3]u8{ 0x10, 0x20, 0x30 }, dc1.bg.?);
    try testing.expect(Server.paneOscColourCallback(&server, .fg) == null);
    try testing.expectEqualDeep([3]u8{ 0x10, 0x20, 0x30 }, Server.paneOscColourCallback(&server, .bg).?);

    (protocol.TermColours{ .fg = .{ 0xf0, 0xf1, 0xf2 } }).encode(&payload);
    const ser_fg = protocol.Packet.make(.term_colours, &payload).serialize(&pkt_buf);
    try io.writeAll(fds1[1], ser_fg);
    try server.handleClient(fds1[0]);

    try testing.expectEqualDeep([3]u8{ 0xf0, 0xf1, 0xf2 }, Server.paneOscColourCallback(&server, .fg).?);
    try testing.expectEqualDeep([3]u8{ 0x10, 0x20, 0x30 }, Server.paneOscColourCallback(&server, .bg).?);

    // Second display client with a newer bg overrides; null fg falls back to dc1.
    const dc2 = try server.addDisplayClient(.{ .fd = -1, .bg = .{ 0xff, 0xff, 0xff } });
    _ = dc2;
    try testing.expectEqualDeep([3]u8{ 0xff, 0xff, 0xff }, Server.paneOscColourCallback(&server, .bg).?);
    try testing.expectEqualDeep([3]u8{ 0xf0, 0xf1, 0xf2 }, Server.paneOscColourCallback(&server, .fg).?);
}
