const std = @import("std");
const testing = std.testing;

pub const Error = error{
    InvalidPacket,
    SizeMismatch,
    InvalidData,
};

pub const MAX_PACKET_SIZE = 16 * 1024 * 1024; // 16 MiB (server-to-client maximum; must fit a large sixel frame)
pub const MAX_CLIENT_PACKET_SIZE = 8192; // 8 KiB (client-to-server maximum)

pub const MessageType = enum(u8) {
    identify_term = 0x01, // Payload: Opaque terminal name string (e.g. "xterm-256color")
    command = 0x04,
    resize = 0x05,
    detach = 0x06,
    stdin_data = 0x08,
    cell_size = 0x09, // Payload: u32 cell_height_px, u32 cell_width_px (little-endian)
    redraw = 0x0A, // Client → server: reset this client's diff state; full repaint next render
    term_colours = 0x0B, // Client → server: outer terminal OSC 10/11 fg/bg RGB (8-byte payload)

    ready = 0x80,
    output = 0x81,
    exit = 0x82,
    err = 0x83,
    request_cell_size = 0x84, // Server → client: please query CSI 14 t and reply with cell_size
    client_log = 0x85, // Server → client: path for the client's log (empty = disabled)

    pub fn isRequest(self: MessageType) bool {
        return @intFromEnum(self) < 0x80;
    }

    pub fn fromByte(byte: u8) ?MessageType {
        return switch (byte) {
            0x01 => .identify_term,
            0x04 => .command,
            0x05 => .resize,
            0x06 => .detach,
            0x08 => .stdin_data,
            0x09 => .cell_size,
            0x0A => .redraw,
            0x0B => .term_colours,
            0x80 => .ready,
            0x81 => .output,
            0x82 => .exit,
            0x83 => .err,
            0x84 => .request_cell_size,
            0x85 => .client_log,
            else => return null,
        };
    }
};

pub const Header = struct {
    length: u32,
    msg_type: u8,

    pub fn encode(self: Header, buf: *[5]u8) void {
        std.mem.writeInt(u32, buf[0..4], self.length, .little);
        buf[4] = self.msg_type;
    }
};

pub const Packet = struct {
    header: Header,
    data: []const u8,
    is_owned: bool = false,

    pub fn deinit(self: *Packet, allocator: std.mem.Allocator) void {
        if (self.is_owned) {
            allocator.free(self.data);
            self.is_owned = false;
        }
    }

    pub fn serialize(self: Packet, buf: []u8) []u8 {
        const required = 5 + self.data.len;
        if (buf.len < required) return buf[0..0];
        var hdr_buf: [5]u8 = undefined;
        self.header.encode(&hdr_buf);
        @memcpy(buf[0..5], &hdr_buf);
        if (self.data.len > 0) {
            @memcpy(buf[5..][0..self.data.len], self.data);
        }
        return buf[0..required];
    }

    pub fn deserialize(buf: []const u8) Error!Packet {
        if (buf.len < 5) return error.InvalidPacket;
        const len = std.mem.readInt(u32, buf[0..4], .little);
        if (len < 5) return error.InvalidPacket;
        if (buf.len < len) return error.SizeMismatch;
        return Packet{
            .header = .{
                .length = len,
                .msg_type = buf[4],
            },
            .data = buf[5..len],
        };
    }

    pub fn make(msg_type: MessageType, data: []const u8) Packet {
        // Keep header and body consistent: instead of clamping the declared
        // length while keeping the full slice (serialize would copy more body
        // than the header declares), truncate the body to what a u32 length
        // can describe. Unreachable with real payloads (bug #389).
        const max_body = std.math.maxInt(u32) - 5;
        const body = if (data.len > max_body) data[0..max_body] else data;
        const length: u32 = @intCast(5 + body.len);

        return Packet{
            .header = .{
                .length = length,
                .msg_type = @intFromEnum(msg_type),
            },
            .data = body,
        };
    }
};

pub const TermColours = struct {
    pub const FLAG_FG: u8 = 0x01;
    pub const FLAG_BG: u8 = 0x02;
    pub const PAYLOAD_LEN: usize = 8;

    fg: ?[3]u8 = null,
    bg: ?[3]u8 = null,

    pub fn encode(self: TermColours, buf: *[PAYLOAD_LEN]u8) void {
        var flags: u8 = 0;
        if (self.fg) |fg| {
            flags |= FLAG_FG;
            buf[1] = fg[0];
            buf[2] = fg[1];
            buf[3] = fg[2];
        } else {
            buf[1] = 0;
            buf[2] = 0;
            buf[3] = 0;
        }
        if (self.bg) |bg| {
            flags |= FLAG_BG;
            buf[4] = bg[0];
            buf[5] = bg[1];
            buf[6] = bg[2];
        } else {
            buf[4] = 0;
            buf[5] = 0;
            buf[6] = 0;
        }
        buf[0] = flags;
        buf[7] = 0;
    }

    pub fn decode(data: []const u8) Error!TermColours {
        if (data.len < PAYLOAD_LEN) return error.InvalidData;
        const flags = data[0];
        return .{
            .fg = if ((flags & FLAG_FG) != 0) .{ data[1], data[2], data[3] } else null,
            .bg = if ((flags & FLAG_BG) != 0) .{ data[4], data[5], data[6] } else null,
        };
    }
};

/// Validate a wire-declared packet length before waiting for its body.
/// Shared by the client's stream parser so a corrupted/hostile length can
/// never pin the client buffering forever (bug #375).
pub fn validPacketLength(pkt_len: u32) bool {
    return pkt_len >= 5 and pkt_len <= MAX_PACKET_SIZE;
}

test "validPacketLength bounds — bug #375" {
    try testing.expect(validPacketLength(5));
    try testing.expect(validPacketLength(MAX_PACKET_SIZE));
    try testing.expect(!validPacketLength(4));
    try testing.expect(!validPacketLength(0));
    try testing.expect(!validPacketLength(MAX_PACKET_SIZE + 1));
    try testing.expect(!validPacketLength(std.math.maxInt(u32)));
}

test "header encode" {
    var buf: [5]u8 = undefined;
    const hdr = Header{ .length = 0x01020304, .msg_type = 0xAA };
    hdr.encode(&buf);
    try testing.expectEqual(@as(u8, 0x04), buf[0]);
    try testing.expectEqual(@as(u8, 0xAA), buf[4]);
}

test "packet round trip" {
    const original = Packet.make(.command, "hello");
    var buf: [128]u8 = undefined;
    const serialized = original.serialize(&buf);
    const parsed = try Packet.deserialize(serialized);
    try testing.expectEqual(@as(u8, @intFromEnum(MessageType.command)), parsed.header.msg_type);
    try testing.expectEqual(@as(u32, 10), parsed.header.length);
    try testing.expectEqualStrings("hello", parsed.data);
}

test "packet with no data" {
    const p = Packet.make(.ready, "");
    try testing.expectEqual(@as(u32, 5), p.header.length);
}

test "packet deinit frees owned data and is idempotent" {
    var pkt = Packet{
        .header = .{ .length = 6, .msg_type = @intFromEnum(MessageType.ready) },
        .data = try testing.allocator.dupe(u8, "hello"),
        .is_owned = true,
    };
    pkt.deinit(testing.allocator);
    pkt.deinit(testing.allocator);
}

test "message type fromByte rejects invalid values" {
    try testing.expect(MessageType.fromByte(0x00) == null);
    try testing.expect(MessageType.fromByte(0x02) == null); // identify_cwd removed
    try testing.expect(MessageType.fromByte(0x03) == null); // identify_done removed
    try testing.expect(MessageType.fromByte(0x07) == null); // shell removed
    try testing.expect(MessageType.fromByte(0x7F) == null);
    try testing.expectEqual(MessageType.request_cell_size, MessageType.fromByte(0x84).?);
    try testing.expect(MessageType.fromByte(0xFF) == null);
    try testing.expectEqual(MessageType.command, MessageType.fromByte(0x04).?);
    try testing.expectEqual(MessageType.ready, MessageType.fromByte(0x80).?);
    try testing.expectEqual(MessageType.detach, MessageType.fromByte(0x06).?);
    try testing.expectEqual(MessageType.output, MessageType.fromByte(0x81).?);
    try testing.expectEqual(MessageType.cell_size, MessageType.fromByte(0x09).?);
    try testing.expectEqual(MessageType.redraw, MessageType.fromByte(0x0A).?);
    try testing.expectEqual(MessageType.term_colours, MessageType.fromByte(0x0B).?);
    try testing.expectEqual(MessageType.client_log, MessageType.fromByte(0x85).?);
}

test "TermColours encode/decode round trip — bug #580" {
    var buf: [TermColours.PAYLOAD_LEN]u8 = undefined;

    const both = TermColours{ .fg = .{ 0xe5, 0xe5, 0xe5 }, .bg = .{ 0x1e, 0x1e, 0x2e } };
    both.encode(&buf);
    const decoded_both = try TermColours.decode(&buf);
    try testing.expectEqualDeep(both.fg, decoded_both.fg);
    try testing.expectEqualDeep(both.bg, decoded_both.bg);

    const bg_only = TermColours{ .bg = .{ 0x00, 0x00, 0x00 } };
    bg_only.encode(&buf);
    const decoded_bg = try TermColours.decode(&buf);
    try testing.expect(decoded_bg.fg == null);
    try testing.expectEqualDeep([3]u8{ 0x00, 0x00, 0x00 }, decoded_bg.bg.?);

    const fg_only = TermColours{ .fg = .{ 0xff, 0xff, 0xff } };
    fg_only.encode(&buf);
    const decoded_fg = try TermColours.decode(&buf);
    try testing.expectEqualDeep([3]u8{ 0xff, 0xff, 0xff }, decoded_fg.fg.?);
    try testing.expect(decoded_fg.bg == null);

    try testing.expectError(error.InvalidData, TermColours.decode(buf[0..7]));
}

test "message type request detection" {
    try testing.expect(MessageType.command.isRequest());
    try testing.expect(!MessageType.ready.isRequest());
}

test "packet layout byte-exact structure" {
    const pkt = Packet.make(.command, "A");
    var buf: [16]u8 = undefined;
    const serialized = pkt.serialize(&buf);

    try testing.expectEqual(@as(usize, 6), serialized.len);
    try testing.expectEqual(@as(u8, 0x06), serialized[0]);
    try testing.expectEqual(@as(u8, 0x00), serialized[1]);
    try testing.expectEqual(@as(u8, 0x00), serialized[2]);
    try testing.expectEqual(@as(u8, 0x00), serialized[3]);
    try testing.expectEqual(@as(u8, 0x04), serialized[4]);
    try testing.expectEqual(@as(u8, 0x41), serialized[5]);
}

test "packet deserialize works with trailing data" {
    const original = Packet.make(.command, "hello");
    var buf: [128]u8 = undefined;
    const serialized = original.serialize(&buf);

    // Append extra garbage to the end of the buffer
    var larger_buf: [256]u8 = undefined;
    @memcpy(larger_buf[0..serialized.len], serialized);
    @memcpy(larger_buf[serialized.len..][0..10], "extradata!");

    const parsed = try Packet.deserialize(larger_buf[0 .. serialized.len + 10]);
    try testing.expectEqual(MessageType.command, @as(MessageType, @enumFromInt(parsed.header.msg_type)));
    try testing.expectEqual(@as(u32, 10), parsed.header.length);
    try testing.expectEqualStrings("hello", parsed.data);
}

test "packet serialize handles small buffer safely — bug #228" {
    const pkt = Packet.make(.command, "hello");
    var small_buf: [4]u8 = undefined;
    const res = pkt.serialize(&small_buf);
    try testing.expectEqual(@as(usize, 0), res.len);
}

test "packet deserialize handles malformed len < 5 — bug #228" {
    const bad_pkt = [_]u8{ 0x03, 0x00, 0x00, 0x00, 0x01 }; // len = 3 (< 5)
    try testing.expectError(error.InvalidPacket, Packet.deserialize(&bad_pkt));
}

test "Packet.make clamps length safely without integer overflow — bug #258" {
    const pkt = Packet.make(.command, "hello");
    try testing.expectEqual(@as(u32, 10), pkt.header.length);
}
