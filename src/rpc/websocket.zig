//! RFC 6455 upgrade validation and message framing for the native listener.
const std = @import("std");

pub const Upgrade = struct {
    requested: bool = false,
    connection_upgrade: bool = false,
    key: ?[]const u8 = null,
    version: ?[]const u8 = null,
    origin: ?[]const u8 = null,
    duplicate: bool = false,

    pub fn inspect(request: *const std.http.Server.Request) Upgrade {
        var result: Upgrade = .{};
        var headers = request.iterateHeaders();
        while (headers.next()) |header| {
            const name = header.name;
            if (std.ascii.eqlIgnoreCase(name, "upgrade")) {
                result.requested = result.requested or hasToken(header.value, "websocket");
            } else if (std.ascii.eqlIgnoreCase(name, "connection")) {
                result.connection_upgrade = result.connection_upgrade or hasToken(header.value, "upgrade");
            } else if (std.ascii.eqlIgnoreCase(name, "sec-websocket-key")) {
                result.setOnce(&result.key, header.value);
            } else if (std.ascii.eqlIgnoreCase(name, "sec-websocket-version")) {
                result.setOnce(&result.version, header.value);
            } else if (std.ascii.eqlIgnoreCase(name, "origin")) {
                result.setOnce(&result.origin, header.value);
            }
        }
        return result;
    }

    fn setOnce(self: *Upgrade, field: *?[]const u8, value: []const u8) void {
        if (field.* != null) self.duplicate = true;
        field.* = value;
    }

    pub fn validKey(self: Upgrade) ?[]const u8 {
        if (self.duplicate or !self.connection_upgrade) return null;
        if (!std.mem.eql(u8, self.version orelse return null, "13")) return null;
        const key = self.key orelse return null;
        const decoder = std.base64.standard.Decoder;
        var nonce: [16]u8 = undefined;
        if ((decoder.calcSizeForSlice(key) catch return null) != nonce.len) return null;
        decoder.decode(&nonce, key) catch return null;
        return key;
    }

    pub fn originAllowed(self: Upgrade, host: []const u8, allowed: ?[]const u8) bool {
        const origin = self.origin orelse return true;
        if (allowed) |value| {
            if (std.mem.eql(u8, value, "*") or std.mem.eql(u8, value, origin)) return true;
        }
        const origin_host = if (origin.len >= 7 and std.ascii.eqlIgnoreCase(origin[0..7], "http://"))
            origin[7..]
        else if (origin.len >= 8 and std.ascii.eqlIgnoreCase(origin[0..8], "https://"))
            origin[8..]
        else
            return false;
        return std.ascii.eqlIgnoreCase(origin_host, host);
    }
};

fn hasToken(header: []const u8, token: []const u8) bool {
    var tokens = std.mem.splitScalar(u8, header, ',');
    while (tokens.next()) |item| {
        if (std.ascii.eqlIgnoreCase(std.mem.trim(u8, item, " \t"), token)) return true;
    }
    return false;
}

pub const Opcode = enum(u4) {
    continuation = 0,
    text = 1,
    binary = 2,
    close = 8,
    ping = 9,
    pong = 10,
};

pub const Frame = struct {
    final: bool,
    opcode: Opcode,
    len: usize,
    mask: [4]u8,

    fn read(reader: *std.Io.Reader, max_bytes: usize) !Frame {
        var bytes: [2]u8 = undefined;
        try reader.readSliceAll(&bytes);
        if (bytes[0] & 0x70 != 0 or bytes[1] & 0x80 == 0) return error.Protocol;
        const opcode = std.enums.fromInt(Opcode, bytes[0] & 0x0f) orelse return error.Protocol;
        const final = bytes[0] & 0x80 != 0;
        const control = @backingInt(opcode) >= 8;
        const marker = bytes[1] & 0x7f;
        if (control and (!final or marker > 125)) return error.Protocol;
        const len: u64 = switch (marker) {
            126 => len: {
                const n = try reader.takeInt(u16, .big);
                if (n < 126) return error.Protocol;
                break :len n;
            },
            127 => len: {
                const n = try reader.takeInt(u64, .big);
                if (n < 65536 or n >> 63 != 0) return error.Protocol;
                break :len n;
            },
            else => marker,
        };
        if (!control and len > max_bytes) return error.MessageTooLarge;
        var frame = Frame{ .final = final, .opcode = opcode, .len = @intCast(len), .mask = undefined };
        try reader.readSliceAll(&frame.mask);
        return frame;
    }

    fn readPayload(self: Frame, reader: *std.Io.Reader, dest: []u8) !void {
        std.debug.assert(dest.len == self.len);
        try reader.readSliceAll(dest);
        for (dest, 0..) |*byte, i| byte.* ^= self.mask[i % self.mask.len];
    }
};

pub fn writeFrame(writer: *std.Io.Writer, opcode: Opcode, payload: []const u8) !void {
    try writer.writeByte(0x80 | @as(u8, @backingInt(opcode)));
    if (payload.len <= 125) {
        try writer.writeByte(@intCast(payload.len));
    } else if (payload.len <= std.math.maxInt(u16)) {
        try writer.writeByte(126);
        try writer.writeInt(u16, @intCast(payload.len), .big);
    } else {
        try writer.writeByte(127);
        try writer.writeInt(u64, payload.len, .big);
    }
    try writer.writeAll(payload);
    try writer.flush();
}

pub fn writeClose(writer: *std.Io.Writer, code: u16) !void {
    var bytes: [2]u8 = undefined;
    std.mem.writeInt(u16, &bytes, code, .big);
    try writeFrame(writer, .close, &bytes);
}

fn validateClose(payload: []const u8) !void {
    if (payload.len == 0) return;
    if (payload.len < 2) return error.Protocol;
    const code = std.mem.readInt(u16, payload[0..2], .big);
    switch (code) {
        1000...1003, 1007...1014, 3000...4999 => {},
        else => return error.Protocol,
    }
    if (!std.unicode.utf8ValidateSlice(payload[2..])) return error.InvalidUtf8;
}

pub const Messages = struct {
    payload: std.ArrayList(u8) = .empty,
    fragmented: bool = false,

    pub const Event = union(enum) {
        incomplete,
        text: []const u8,
        ping: []const u8,
        pong,
        close: []const u8,
    };

    pub fn deinit(self: *Messages, allocator: std.mem.Allocator) void {
        self.payload.deinit(allocator);
    }

    pub fn read(
        self: *Messages,
        allocator: std.mem.Allocator,
        reader: *std.Io.Reader,
        max_bytes: usize,
        control_buffer: *[125]u8,
    ) !Event {
        const frame = try Frame.read(reader, max_bytes);
        switch (frame.opcode) {
            .ping, .pong, .close => {
                const bytes = control_buffer[0..frame.len];
                try frame.readPayload(reader, bytes);
                if (frame.opcode == .ping) return .{ .ping = bytes };
                if (frame.opcode == .pong) return .pong;
                try validateClose(bytes);
                return .{ .close = bytes };
            },
            .continuation => if (!self.fragmented) return error.Protocol,
            .text, .binary => {
                if (self.fragmented) return error.Protocol;
                if (frame.opcode == .binary) return error.UnsupportedData;
                if (self.payload.capacity > 64 * 1024) {
                    self.payload.clearAndFree(allocator);
                } else {
                    self.payload.clearRetainingCapacity();
                }
            },
        }

        if (frame.len > max_bytes - self.payload.items.len) return error.MessageTooLarge;
        const dest = try self.payload.addManyAsSlice(allocator, frame.len);
        try frame.readPayload(reader, dest);
        self.fragmented = !frame.final;
        if (self.fragmented) return .incomplete;
        if (!std.unicode.utf8ValidateSlice(self.payload.items)) return error.InvalidUtf8;
        return .{ .text = self.payload.items };
    }
};

test "masked fragments handle interleaved ping and close" {
    const bytes = "\x01\x82abcd" ++ "\x09\x07" ++
        "\x89\x81abcd" ++ "\x40" ++
        "\x80\x83abcd" ++ "\x0d\x0e\x0c" ++
        "\x88\x82abcd" ++ "\x62\x8a";
    var reader = std.Io.Reader.fixed(bytes);
    var messages: Messages = .{};
    defer messages.deinit(std.testing.allocator);
    var control: [125]u8 = undefined;
    try std.testing.expect((try messages.read(std.testing.allocator, &reader, 5, &control)) == .incomplete);
    const ping = try messages.read(std.testing.allocator, &reader, 5, &control);
    try std.testing.expectEqualStrings("!", ping.ping);
    const text = try messages.read(std.testing.allocator, &reader, 5, &control);
    try std.testing.expectEqualStrings("hello", text.text);
    const close = try messages.read(std.testing.allocator, &reader, 5, &control);
    try std.testing.expectEqualStrings("\x03\xe8", close.close);
}

test "originAllowed permits both http and https same-origin upgrades" {
    const http_upgrade: Upgrade = .{ .origin = "http://rpc.example.com:8545" };
    const https_upgrade: Upgrade = .{ .origin = "HTTPS://rpc.example.com" };
    const evil_upgrade: Upgrade = .{ .origin = "https://evil.example.com" };
    try std.testing.expect(http_upgrade.originAllowed("rpc.example.com:8545", null));
    try std.testing.expect(https_upgrade.originAllowed("rpc.example.com", null));
    try std.testing.expect(!evil_upgrade.originAllowed("rpc.example.com", null));
}

test "invalid frame flags, sizes, close payloads and continuations" {
    var control: [125]u8 = undefined;
    var messages: Messages = .{};
    defer messages.deinit(std.testing.allocator);
    const cases = .{
        .{ "\x81\x00", error.Protocol },
        .{ "\xc1\x80", error.Protocol },
        .{ "\x89\xfe", error.Protocol },
        .{ "\x09\x80", error.Protocol },
        .{ "\x81\xfe\x00\x7d", error.Protocol },
        .{ "\x81\xff\x80\x00\x00\x00\x00\x00\x00\x00", error.Protocol },
        .{ "\x80\x80abcd", error.Protocol },
        .{ "\x88\x81abcd\x00", error.Protocol },
        .{ "\x81\x81\x00\x00\x00\x00\xff", error.InvalidUtf8 },
        .{ "\x81\x8b", error.MessageTooLarge },
    };
    inline for (cases) |case| {
        var reader = std.Io.Reader.fixed(case[0]);
        try std.testing.expectError(case[1], messages.read(std.testing.allocator, &reader, 10, &control));
    }
}

test "server writes all three length encodings without masking" {
    var data = @as([65536]u8, @splat('x'));
    const lengths = [_]usize{ 0, 125, 126, 65535, 65536 };
    const headers = [_][]const u8{
        "\x81\x00",
        "\x81\x7d",
        "\x81\x7e\x00\x7e",
        "\x81\x7e\xff\xff",
        "\x81\x7f\x00\x00\x00\x00\x00\x01\x00\x00",
    };
    for (lengths, headers) |length, header| {
        var writer = std.Io.Writer.Allocating.init(std.testing.allocator);
        defer writer.deinit();
        try writeFrame(&writer.writer, .text, data[0..length]);
        try std.testing.expectEqualStrings(header, writer.written()[0..header.len]);
        try std.testing.expectEqualStrings(data[0..length], writer.written()[header.len..]);
    }
}

test "client extended lengths decode and unmask at the configured boundary" {
    const allocator = std.testing.allocator;
    const lengths = [_]usize{ 126, 65536 };
    const headers = [_][]const u8{
        "\x81\xfe\x00\x7e",
        "\x81\xff\x00\x00\x00\x00\x00\x01\x00\x00",
    };
    for (lengths, headers) |len, header| {
        const mask = "abcd";
        const wire = try allocator.alloc(u8, header.len + mask.len + len);
        defer allocator.free(wire);
        @memcpy(wire[0..header.len], header);
        @memcpy(wire[header.len..][0..mask.len], mask);
        for (wire[header.len + mask.len ..], 0..) |*byte, index| byte.* = mask[index % mask.len] ^ 'x';
        var reader = std.Io.Reader.fixed(wire);
        var messages: Messages = .{};
        defer messages.deinit(allocator);
        var control: [125]u8 = undefined;
        const event = try messages.read(allocator, &reader, len, &control);
        try std.testing.expectEqual(len, event.text.len);
        try std.testing.expect(std.mem.allEqual(u8, event.text, 'x'));
    }
}
