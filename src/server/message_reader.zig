const std = @import("std");
const testing = std.testing;
const protocol = @import("protocol.zig");
const Packet = protocol.Packet;
const MessageType = protocol.MessageType;

pub const ReadError = error{
    InvalidPacket,
    PacketTooLarge,
    ConnectionClosed,
    ReadFailed,
    BufferFull,
};

pub const MessageReader = struct {
    // MAX_CLIENT_PACKET_SIZE + one server read chunk (4096, server.zig):
    // a full buffer may hold one complete max-size packet plus the head of
    // the next arriving in a single read. With only MAX_CLIENT_PACKET_SIZE
    // the reader returned BufferFull — and the server disconnected the
    // client — for legitimate back-to-back max-size packets (bug #599).
    buf: [protocol.MAX_CLIENT_PACKET_SIZE + 4096]u8 = undefined,
    head: usize = 0,
    pos: usize = 0,

    pub fn len(self: *const MessageReader) usize {
        return self.pos - self.head;
    }

    pub fn reset(self: *MessageReader) void {
        self.head = 0;
        self.pos = 0;
    }

    pub fn feed(self: *MessageReader, data: []const u8) ReadError!void {
        if (self.head >= self.pos) {
            self.head = 0;
            self.pos = 0;
        }
        if (data.len > self.buf.len - self.pos) {
            const unread = self.pos - self.head;
            if (self.head > 0 and data.len <= self.buf.len - unread) {
                if (unread > 0) {
                    std.mem.copyForwards(u8, self.buf[0..unread], self.buf[self.head..self.pos]);
                }
                self.head = 0;
                self.pos = unread;
            } else {
                return error.BufferFull;
            }
        }
        @memcpy(self.buf[self.pos..][0..data.len], data);
        self.pos += data.len;
    }

    pub fn tryParse(self: *MessageReader) ReadError!?Packet {
        const avail = self.pos - self.head;
        if (avail < 5) return null;

        const slice = self.buf[self.head..self.pos];
        const pkt_len = std.mem.readInt(u32, slice[0..4], .little);
        if (pkt_len < 5) return error.InvalidPacket;
        // The packet cap is the wire maximum, not the (now larger) buffer.
        if (pkt_len > protocol.MAX_CLIENT_PACKET_SIZE) return error.PacketTooLarge;

        if (avail < pkt_len) return null;

        const pkt = Packet{
            .header = .{
                .length = pkt_len,
                .msg_type = slice[4],
            },
            .data = slice[5..pkt_len],
        };

        return pkt;
    }

    pub fn consume(self: *MessageReader, pkt: Packet) void {
        const consumed: usize = pkt.header.length;
        if (self.head + consumed >= self.pos) {
            self.head = 0;
            self.pos = 0;
        } else {
            self.head += consumed;
        }
    }
};

pub fn serializePacket(pkt: Packet, out: []u8) []u8 {
    return pkt.serialize(out);
}

pub fn makeCommandPacket(cmd: []const u8) Packet {
    return Packet.make(.command, cmd);
}

pub fn makeReadyPacket() Packet {
    return Packet.make(.ready, "");
}

pub fn makeOutputPacket(data: []const u8) Packet {
    return Packet.make(.output, data);
}

pub fn makeErrorPacket(msg: []const u8) Packet {
    return Packet.make(.err, msg);
}

const exit_codes = init: {
    var arr: [256]u8 = undefined;
    for (&arr, 0..) |*item, i| {
        item.* = @intCast(i);
    }
    break :init arr;
};

pub fn makeExitPacket(code: u8) Packet {
    return Packet.make(.exit, exit_codes[code..][0..1]);
}

/// Decode a packet's message type byte safely. Returns null for bytes that
/// are not a valid MessageType — unlike @enumFromInt on a closed enum, which
/// would panic on wire-controlled input (bug #389).
pub fn packetType(pkt: Packet) ?MessageType {
    return MessageType.fromByte(pkt.header.msg_type);
}

test "message reader empty buffer" {
    var reader = MessageReader{};
    const pkt = try reader.tryParse();
    try testing.expect(pkt == null);
}

test "message reader partial header" {
    var reader = MessageReader{};
    try reader.feed(&[_]u8{ 0x06, 0x00, 0x00 });
    const pkt = try reader.tryParse();
    try testing.expect(pkt == null);
}

test "message reader complete packet" {
    var reader = MessageReader{};
    const original = Packet.make(.command, "hello");
    var buf: [128]u8 = undefined;
    const serialized = original.serialize(&buf);
    try reader.feed(serialized);

    const pkt = (try reader.tryParse()).?;
    try testing.expectEqual(@as(u8, @intFromEnum(MessageType.command)), pkt.header.msg_type);
    try testing.expectEqualStrings("hello", pkt.data);

    reader.consume(pkt);
    try testing.expectEqual(@as(usize, 0), reader.pos);
}

test "message reader partial body" {
    var reader = MessageReader{};
    const original = Packet.make(.command, "hello");
    var buf: [128]u8 = undefined;
    const serialized = original.serialize(&buf);

    try reader.feed(serialized[0..5]);
    const pkt1 = try reader.tryParse();
    try testing.expect(pkt1 == null);

    try reader.feed(serialized[5..]);
    const pkt2 = (try reader.tryParse()).?;
    try testing.expectEqualStrings("hello", pkt2.data);
}

test "message reader two packets" {
    var reader = MessageReader{};

    const pkt1 = Packet.make(.command, "cmd1");
    const pkt2 = Packet.make(.ready, "ok");
    var buf1: [128]u8 = undefined;
    var buf2: [128]u8 = undefined;
    const s1 = pkt1.serialize(&buf1);
    const s2 = pkt2.serialize(&buf2);

    try reader.feed(s1);
    try reader.feed(s2);

    const parsed1 = (try reader.tryParse()).?;
    try testing.expectEqualStrings("cmd1", parsed1.data);
    reader.consume(parsed1);

    const parsed2 = (try reader.tryParse()).?;
    try testing.expectEqualStrings("ok", parsed2.data);
    reader.consume(parsed2);
}

test "message reader invalid packet" {
    var reader = MessageReader{};
    try reader.feed(&[_]u8{ 0x03, 0x00, 0x00, 0x00, 0x01 });
    try testing.expectError(error.InvalidPacket, reader.tryParse());
}

test "message reader reset" {
    var reader = MessageReader{};
    try reader.feed("some data");
    reader.reset();
    try testing.expectEqual(@as(usize, 0), reader.pos);
}

test "make command packet" {
    const pkt = makeCommandPacket("new-session test");
    try testing.expectEqual(@as(u8, @intFromEnum(MessageType.command)), pkt.header.msg_type);
    try testing.expectEqualStrings("new-session test", pkt.data);
}

test "make ready packet" {
    const pkt = makeReadyPacket();
    try testing.expectEqual(@as(u8, @intFromEnum(MessageType.ready)), pkt.header.msg_type);
    try testing.expectEqual(@as(u32, 5), pkt.header.length);
}

test "make output packet" {
    const pkt = makeOutputPacket("session created");
    try testing.expectEqualStrings("session created", pkt.data);
}

test "make error packet" {
    const pkt = makeErrorPacket("unknown command");
    try testing.expectEqualStrings("unknown command", pkt.data);
}

test "make exit packet" {
    const pkt = makeExitPacket(0);
    try testing.expectEqual(@as(usize, 1), pkt.data.len);
    try testing.expectEqual(@as(u8, 0), pkt.data[0]);
}

test "packet type helper" {
    const pkt = Packet.make(.command, "test");
    try testing.expectEqual(MessageType.command, packetType(pkt).?);

    // Wire-controlled garbage must decode to null, not panic (bug #389).
    var bad = pkt;
    bad.header.msg_type = 0xEE;
    try testing.expect(packetType(bad) == null);
}

test "serialize and parse round trip" {
    var reader = MessageReader{};

    const original = makeCommandPacket("split-window -v");
    var buf: [128]u8 = undefined;
    const serialized = serializePacket(original, &buf);
    try reader.feed(serialized);

    const parsed = (try reader.tryParse()).?;
    try testing.expectEqual(MessageType.command, packetType(parsed).?);
    try testing.expectEqualStrings("split-window -v", parsed.data);
}

test "message reader large packet" {
    var reader = MessageReader{};

    var data: [256]u8 = undefined;
    @memset(&data, 'A');
    const pkt = Packet.make(.output, &data);
    var buf: [512]u8 = undefined;
    const serialized = pkt.serialize(&buf);
    try reader.feed(serialized);

    const parsed = (try reader.tryParse()).?;
    try testing.expectEqual(@as(usize, 256), parsed.data.len);
}

test "message reader consume partial remaining" {
    var reader = MessageReader{};

    const pkt1 = Packet.make(.command, "a");
    const pkt2 = Packet.make(.ready, "b");
    var buf1: [128]u8 = undefined;
    var buf2: [128]u8 = undefined;
    const s1 = pkt1.serialize(&buf1);
    const s2 = pkt2.serialize(&buf2);

    var combined: [128]u8 = undefined;
    @memcpy(combined[0..s1.len], s1);
    @memcpy(combined[s1.len..][0..s2.len], s2);
    try reader.feed(combined[0 .. s1.len + s2.len]);

    const p1 = (try reader.tryParse()).?;
    try testing.expectEqualStrings("a", p1.data);
    reader.consume(p1);

    try testing.expect(reader.pos > 0);

    const p2 = (try reader.tryParse()).?;
    try testing.expectEqualStrings("b", p2.data);
    reader.consume(p2);

    try testing.expectEqual(@as(usize, 0), reader.pos);
}

test "message reader rejects client packet exceeding MAX_CLIENT_PACKET_SIZE" {
    var reader = MessageReader{};

    // Create a packet that is slightly too large
    var header_buf: [5]u8 = undefined;
    const len = protocol.MAX_CLIENT_PACKET_SIZE + 1;
    std.mem.writeInt(u32, header_buf[0..4], len, .little);
    header_buf[4] = @intFromEnum(protocol.MessageType.command);

    try reader.feed(&header_buf);

    // Feeding should either succeed or fail depending on buffer space.
    // If it succeeds, tryParse should reject it as PacketTooLarge.
    try testing.expectError(error.PacketTooLarge, reader.tryParse());
}

test "back-to-back max-size client packets parse without BufferFull — bug #599" {
    var reader = MessageReader{};

    // 30 legitimate 4293-byte stdin_data packets (4288 payload + header),
    // fed in 4096-byte server reads exactly as handleClient does. The old
    // 8192-byte buffer only BufferFulls after ~21 packets (the
    // 4293 mod 4096 drift cycles the partial length into the dead window)
    // — two packets passed pre- and post-fix and guarded nothing.
    const n_pkts = 30;
    var stream_buf: [4293 * n_pkts]u8 = undefined;
    var payload: [4288]u8 = undefined;
    for (0..n_pkts) |k| {
        @memset(&payload, @intCast('A' + k));
        const pkt = Packet.make(.stdin_data, &payload);
        const ser = pkt.serialize(stream_buf[k * 4293 ..]);
        try testing.expectEqual(@as(usize, 4293), ser.len);
    }
    const stream = stream_buf[0..];

    var parsed_count: usize = 0;
    var off: usize = 0;
    while (off < stream.len) {
        const chunk = stream[off..@min(off + 4096, stream.len)];
        try reader.feed(chunk); // must not BufferFull (bug #599)
        off += chunk.len;
        while (try reader.tryParse()) |p| {
            try testing.expectEqual(@as(usize, 4293), p.header.length);
            const expected: u8 = @intCast('A' + parsed_count);
            for (p.data) |b| try testing.expectEqual(expected, b);
            parsed_count += 1;
            reader.consume(p);
        }
    }
    try testing.expectEqual(@as(usize, n_pkts), parsed_count);
}

test "message reader compacts on feed only when tail space is exhausted" {
    var reader = MessageReader{};

    const pkt_a = Packet.make(.stdin_data, "0123456789A"); // 16 bytes
    var ser_buf: [32]u8 = undefined;
    const ser = pkt_a.serialize(&ser_buf);

    // Fill almost the entire 8 KiB buffer with 500 packets (8,000 bytes).
    for (0..500) |_| {
        try reader.feed(ser);
    }
    try testing.expectEqual(@as(usize, 8000), reader.len());

    // Consume 499 packets: head advances in O(1) without shifting.
    for (0..499) |_| {
        const parsed = (try reader.tryParse()).?;
        try testing.expectEqualStrings("0123456789A", parsed.data);
        reader.consume(parsed);
    }
    try testing.expectEqual(@as(usize, 16), reader.len());
    try testing.expectEqual(@as(usize, 7984), reader.head);

    // Feed 300 more packets (4800 bytes > 4288 tail bytes remaining in the
    // enlarged buffer, bug #599): feed must compact exactly once.
    for (0..300) |_| {
        try reader.feed(ser);
    }
    try testing.expectEqual(@as(usize, 0), reader.head);
    try testing.expectEqual(@as(usize, 301 * 16), reader.len());

    // Drain all 301 packets cleanly.
    var drained: usize = 0;
    while (try reader.tryParse()) |p| {
        try testing.expectEqualStrings("0123456789A", p.data);
        reader.consume(p);
        drained += 1;
    }
    try testing.expectEqual(@as(usize, 301), drained);
    try testing.expectEqual(@as(usize, 0), reader.pos);
    try testing.expectEqual(@as(usize, 0), reader.head);
}
