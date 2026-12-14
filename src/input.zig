const std = @import("std");
const testing = std.testing;
const compat = @import("compat.zig");
const screen_mod = @import("screen.zig");
const Screen = screen_mod.Screen;
const key = @import("key.zig");

pub const Error = screen_mod.Error;

pub const InputParser = struct {
    screen: *Screen,
    state: State = .ground,
    // 32 slots: long SGR chains (colon-heavy styling) legally exceed 16;
    // the old cap silently folded extras (bug #388).
    params: [32]u32 = undefined,
    sub_params: [32]bool = undefined,
    param_count: u32 = 0,
    param_val: u32 = 0,
    collecting_param: bool = false,
    params_started: bool = false,
    intermediate: u8 = 0,
    private_marker: u8 = 0,
    osc_buf: std.ArrayList(u8) = .empty,
    pty: ?*@import("server/pty.zig").Pty = null,
    utf8_buf: [4]u8 = undefined,
    utf8_len: u8 = 0,
    utf8_expected: u8 = 0,
    title_cb: ?*const fn (ctx: ?*anyopaque, title: []const u8) void = null,
    title_ctx: ?*anyopaque = null,
    rename_cb: ?*const fn (ctx: ?*anyopaque, title: []const u8) void = null,
    rename_ctx: ?*anyopaque = null,
    osc_is_rename: bool = false,
    clipboard_cb: ?*const fn (ctx: ?*anyopaque, target: []const u8, base64: []const u8) void = null,
    clipboard_ctx: ?*anyopaque = null,
    osc_colour_cb: ?*const fn (ctx: ?*anyopaque, kind: OscColourKind) ?[3]u8 = null,
    osc_colour_ctx: ?*anyopaque = null,
    /// Growable buffer for accumulating raw DCS / sixel bytes.
    /// Re-used across calls; reset to len=0 on each new DCS.
    dcs_buf: std.ArrayList(u8) = .empty,
    /// True when the current DCS sequence is a sixel stream (final byte 'q').
    dcs_is_sixel: bool = false,

    pub const OscColourKind = enum { fg, bg };

    const State = enum {
        ground,
        esc,
        esc_intermediate,
        csi_param,
        csi_intermediate,
        osc_string,
        osc_esc,
        osc_discard,
        osc_discard_esc,
        dcs_entry,
        dcs_param,
        dcs_intermediate,
        dcs_sixel, // accumulating sixel payload bytes
        dcs_sixel_esc, // saw ESC inside sixel — waiting for \\ (ST)
        dcs_discard, // consuming non-sixel DCS body until ST
        dcs_discard_esc, // saw ESC inside dcs_discard — waiting for \\ (ST)
        sos_pm_apc_string,
        sos_pm_apc_esc, // saw ESC inside SOS/PM/APC — waiting for \\ (ST)
    };

    pub fn init(screen: *Screen) InputParser {
        return InputParser{
            .screen = screen,
            .utf8_len = 0,
            .utf8_expected = 0,
            .title_cb = null,
            .title_ctx = null,
            .rename_cb = null,
            .rename_ctx = null,
            .osc_is_rename = false,
            .clipboard_cb = null,
            .clipboard_ctx = null,
            .osc_colour_cb = null,
            .osc_colour_ctx = null,
            .dcs_buf = .empty,
            .osc_buf = .empty,
        };
    }

    pub fn reset(self: *InputParser) void {
        self.state = .ground;
        self.param_count = 0;
        self.param_val = 0;
        self.collecting_param = false;
        self.params_started = false;
        self.intermediate = 0;
        self.private_marker = 0;
        self.utf8_len = 0;
        self.utf8_expected = 0;
        self.title_cb = null;
        self.title_ctx = null;
        self.rename_cb = null;
        self.rename_ctx = null;
        self.osc_is_rename = false;
        self.clipboard_cb = null;
        self.clipboard_ctx = null;
        self.osc_colour_cb = null;
        self.osc_colour_ctx = null;
        self.dcs_buf.clearRetainingCapacity();
        self.dcs_is_sixel = false;
        self.osc_buf.clearRetainingCapacity();
    }

    pub fn deinit(self: *InputParser) void {
        self.rename_cb = null;
        self.rename_ctx = null;
        self.osc_is_rename = false;
        self.dcs_buf.deinit(self.screen.allocator);
        self.osc_buf.deinit(self.screen.allocator);
    }

    fn clearParams(self: *InputParser) void {
        for (&self.params) |*p| p.* = 0;
        for (&self.sub_params) |*s| s.* = false;
        self.param_count = 0;
        self.param_val = 0;
        self.collecting_param = false;
        self.params_started = false;
    }

    fn pushParam(self: *InputParser) void {
        if (self.param_count < self.params.len) {
            if (self.params_started) {
                self.params[self.param_count] = self.param_val;
            } else {
                self.params[self.param_count] = 0;
            }
            self.param_count += 1;
        }
        self.param_val = 0;
        self.collecting_param = false;
        self.params_started = false;
    }

    fn param(self: *InputParser, idx: u32) u32 {
        if (idx < self.param_count) return self.params[idx];
        return 0;
    }

    fn paramDefault(self: *InputParser, idx: u32, default: u32) u32 {
        const p = self.param(idx);
        return if (p == 0) default else p;
    }

    pub fn advance(self: *InputParser, byte: u8) Error!void {
        if (self.state == .ground) {
            if (self.utf8_expected > 0) {
                if (byte >= 0x80 and byte <= 0xBF) {
                    self.utf8_buf[self.utf8_len] = byte;
                    self.utf8_len += 1;
                    if (self.utf8_len == self.utf8_expected) {
                        const cp = std.unicode.utf8Decode(self.utf8_buf[0..self.utf8_expected]) catch '?';
                        try self.screen.writeChar(cp);
                        self.utf8_expected = 0;
                        self.utf8_len = 0;
                    }
                    return;
                }
                self.utf8_expected = 0;
                self.utf8_len = 0;
            }
            if (byte >= 0xC2 and byte <= 0xF4) {
                const expected = std.unicode.utf8ByteSequenceLength(byte) catch 0;
                if (expected >= 2 and expected <= 4) {
                    self.utf8_expected = @intCast(expected);
                    self.utf8_buf[0] = byte;
                    self.utf8_len = 1;
                    return;
                }
            }
        }

        // Everywhere except ground, 0x18 (CAN) and 0x1A (SUB) immediately abort the
        // current sequence and return to ground per VT/ECMA-48 parser spec (bug #388).
        if (self.state != .ground and (byte == 0x18 or byte == 0x1A)) {
            self.toGround();
            return;
        }

        switch (self.state) {
            .ground => try self.advanceGround(byte),
            .esc => try self.advanceEsc(byte),
            .esc_intermediate => try self.advanceEscIntermediate(byte),
            .csi_param => try self.advanceCsiParam(byte),
            .csi_intermediate => try self.advanceCsiIntermediate(byte),
            .osc_string => try self.advanceOsc(byte),
            .osc_esc => try self.advanceOscEsc(byte),
            .osc_discard => self.advanceOscDiscard(byte),
            .osc_discard_esc => self.advanceOscDiscardEsc(byte),
            .dcs_entry => try self.advanceDcsEntry(byte),
            .dcs_param => try self.advanceDcsParam(byte),
            .dcs_intermediate => try self.advanceDcsIntermediate(byte),
            .dcs_sixel => try self.advanceDcsSixel(byte),
            .dcs_sixel_esc => try self.advanceDcsSixelEsc(byte),
            .dcs_discard => self.advanceDcsDiscard(byte),
            .dcs_discard_esc => self.advanceDcsDiscardEsc(byte),
            .sos_pm_apc_string => self.advanceSosPmApc(byte),
            .sos_pm_apc_esc => self.advanceSosPmApcEsc(byte),
        }
    }

    fn toGround(self: *InputParser) void {
        self.state = .ground;
        self.clearParams();
        self.intermediate = 0;
        self.private_marker = 0;
        self.osc_buf.clearRetainingCapacity();
        self.osc_is_rename = false;
        self.dcs_buf.clearRetainingCapacity();
        self.dcs_is_sixel = false;
    }

    fn advanceGround(self: *InputParser, byte: u8) Error!void {
        switch (byte) {
            0x00...0x06, 0x0E...0x1A, 0x1C...0x1F => {},
            0x07 => {},
            0x08 => try self.screen.writeChar(0x08),
            0x09 => try self.screen.writeChar('\t'),
            // VT/FF act as LF, matching tmux input_c0_dispatch (bug #594).
            0x0A, 0x0B, 0x0C => try self.screen.writeChar('\n'),
            0x0D => try self.screen.writeChar('\r'),
            0x1B => {
                self.state = .esc;
            },
            0x7F => {},
            0x20...0x7E => try self.screen.writeChar(byte),
            0x84 => try self.screen.index(), // IND
            0x85 => {
                // bug #524: NEL is CR + LF, so it returns to column 0 before
                // moving down. Treating it as a bare IND stair-steps any
                // application that uses 8-bit NEL for line breaks.
                self.screen.cursor.x = 0;
                try self.screen.index();
            },
            0x88 => {}, // HTS: no configurable tab stops to record
            0x8D => try self.screen.reverseIndex(), // RI
            0x8E, 0x8F => {}, // SS2/SS3 single-shift: next char prints as-is
            // Remaining C1 controls (PAD, HOP, SSA, ESA, HTJ, ...) are
            // single-byte with no final byte; ignore them like the arms
            // below instead of eating the next byte as an escape final —
            // 0x80 'c' used to dispatch a full RIS (bug #592).
            0x80...0x83, 0x86, 0x87, 0x89...0x8C => {},
            0x90 => self.state = .dcs_entry,
            0x98 => self.state = .sos_pm_apc_string,
            0x9B => {
                self.state = .csi_param;
                self.clearParams();
                self.params_started = true;
            },
            0x9C => {},
            0x9D => {
                // 0x9D is 8-bit OSC (matching 7-bit ESC ]), not PM (bug #388).
                self.state = .osc_string;
                self.osc_is_rename = false;
                self.osc_buf.clearRetainingCapacity();
                self.clearParams();
            },
            0x9E => self.state = .sos_pm_apc_string,
            0x9F => self.state = .sos_pm_apc_string,
            0x91...0x97, 0x99...0x9A, 0xA0...0xBF, 0xC0...0xFF => {},
        }
    }

    fn advanceEsc(self: *InputParser, byte: u8) Error!void {
        self.state = .ground;
        switch (byte) {
            '[' => {
                self.state = .csi_param;
                self.clearParams();
                self.params_started = true;
            },
            ']' => {
                self.state = .osc_string;
                self.osc_is_rename = false;
                self.osc_buf.clearRetainingCapacity();
                self.clearParams();
            },
            'P' => self.state = .dcs_entry,
            'X' => self.state = .sos_pm_apc_string,
            '^' => self.state = .sos_pm_apc_string,
            '_' => self.state = .sos_pm_apc_string,
            '7' => self.screen.saveCursor(),
            '8' => self.screen.restoreCursor(),
            'D' => try self.screen.index(),
            'M' => try self.screen.reverseIndex(),
            'c' => try self.screen.resetHard(),
            '=', '>' => {},
            '<' => {},
            'k' => {
                // Screen / tmux window rename sequence: ESC k <title> ST (bug #563, #634)
                self.state = .osc_string;
                self.osc_is_rename = true;
                self.osc_buf.clearRetainingCapacity();
                self.clearParams();
            },
            0x20...0x2F => {
                self.intermediate = byte;
                self.state = .esc_intermediate;
            },
            else => {},
        }
    }

    fn advanceEscIntermediate(self: *InputParser, byte: u8) Error!void {
        switch (byte) {
            0x20...0x2F => {
                self.intermediate = byte;
            },
            0x30...0x7E => {
                // Ignore G0/G1 charset selections and other 3-byte ESC sequences
                self.toGround();
            },
            else => self.toGround(),
        }
    }

    fn advanceCsiParam(self: *InputParser, byte: u8) Error!void {
        switch (byte) {
            '0'...'9' => {
                self.collecting_param = true;
                self.params_started = true;
                self.param_val = self.param_val *| 10 +| (byte - '0');
            },
            ':' => {
                self.pushParam();
                if (self.param_count < self.sub_params.len) {
                    self.sub_params[self.param_count] = true;
                }
                self.collecting_param = true;
                self.params_started = true;
                self.param_val = 0;
            },
            ';' => {
                self.pushParam();
            },
            0x3C...0x3F => {
                // Private marker prefix — only valid before any parameters
                if (self.param_count == 0 and !self.collecting_param) {
                    self.private_marker = byte;
                    self.intermediate = byte;
                } else {
                    self.state = .csi_intermediate;
                }
            },
            0x20...0x2F => {
                // intermediate bytes — transition to intermediate state
                self.pushParam();
                self.intermediate = byte;
                self.state = .csi_intermediate;
            },
            0x40...0x7E => {
                self.pushParam();
                try self.dispatchCsi(byte);
            },
            0x1B => {
                self.toGround();
                self.state = .esc;
            },
            else => self.toGround(),
        }
    }

    fn advanceCsiIntermediate(self: *InputParser, byte: u8) Error!void {
        switch (byte) {
            0x20...0x2F => {
                self.intermediate = byte;
            },
            0x40...0x7E => {
                try self.dispatchCsi(byte);
            },
            0x1B => {
                self.toGround();
                self.state = .esc;
            },
            else => self.toGround(),
        }
    }

    fn advanceOsc(self: *InputParser, byte: u8) Error!void {
        switch (byte) {
            0x07 => {
                self.dispatchOsc(true);
                self.toGround();
            },
            0x9C => {
                self.dispatchOsc(false);
                self.toGround();
            },
            0x1B => {
                self.state = .osc_esc;
            },
            0x00...0x06, 0x08...0x1A, 0x1C...0x1F => {},
            0x20...0x7E, 0x7F, 0x80...0x9B, 0x9D...0xFF => {
                // Cap OSC buffer at 1 MiB to prevent unbounded memory growth — bug #261.
                if (self.osc_buf.items.len < 1024 * 1024) {
                    try self.osc_buf.append(self.screen.allocator, byte);
                } else {
                    self.osc_buf.clearRetainingCapacity();
                    self.state = .osc_discard;
                }
            },
        }
    }

    fn advanceOscEsc(self: *InputParser, byte: u8) Error!void {
        if (byte == '\\') {
            // ESC \ = ST — terminate and dispatch the OSC.
            self.dispatchOsc(false);
            self.toGround();
            return;
        }
        // Stray ESC inside an OSC aborts the string (toGround clears
        // osc_buf). Reprocess the pending ESC plus this byte as a fresh
        // escape sequence — swallowing either corrupted the following
        // sequence into literal text (bug #377): `ESC]0;t ESC[31m`.
        self.toGround();
        self.state = .esc;
        if (byte == 0x1B) return; // a new ESC: stay pending for its final
        try self.advanceEsc(byte);
    }

    fn advanceOscDiscard(self: *InputParser, byte: u8) void {
        switch (byte) {
            0x07 => self.toGround(),
            0x1B => self.state = .osc_discard_esc,
            0x9C => self.toGround(),
            else => {},
        }
    }

    fn advanceOscDiscardEsc(self: *InputParser, byte: u8) void {
        switch (byte) {
            '\\' => self.toGround(),
            0x1B => {}, // stay pending so ESC ESC \\ terminates (bug #549)
            else => self.state = .osc_discard,
        }
    }

    fn advanceDcsEntry(self: *InputParser, byte: u8) !void {
        // Prepend "ESC P" to the accumulation buffer so we can re-emit the
        // complete sequence later. We do this lazily on the first byte of the
        // DCS body rather than when ESC P is first seen, to avoid allocating
        // for non-sixel DCS sequences that will be discarded.
        switch (byte) {
            '0'...'9', ';', ':', '<', '=', '>', '?' => {
                // Buffer the first param byte(s) so they survive passthrough
                // (bug #548): advanceDcsParam is only called for *subsequent*
                // bytes, so the first one must be captured here.
                if (self.dcs_buf.items.len == 0) {
                    try self.dcs_buf.appendSlice(self.screen.allocator, "\x1bP");
                }
                if (self.dcs_buf.items.len < 3 + 16) {
                    try self.dcs_buf.append(self.screen.allocator, byte);
                }
                self.state = .dcs_param;
            },
            0x20...0x2F => {
                self.state = .dcs_intermediate;
            },
            'q' => {
                // Sixel final byte — start accumulating
                self.dcs_is_sixel = true;
                self.dcs_buf.clearRetainingCapacity();
                // ESC P <params so far are already gone — we have no params yet
                // because we came straight from dcs_entry. Prepend the DCS intro.
                try self.dcs_buf.appendSlice(self.screen.allocator, "\x1bP");
                try self.dcs_buf.append(self.screen.allocator, byte);
                self.state = .dcs_sixel;
            },
            0x40...'p', 'r'...0x7E => {
                // Non-sixel DCS final — discard body until ST
                self.state = .dcs_discard;
            },
            else => {
                self.state = .dcs_discard;
            },
        }
    }

    fn advanceDcsParam(self: *InputParser, byte: u8) !void {
        switch (byte) {
            '0'...'9', ';', ':', '<', '=', '>', '?' => {
                // Buffer DCS parameters (P1;P2;P3) so transparency/aspect
                // settings survive passthrough (bug #548).
                if (self.dcs_buf.items.len == 0) {
                    try self.dcs_buf.appendSlice(self.screen.allocator, "\x1bP");
                }
                if (self.dcs_buf.items.len < 3 + 16) {
                    try self.dcs_buf.append(self.screen.allocator, byte);
                }
            },
            0x20...0x2F => {
                self.state = .dcs_intermediate;
            },
            'q' => {
                // Sixel — preserve any params captured above.
                self.dcs_is_sixel = true;
                if (self.dcs_buf.items.len == 0) {
                    try self.dcs_buf.appendSlice(self.screen.allocator, "\x1bP");
                }
                try self.dcs_buf.append(self.screen.allocator, 'q');
                self.state = .dcs_sixel;
            },
            0x40...'p', 'r'...0x7E => {
                // Non-sixel DCS final — discard body until ST
                self.state = .dcs_discard;
            },
            else => {
                self.state = .dcs_discard;
            },
        }
    }

    fn advanceDcsIntermediate(self: *InputParser, byte: u8) Error!void {
        switch (byte) {
            0x20...0x2F => {},
            0x40...0x7E => {
                // Non-sixel DCS final after intermediate (e.g. DECRQSS ESC P $ q) — discard body until ST
                self.state = .dcs_discard;
            },
            else => {
                self.state = .dcs_discard;
            },
        }
    }

    /// Accumulate raw sixel payload bytes.
    /// The buffer grows without a fixed limit but is bounded in practice by the
    /// 1024-byte `esc_buf` upstream cap in server.zig that feeds us data, so a
    /// single call contributes at most ~4 KiB per read cycle.
    fn advanceDcsSixel(self: *InputParser, byte: u8) !void {
        if (byte == 0x1B) {
            // Possible ST (ESC \) — buffer the ESC, wait for \
            self.state = .dcs_sixel_esc;
            return;
        }
        if (byte == 0x9C) {
            // 8-bit ST — dispatch
            try self.dispatchDcsSixel();
            return;
        }
        // Cap raw sixel data at MAX_SIXEL_DATA to prevent runaway memory use.
        const max_sixel = @import("screen.zig").MAX_SIXEL_DATA;
        if (self.dcs_buf.items.len < max_sixel) {
            try self.dcs_buf.append(self.screen.allocator, byte);
        } else {
            // Buffer full: discard the rest of the payload until ST and reclaim memory.
            self.dcs_is_sixel = false;
            self.dcs_buf.deinit(self.screen.allocator);
            self.dcs_buf = .empty;
            self.state = .dcs_discard;
        }
    }

    fn advanceDcsSixelEsc(self: *InputParser, byte: u8) !void {
        if (byte == '\\') {
            // ESC \ = ST — dispatch the sixel image
            try self.dispatchDcsSixel();
        } else if (byte == 0x1B) {
            // ESC ESC: the first ESC was data, this one is the new ST
            // candidate — stay pending so the following '\' terminates
            // instead of being swallowed as payload (bug #388).
        } else if (self.dcs_buf.items.len < @import("screen.zig").MAX_SIXEL_DATA) {
            // Not a ST; the ESC was part of data. Append ESC and this byte.
            try self.dcs_buf.append(self.screen.allocator, 0x1B);
            try self.dcs_buf.append(self.screen.allocator, byte);
            self.state = .dcs_sixel;
        } else {
            // Buffer full: discard the rest of the payload until ST and reclaim memory.
            self.dcs_is_sixel = false;
            self.dcs_buf.deinit(self.screen.allocator);
            self.dcs_buf = .empty;
            self.state = .dcs_discard;
        }
    }

    fn advanceDcsDiscard(self: *InputParser, byte: u8) void {
        if (byte == 0x1B) {
            self.state = .dcs_discard_esc;
        } else if (byte == 0x9C) {
            self.toGround();
        }
        // else: consume and discard
    }

    fn advanceDcsDiscardEsc(self: *InputParser, byte: u8) void {
        if (byte == '\\') {
            self.toGround();
        } else if (byte == 0x1B) {
            // stay pending so ESC ESC \\ terminates (bug #549)
        } else {
            self.state = .dcs_discard;
        }
    }

    /// Saturating decimal parse of a leading digit run. Wire-controlled
    /// sixel raster dimensions must never overflow u32 (bug #356); values
    /// beyond maxInt(u32) saturate instead of panicking or wrapping.
    fn parseDigitRunSaturating(s: []const u8) ?u32 {
        var val: u32 = 0;
        var has_val = false;
        for (s) |c| {
            if (!std.ascii.isDigit(c)) break;
            has_val = true;
            const digit: u32 = c - '0';
            if (val > (std.math.maxInt(u32) - digit) / 10) return std.math.maxInt(u32);
            val = val * 10 + digit;
        }
        return if (has_val) val else null;
    }

    /// Any sixel dimension above this is garbage from a hostile/broken
    /// producer; real images never approach it. Clamping keeps downstream
    /// cell math well inside u32 (bug #356).
    const MAX_SIXEL_DIM: u32 = 65535;

    /// Parse sixel pixel dimensions and hand off to Screen.
    fn dispatchDcsSixel(self: *InputParser) !void {
        defer self.toGround();
        if (!self.dcs_is_sixel) return;
        self.dcs_is_sixel = false;

        // Append the ST terminator so the outer terminal can parse it.
        try self.dcs_buf.appendSlice(self.screen.allocator, "\x1b\\");

        // Bug #298 diagnostic: log what triggered the sixel path so a false
        // positive from a non-sixel DCS (e.g. opencode) can be identified.
        const preview_len = @min(self.dcs_buf.items.len, 40);
        std.log.debug("sixel DCS captured: len={d} bytes, preview={s}", .{ self.dcs_buf.items.len, self.dcs_buf.items[0..preview_len] });

        var px_width: u32 = 0;
        var px_height: u32 = 0;

        // Try to parse raster attributes command if present: " Pan ; Pad ; Ph ; Pv
        // The dcs_buf contains "\x1bPq" (len 3) followed by payload.
        if (std.mem.indexOfScalar(u8, self.dcs_buf.items[3..], '"')) |quote_idx_offset| {
            const quote_idx = 3 + quote_idx_offset;
            var it = std.mem.splitScalar(u8, self.dcs_buf.items[quote_idx + 1 ..], ';');
            _ = it.next(); // skip Pan
            _ = it.next(); // skip Pad
            if (it.next()) |ph_str| {
                px_width = parseDigitRunSaturating(ph_str) orelse 0;
                px_width = @min(px_width, MAX_SIXEL_DIM);
            }
            if (it.next()) |pv_str| {
                px_height = parseDigitRunSaturating(pv_str) orelse 0;
                px_height = @min(px_height, MAX_SIXEL_DIM);
            }
        }

        // Fallback to band estimation if raster height was not found or 0
        if (px_height == 0) {
            var bands: u32 = 1;
            for (self.dcs_buf.items) |b| {
                if (b == '-') bands += 1;
            }
            px_height = @min(bands *| 6, MAX_SIXEL_DIM);
        }

        // Transfer buffer ownership to Screen (bug #542).
        const owned = try self.dcs_buf.toOwnedSlice(self.screen.allocator);
        self.dcs_buf = .empty;
        try self.screen.addSixelImage(owned, px_width, px_height);
    }

    fn advanceSosPmApc(self: *InputParser, byte: u8) void {
        switch (byte) {
            0x1B => {
                self.state = .sos_pm_apc_esc;
            },
            0x9C => {
                self.toGround();
            },
            else => {},
        }
    }

    fn advanceSosPmApcEsc(self: *InputParser, byte: u8) void {
        if (byte == '\\') {
            self.toGround();
        } else if (byte == 0x1B) {
            // stay pending so ESC ESC \\ terminates (bug #549)
        } else {
            self.state = .sos_pm_apc_string;
        }
    }

    fn dispatchCsi(self: *InputParser, final: u8) Error!void {
        defer self.toGround();
        const p = self.paramDefault(0, 1);

        switch (final) {
            '@' => {
                const n = self.paramDefault(0, 1);
                self.screen.insertChars(n);
            },
            'b' => {
                const count = self.paramDefault(0, 1);
                try self.screen.repeatLastChar(count);
            },
            'A' => self.screen.cursorUp(p),
            'B' => self.screen.cursorDown(p),
            'C' => self.screen.cursorForward(p),
            'D' => self.screen.cursorBack(p),
            'E' => {
                const n = self.paramDefault(0, 1);
                self.screen.cursorDown(n);
                self.screen.cursor.x = 0;
            },
            'F' => {
                const n = self.paramDefault(0, 1);
                self.screen.cursorUp(n);
                self.screen.cursor.x = 0;
            },
            'G', '`' => {
                const x = (self.paramDefault(0, 1) -| 1);
                self.screen.cursorColumn(x);
            },
            'H', 'f' => {
                const row = (self.paramDefault(0, 1) -| 1);
                const col = (self.paramDefault(1, 1) -| 1);
                self.screen.cursorPosition(col, row);
            },
            'J' => {
                // Out-of-range modes are ignored, not masked (bug #595):
                // CSI 258 J must not alias to mode 2 (erase display).
                const ed_mode = self.param(0);
                if (ed_mode <= 3) self.screen.eraseDisplay(@intCast(ed_mode));
            },
            'K' => {
                const el_mode = self.param(0);
                if (el_mode <= 3) self.screen.eraseLine(@intCast(el_mode));
            },
            'L' => {
                const n = self.paramDefault(0, 1);
                try self.screen.insertLines(n);
            },
            'M' => {
                const n = self.paramDefault(0, 1);
                try self.screen.deleteLines(n);
            },
            'P' => {
                const n = self.paramDefault(0, 1);
                self.screen.deleteChars(n);
            },
            'Z' => {
                const count = @min(self.paramDefault(0, 1), 1000);
                var i: u32 = 0;
                while (i < count) : (i += 1) {
                    if (self.screen.cursor.x > 0) {
                        const ts = self.screen.tab_stop;
                        // bug #526: guard the modulo the same way the TAB path
                        // does (bug #463). tab_stop is never zero in production
                        // today, but the two handlers of the same concept must
                        // agree that it can be.
                        if (ts == 0) break;
                        const remainder = self.screen.cursor.x % ts;
                        if (remainder > 0) {
                            self.screen.cursor.x -= remainder;
                        } else if (self.screen.cursor.x >= ts) {
                            self.screen.cursor.x -= ts;
                        } else {
                            self.screen.cursor.x = 0;
                        }
                    } else if (self.screen.cursor.y > 0 and self.screen.grid.getLine(self.screen.cursor.y - 1).wrapped) {
                        self.screen.cursor.y -= 1;
                        self.screen.cursor.x = self.screen.grid.width -| 1;
                    } else {
                        break;
                    }
                }
                self.screen.dirty = true;
            },
            'S' => {
                if (self.intermediate == '?') {
                    // XTSMGRAPHICS — graphics attribute query.
                    // CSI ? Ps1 ; Ps2 S
                    //   Ps1=1 = number of colour registers
                    //   Ps1=2 = sixel geometry
                    // We report sixel as supported with no size limit (0;0).
                    const ps1 = self.param(0);
                    // Only claim support for capabilities we actually have:
                    // Ps1=1 (colour registers) and Ps1=2 (sixel geometry).
                    // Replying "supported" for unknown probes caused apps to
                    // rely on features szn lacks (bug #388).
                    if (ps1 != 1 and ps1 != 2) return;
                    if (self.pty) |pty| {
                        var buf: [64]u8 = undefined;
                        const rep = std.fmt.bufPrint(&buf, "\x1b[?{d};0;0S", .{ps1}) catch {
                            std.log.warn("XTSMGRAPHICS response buffer too small for ps1={d}", .{ps1});
                            return;
                        };
                        pty.writeInput(rep) catch |err| {
                            std.log.warn("XTSMGRAPHICS writeInput error: {any}", .{err});
                        };
                    }
                } else {
                    const n = self.paramDefault(0, 1);
                    try self.screen.scrollUp(n);
                }
            },
            'T' => {
                const n = self.paramDefault(0, 1);
                try self.screen.scrollDown(n);
            },
            'X' => {
                const n = self.paramDefault(0, 1);
                self.screen.eraseChars(n);
            },
            'd' => {
                const y = (self.paramDefault(0, 1) -| 1);
                self.screen.cursorLine(y);
            },
            'e' => {
                const n = self.paramDefault(0, 1);
                self.screen.cursorDown(n);
            },
            'h' => {
                if (self.intermediate == '?') {
                    try self.dispatchDecset(true);
                } else {
                    try self.dispatchAnsiMode(true);
                }
            },
            'l' => {
                if (self.intermediate == '?') {
                    try self.dispatchDecset(false);
                } else {
                    try self.dispatchAnsiMode(false);
                }
            },
            'm' => {
                if (self.intermediate == 0) {
                    if (self.param_count == 0) {
                        self.screen.setSgr(&.{}, &.{});
                    } else {
                        self.screen.setSgr(self.params[0..self.param_count], self.sub_params[0..self.param_count]);
                    }
                } else if (self.intermediate == '>') {
                    const sub_mode = self.param(0);
                    if (sub_mode == 4) {
                        if (self.param_count >= 2) {
                            // modifyOtherKeys level is a small mode number;
                            // never truncate wire data into it (bug #355).
                            self.screen.extkeys = @truncate(self.params[1]);
                        } else {
                            self.screen.extkeys = 0;
                        }
                    }
                }
            },
            'r' => {
                if (self.intermediate == 0) {
                    const top = (self.paramDefault(0, 1) -| 1);
                    const bottom = (self.paramDefault(1, self.screen.grid.height) -| 1);
                    self.screen.setScrollRegion(top, bottom);
                }
            },
            'n' => {
                const n = self.param(0);
                if (n == 5) {
                    if (self.pty) |pty| {
                        pty.writeInput("\x1b[0n") catch |err| {
                            std.log.warn("DSR status writeInput error: {any}", .{err});
                        };
                    }
                } else if (n == 6) {
                    if (self.pty) |pty| {
                        var rep_buf: [64]u8 = undefined;
                        const rep = std.fmt.bufPrint(&rep_buf, "\x1b[{d};{d}R", .{ self.screen.cursor.y + 1, self.screen.cursor.x + 1 }) catch {
                            std.log.warn("DSR response buffer too small for cursor position", .{});
                            return;
                        };
                        std.log.debug("DSR response sent to pane: {s}", .{rep});
                        pty.writeInput(rep) catch |err| {
                            std.log.warn("DSR writeInput error: {any}", .{err});
                        };
                    }
                }
            },
            'c' => {
                // Device Attributes.
                // CSI c    (intermediate == 0) → Primary DA (DA1)
                //   Respond: VT300-class + sixel (4) + colour text (22)
                //   ESC [ ? 63 ; 4 ; 22 c
                //   This is the same response tmux hard-codes.
                // CSI > c  (intermediate == '>') → Secondary DA (DA2)
                //   Respond: type=0 (VT100), firmware=10, ROM cartridge=0
                //   ESC [ > 0 ; 10 ; 0 c
                if (self.pty) |pty| {
                    const rep: []const u8 = if (self.intermediate == '>')
                        "\x1b[>0;10;0c"
                    else
                        "\x1b[?63;4;22c";
                    std.log.debug("DA response sent to pane: {s}", .{rep});
                    pty.writeInput(rep) catch |err| {
                        std.log.warn("DA response writeInput error: {any}", .{err});
                    };
                }
            },
            's' => {
                if (self.intermediate == 0) {
                    self.screen.saveCursor();
                }
            },
            'u' => {
                if (self.intermediate == 0) {
                    self.screen.restoreCursor();
                } else if (self.intermediate == '=') {
                    const flags = self.param(0);
                    const mode = if (self.param_count >= 2) self.params[1] else 1;
                    switch (mode) {
                        1 => {
                            self.screen.kitty_kbd_flags = flags;
                        },
                        2 => {
                            if (self.screen.kitty_kbd_stack_len < self.screen.kitty_kbd_stack.len) {
                                self.screen.kitty_kbd_stack[self.screen.kitty_kbd_stack_len] = self.screen.kitty_kbd_flags;
                                self.screen.kitty_kbd_stack_len += 1;
                            }
                            self.screen.kitty_kbd_flags = flags;
                        },
                        3 => {
                            const count = if (self.param_count >= 1) self.params[0] else 1;
                            var pop_count: u32 = 0;
                            while (pop_count < count and self.screen.kitty_kbd_stack_len > 0) : (pop_count += 1) {
                                self.screen.kitty_kbd_stack_len -= 1;
                                self.screen.kitty_kbd_flags = self.screen.kitty_kbd_stack[self.screen.kitty_kbd_stack_len];
                            }
                        },
                        else => {},
                    }
                } else if (self.intermediate == '?') {
                    if (self.pty) |pty| {
                        var rep_buf: [64]u8 = undefined;
                        const rep = std.fmt.bufPrint(&rep_buf, "\x1b[?{d}u", .{self.screen.kitty_kbd_flags}) catch return;
                        std.log.debug("kitty keyboard query response sent to pane: {s}", .{rep});
                        pty.writeInput(rep) catch |err| {
                            std.log.warn("CSI ? u writeInput error: {any}", .{err});
                        };
                    }
                }
            },
            'p' => {
                if (self.intermediate == '$') {
                    const mode = self.param(0);
                    var status: u8 = 0;
                    if (self.private_marker == '?') {
                        status = switch (mode) {
                            1 => if (self.screen.mode.keypad) @as(u8, 1) else @as(u8, 2),
                            6 => if (self.screen.mode.origin) @as(u8, 1) else @as(u8, 2),
                            7 => if (self.screen.mode.line_wrap) @as(u8, 1) else @as(u8, 2),
                            25 => if (self.screen.mode.cursor) @as(u8, 1) else @as(u8, 2),
                            1000 => if (self.screen.mode.mouse_standard) @as(u8, 1) else @as(u8, 2),
                            1002 => if (self.screen.mode.mouse_button) @as(u8, 1) else @as(u8, 2),
                            1003 => if (self.screen.mode.mouse_any) @as(u8, 1) else @as(u8, 2),
                            1004 => if (self.screen.mode.focus) @as(u8, 1) else @as(u8, 2),
                            1006 => if (self.screen.mode.mouse_sgr) @as(u8, 1) else @as(u8, 2),
                            1049 => if (self.screen.mode.alt_screen) @as(u8, 1) else @as(u8, 2),
                            2004 => if (self.screen.mode.paste) @as(u8, 1) else @as(u8, 2),
                            2026 => if (self.screen.mode.sync) @as(u8, 1) else @as(u8, 2),
                            else => @as(u8, 0), // Not recognized
                        };
                        if (self.pty) |pty| {
                            var rep_buf: [64]u8 = undefined;
                            const rep = std.fmt.bufPrint(&rep_buf, "\x1b[?{d};{d}$y", .{ mode, status }) catch return;
                            std.log.debug("DECRQM private response sent to pane: mode={d} status={d}", .{ mode, status });
                            pty.writeInput(rep) catch |err| {
                                std.log.warn("DECRQM private response writeInput error: {any}", .{err});
                            };
                        }
                    } else {
                        status = switch (mode) {
                            4 => if (self.screen.mode.insert) @as(u8, 1) else @as(u8, 2),
                            else => @as(u8, 0), // Not recognized
                        };
                        if (self.pty) |pty| {
                            var rep_buf: [64]u8 = undefined;
                            const rep = std.fmt.bufPrint(&rep_buf, "\x1b[{d};{d}$y", .{ mode, status }) catch return;
                            pty.writeInput(rep) catch |err| {
                                std.log.warn("DECRQM ANSI response writeInput error: {any}", .{err});
                            };
                        }
                    }
                }
            },
            else => {},
        }
    }

    fn dispatchDecset(self: *InputParser, enable: bool) Error!void {
        var i: u32 = 0;
        while (i < self.param_count) : (i += 1) {
            switch (self.params[i]) {
                1 => self.screen.mode.keypad = enable,
                6 => self.screen.setOriginMode(enable), // DECOM (bug #523)
                7 => self.screen.mode.line_wrap = enable,
                12 => {}, // cursor blink — not implemented
                25 => self.screen.mode.cursor = enable,
                1000 => self.screen.mode.mouse_standard = enable,
                1002 => self.screen.mode.mouse_button = enable,
                1003 => self.screen.mode.mouse_any = enable,
                1004 => self.screen.mode.focus = enable,
                1006 => self.screen.mode.mouse_sgr = enable,
                1049 => {
                    try self.screen.useAltScreen(enable);
                },
                2004 => self.screen.mode.paste = enable,
                2026 => self.screen.mode.sync = enable,
                else => {},
            }
        }
    }

    fn dispatchAnsiMode(self: *InputParser, enable: bool) Error!void {
        var i: u32 = 0;
        while (i < self.param_count) : (i += 1) {
            switch (self.params[i]) {
                4 => self.screen.mode.insert = enable,
                else => {},
            }
        }
    }

    fn dispatchOsc(self: *InputParser, terminated_by_bel: bool) void {
        const is_rename = self.osc_is_rename;
        self.osc_is_rename = false;
        defer {
            if (self.osc_buf.capacity > 64 * 1024) {
                self.osc_buf.deinit(self.screen.allocator);
                self.osc_buf = .empty;
            } else {
                self.osc_buf.clearRetainingCapacity();
            }
        }
        if (is_rename) {
            if (self.rename_cb) |cb| {
                cb(self.rename_ctx, self.osc_buf.items);
            } else if (self.title_cb) |cb| {
                cb(self.title_ctx, self.osc_buf.items);
            }
            return;
        }
        const osc_len = self.osc_buf.items.len;
        // Find first semicolon to separate command
        var cmd_end: u32 = 0;
        while (cmd_end < osc_len and self.osc_buf.items[cmd_end] != ';') : (cmd_end += 1) {}
        const cmd_str = self.osc_buf.items[0..cmd_end];
        const cmd = std.fmt.parseInt(u32, cmd_str, 10) catch {
            return;
        };
        const data_start = if (cmd_end < osc_len) cmd_end + 1 else cmd_end;
        const data = self.osc_buf.items[data_start..osc_len];

        switch (cmd) {
            0, 2 => {
                if (self.title_cb) |cb| {
                    cb(self.title_ctx, data);
                }
            },
            10, 11 => {
                // OSC 10 (foreground) / OSC 11 (background) colour query:
                // reply with 16-bit X11 RGB channels using the matching
                // terminator (BEL vs ST), or stay silent when unknown (#580).
                if (!std.mem.eql(u8, data, "?")) return;
                const pty = self.pty orelse return;
                const cb = self.osc_colour_cb orelse return;
                const kind: OscColourKind = if (cmd == 10) .fg else .bg;
                const rgb = cb(self.osc_colour_ctx, kind) orelse return;
                const end: []const u8 = if (terminated_by_bel) "\x07" else "\x1b\\";
                var rep_buf: [64]u8 = undefined;
                const rep = std.fmt.bufPrint(
                    &rep_buf,
                    "\x1b]{d};rgb:{x:0>2}{x:0>2}/{x:0>2}{x:0>2}/{x:0>2}{x:0>2}{s}",
                    .{ cmd, rgb[0], rgb[0], rgb[1], rgb[1], rgb[2], rgb[2], end },
                ) catch return;
                std.log.debug("OSC {d} colour response sent to pane: {s}", .{ cmd, rep });
                pty.writeInput(rep) catch |err| {
                    std.log.warn("OSC {d} response writeInput error: {any}", .{ cmd, err });
                };
            },
            52 => {
                // Set clipboard: 52;Pc;data
                var semicolon: u32 = 0;
                while (semicolon < data.len and data[semicolon] != ';') : (semicolon += 1) {}
                if (semicolon < data.len) {
                    const target = data[0..semicolon];
                    const base64 = data[semicolon + 1 ..];
                    if (self.clipboard_cb) |cb| {
                        cb(self.clipboard_ctx, target, base64);
                    }
                }
            },
            8 => {
                // OSC 8 hyperlinks: 8;params;URI. Split only at the FIRST
                // semicolon — URIs may legitimately contain more of them.
                const sep = std.mem.indexOfScalar(u8, data, ';') orelse return;
                const params = data[0..sep];
                const uri = data[sep + 1 ..];
                const id = self.screen.hyperlinks.put(uri, params) catch |err| {
                    std.log.warn("OSC 8 hyperlink dropped: {any}", .{err});
                    return;
                };
                self.screen.setActiveLink(id);
                self.screen.dirty = true;
            },
            else => {},
        }
    }

    /// Batch feed: fast-forwards runs of printable ASCII straight to the
    /// screen in one loop, delegating control bytes and UTF-8 sequences to
    /// the byte-at-a-time state machine. A 4096-byte read of ordinary text
    /// now costs one run walk instead of 4096 state dispatches (bug #478).
    pub fn advanceBatch(self: *InputParser, bytes: []const u8) Error!void {
        var i: usize = 0;
        while (i < bytes.len) {
            if (self.state == .ground and self.utf8_expected == 0) {
                var end = i;
                while (end < bytes.len and bytes[end] >= 0x20 and bytes[end] <= 0x7E) : (end += 1) {}
                if (end > i) {
                    try self.screen.writeStr(bytes[i..end]);
                    i = end;
                    continue;
                }
            }
            try self.advance(bytes[i]);
            i += 1;
        }
    }

    pub fn feed(self: *InputParser, bytes: []const u8) Error!void {
        try self.advanceBatch(bytes);
    }
};

test "ground printable chars" {
    var screen: Screen = undefined;
    try screen.init(testing.allocator, 10, 3);
    defer screen.deinit();
    var parser = InputParser.init(&screen);
    try parser.feed("Hello");
    try testing.expectEqual(@as(u21, 'H'), screen.grid.getCell(0, 0).char);
    try testing.expectEqual(@as(u21, 'e'), screen.grid.getCell(1, 0).char);
    try testing.expectEqual(@as(u21, 'l'), screen.grid.getCell(2, 0).char);
    try testing.expectEqual(@as(u21, 'l'), screen.grid.getCell(3, 0).char);
    try testing.expectEqual(@as(u21, 'o'), screen.grid.getCell(4, 0).char);
    try testing.expectEqual(@as(u32, 5), screen.cursor.x);
}

test "CSI b REP repeat last char" {
    var screen: Screen = undefined;
    try screen.init(testing.allocator, 10, 3);
    defer screen.deinit();
    var parser = InputParser.init(&screen);
    try parser.feed("A\x1b[3b");
    try testing.expectEqual(@as(u21, 'A'), screen.grid.getCell(0, 0).char);
    try testing.expectEqual(@as(u21, 'A'), screen.grid.getCell(1, 0).char);
    try testing.expectEqual(@as(u21, 'A'), screen.grid.getCell(2, 0).char);
    try testing.expectEqual(@as(u21, 'A'), screen.grid.getCell(3, 0).char);
    try testing.expectEqual(@as(u32, 4), screen.cursor.x);
}

test "newline via parser" {
    var screen: Screen = undefined;
    try screen.init(testing.allocator, 10, 3);
    defer screen.deinit();
    var parser = InputParser.init(&screen);
    // LF moves down only; cursor X is preserved.  'c' follows after 'b' on
    // the next row — i.e., at (2, 1), not (0, 1).
    try parser.feed("ab\nc");
    try testing.expectEqual(@as(u21, 'a'), screen.grid.getCell(0, 0).char);
    try testing.expectEqual(@as(u21, 'b'), screen.grid.getCell(1, 0).char);
    try testing.expectEqual(@as(u21, 'c'), screen.grid.getCell(2, 1).char);
}

test "carriage return" {
    var screen: Screen = undefined;
    try screen.init(testing.allocator, 10, 3);
    defer screen.deinit();
    var parser = InputParser.init(&screen);
    try parser.feed("abcdefg\rX");
    try testing.expectEqual(@as(u21, 'X'), screen.grid.getCell(0, 0).char);
}

test "tab character" {
    var screen: Screen = undefined;
    try screen.init(testing.allocator, 80, 24);
    defer screen.deinit();
    var parser = InputParser.init(&screen);
    try parser.feed("\t");
    try testing.expectEqual(@as(u32, 8), screen.cursor.x);
}

test "NEL (0x85) resets the column before moving down — bug #524" {
    var screen: Screen = undefined;
    try screen.init(testing.allocator, 10, 3);
    defer screen.deinit();
    var parser = InputParser.init(&screen);

    try parser.feed("abc");
    try testing.expectEqual(@as(u32, 3), screen.cursor.x);

    // ECMA-48 defines NEL as CR + LF: column 0 of the next line.
    try parser.feed("\x85");
    try testing.expectEqual(@as(u32, 0), screen.cursor.x);
    try testing.expectEqual(@as(u32, 1), screen.cursor.y);

    // IND (0x84) still preserves the column.
    try parser.feed("xy");
    try parser.feed("\x84");
    try testing.expectEqual(@as(u32, 2), screen.cursor.x);
    try testing.expectEqual(@as(u32, 2), screen.cursor.y);
}

test "ED/EL out-of-range parameters are ignored, not masked — bug #595" {
    var screen: Screen = undefined;
    try screen.init(testing.allocator, 10, 3);
    defer screen.deinit();
    var parser = InputParser.init(&screen);

    // Grid is 10 wide: screen is exactly "hello worl" (10 cells).
    try parser.feed("hello worl");
    // 258 & 0xFF == 2 would erase the whole display; 256 & 0xFF == 0 would
    // erase from the cursor. Both must be no-ops now (cursor parked at 0
    // so a masked 0K WOULD erase — the earlier assertion was vacuous).
    try parser.feed("\x1b[1G"); // column 1 (cursor x = 0)
    try parser.feed("\x1b[258J");
    try testing.expectEqual(@as(u21, 'h'), screen.grid.getCell(0, 0).char);
    try parser.feed("\x1b[256K");
    try testing.expectEqual(@as(u21, 'h'), screen.grid.getCell(0, 0).char);
    try testing.expectEqual(@as(u21, 'w'), screen.grid.getCell(6, 0).char);
    // In-range modes still work: 0K erases from cursor, 2J erases all.
    try parser.feed("\x1b[0K");
    try testing.expectEqual(@as(u21, 0), screen.grid.getCell(6, 0).char);
    try parser.feed("\x1b[2J");
    try testing.expectEqual(@as(u21, 0), screen.grid.getCell(0, 0).char);
}

test "VT and FF act as LF — bug #594" {
    var screen: Screen = undefined;
    try screen.init(testing.allocator, 10, 3);
    defer screen.deinit();
    var parser = InputParser.init(&screen);

    // LF/VT/FF index down keeping the column (no implicit CR, as in tmux
    // without MODE_CRLF): a(0,0), b(1,1), c(2,2).
    try parser.feed("a\x0bb\x0cc");
    try testing.expectEqual(@as(u21, 'a'), screen.grid.getCell(0, 0).char);
    try testing.expectEqual(@as(u21, 'b'), screen.grid.getCell(1, 1).char);
    try testing.expectEqual(@as(u21, 'c'), screen.grid.getCell(2, 2).char);
}

test "stray C1 bytes are ignored, not escape introducers — bug #592" {
    var screen: Screen = undefined;
    try screen.init(testing.allocator, 10, 3);
    defer screen.deinit();
    var parser = InputParser.init(&screen);

    try parser.feed("ab");
    // PAD (0x80) followed by 'c' must NOT dispatch ESC c (RIS), and the
    // 'c' must print normally.
    try parser.feed("\x80");
    try testing.expectEqual(.ground, parser.state);
    try parser.feed("c");
    try testing.expectEqual(@as(u21, 'a'), screen.grid.getCell(0, 0).char);
    try testing.expectEqual(@as(u21, 'b'), screen.grid.getCell(1, 0).char);
    try testing.expectEqual(@as(u21, 'c'), screen.grid.getCell(2, 0).char);
}

test "CBT (CSI Z) survives a zero tab_stop — bug #526" {
    var screen: Screen = undefined;
    try screen.init(testing.allocator, 20, 3);
    defer screen.deinit();
    var parser = InputParser.init(&screen);

    try parser.feed("abc");
    // tab_stop is only ever zeroed by tests today, but the guard must hold:
    // the TAB path gained one for bug #463 and CBT must agree.
    screen.tab_stop = 0;
    try parser.feed("\x1b[1Z");
    try testing.expectEqual(@as(u32, 3), screen.cursor.x);
}

test "DECSET/DECRST 6 toggles origin mode — bug #523" {
    var screen: Screen = undefined;
    try screen.init(testing.allocator, 20, 5);
    defer screen.deinit();
    var parser = InputParser.init(&screen);

    try parser.feed("\x1b[2;4r"); // scroll region = rows 1..3 (0-based)
    try parser.feed("\x1b[?6h"); // DECOM on
    try testing.expect(screen.mode.origin);
    // Origin mode homes the cursor to the region's top-left.
    try testing.expectEqual(@as(u32, 0), screen.cursor.x);
    try testing.expectEqual(@as(u32, 1), screen.cursor.y);

    try parser.feed("\x1b[?6l"); // DECOM off
    try testing.expect(!screen.mode.origin);
    try testing.expectEqual(@as(u32, 0), screen.cursor.y);
}

test "origin-mode CUP with a saturated row clamps instead of overflowing — bug #525" {
    var screen: Screen = undefined;
    try screen.init(testing.allocator, 20, 5);
    defer screen.deinit();
    var parser = InputParser.init(&screen);

    try parser.feed("\x1b[2;4r");
    try parser.feed("\x1b[?6h");
    // The row parameter saturates at maxInt(u32)-1, so `row + region_top`
    // would trap in Debug/ReleaseSafe without the saturating add.
    try parser.feed("\x1b[4294967295;1H");
    try testing.expect(screen.cursor.y <= 3);
}

test "CUU cursor up" {
    var screen: Screen = undefined;
    try screen.init(testing.allocator, 80, 24);
    defer screen.deinit();
    screen.cursor.y = 5;
    var parser = InputParser.init(&screen);
    try parser.feed("\x1b[2A");
    try testing.expectEqual(@as(u32, 3), screen.cursor.y);
}

test "CUD cursor down" {
    var screen: Screen = undefined;
    try screen.init(testing.allocator, 80, 24);
    defer screen.deinit();
    screen.cursor.y = 5;
    var parser = InputParser.init(&screen);
    try parser.feed("\x1b[3B");
    try testing.expectEqual(@as(u32, 8), screen.cursor.y);
}

test "CUF cursor forward" {
    var screen: Screen = undefined;
    try screen.init(testing.allocator, 80, 24);
    defer screen.deinit();
    var parser = InputParser.init(&screen);
    try parser.feed("\x1b[5C");
    try testing.expectEqual(@as(u32, 5), screen.cursor.x);
}

test "CUB cursor back" {
    var screen: Screen = undefined;
    try screen.init(testing.allocator, 80, 24);
    defer screen.deinit();
    screen.cursor.x = 10;
    var parser = InputParser.init(&screen);
    try parser.feed("\x1b[4D");
    try testing.expectEqual(@as(u32, 6), screen.cursor.x);
}

test "CUP cursor position" {
    var screen: Screen = undefined;
    try screen.init(testing.allocator, 80, 24);
    defer screen.deinit();
    var parser = InputParser.init(&screen);
    try parser.feed("\x1b[5;10H");
    try testing.expectEqual(@as(u32, 9), screen.cursor.x);
    try testing.expectEqual(@as(u32, 4), screen.cursor.y);
}

test "CHA cursor horizontal absolute" {
    var screen: Screen = undefined;
    try screen.init(testing.allocator, 80, 24);
    defer screen.deinit();
    var parser = InputParser.init(&screen);
    try parser.feed("\x1b[20G");
    try testing.expectEqual(@as(u32, 19), screen.cursor.x);
}

test "VPA vertical position absolute" {
    var screen: Screen = undefined;
    try screen.init(testing.allocator, 80, 24);
    defer screen.deinit();
    var parser = InputParser.init(&screen);
    try parser.feed("\x1b[15d");
    try testing.expectEqual(@as(u32, 14), screen.cursor.y);
}

test "HVP horizontal vertical position" {
    var screen: Screen = undefined;
    try screen.init(testing.allocator, 80, 24);
    defer screen.deinit();
    var parser = InputParser.init(&screen);
    try parser.feed("\x1b[3;7f");
    try testing.expectEqual(@as(u32, 6), screen.cursor.x);
    try testing.expectEqual(@as(u32, 2), screen.cursor.y);
}

test "EL erase line" {
    var screen: Screen = undefined;
    try screen.init(testing.allocator, 10, 3);
    defer screen.deinit();
    var parser = InputParser.init(&screen);
    try parser.feed("ABCDE");
    screen.cursor.x = 2;
    try parser.feed("\x1b[K");
    try testing.expectEqual(@as(u21, 'A'), screen.grid.getCell(0, 0).char);
    try testing.expectEqual(@as(u21, 'B'), screen.grid.getCell(1, 0).char);
    try testing.expectEqual(@as(u21, 0), screen.grid.getCell(2, 0).char);
}

test "ED erase display" {
    var screen: Screen = undefined;
    try screen.init(testing.allocator, 10, 3);
    defer screen.deinit();
    var parser = InputParser.init(&screen);
    try parser.feed("ABCDE\n12345");
    screen.cursor.x = 0;
    screen.cursor.y = 0;
    try parser.feed("\x1b[J");
    try testing.expectEqual(@as(u21, 0), screen.grid.getCell(0, 0).char);
}

test "IL insert lines" {
    var screen: Screen = undefined;
    try screen.init(testing.allocator, 10, 5);
    defer screen.deinit();
    var parser = InputParser.init(&screen);
    try screen.writeStr("line1\r\nline2\r\nline3");
    screen.cursor.y = 1;
    try parser.feed("\x1b[2L");
    try testing.expectEqual(@as(u21, 0), screen.grid.getCell(0, 1).char);
    try testing.expectEqual(@as(u21, 0), screen.grid.getCell(0, 2).char);
    try testing.expectEqual(@as(u21, 'l'), screen.grid.getCell(0, 3).char);
}

test "DL delete lines" {
    var screen: Screen = undefined;
    try screen.init(testing.allocator, 10, 5);
    defer screen.deinit();
    var parser = InputParser.init(&screen);
    try screen.writeStr("line1\r\nline2\r\nline3");
    screen.cursor.y = 1;
    try parser.feed("\x1b[M");
    try testing.expectEqual(@as(u21, 0), screen.grid.getCell(0, 4).char);
    try testing.expectEqual(@as(u21, 'l'), screen.grid.getCell(0, 1).char);
}

test "DCH delete chars" {
    var screen: Screen = undefined;
    try screen.init(testing.allocator, 10, 3);
    defer screen.deinit();
    var parser = InputParser.init(&screen);
    try screen.writeStr("ABCDE");
    screen.cursor.x = 2;
    try parser.feed("\x1b[P");
    try testing.expectEqual(@as(u21, 'A'), screen.grid.getCell(0, 0).char);
    try testing.expectEqual(@as(u21, 'B'), screen.grid.getCell(1, 0).char);
    try testing.expectEqual(@as(u21, 'D'), screen.grid.getCell(2, 0).char);
    try testing.expectEqual(@as(u21, 'E'), screen.grid.getCell(3, 0).char);
}

test "ICH insert chars" {
    var screen: Screen = undefined;
    try screen.init(testing.allocator, 10, 3);
    defer screen.deinit();
    var parser = InputParser.init(&screen);
    try screen.writeStr("ABDE");
    screen.cursor.x = 2;
    try parser.feed("\x1b[@");
    try testing.expectEqual(@as(u21, 'A'), screen.grid.getCell(0, 0).char);
    try testing.expectEqual(@as(u21, 'B'), screen.grid.getCell(1, 0).char);
    try testing.expectEqual(@as(u21, 0), screen.grid.getCell(2, 0).char);
    try testing.expectEqual(@as(u21, 'D'), screen.grid.getCell(3, 0).char);
}

test "SU scroll up" {
    var screen: Screen = undefined;
    try screen.init(testing.allocator, 10, 5);
    defer screen.deinit();
    var parser = InputParser.init(&screen);
    try screen.writeStr("line1\r\nline2\r\nline3\r\nline4");
    try parser.feed("\x1b[S");
    try testing.expectEqual(@as(u21, 'l'), screen.grid.getCell(0, 0).char);
}

test "SD scroll down" {
    var screen: Screen = undefined;
    try screen.init(testing.allocator, 10, 5);
    defer screen.deinit();
    var parser = InputParser.init(&screen);
    try screen.writeStr("line1\nline2\nline3");
    try parser.feed("\x1b[T");
    // SD moves content down: line1 moves from line 0 to line 1, line 0 is cleared
    try testing.expectEqual(@as(u21, 0), screen.grid.getCell(0, 0).char);
    try testing.expectEqual(@as(u21, 'l'), screen.grid.getCell(0, 1).char);
}

test "DECSC DECRC save restore cursor" {
    var screen: Screen = undefined;
    try screen.init(testing.allocator, 80, 24);
    defer screen.deinit();
    var parser = InputParser.init(&screen);
    try parser.feed("\x1b[5;10H");
    try testing.expectEqual(@as(u32, 9), screen.cursor.x);
    try testing.expectEqual(@as(u32, 4), screen.cursor.y);

    try parser.feed("\x1b7");
    try parser.feed("\x1b[3;5H");
    try testing.expectEqual(@as(u32, 4), screen.cursor.x);
    try testing.expectEqual(@as(u32, 2), screen.cursor.y);

    try parser.feed("\x1b8");
    try testing.expectEqual(@as(u32, 9), screen.cursor.x);
    try testing.expectEqual(@as(u32, 4), screen.cursor.y);
}

test "CSI s and CSI u save restore cursor" {
    var screen: Screen = undefined;
    try screen.init(testing.allocator, 80, 24);
    defer screen.deinit();
    var parser = InputParser.init(&screen);
    try parser.feed("\x1b[5;10H");
    try testing.expectEqual(@as(u32, 9), screen.cursor.x);
    try testing.expectEqual(@as(u32, 4), screen.cursor.y);

    try parser.feed("\x1b[s");
    try parser.feed("\x1b[3;5H");
    try testing.expectEqual(@as(u32, 4), screen.cursor.x);
    try testing.expectEqual(@as(u32, 2), screen.cursor.y);

    try parser.feed("\x1b[u");
    try testing.expectEqual(@as(u32, 9), screen.cursor.x);
    try testing.expectEqual(@as(u32, 4), screen.cursor.y);
}

test "IND index" {
    var screen: Screen = undefined;
    try screen.init(testing.allocator, 10, 3);
    defer screen.deinit();
    var parser = InputParser.init(&screen);
    try screen.writeStr("line1\r\nline2");
    screen.cursor.y = 2;
    try parser.feed("\x1bD");
    try testing.expectEqual(@as(u32, 2), screen.cursor.y);
    try testing.expectEqual(@as(u21, 'l'), screen.grid.getCell(0, 0).char);
}

test "RI reverse index" {
    var screen: Screen = undefined;
    try screen.init(testing.allocator, 10, 3);
    defer screen.deinit();
    var parser = InputParser.init(&screen);
    try screen.writeStr("line1\r\nline2");
    screen.cursor.y = 1;
    try parser.feed("\x1bM");
    try testing.expectEqual(@as(u32, 0), screen.cursor.y);
    try testing.expectEqual(@as(u21, 'l'), screen.grid.getCell(0, 0).char);
    try testing.expectEqual(@as(u32, 5), screen.cursor.x);
}

test "RIS reset" {
    var screen: Screen = undefined;
    try screen.init(testing.allocator, 10, 3);
    defer screen.deinit();
    var parser = InputParser.init(&screen);
    try screen.writeStr("hello");
    try parser.feed("\x1bc");
    try testing.expect(screen.grid.isEmpty());
}

test "SGR bold" {
    var screen: Screen = undefined;
    try screen.init(testing.allocator, 10, 3);
    defer screen.deinit();
    var parser = InputParser.init(&screen);
    try parser.feed("\x1b[1mX");
    try testing.expect(screen.grid.getCell(0, 0).attr.bold);
}

test "SGR colours indexed" {
    var screen: Screen = undefined;
    try screen.init(testing.allocator, 10, 3);
    defer screen.deinit();
    var parser = InputParser.init(&screen);
    try parser.feed("\x1b[31;42mA");
    const cell = screen.grid.getCell(0, 0);
    try testing.expectEqual(@as(u8, 1), cell.fg.value);
    try testing.expectEqual(@as(u8, 2), cell.bg.value);
}

test "SGR reset clears attributes" {
    var screen: Screen = undefined;
    try screen.init(testing.allocator, 10, 3);
    defer screen.deinit();
    var parser = InputParser.init(&screen);
    try parser.feed("\x1b[1;31mX\x1b[0mY");
    try testing.expect(screen.grid.getCell(0, 0).attr.bold);
    try testing.expect(!screen.grid.getCell(1, 0).attr.bold);
}

test "DECSTBM set scroll region" {
    var screen: Screen = undefined;
    try screen.init(testing.allocator, 10, 5);
    defer screen.deinit();
    var parser = InputParser.init(&screen);
    try parser.feed("\x1b[2;4r");
    try testing.expectEqual(@as(u32, 1), screen.scroll_region.?[0]);
    try testing.expectEqual(@as(u32, 3), screen.scroll_region.?[1]);

    // Reset via bare CSI r clears scroll region — bug #451
    try parser.feed("\x1b[r");
    try testing.expect(screen.scroll_region == null);

    // Full-screen CSI 1;5r also clears scroll region
    try parser.feed("\x1b[2;4r");
    try testing.expect(screen.scroll_region != null);
    try parser.feed("\x1b[1;5r");
    try testing.expect(screen.scroll_region == null);
}

test "ECH erase chars" {
    var screen: Screen = undefined;
    try screen.init(testing.allocator, 10, 3);
    defer screen.deinit();
    var parser = InputParser.init(&screen);
    try screen.writeStr("ABCDE");
    screen.cursor.x = 1;
    try parser.feed("\x1b[2X");
    try testing.expectEqual(@as(u21, 'A'), screen.grid.getCell(0, 0).char);
    try testing.expectEqual(@as(u21, 0), screen.grid.getCell(1, 0).char);
    try testing.expectEqual(@as(u21, 0), screen.grid.getCell(2, 0).char);
    try testing.expectEqual(@as(u21, 'D'), screen.grid.getCell(3, 0).char);
}

test "multiple sequences" {
    var screen: Screen = undefined;
    try screen.init(testing.allocator, 80, 24);
    defer screen.deinit();
    var parser = InputParser.init(&screen);
    try parser.feed("\x1b[31mHello\x1b[32m World\x1b[0m!");
    try testing.expectEqual(@as(u21, 'H'), screen.grid.getCell(0, 0).char);
    try testing.expect(screen.grid.getCell(0, 0).attr.bold == false);
    try testing.expectEqual(@as(u21, '!'), screen.grid.getCell(11, 0).char);
}

test "CNL cursor next line" {
    var screen: Screen = undefined;
    try screen.init(testing.allocator, 80, 24);
    defer screen.deinit();
    screen.cursor.x = 5;
    screen.cursor.y = 3;
    var parser = InputParser.init(&screen);
    try parser.feed("\x1b[2E");
    try testing.expectEqual(@as(u32, 5), screen.cursor.y);
    try testing.expectEqual(@as(u32, 0), screen.cursor.x);
}

test "CPL cursor previous line" {
    var screen: Screen = undefined;
    try screen.init(testing.allocator, 80, 24);
    defer screen.deinit();
    screen.cursor.x = 5;
    screen.cursor.y = 7;
    var parser = InputParser.init(&screen);
    try parser.feed("\x1b[3F");
    try testing.expectEqual(@as(u32, 4), screen.cursor.y);
    try testing.expectEqual(@as(u32, 0), screen.cursor.x);
}

test "default param (1) for cursor movement" {
    var screen: Screen = undefined;
    try screen.init(testing.allocator, 80, 24);
    defer screen.deinit();
    screen.cursor.y = 5;
    var parser = InputParser.init(&screen);
    try parser.feed("\x1b[A");
    try testing.expectEqual(@as(u32, 4), screen.cursor.y);
}

test "CSI param overflow saturates — bug #99" {
    // 12 consecutive digits would overflow u32 with plain multiply+add.
    // With *| and +|, the value should saturate at maxInt(u32).
    var screen: Screen = undefined;
    try screen.init(testing.allocator, 80, 24);
    defer screen.deinit();
    var parser = InputParser.init(&screen);

    // Feed ESC [ 999999999999 A (enough digits to overflow u32)
    try parser.feed("\x1b[999999999999A");
    // param_val saturates at maxInt(u32); CUU cursor up with
    // maxInt(u32) should clamp to screen top.
    try testing.expectEqual(@as(u32, 0), screen.cursor.y);
}

test "VPR vertical position relative" {
    var screen: Screen = undefined;
    try screen.init(testing.allocator, 80, 24);
    defer screen.deinit();
    screen.cursor.y = 3;
    var parser = InputParser.init(&screen);
    try parser.feed("\x1b[4e");
    try testing.expectEqual(@as(u32, 7), screen.cursor.y);
}

test "SGR 256-colour foreground" {
    var screen: Screen = undefined;
    try screen.init(testing.allocator, 10, 3);
    defer screen.deinit();
    var parser = InputParser.init(&screen);
    try parser.feed("\x1b[38;5;42mA");
    const cell = screen.grid.getCell(0, 0);
    try testing.expectEqual(@as(u8, 42), cell.fg.value);
}

test "SGR true colour foreground" {
    var screen: Screen = undefined;
    try screen.init(testing.allocator, 10, 3);
    defer screen.deinit();
    var parser = InputParser.init(&screen);
    try parser.feed("\x1b[38;2;255;128;0mA");
    const cell = screen.grid.getCell(0, 0);
    try testing.expectEqual(@as(u24, 0xFF8000), cell.fg.value);
}

test "osc title ignored no crash" {
    var screen: Screen = undefined;
    try screen.init(testing.allocator, 80, 24);
    defer screen.deinit();
    var parser = InputParser.init(&screen);
    defer parser.deinit();
    try parser.feed("\x1b]0;my title\x07");
    // Just verify no crash and parser returns to ground
    try testing.expectEqual(@as(u8, @intFromEnum(InputParser.State.ground)), @intFromEnum(parser.state));
}

test "stray ESC in OSC aborts string and next sequence still runs — bug #377" {
    var screen: Screen = undefined;
    try screen.init(testing.allocator, 80, 24);
    defer screen.deinit();
    var parser = InputParser.init(&screen);
    defer parser.deinit();

    // Title terminated by a bare ESC (no ST), followed by SGR red.
    // With the bug the '[' was swallowed and "31m" printed as literal text.
    try parser.feed("\x1b]0;broken title\x1b[31mX");

    try testing.expectEqual(@as(u32, 1), screen.cursor.x);
    const cell = screen.grid.getCell(0, 0);
    try testing.expectEqual(@as(u21, 'X'), cell.char);
    try testing.expect(cell.fg == @import("colour.zig").Colour.fromIndexed(1));
}

test "BS backspace moves cursor back" {
    var screen: Screen = undefined;
    try screen.init(testing.allocator, 10, 3);
    defer screen.deinit();
    var parser = InputParser.init(&screen);
    try parser.feed("AB\x08");
    try testing.expectEqual(@as(u32, 1), screen.cursor.x);
}

test "control chars 0x00-0x06 ignored" {
    var screen: Screen = undefined;
    try screen.init(testing.allocator, 10, 3);
    defer screen.deinit();
    var parser = InputParser.init(&screen);
    try parser.feed(&[_]u8{ 0x00, 0x01, 0x02 });
    try testing.expectEqual(@as(u32, 0), screen.cursor.x);
}

test "scroll region mode cursor movement" {
    var screen: Screen = undefined;
    try screen.init(testing.allocator, 10, 5);
    defer screen.deinit();
    var parser = InputParser.init(&screen);
    try parser.feed("\x1b[2;4r");
    try parser.feed("\x1b[4;1H");
    try parser.feed("X");
    try testing.expectEqual(@as(u21, 'X'), screen.grid.getCell(0, 3).char);
}

test "SGR bold off" {
    var screen: Screen = undefined;
    try screen.init(testing.allocator, 10, 3);
    defer screen.deinit();
    var parser = InputParser.init(&screen);
    try parser.feed("\x1b[1;22mX");
    try testing.expect(!screen.grid.getCell(0, 0).attr.bold);
}

test "SGR italic off" {
    var screen: Screen = undefined;
    try screen.init(testing.allocator, 10, 3);
    defer screen.deinit();
    var parser = InputParser.init(&screen);
    try parser.feed("\x1b[3;23mX");
    try testing.expect(!screen.grid.getCell(0, 0).attr.italic);
}

test "SGR underline off" {
    var screen: Screen = undefined;
    try screen.init(testing.allocator, 10, 3);
    defer screen.deinit();
    var parser = InputParser.init(&screen);
    try parser.feed("\x1b[4;24mX");
    try testing.expect(!screen.grid.getCell(0, 0).attr.underline);
}

test "SGR blink off" {
    var screen: Screen = undefined;
    try screen.init(testing.allocator, 10, 3);
    defer screen.deinit();
    var parser = InputParser.init(&screen);
    try parser.feed("\x1b[5;25mX");
    try testing.expect(!screen.grid.getCell(0, 0).attr.blink);
}

test "SGR reverse off" {
    var screen: Screen = undefined;
    try screen.init(testing.allocator, 10, 3);
    defer screen.deinit();
    var parser = InputParser.init(&screen);
    try parser.feed("\x1b[7;27mX");
    try testing.expect(!screen.grid.getCell(0, 0).attr.reverse);
}

test "SGR concealed off" {
    var screen: Screen = undefined;
    try screen.init(testing.allocator, 10, 3);
    defer screen.deinit();
    var parser = InputParser.init(&screen);
    try parser.feed("\x1b[8;28mX");
    try testing.expect(!screen.grid.getCell(0, 0).attr.concealed);
}

test "SGR strikethrough off" {
    var screen: Screen = undefined;
    try screen.init(testing.allocator, 10, 3);
    defer screen.deinit();
    var parser = InputParser.init(&screen);
    try parser.feed("\x1b[9;29mX");
    try testing.expect(!screen.grid.getCell(0, 0).attr.strikethrough);
}

test "SGR bright foreground colours" {
    var screen: Screen = undefined;
    try screen.init(testing.allocator, 10, 3);
    defer screen.deinit();
    var parser = InputParser.init(&screen);
    try parser.feed("\x1b[91mA");
    try testing.expectEqual(@as(u8, 9), screen.grid.getCell(0, 0).fg.value);
}

test "SGR bright background colours" {
    var screen: Screen = undefined;
    try screen.init(testing.allocator, 10, 3);
    defer screen.deinit();
    var parser = InputParser.init(&screen);
    try parser.feed("\x1b[100mA");
    try testing.expectEqual(@as(u8, 8), screen.grid.getCell(0, 0).bg.value);
}

test "SGR double underline" {
    var screen: Screen = undefined;
    try screen.init(testing.allocator, 10, 3);
    defer screen.deinit();
    var parser = InputParser.init(&screen);
    try parser.feed("\x1b[21mA");
    try testing.expect(screen.grid.getCell(0, 0).attr.double_underline);
}

test "SGR subparameter double/curly underline" {
    var screen: Screen = undefined;
    try screen.init(testing.allocator, 10, 3);
    defer screen.deinit();
    var parser = InputParser.init(&screen);

    // Test double underline 4:2
    try parser.feed("\x1b[4:2mA");
    try testing.expect(screen.grid.getCell(0, 0).attr.double_underline);
    try testing.expect(!screen.grid.getCell(0, 0).attr.underline);

    // Test curly underline 4:3
    try parser.feed("\x1b[4:3mB");
    try testing.expect(screen.grid.getCell(1, 0).attr.curly_underline);
    try testing.expect(!screen.grid.getCell(1, 0).attr.underline);

    // Test turn off underlines 24
    try parser.feed("\x1b[24mC");
    try testing.expect(!screen.grid.getCell(2, 0).attr.underline);
    try testing.expect(!screen.grid.getCell(2, 0).attr.double_underline);
    try testing.expect(!screen.grid.getCell(2, 0).attr.curly_underline);
}

test "SGR reset fg default" {
    var screen: Screen = undefined;
    try screen.init(testing.allocator, 10, 3);
    defer screen.deinit();
    var parser = InputParser.init(&screen);
    try parser.feed("\x1b[31;39mA");
    try testing.expectEqual(@as(u8, 0), screen.grid.getCell(0, 0).fg.value);
}

test "SGR reset bg default" {
    var screen: Screen = undefined;
    try screen.init(testing.allocator, 10, 3);
    defer screen.deinit();
    var parser = InputParser.init(&screen);
    try parser.feed("\x1b[41;49mA");
    try testing.expectEqual(@as(u8, 0), screen.grid.getCell(0, 0).bg.value);
}

test "DECSET cursor keys application mode" {
    var screen: Screen = undefined;
    try screen.init(testing.allocator, 80, 24);
    defer screen.deinit();
    var parser = InputParser.init(&screen);
    try parser.feed("\x1b[?1h");
    try testing.expect(screen.mode.keypad);
    try parser.feed("\x1b[?1l");
    try testing.expect(!screen.mode.keypad);
}

test "DECSET cursor visibility" {
    var screen: Screen = undefined;
    try screen.init(testing.allocator, 80, 24);
    defer screen.deinit();
    var parser = InputParser.init(&screen);
    try parser.feed("\x1b[?25l");
    try testing.expect(!screen.mode.cursor);
    try parser.feed("\x1b[?25h");
    try testing.expect(screen.mode.cursor);
}

test "DECSET mouse modes" {
    var screen: Screen = undefined;
    try screen.init(testing.allocator, 80, 24);
    defer screen.deinit();
    var parser = InputParser.init(&screen);
    try parser.feed("\x1b[?1000h");
    try testing.expect(screen.mode.mouse_standard);
    try parser.feed("\x1b[?1002h");
    try testing.expect(screen.mode.mouse_button);
    try parser.feed("\x1b[?1006h");
    try testing.expect(screen.mode.mouse_sgr);
    try parser.feed("\x1b[?1004h");
    try testing.expect(screen.mode.focus);
    try parser.feed("\x1b[?2004h");
    try testing.expect(screen.mode.paste);
}

test "DECSET alt screen via 1049" {
    var screen: Screen = undefined;
    try screen.init(testing.allocator, 80, 24);
    defer screen.deinit();
    var parser = InputParser.init(&screen);
    try screen.writeStr("normal");
    try parser.feed("\x1b[?1049h");
    try testing.expect(screen.grid.isEmpty());
    try testing.expect(screen.mode.alt_screen);
}

test "SM IRM insert mode" {
    var screen: Screen = undefined;
    try screen.init(testing.allocator, 10, 3);
    defer screen.deinit();
    var parser = InputParser.init(&screen);
    try parser.feed("\x1b[4h");
    try testing.expect(screen.mode.insert);
    try parser.feed("\x1b[4l");
    try testing.expect(!screen.mode.insert);
}

test "DECSET line wrap mode ?7" {
    var screen: Screen = undefined;
    try screen.init(testing.allocator, 80, 24);
    defer screen.deinit();
    var parser = InputParser.init(&screen);
    try testing.expect(screen.mode.line_wrap);
    try parser.feed("\x1b[?7l");
    try testing.expect(!screen.mode.line_wrap);
    try parser.feed("\x1b[?7h");
    try testing.expect(screen.mode.line_wrap);
}

test "multiple DECSET params" {
    var screen: Screen = undefined;
    try screen.init(testing.allocator, 80, 24);
    defer screen.deinit();
    var parser = InputParser.init(&screen);
    try parser.feed("\x1b[?1000;1002;1006h");
    try testing.expect(screen.mode.mouse_standard);
    try testing.expect(screen.mode.mouse_button);
    try testing.expect(screen.mode.mouse_sgr);
}

test "OSC 52 clipboard ignored no crash" {
    var screen: Screen = undefined;
    try screen.init(testing.allocator, 80, 24);
    defer screen.deinit();
    var parser = InputParser.init(&screen);
    defer parser.deinit();
    try parser.feed("\x1b]52;c;dGVzdA==\x07");
    try testing.expectEqual(@as(u8, @intFromEnum(InputParser.State.ground)), @intFromEnum(parser.state));
}

test "OSC 8 hyperlink is attached to subsequently printed cells" {
    var screen: Screen = undefined;
    try screen.init(testing.allocator, 80, 24);
    defer screen.deinit();
    var parser = InputParser.init(&screen);
    defer parser.deinit();

    try parser.feed("\x1b]8;;https://example.com/a\x1b\\ABC");
    const link = screen.grid.getCell(0, 0).link;
    try testing.expect(link != 0);
    try testing.expectEqual(link, screen.grid.getCell(1, 0).link);
    try testing.expectEqual(link, screen.grid.getCell(2, 0).link);
    try testing.expectEqualStrings("https://example.com/a", screen.hyperlinks.getUri(link).?);
    try testing.expectEqualStrings("https://example.com/a", screen.hyperlinkAt(1, 0).?);

    // SGR reset does not close an OSC 8 hyperlink.
    try parser.feed("\x1b[mD");
    try testing.expectEqual(link, screen.grid.getCell(3, 0).link);

    // An empty URI closes it for cells printed afterwards.
    try parser.feed("\x1b]8;;\x1b\\E");
    try testing.expectEqual(@as(u32, 0), screen.grid.getCell(4, 0).link);
    try testing.expect(screen.hyperlinkAt(4, 0) == null);
}

test "OSC 8 named id is reused and URI updates" {
    var screen: Screen = undefined;
    try screen.init(testing.allocator, 80, 24);
    defer screen.deinit();
    var parser = InputParser.init(&screen);
    defer parser.deinit();

    try parser.feed("\x1b]8;id=docs;https://example.com/old\x1b\\A");
    const first = screen.grid.getCell(0, 0).link;
    try parser.feed("\x1b]8;id=docs;https://example.com/new\x1b\\B");
    const second = screen.grid.getCell(1, 0).link;
    try testing.expectEqual(first, second);
    try testing.expectEqual(@as(usize, 1), screen.hyperlinks.entries.items.len);
    try testing.expectEqualStrings("https://example.com/new", screen.hyperlinks.getUri(first).?);
}

test "OSC 8 URI may contain semicolons" {
    var screen: Screen = undefined;
    try screen.init(testing.allocator, 80, 24);
    defer screen.deinit();
    var parser = InputParser.init(&screen);
    defer parser.deinit();

    try parser.feed("\x1b]8;;https://example.com/?a=1;b=2\x1b\\A");
    try testing.expectEqualStrings(
        "https://example.com/?a=1;b=2",
        screen.hyperlinkAt(0, 0).?,
    );
}

test "malformed OSC 8 is ignored without crashing" {
    var screen: Screen = undefined;
    try screen.init(testing.allocator, 80, 24);
    defer screen.deinit();
    var parser = InputParser.init(&screen);
    defer parser.deinit();

    try parser.feed("\x1b]8\x1b\\A");
    try testing.expectEqual(@as(u32, 0), screen.grid.getCell(0, 0).link);
    try testing.expectEqual(@as(u8, @intFromEnum(InputParser.State.ground)), @intFromEnum(parser.state));
}

test "OSC with ST terminator" {
    var screen: Screen = undefined;
    try screen.init(testing.allocator, 80, 24);
    defer screen.deinit();
    var parser = InputParser.init(&screen);
    defer parser.deinit();
    try parser.feed("\x1b]0;test\x1b\\");
    try testing.expectEqual(@as(u8, @intFromEnum(InputParser.State.ground)), @intFromEnum(parser.state));
}

test "OSC with ST terminator invokes title callback" {
    var screen: Screen = undefined;
    try screen.init(testing.allocator, 80, 24);
    defer screen.deinit();
    var parser = InputParser.init(&screen);
    defer parser.deinit();
    var mock = TitleMock{};
    parser.title_cb = TitleMock.callback;
    parser.title_ctx = &mock;
    try parser.feed("\x1b]0;my title\x1b\\");
    try testing.expect(mock.called);
    try testing.expectEqualStrings("my title", mock.title[0..mock.len]);
}

test "OSC with BEL terminator still works" {
    var screen: Screen = undefined;
    try screen.init(testing.allocator, 80, 24);
    defer screen.deinit();
    var parser = InputParser.init(&screen);
    defer parser.deinit();
    var mock = TitleMock{};
    parser.title_cb = TitleMock.callback;
    parser.title_ctx = &mock;
    try parser.feed("\x1b]0;title2\x07");
    try testing.expect(mock.called);
    try testing.expectEqualStrings("title2", mock.title[0..mock.len]);
}

test "C1 control 8-bit CSI" {
    var screen: Screen = undefined;
    try screen.init(testing.allocator, 80, 24);
    defer screen.deinit();
    var parser = InputParser.init(&screen);
    try parser.feed(&[_]u8{ 0x9B, 0x33, 0x42 }); // 8-bit CSI 3 B
    try testing.expectEqual(@as(u32, 3), screen.cursor.y);
}

test "UTF-8 multi-byte character parsing" {
    var screen: Screen = undefined;
    try screen.init(testing.allocator, 80, 24);
    defer screen.deinit();
    var parser = InputParser.init(&screen);
    // ❯ (U+276F) is a Dingbats ornament rendered width 1 by terminals
    // (excluded from the width-2 Dingbats range — see char_width.zig
    // bug #206), so it occupies only column 0.
    try parser.feed("❯abc");
    try testing.expectEqual(@as(u21, 0x276f), screen.grid.getCell(0, 0).char); // U+276F is ❯
    try testing.expectEqual(@as(bool, false), screen.grid.getCell(1, 0).is_padding);
    try testing.expectEqual(@as(u21, 'a'), screen.grid.getCell(1, 0).char);
    try testing.expectEqual(@as(u21, 'b'), screen.grid.getCell(2, 0).char);
    try testing.expectEqual(@as(u21, 'c'), screen.grid.getCell(3, 0).char);
    try testing.expectEqual(@as(u32, 4), screen.cursor.x);
    try testing.expectEqual(@as(u8, @intFromEnum(InputParser.State.ground)), @intFromEnum(parser.state));
}

const TitleMock = struct {
    called: bool = false,
    title: [64]u8 = undefined,
    len: usize = 0,

    fn callback(ctx: ?*anyopaque, title: []const u8) void {
        const self: *TitleMock = @ptrCast(@alignCast(ctx orelse return));
        self.called = true;
        @memcpy(self.title[0..title.len], title);
        self.len = title.len;
    }
};

test "OSC 2 window title parsing" {
    var screen: Screen = undefined;
    try screen.init(testing.allocator, 80, 24);
    defer screen.deinit();
    var parser = InputParser.init(&screen);
    defer parser.deinit();
    var mock = TitleMock{};
    parser.title_cb = TitleMock.callback;
    parser.title_ctx = &mock;

    try parser.feed("\x1b]2;Python Editor\x07");
    try testing.expect(mock.called);
    try testing.expectEqualStrings("Python Editor", mock.title[0..mock.len]);
}

test "DCS string ignored" {
    var screen: Screen = undefined;
    try screen.init(testing.allocator, 80, 24);
    defer screen.deinit();
    var parser = InputParser.init(&screen);
    try parser.feed(&[_]u8{ 0x90, 0x61, 0x62, 0x9C }); // DCS "ab" ST
    try testing.expectEqual(@as(u8, @intFromEnum(InputParser.State.ground)), @intFromEnum(parser.state));
}

test "invalid CSI ignored" {
    var screen: Screen = undefined;
    try screen.init(testing.allocator, 80, 24);
    defer screen.deinit();
    var parser = InputParser.init(&screen);
    try parser.feed("\x1b[?z"); // invalid final byte
    try testing.expectEqual(@as(u8, @intFromEnum(InputParser.State.ground)), @intFromEnum(parser.state));
}

test "SGR 256-colour background" {
    var screen: Screen = undefined;
    try screen.init(testing.allocator, 10, 3);
    defer screen.deinit();
    var parser = InputParser.init(&screen);
    try parser.feed("\x1b[48;5;99mA");
    try testing.expectEqual(@as(u8, 99), screen.grid.getCell(0, 0).bg.value);
}

test "SGR true colour background" {
    var screen: Screen = undefined;
    try screen.init(testing.allocator, 10, 3);
    defer screen.deinit();
    var parser = InputParser.init(&screen);
    try parser.feed("\x1b[48;2;10;20;30mA");
    const cell = screen.grid.getCell(0, 0);
    try testing.expectEqual(@as(u24, 0x0A141E), cell.bg.value);
}

test "SGR bright fg colours" {
    var screen: Screen = undefined;
    try screen.init(testing.allocator, 10, 3);
    defer screen.deinit();
    var parser = InputParser.init(&screen);
    try parser.feed("\x1b[95mA");
    try testing.expectEqual(@as(u8, 13), screen.grid.getCell(0, 0).fg.value);
}

test "CNL with default param 1" {
    var screen: Screen = undefined;
    try screen.init(testing.allocator, 80, 24);
    defer screen.deinit();
    screen.cursor.y = 3;
    var parser = InputParser.init(&screen);
    try parser.feed("\x1b[E");
    try testing.expectEqual(@as(u32, 4), screen.cursor.y);
    try testing.expectEqual(@as(u32, 0), screen.cursor.x);
}

test "CPL with default param 1" {
    var screen: Screen = undefined;
    try screen.init(testing.allocator, 80, 24);
    defer screen.deinit();
    screen.cursor.y = 3;
    var parser = InputParser.init(&screen);
    try parser.feed("\x1b[F");
    try testing.expectEqual(@as(u32, 2), screen.cursor.y);
    try testing.expectEqual(@as(u32, 0), screen.cursor.x);
}

test "SGR dim on and off" {
    var screen: Screen = undefined;
    try screen.init(testing.allocator, 10, 3);
    defer screen.deinit();
    var parser = InputParser.init(&screen);
    try parser.feed("\x1b[2;22mX");
    try testing.expect(!screen.grid.getCell(0, 0).attr.dim);
}

test "ESC = and > (keypad mode) no crash" {
    var screen: Screen = undefined;
    try screen.init(testing.allocator, 80, 24);
    defer screen.deinit();
    var parser = InputParser.init(&screen);
    try parser.feed("\x1b=\x1b>");
    try testing.expectEqual(@as(u8, @intFromEnum(InputParser.State.ground)), @intFromEnum(parser.state));
}

test "newline at bottom of scroll region" {
    var screen: Screen = undefined;
    try screen.init(testing.allocator, 10, 5);
    defer screen.deinit();
    var parser = InputParser.init(&screen);
    try parser.feed("\x1b[2;4r");
    try screen.writeStr("aaaa\nbbbb\ncccc\ndddd\neeee");
    screen.cursor.x = 0;
    screen.cursor.y = 3;
    try parser.feed("\n");
    try testing.expectEqual(@as(u32, 3), screen.cursor.y);
}

test "cursorPosition honours origin mode" {
    var screen: Screen = undefined;
    try screen.init(testing.allocator, 10, 5);
    defer screen.deinit();
    screen.setScrollRegion(1, 3);
    screen.setOriginMode(true);
    var parser = InputParser.init(&screen);
    try parser.feed("\x1b[2;1H");
    try testing.expectEqual(@as(u32, 2), screen.cursor.y);
    try testing.expectEqual(@as(u32, 0), screen.cursor.x);
}

const VMIN: usize = switch (@import("builtin").os.tag) {
    .linux => 6,
    .macos, .ios => 16,
    .freebsd => 4,
    else => 6,
};
const VTIME: usize = switch (@import("builtin").os.tag) {
    .linux => 5,
    .macos, .ios => 17,
    .freebsd => 5,
    else => 5,
};

fn setRaw(fd: i32) void {
    // compat, not std.posix: with link_libc, posix.tc* resolve to the real
    // glibc functions, but Zig's linux.termios is 44 bytes (NCCS=19) while
    // glibc's is 60 (NCCS=32), so glibc writes 16 bytes past the buffer and
    // smashes the stack. compat issues raw ioctls.
    var raw = compat.tcgetattr(fd) catch return;
    raw.iflag = .{ .BRKINT = true };
    raw.lflag = .{};
    raw.oflag = .{};
    raw.cc[VMIN] = 1;
    raw.cc[VTIME] = 0;
    compat.tcsetattr(fd, .FLUSH, raw) catch {};
}

test "input test helper VMIN and VTIME match the target platform — bug #497" {
    switch (@import("builtin").os.tag) {
        .linux => {
            try testing.expectEqual(@as(usize, 6), VMIN);
            try testing.expectEqual(@as(usize, 5), VTIME);
        },
        .macos, .ios => {
            try testing.expectEqual(@as(usize, 16), VMIN);
            try testing.expectEqual(@as(usize, 17), VTIME);
        },
        .freebsd => {
            try testing.expectEqual(@as(usize, 4), VMIN);
            try testing.expectEqual(@as(usize, 5), VTIME);
        },
        else => {},
    }
}

test "DSR cursor position report" {
    const pty_mod = @import("server/pty.zig");
    var pty = try pty_mod.Pty.open();
    defer pty.deinit();
    setRaw(pty.slave);

    var screen: Screen = undefined;
    try screen.init(testing.allocator, 80, 24);
    defer screen.deinit();

    var parser = InputParser.init(&screen);
    parser.pty = &pty;

    try parser.feed("\x1b[6n");

    // Read response from the slave end: \x1b[<row>;<col>R
    var resp: [32]u8 = undefined;
    const n = std.c.read(pty.slave, &resp, resp.len);
    try testing.expect(n > 0);
    const expected = "\x1b[1;1R";
    try testing.expectEqual(@as(usize, expected.len), @as(usize, @intCast(n)));
    try testing.expectEqualStrings(expected, resp[0..@as(usize, @intCast(n))]);
}

test "DSR cursor position report with cursor moved" {
    const pty_mod = @import("server/pty.zig");
    var pty = try pty_mod.Pty.open();
    defer pty.deinit();
    setRaw(pty.slave);

    var screen: Screen = undefined;
    try screen.init(testing.allocator, 80, 24);
    defer screen.deinit();
    screen.cursor.x = 5;
    screen.cursor.y = 3;

    var parser = InputParser.init(&screen);
    parser.pty = &pty;

    try parser.feed("\x1b[6n");

    var resp: [32]u8 = undefined;
    const n = std.c.read(pty.slave, &resp, resp.len);
    try testing.expect(n > 0);
    const expected = "\x1b[4;6R";
    try testing.expectEqual(@as(usize, expected.len), @as(usize, @intCast(n)));
    try testing.expectEqualStrings(expected, resp[0..@as(usize, @intCast(n))]);
}

test "3-byte ESC sequences are consumed and ignored without cursor side effects" {
    var screen: Screen = undefined;
    try screen.init(testing.allocator, 80, 24);
    defer screen.deinit();
    var parser = InputParser.init(&screen);

    // Initial cursor: (0, 0)
    try testing.expectEqual(@as(u32, 0), screen.cursor.x);
    try testing.expectEqual(@as(u32, 0), screen.cursor.y);

    // Feed G0 charset selection to ASCII: ESC ( B
    // If parsed incorrectly as CSI B, it would execute CUD (Cursor Down) and move cursor.y to 1.
    try parser.feed("\x1b(B");

    try testing.expectEqual(@as(u32, 0), screen.cursor.y);
    try testing.expectEqual(@as(u8, @intFromEnum(InputParser.State.ground)), @intFromEnum(parser.state));

    // Feed G0 charset selection to Line Drawing: ESC ( 0
    try parser.feed("\x1b(0");

    try testing.expectEqual(@as(u32, 0), screen.cursor.y);
    try testing.expectEqual(@as(u8, @intFromEnum(InputParser.State.ground)), @intFromEnum(parser.state));
}

// ─── Sixel tests ────────────────────────────────────────────────────────────

test "sixel DCS ESC-backslash terminator stores image" {
    var screen: Screen = undefined;
    try screen.init(testing.allocator, 80, 24);
    defer screen.deinit();
    screen.cell_size_known = true;
    var parser = InputParser.init(&screen);
    defer parser.deinit();

    // Minimal sixel: ESC P q <payload> ESC \
    // The payload is just one band of 'A' (0x41 in sixel = colour 1, 6 pixels tall).
    const sixel = "\x1bPq!1A\x1b\\";
    try parser.feed(sixel);

    // After dispatch the parser must be back in ground state.
    try testing.expectEqual(InputParser.State.ground, parser.state);

    // Exactly one image should have been stored.
    const SixelImage = @import("screen.zig").SixelImage;
    var count: usize = 0;
    var opt_found: ?SixelImage = null;
    for (screen.sixel_images) |opt_img| {
        if (opt_img) |img| {
            count += 1;
            if (opt_found == null) opt_found = img;
        }
    }
    try testing.expectEqual(@as(usize, 1), count);

    // The stored data must contain the raw DCS bytes including the ST.
    const img = opt_found.?;
    try testing.expect(std.mem.indexOf(u8, img.data, "\x1bP") != null);
    try testing.expect(std.mem.endsWith(u8, img.data, "\x1b\\"));

    // Image was anchored at cursor origin (0,0).
    try testing.expectEqual(@as(u32, 0), img.col);
    try testing.expectEqual(@as(i32, 0), img.row);
}

test "sixel DCS 8-bit ST (0x9C) terminator stores image" {
    var screen: Screen = undefined;
    try screen.init(testing.allocator, 80, 24);
    defer screen.deinit();
    screen.cell_size_known = true;
    var parser = InputParser.init(&screen);
    defer parser.deinit();

    // Same as above but using the 8-bit C1 ST (0x9C) instead of ESC \.
    const sixel = "\x1bPqAA\x9c";
    try parser.feed(sixel);

    try testing.expectEqual(InputParser.State.ground, parser.state);
    const SixelImage = @import("screen.zig").SixelImage;
    var count: usize = 0;
    var opt_found: ?SixelImage = null;
    for (screen.sixel_images) |opt_img| {
        if (opt_img) |img| {
            count += 1;
            if (opt_found == null) opt_found = img;
        }
    }
    try testing.expectEqual(@as(usize, 1), count);
    // Data should still contain the trailing ESC \ (we normalise to 7-bit).
    try testing.expect(std.mem.endsWith(u8, opt_found.?.data, "\x1b\\"));
}

test "sixel pixel height estimated from band count" {
    var screen: Screen = undefined;
    try screen.init(testing.allocator, 80, 24);
    defer screen.deinit();
    screen.cell_size_known = true;
    var parser = InputParser.init(&screen);
    defer parser.deinit();

    // 3 '-' characters = 4 bands (initial 1 + 3 newlines) = 24 px height.
    const sixel = "\x1bPqA-A-A-A\x1b\\";
    try parser.feed(sixel);

    const SixelImage = @import("screen.zig").SixelImage;
    var count: usize = 0;
    var opt_found: ?SixelImage = null;
    for (screen.sixel_images) |opt_img| {
        if (opt_img) |img| {
            count += 1;
            if (opt_found == null) opt_found = img;
        }
    }
    try testing.expectEqual(@as(usize, 1), count);
    // bands = 1 + count('-') = 1 + 3 = 4,  px_height = 4 * 6 = 24
    try testing.expectEqual(@as(u32, 24), opt_found.?.px_height);
}

test "DECRQSS DCS sequence is discarded and not misrouted as sixel — bug #429" {
    var screen: Screen = undefined;
    try screen.init(testing.allocator, 80, 24);
    defer screen.deinit();
    screen.cell_size_known = true;
    var parser = InputParser.init(&screen);
    defer parser.deinit();

    // DECRQSS format: ESC P $ q " p ESC \
    const decrqss = "\x1bP$q\"p\x1b\\";
    try parser.feed(decrqss);

    // Must return to ground state and NOT create any sixel image
    try testing.expectEqual(InputParser.State.ground, parser.state);
    for (screen.sixel_images) |opt_img| {
        try testing.expect(opt_img == null);
    }
}

test "sixel pixel dimensions parsed from raster attributes" {
    var screen: Screen = undefined;
    try screen.init(testing.allocator, 80, 24);
    defer screen.deinit();
    screen.cell_size_known = true;
    var parser = InputParser.init(&screen);
    defer parser.deinit();

    // Sixel with raster attributes command setting aspect ratio 1:1, width 320, height 240
    const sixel = "\x1bPq\"1;1;320;240A\x1b\\";
    try parser.feed(sixel);

    const SixelImage = @import("screen.zig").SixelImage;
    var count: usize = 0;
    var opt_found: ?SixelImage = null;
    for (screen.sixel_images) |opt_img| {
        if (opt_img) |img| {
            count += 1;
            if (opt_found == null) opt_found = img;
        }
    }
    try testing.expectEqual(@as(usize, 1), count);
    const img = opt_found.?;
    try testing.expectEqual(@as(u32, 320), img.px_width);
    try testing.expectEqual(@as(u32, 240), img.px_height);
}

test "sixel raster dimensions saturate instead of overflowing — bug #356" {
    // Helper-level semantics: leading digit runs, saturation at maxInt(u32).
    try testing.expectEqual(@as(?u32, 240), InputParser.parseDigitRunSaturating("240;rest"));
    try testing.expectEqual(@as(?u32, 42), InputParser.parseDigitRunSaturating("42x"));
    try testing.expectEqual(@as(?u32, null), InputParser.parseDigitRunSaturating(""));
    try testing.expectEqual(@as(?u32, null), InputParser.parseDigitRunSaturating("abc"));
    try testing.expectEqual(
        @as(?u32, std.math.maxInt(u32)),
        InputParser.parseDigitRunSaturating("99999999999"),
    );

    var screen: Screen = undefined;
    try screen.init(testing.allocator, 80, 24);
    defer screen.deinit();
    screen.cell_size_known = true;
    var parser = InputParser.init(&screen);
    defer parser.deinit();

    // 11-digit width/height overflowed u32 with the bug (checked-multiply
    // panic in safe builds). Must parse saturated and not panic.
    const sixel = "\x1bPq\"1;1;99999999999;88888888888A\x1b\\";
    try parser.feed(sixel);
}

test "sixel cursor advances after image" {
    var screen: Screen = undefined;
    try screen.init(testing.allocator, 80, 24);
    defer screen.deinit();
    screen.cell_size_known = true;
    var parser = InputParser.init(&screen);
    defer parser.deinit();

    // Single-band image (6 px tall, 1 cell row = 1 row advance).
    const sixel = "\x1bPqA\x1b\\";
    try parser.feed(sixel);

    // Cursor should have moved down by 1 row and reset to column 0.
    try testing.expectEqual(@as(u32, 0), screen.cursor.x);
    try testing.expectEqual(@as(u32, 1), screen.cursor.y);
}

test "sixel from dcs_param path (ESC P 0 ; 0 q ...)" {
    var screen: Screen = undefined;
    try screen.init(testing.allocator, 80, 24);
    defer screen.deinit();
    screen.cell_size_known = true;
    var parser = InputParser.init(&screen);
    defer parser.deinit();

    // With parameters before 'q': ESC P 0 ; 0 q <payload> ESC \
    const sixel = "\x1bP0;0qA\x1b\\";
    try parser.feed(sixel);

    try testing.expectEqual(InputParser.State.ground, parser.state);
    var count: usize = 0;
    for (screen.sixel_images) |opt_img| {
        if (opt_img != null) count += 1;
    }
    try testing.expectEqual(@as(usize, 1), count);
}

test "non-sixel DCS sequence is silently discarded" {
    var screen: Screen = undefined;
    try screen.init(testing.allocator, 80, 24);
    defer screen.deinit();
    var parser = InputParser.init(&screen);
    defer parser.deinit();

    // tmux passthrough DCS (final byte '!') — not sixel, must be dropped.
    const tmux_dcs = "\x1bPtmux;\x1b\x1b[31mHello\x1b\x1b[m\x1b\\";
    try parser.feed(tmux_dcs);

    try testing.expectEqual(InputParser.State.ground, parser.state);
    // No images stored.
    var count: usize = 0;
    for (screen.sixel_images) |opt_img| {
        if (opt_img != null) count += 1;
    }
    try testing.expectEqual(@as(usize, 0), count);
}

test "sixel MAX_SIXEL_DATA cap transitions to discard and frees memory — bug #423" {
    var screen: Screen = undefined;
    try screen.init(testing.allocator, 80, 24);
    defer screen.deinit();
    var parser = InputParser.init(&screen);
    defer parser.deinit();

    // Enter sixel state
    try parser.feed("\x1bPq");

    // Fill buffer past the MAX_SIXEL_DATA (8 MiB) cap.
    const chunk_size = 64 * 1024;
    const chunk = try testing.allocator.alloc(u8, chunk_size);
    defer testing.allocator.free(chunk);
    @memset(chunk, '#');

    const num_chunks = (8 * 1024 * 1024) / chunk_size; // 128
    for (0..num_chunks) |_| {
        try parser.feed(chunk);
    }

    // Buffer is now at exactly 8 MiB. One more byte triggers the cap.
    // The parser should transition to .dcs_discard and free dcs_buf capacity.
    try parser.feed(&[_]u8{'#'});
    try testing.expectEqual(InputParser.State.dcs_discard, parser.state);
    try testing.expectEqual(@as(usize, 0), parser.dcs_buf.capacity);

    // Send ST — should return to ground.
    try parser.feed("\x1b\\");
    try testing.expectEqual(InputParser.State.ground, parser.state);

    // No image was stored (cap was exceeded, data discarded).
    var count: usize = 0;
    for (screen.sixel_images) |opt_img| {
        if (opt_img != null) count += 1;
    }
    try testing.expectEqual(@as(usize, 0), count);
}

// ─── Device Attributes tests ─────────────────────────────────────────────────
//
// We need to capture bytes that InputParser writes back to the child via
// Pty.writeInput(). writeInput() only calls write(self.master, ...), so we
// create a fake Pty with master = pipe write-end and read from the read-end.
// This avoids PTY line-discipline transformations (e.g. echo, ^[ expansion).

const Pty = @import("server/pty.zig").Pty;
const c_sys = struct {
    extern "c" fn pipe(fds: *[2]c_int) c_int;
    extern "c" fn close(fd: c_int) c_int;
    extern "c" fn read(fd: c_int, buf: [*]u8, nbyte: usize) isize;
    extern "c" fn fcntl(fd: c_int, cmd: c_int, ...) c_int;
    const F_SETFL = 4;
    const O_NONBLOCK = switch (@import("builtin").os.tag) {
        .linux => @as(c_int, 0o4000),
        else => @as(c_int, 0x0004),
    };
};

/// Create a fake Pty whose writeInput writes into a pipe.
/// Returns {pty, read_fd}. Caller must close read_fd and call pty.deinit().
fn makePipePty() !struct { pty: Pty, read_fd: i32 } {
    var fds: [2]c_int = undefined;
    if (c_sys.pipe(&fds) < 0) return error.PipeFailed;
    return .{
        .pty = Pty{ .master = fds[1], .slave = -1, .pid = -1 },
        .read_fd = fds[0],
    };
}

/// Read all available bytes from a pipe fd into buf (non-blocking).
fn drainFd(fd: i32, buf: []u8) []u8 {
    _ = c_sys.fcntl(fd, c_sys.F_SETFL, c_sys.O_NONBLOCK);
    const n = c_sys.read(fd, buf.ptr, buf.len);
    if (n <= 0) return buf[0..0];
    return buf[0..@intCast(n)];
}
test "DA1 (CSI c) responds with sixel capability" {
    var p = try makePipePty();
    defer _ = c_sys.close(p.read_fd);
    defer p.pty.deinit();

    var screen: Screen = undefined;
    try screen.init(testing.allocator, 80, 24);
    defer screen.deinit();
    var parser = InputParser.init(&screen);
    defer parser.deinit();
    parser.pty = &p.pty;

    try parser.feed("\x1b[c"); // DA1

    var buf: [64]u8 = undefined;
    const got = drainFd(p.read_fd, &buf);
    try testing.expectEqualStrings("\x1b[?63;4;22c", got);
}

test "DA2 (CSI > c) responds with secondary attributes" {
    var p = try makePipePty();
    defer _ = c_sys.close(p.read_fd);
    defer p.pty.deinit();

    var screen: Screen = undefined;
    try screen.init(testing.allocator, 80, 24);
    defer screen.deinit();
    var parser = InputParser.init(&screen);
    defer parser.deinit();
    parser.pty = &p.pty;

    try parser.feed("\x1b[>c"); // DA2

    var buf: [64]u8 = undefined;
    const got = drainFd(p.read_fd, &buf);
    try testing.expectEqualStrings("\x1b[>0;10;0c", got);
}

test "DSR cursor position over pipe" {
    var p = try makePipePty();
    defer _ = c_sys.close(p.read_fd);
    defer p.pty.deinit();

    var screen: Screen = undefined;
    try screen.init(testing.allocator, 80, 24);
    defer screen.deinit();
    screen.cursor.x = 3;
    screen.cursor.y = 7;

    var parser = InputParser.init(&screen);
    defer parser.deinit();
    parser.pty = &p.pty;

    try parser.feed("\x1b[6n");
    var buf: [64]u8 = undefined;
    const got = drainFd(p.read_fd, &buf);
    try testing.expectEqualStrings("\x1b[8;4R", got);
}

test "DECRQM responds with mode status" {
    var p = try makePipePty();
    defer _ = c_sys.close(p.read_fd);
    defer p.pty.deinit();

    var screen: Screen = undefined;
    try screen.init(testing.allocator, 80, 24);
    defer screen.deinit();
    var parser = InputParser.init(&screen);
    defer parser.deinit();
    parser.pty = &p.pty;

    // Test DECRQM private mode 2026 (synchronized output) — default reset (2)
    try parser.feed("\x1b[?2026$p");
    var buf: [64]u8 = undefined;
    var got = drainFd(p.read_fd, &buf);
    try testing.expectEqualStrings("\x1b[?2026;2$y", got);

    // Test DECRQM private mode 2026 after enabling it
    try parser.feed("\x1b[?2026h");
    try testing.expect(screen.mode.sync);
    try parser.feed("\x1b[?2026$p");
    got = drainFd(p.read_fd, &buf);
    try testing.expectEqualStrings("\x1b[?2026;1$y", got);

    // Test DECRQM ANSI mode 4 (insert) — default reset (2)
    try parser.feed("\x1b[4$p");
    got = drainFd(p.read_fd, &buf);
    try testing.expectEqualStrings("\x1b[4;2$y", got);

    // Test DECRQM unknown private mode (e.g. 2027) — not recognized (0)
    try parser.feed("\x1b[?2027$p");
    got = drainFd(p.read_fd, &buf);
    try testing.expectEqualStrings("\x1b[?2027;0$y", got);
}

test "kitty keyboard protocol and extkeys" {
    var p = try makePipePty();
    defer _ = c_sys.close(p.read_fd);
    defer p.pty.deinit();

    var screen: Screen = undefined;
    try screen.init(testing.allocator, 80, 24);
    defer screen.deinit();
    var parser = InputParser.init(&screen);
    defer parser.deinit();
    parser.pty = &p.pty;

    // Test extkeys mode setting
    try parser.feed("\x1b[>4;2m");
    try testing.expectEqual(@as(u8, 2), screen.extkeys);

    try parser.feed("\x1b[>4m");
    try testing.expectEqual(@as(u8, 0), screen.extkeys);

    // Test kitty kbd flags setting/querying
    try parser.feed("\x1b[=1;1u");
    try testing.expectEqual(@as(u32, 1), screen.kitty_kbd_flags);

    try parser.feed("\x1b[?u");
    var buf: [64]u8 = undefined;
    const got = drainFd(p.read_fd, &buf);
    try testing.expectEqualStrings("\x1b[?1u", got);

    // Test kitty kbd stack operations (push/pop)
    try parser.feed("\x1b[=5;2u"); // push 5
    try testing.expectEqual(@as(u32, 5), screen.kitty_kbd_flags);
    try testing.expectEqual(@as(u8, 1), screen.kitty_kbd_stack_len);
    try testing.expectEqual(@as(u32, 1), screen.kitty_kbd_stack[0]);

    try parser.feed("\x1b[=1;3u"); // pop 1
    try testing.expectEqual(@as(u32, 1), screen.kitty_kbd_flags);
    try testing.expectEqual(@as(u8, 0), screen.kitty_kbd_stack_len);
}

test "modifyOtherKeys huge level does not panic — bug #355" {
    var p = try makePipePty();
    defer _ = c_sys.close(p.read_fd);
    defer p.pty.deinit();

    var screen: Screen = undefined;
    try screen.init(testing.allocator, 80, 24);
    defer screen.deinit();
    var parser = InputParser.init(&screen);
    defer parser.deinit();
    parser.pty = &p.pty;

    // With the bug, @intCast(u32 → u8) panicked on wire-controlled values.
    try parser.feed("\x1b[>4;999999m");
    try testing.expectEqual(@as(u8, @truncate(@as(u32, 999999))), screen.extkeys);

    // Normal levels still work.
    try parser.feed("\x1b[>4;2m");
    try testing.expectEqual(@as(u8, 2), screen.extkeys);
}

test "XTSMGRAPHICS (CSI ? 2 ; 1 S) reports sixel supported" {
    var p = try makePipePty();
    defer _ = c_sys.close(p.read_fd);
    defer p.pty.deinit();

    var screen: Screen = undefined;
    try screen.init(testing.allocator, 80, 24);
    defer screen.deinit();
    var parser = InputParser.init(&screen);
    defer parser.deinit();
    parser.pty = &p.pty;

    try parser.feed("\x1b[?2;1S"); // XTSMGRAPHICS sixel query

    var buf: [64]u8 = undefined;
    const got = drainFd(p.read_fd, &buf);
    // Ps1=2 echoed back, status=0 (supported), width=0 height=0 (unlimited)
    try testing.expectEqualStrings("\x1b[?2;0;0S", got);
}

test "DCS sixel intermediate propagates append error" {
    var screen: Screen = undefined;
    try screen.init(testing.allocator, 80, 24);
    defer screen.deinit();
    var parser = InputParser.init(&screen);
    defer parser.deinit();

    // A DCS sixel sequence: ESC P q <data> ESC \
    try parser.feed("\x1bPq#0;2;100;200;0;0;0;0;0\x1b\\");
    // Should not crash — advanceDcsIntermediate must propagate errors from appendSlice.
    // (Happy-path: sixel data was buffered and dispatched without error.)
    try testing.expect(parser.state == .ground);
}

test "XTSMGRAPHICS does not interfere with scroll-up (CSI S without ?)" {
    var screen: Screen = undefined;
    try screen.init(testing.allocator, 80, 5);
    defer screen.deinit();

    // Fill rows so we can detect a scroll.
    for (0..5) |i| screen.grid.writeChar(0, @intCast(i), @intCast('A' + i));

    var parser = InputParser.init(&screen);
    defer parser.deinit();
    // No PTY — scroll-up must still work normally.

    try parser.feed("\x1b[1S"); // CSI 1 S = scroll up 1 line (no intermediate)

    // 'A' moved to history; visible row 0 is now what was row 1 ('B').
    try testing.expectEqual(@as(u21, 'B'), screen.grid.getCell(0, 0).char);
}

test "partial UTF-8 aborted by ESC — bug #114" {
    var screen: Screen = undefined;
    try screen.init(testing.allocator, 80, 24);
    defer screen.deinit();

    var parser = InputParser.init(&screen);
    defer parser.deinit();

    screen.cursor.x = 5;
    screen.cursor.y = 10;

    // Feed a UTF-8 lead byte (0xC3 starts a 2-byte sequence) then ESC.
    // With the bug, ESC is consumed as a continuation byte and the CSI
    // below is processed from .ground, writing 'A' and 'B' as characters.
    // With the fix, ESC aborts the partial UTF-8 and transitions to .esc.
    try parser.feed(&[_]u8{ 0xC3, 0x1B, '[', 'A' }); // CSI A = cursor up

    // Cursor should have moved up from y=10 to y=9.
    try testing.expectEqual(@as(u32, 5), screen.cursor.x);
    try testing.expectEqual(@as(u32, 9), screen.cursor.y);

    // No stray '?' (failed UTF-8 replacement) should have been written.
    try testing.expectEqual(@as(u21, 0), screen.grid.getCell(5, 10).char);
}

test "SOS/PM/APC with ESC backslash ST terminator — bug #131" {
    var screen: Screen = undefined;
    try screen.init(testing.allocator, 80, 24);
    defer screen.deinit();

    var parser = InputParser.init(&screen);
    defer parser.deinit();

    // SOS (ESC X) begins a string; ESC \ (ST) should terminate it.
    try parser.feed(&[_]u8{ 0x1B, 'X', 'h', 'e', 'l', 'l', 'o', 0x1B, '\\' });
    try testing.expect(parser.state == .ground);

    // Also test 8-bit SOS (0x98) + ESC \ termination
    try parser.feed(&[_]u8{ 0x98, 'w', 'o', 'r', 'l', 'd', 0x1B, '\\' });
    try testing.expect(parser.state == .ground);
}

test "CSI private marker after parameter digits is rejected — bug #138" {
    var parser = InputParser.init(undefined);
    try parser.feed(&[_]u8{ 0x1B, '[', '2', '5', '?', 'h' });
    try testing.expect(parser.state == .ground);
}

test "DECSM 1000/1002/1003/1006 mouse modes set screen flags for inner app compatibility — bug #247" {
    var screen: Screen = undefined;
    try screen.init(testing.allocator, 80, 24);
    defer screen.deinit();

    var parser = InputParser.init(&screen);
    defer parser.deinit();

    // DECSM 1000 (normal mouse tracking)
    try parser.feed("\x1b[?1000h");
    try testing.expect(screen.mode.mouse_standard);

    // DECSM 1002 (button event tracking)
    try parser.feed("\x1b[?1002h");
    try testing.expect(screen.mode.mouse_button);

    // DECSM 1006 (SGR mouse tracking)
    try parser.feed("\x1b[?1006h");
    try testing.expect(screen.mode.mouse_sgr);

    // DECSM 1003 (any-motion mouse tracking) — bug #422
    try parser.feed("\x1b[?1003h");
    try testing.expect(screen.mode.mouse_any);

    // DECRST 1000 turns off mouse_standard but leaves mouse_any active — bug #422
    try parser.feed("\x1b[?1000l");
    try testing.expect(!screen.mode.mouse_standard);
    try testing.expect(screen.mode.mouse_any);
}

test "OSC buffer capped at 1 MiB to prevent OOM — bug #261" {
    var screen: Screen = undefined;
    try screen.init(testing.allocator, 80, 24);
    defer screen.deinit();

    var parser = InputParser.init(&screen);
    defer parser.deinit();

    // Feed 1 MiB + 1 bytes of OSC data without terminator — should cap and drop to ground.
    var buf: [1024]u8 = undefined;
    @memset(&buf, 'A');
    const chunk = &buf;

    var total: usize = 0;
    const target = 1024 * 1024 + 256; // exceed the 1 MiB cap
    while (total < target) : (total += chunk.len) {
        const remaining = target - total;
        const send = if (remaining < chunk.len) remaining else chunk.len;
        try parser.feed(chunk[0..send]);
    }

    // Parser should have dropped back to ground state after hitting the cap.
    try testing.expectEqual(InputParser.State.ground, parser.state);
    // Buffer should have been cleared when capping.
    try testing.expectEqual(0, parser.osc_buf.items.len);
}

test "C1 NEL moves down without swallowing next byte — bug #388" {
    var screen: Screen = undefined;
    try screen.init(testing.allocator, 10, 5);
    defer screen.deinit();
    var parser = InputParser.init(&screen);
    defer parser.deinit();
    try parser.feed(&[_]u8{ 0x85, 'A' });
    try testing.expectEqual(@as(u32, 1), screen.cursor.y);
    try testing.expectEqual(@as(u21, 'A'), screen.grid.getCell(0, 1).char);
}

test "8-bit OSC (0x9D) collects until BEL — bug #388" {
    var screen: Screen = undefined;
    try screen.init(testing.allocator, 80, 24);
    defer screen.deinit();
    var parser = InputParser.init(&screen);
    defer parser.deinit();
    // With the bug 0x9D routed to PM/APC and the title was discarded until
    // a 7-bit ST that never comes.
    try parser.feed(&[_]u8{ 0x9D, '0', ';', 't', 0x07 });
    try testing.expectEqual(@as(u8, @intFromEnum(InputParser.State.ground)), @intFromEnum(parser.state));
    try testing.expectEqual(@as(u32, 0), screen.cursor.x);
}

test "ESC ESC backslash inside sixel payload still terminates — bug #388" {
    var screen: Screen = undefined;
    try screen.init(testing.allocator, 80, 24);
    defer screen.deinit();
    screen.cell_size_known = true;
    var parser = InputParser.init(&screen);
    defer parser.deinit();

    // Payload "A ESC B" then ESC ESC \: the double-ESC previously ate the
    // real terminator as data.
    try parser.feed("\x1bPqA\x1bB\x1b\x1b\\");
    try testing.expectEqual(@as(u8, @intFromEnum(InputParser.State.ground)), @intFromEnum(parser.state));
    var found: usize = 0;
    for (screen.sixel_images) |img| {
        if (img != null) found += 1;
    }
    try testing.expectEqual(@as(usize, 1), found);
}

test "SGR chain beyond 16 params applies trailing colour — bug #388" {
    var screen: Screen = undefined;
    try screen.init(testing.allocator, 10, 3);
    defer screen.deinit();
    // 18 bold toggles then an indexed colour: the old 16-slot cap dropped it.
    var params: [21]u32 = undefined;
    var subs: [21]bool = undefined;
    for (0..18) |i| {
        params[i] = 1;
        subs[i] = false;
    }
    params[18] = 38;
    params[19] = 5;
    params[20] = 196;
    subs[18] = false;
    subs[19] = false;
    subs[20] = false;
    screen.setSgr(&params, &subs);
    try testing.expect(screen.cur_cell.fg == @import("colour.zig").Colour.fromIndexed(196));
}

test "XTSMGRAPHICS unknown Ps1 gets no reply — bug #388" {
    var p = try makePipePty();
    defer _ = c_sys.close(p.read_fd);
    defer p.pty.deinit();
    var screen: Screen = undefined;
    try screen.init(testing.allocator, 80, 24);
    defer screen.deinit();
    var parser = InputParser.init(&screen);
    defer parser.deinit();
    parser.pty = &p.pty;

    try parser.feed("\x1b[?7;1S"); // Ps1=7 unsupported
    var buf: [64]u8 = undefined;
    try testing.expectEqualStrings("", drainFd(p.read_fd, &buf));

    try parser.feed("\x1b[?2;1S"); // sixel geometry: supported
    try testing.expect(std.mem.indexOf(u8, drainFd(p.read_fd, &buf), "\x1b[?2;") != null);
}

test "CAN (0x18) and SUB (0x1A) abort pending escape, CSI, and OSC sequences — bug #388" {
    var screen: Screen = undefined;
    try screen.init(testing.allocator, 80, 24);
    defer screen.deinit();
    var parser = InputParser.init(&screen);
    defer parser.deinit();

    // 1) Incomplete OSC aborted by CAN (0x18)
    try parser.feed("\x1b]0;unfinished title");
    try testing.expectEqual(InputParser.State.osc_string, parser.state);
    try parser.feed(&[_]u8{0x18}); // CAN
    try testing.expectEqual(InputParser.State.ground, parser.state);
    try testing.expectEqual(@as(usize, 0), parser.osc_buf.items.len);

    // 2) Incomplete CSI aborted by SUB (0x1A)
    try parser.feed("\x1b[10;20");
    try testing.expectEqual(InputParser.State.csi_param, parser.state);
    try parser.feed(&[_]u8{0x1A}); // SUB
    try testing.expectEqual(InputParser.State.ground, parser.state);
    try testing.expectEqual(@as(usize, 0), parser.param_count);

    // 3) Normal character following aborted sequence writes to screen as regular text
    try parser.feed("A");
    try testing.expectEqual(@as(u21, 'A'), screen.grid.getCell(0, 0).char);
}

fn expectScreensEqual(a: *Screen, b: *Screen) !void {
    try testing.expectEqual(a.cursor.x, b.cursor.x);
    try testing.expectEqual(a.cursor.y, b.cursor.y);
    try testing.expectEqual(a.grid.width, b.grid.width);
    try testing.expectEqual(a.grid.height, b.grid.height);
    try testing.expectEqual(a.grid.lines.items.len, b.grid.lines.items.len);
    for (a.grid.lines.items, b.grid.lines.items) |la, lb| {
        try testing.expectEqual(la.wrapped, lb.wrapped);
        try testing.expectEqual(la.cells.items.len, lb.cells.items.len);
        for (la.cells.items, lb.cells.items) |ca, cb| {
            try testing.expect(ca.eql(cb));
        }
    }
}

test "advanceBatch matches byte-at-a-time advance — bug #478" {
    const cases = [_][]const u8{
        "hello world",
        "plain ascii that wraps past the twenty column boundary 0123456789",
        "abc\x1b[31mdef\x1b[0m ghi",
        "line one\r\nline two\tX",
        "caf\xc3\xa9 \xe2\x9c\x93 done",
        "A\x18B\x1b[2Jclear",
        "\x1b]0;title\x07rest",
        "\xff\xfe plain after invalid lead",
        "\x1bPq#0;2;0;0;0#0~~\x1b\\after",
    };
    for (cases) |input| {
        var s1: Screen = undefined;
        try s1.init(testing.allocator, 20, 4);
        defer s1.deinit();
        var s2: Screen = undefined;
        try s2.init(testing.allocator, 20, 4);
        defer s2.deinit();
        var p1 = InputParser.init(&s1);
        defer p1.deinit();
        var p2 = InputParser.init(&s2);
        defer p2.deinit();

        try p1.advanceBatch(input);
        for (input) |b| try p2.advance(b);

        try testing.expectEqual(p1.state, p2.state);
        try expectScreensEqual(&s1, &s2);
    }
}

test "InputParser.deinit uses screen.allocator internally without external allocator arg — bug #499" {
    var screen: Screen = undefined;
    try screen.init(testing.allocator, 80, 24);
    defer screen.deinit();
    var parser = InputParser.init(&screen);
    // Allocate into osc_buf and dcs_buf
    try parser.feed("\x1b]0;temporary title\x07");
    try parser.feed("\x1bPq#0;2;100;100;100#0~~\x1b\\");
    // deinit() must free using screen.allocator without leaking or requiring an allocator argument
    parser.deinit();
}

test "ESC k window rename sequence invokes title callback — bug #563" {
    var screen: Screen = undefined;
    try screen.init(testing.allocator, 80, 24);
    defer screen.deinit();
    var parser = InputParser.init(&screen);
    defer parser.deinit();
    var mock = TitleMock{};
    parser.title_cb = TitleMock.callback;
    parser.title_ctx = &mock;
    try parser.feed("\x1bkvith\x1b\\");
    try testing.expect(mock.called);
    try testing.expectEqualStrings("vith", mock.title[0..mock.len]);

    // Empty title clear sequence
    mock.called = false;
    mock.len = 0;
    try parser.feed("\x1bk\x1b\\");
    try testing.expect(mock.called);
    try testing.expectEqual(@as(usize, 0), mock.len);
}

test "OSC 10/11 queries reply with X11 16-bit RGB matching terminator — bug #580" {
    const MockColours = struct {
        fg: ?[3]u8 = null,
        bg: ?[3]u8 = null,

        fn callback(ctx: ?*anyopaque, kind: InputParser.OscColourKind) ?[3]u8 {
            const self: *@This() = @ptrCast(@alignCast(ctx orelse return null));
            return switch (kind) {
                .fg => self.fg,
                .bg => self.bg,
            };
        }
    };

    var p = try makePipePty();
    defer _ = c_sys.close(p.read_fd);
    defer p.pty.deinit();

    var screen: Screen = undefined;
    try screen.init(testing.allocator, 80, 24);
    defer screen.deinit();
    var parser = InputParser.init(&screen);
    defer parser.deinit();
    parser.pty = &p.pty;

    var colours = MockColours{ .fg = .{ 0xe5, 0xe5, 0xe5 }, .bg = .{ 0x1e, 0x1e, 0x2e } };
    parser.osc_colour_cb = MockColours.callback;
    parser.osc_colour_ctx = &colours;

    var buf: [256]u8 = undefined;

    // BEL-terminated OSC 11 query mirrors BEL terminator
    try parser.feed("\x1b]11;?\x07");
    try testing.expectEqualStrings("\x1b]11;rgb:1e1e/1e1e/2e2e\x07", drainFd(p.read_fd, &buf));

    // ST-terminated OSC 10 query mirrors ST terminator
    try parser.feed("\x1b]10;?\x1b\\");
    try testing.expectEqualStrings("\x1b]10;rgb:e5e5/e5e5/e5e5\x1b\\", drainFd(p.read_fd, &buf));

    // 8-bit ST (0x9C) responds with 7-bit ST
    try parser.feed("\x1b]11;?\x9c");
    try testing.expectEqualStrings("\x1b]11;rgb:1e1e/1e1e/2e2e\x1b\\", drainFd(p.read_fd, &buf));

    // Pipelined OSC 11 + DA1 (exact probe sequence used by vith)
    try parser.feed("\x1b]11;?\x07\x1b[c");
    try testing.expectEqualStrings("\x1b]11;rgb:1e1e/1e1e/2e2e\x07\x1b[?63;4;22c", drainFd(p.read_fd, &buf));

    // Non-query OSC 11 produces no reply
    try parser.feed("\x1b]11;rgb:0000/0000/0000\x07");
    try testing.expectEqual(@as(usize, 0), drainFd(p.read_fd, &buf).len);

    // Unknown colour stays silent on OSC 11 while DA1 still replies
    colours.bg = null;
    try parser.feed("\x1b]11;?\x07\x1b[c");
    try testing.expectEqualStrings("\x1b[?63;4;22c", drainFd(p.read_fd, &buf));
}

test "OSC 0/2 routes to title_cb while ESC k routes to rename_cb — bug #634" {
    var screen: Screen = undefined;
    try screen.init(testing.allocator, 80, 24);
    defer screen.deinit();
    var parser = InputParser.init(&screen);
    defer parser.deinit();

    var title_mock = TitleMock{};
    var rename_mock = TitleMock{};
    parser.title_cb = TitleMock.callback;
    parser.title_ctx = &title_mock;
    parser.rename_cb = TitleMock.callback;
    parser.rename_ctx = &rename_mock;

    // OSC 0 and OSC 2 must invoke only title_cb, never rename_cb.
    try parser.feed("\x1b]0;pane\x07");
    try testing.expect(title_mock.called);
    try testing.expectEqualStrings("pane", title_mock.title[0..title_mock.len]);
    try testing.expect(!rename_mock.called);

    title_mock.called = false;
    title_mock.len = 0;
    try parser.feed("\x1b]2;pane2\x1b\\");
    try testing.expect(title_mock.called);
    try testing.expectEqualStrings("pane2", title_mock.title[0..title_mock.len]);
    try testing.expect(!rename_mock.called);

    // ESC k must invoke only rename_cb, never title_cb (including empty clear).
    title_mock.called = false;
    title_mock.len = 0;
    try parser.feed("\x1bkwin\x1b\\");
    try testing.expect(rename_mock.called);
    try testing.expectEqualStrings("win", rename_mock.title[0..rename_mock.len]);
    try testing.expect(!title_mock.called);

    rename_mock.called = false;
    rename_mock.len = 0;
    try parser.feed("\x1bk\x1b\\");
    try testing.expect(rename_mock.called);
    try testing.expectEqual(@as(usize, 0), rename_mock.len);
    try testing.expect(!title_mock.called);

    // Aborted ESC k clears osc_is_rename so a following OSC 0 still invokes title_cb.
    rename_mock.called = false;
    try parser.feed("\x1bkaborted\x1b[31mX");
    try testing.expect(!rename_mock.called);
    try parser.feed("\x1b]0;after\x07");
    try testing.expect(title_mock.called);
    try testing.expectEqualStrings("after", title_mock.title[0..title_mock.len]);
    try testing.expect(!rename_mock.called);
}
