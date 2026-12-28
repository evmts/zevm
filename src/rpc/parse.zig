const std = @import("std");
const jsonrpc = @import("jsonrpc");
const primitives = @import("primitives");

pub const LightBlockSelector = union(enum) {
    latest,
    earliest,
    pending,
    safe,
    finalized,
    number: u64,
};

pub fn paramsArrayItems(params: ?std.json.Value) ![]const std.json.Value {
    const value = params orelse return error.InvalidParams;
    return switch (value) {
        .array => |array| array.items,
        else => error.InvalidParams,
    };
}

const HEX_INVALID: u8 = 0xff;
const HEX_LUT: [256]u8 = blk: {
    var table = @as([256]u8, @splat(HEX_INVALID));
    for ('0'..'9' + 1) |c| table[c] = @intCast(c - '0');
    for ('a'..'f' + 1) |c| table[c] = @intCast(c - 'a' + 10);
    for ('A'..'F' + 1) |c| table[c] = @intCast(c - 'A' + 10);
    break :blk table;
};

inline fn decodeHexPair(hi_char: u8, lo_char: u8) ?u8 {
    const hi = HEX_LUT[hi_char];
    const lo = HEX_LUT[lo_char];
    if ((hi | lo) == HEX_INVALID) return null;
    return (hi << 4) | lo;
}

pub fn hasHexPrefix(text: []const u8) bool {
    return text.len >= 2 and text[0] == '0' and text[1] == 'x';
}

pub fn isQuantityHex(text: []const u8) bool {
    if (text.len <= 2) return false;
    if (!hasHexPrefix(text)) return false;
    if (text.len > 3 and text[2] == '0') return false;
    for (text[2..]) |c| {
        if (HEX_LUT[c] == HEX_INVALID) return false;
    }
    return true;
}

pub fn parseQuantityString(comptime T: type, text: []const u8) !T {
    if (text.len <= 2 or text[0] != '0' or text[1] != 'x') return error.InvalidParams;
    const hex = text[2..];
    if (hex.len > 1 and hex[0] == '0') return error.InvalidParams;

    const info = @typeInfo(T).int;
    if (info.signedness == .unsigned and info.bits > 4) {
        const max_hex_digits = (info.bits + 3) / 4;
        if (hex.len > max_hex_digits) return error.InvalidParams;
        const Shift = std.math.Log2Int(T);
        var value: T = 0;
        for (hex) |c| {
            const nibble = HEX_LUT[c];
            if (nibble == HEX_INVALID) return error.InvalidParams;
            const shifted = @shlWithOverflow(value, @as(Shift, 4));
            if (shifted[1] != 0) return error.InvalidParams;
            value = shifted[0] | @as(T, nibble);
        }
        return value;
    }

    var value: T = 0;
    for (hex) |c| {
        const nibble = HEX_LUT[c];
        if (nibble == HEX_INVALID) return error.InvalidParams;
        const mul = @mulWithOverflow(value, 16);
        if (mul[1] != 0) return error.InvalidParams;
        const add = @addWithOverflow(mul[0], @as(T, nibble));
        if (add[1] != 0) return error.InvalidParams;
        value = add[0];
    }
    return value;
}

pub fn parseQuantityValue(comptime T: type, value: std.json.Value) !T {
    return switch (value) {
        .string => |text| parseQuantityString(T, text),
        else => error.InvalidParams,
    };
}

pub fn parseQuantity(comptime T: type, quantity: jsonrpc.types.Quantity) !T {
    return parseQuantityValue(T, quantity.value);
}

pub fn validateQuantityValue(value: std.json.Value) !void {
    switch (value) {
        .string => |text| if (!isQuantityHex(text)) return error.InvalidParams,
        else => return error.InvalidParams,
    }
}

pub fn parseAddressString(text: []const u8) !primitives.Address {
    if (text.len != 42 or text[0] != '0' or text[1] != 'x') return error.InvalidParams;
    const hex = text[2..];
    var bytes: [20]u8 = undefined;
    for (&bytes, 0..) |*dst, i| {
        dst.* = decodeHexPair(hex[i * 2], hex[i * 2 + 1]) orelse return error.InvalidParams;
    }
    return .{ .bytes = bytes };
}

pub fn parseAddressValue(value: std.json.Value) !primitives.Address {
    return switch (value) {
        .string => |text| parseAddressString(text),
        else => error.InvalidParams,
    };
}

pub fn isHash32(text: []const u8) bool {
    if (text.len != 66 or text[0] != '0' or text[1] != 'x') return false;
    for (text[2..]) |c| {
        if (HEX_LUT[c] == HEX_INVALID) return false;
    }
    return true;
}

pub fn parseHash32String(text: []const u8) ![32]u8 {
    if (text.len != 66 or text[0] != '0' or text[1] != 'x') return error.InvalidParams;
    const hex = text[2..];
    var bytes: [32]u8 = undefined;
    for (&bytes, 0..) |*dst, i| {
        dst.* = decodeHexPair(hex[i * 2], hex[i * 2 + 1]) orelse return error.InvalidParams;
    }
    return bytes;
}

pub fn parseHash32Value(value: std.json.Value) ![32]u8 {
    return switch (value) {
        .string => |text| parseHash32String(text),
        else => error.InvalidParams,
    };
}

pub fn parseJsonRpcHash32Value(value: std.json.Value) !jsonrpc.types.Hash {
    return .{ .bytes = try parseHash32Value(value) };
}

pub fn validateHash32Value(value: std.json.Value) !void {
    _ = try parseHash32Value(value);
}

pub fn validateHexData(text: []const u8) !void {
    if (!hasHexPrefix(text)) return error.InvalidParams;
    const hex = text[2..];
    if (hex.len % 2 != 0) return error.InvalidParams;
    for (hex) |c| {
        if (HEX_LUT[c] == HEX_INVALID) return error.InvalidParams;
    }
}

pub fn validateHexDataValue(value: std.json.Value) !void {
    const text = switch (value) {
        .string => |s| s,
        else => return error.InvalidParams,
    };
    try validateHexData(text);
}

pub fn hexDataByteLen(value: std.json.Value) !usize {
    const text = switch (value) {
        .string => |s| s,
        else => return error.InvalidParams,
    };
    if (!hasHexPrefix(text)) return error.InvalidParams;
    const hex = text[2..];
    if (hex.len % 2 != 0) return error.InvalidParams;
    return hex.len / 2;
}

pub fn decodeHexDataInto(value: std.json.Value, out: []u8) !void {
    const text = switch (value) {
        .string => |s| s,
        else => return error.InvalidParams,
    };
    if (!hasHexPrefix(text)) return error.InvalidParams;
    const hex = text[2..];
    if (hex.len != out.len * 2) return error.InvalidParams;
    var pos: usize = 0;
    // Decode 16 bytes at a time. Wrapping subtraction maps bytes below each
    // range to large values. Fold ASCII case only for the letter test.
    const V = @Vector(32, u8);
    while (out.len - pos >= 16) : (pos += 16) {
        const ascii: V = hex[pos * 2 ..][0..32].*;
        const digits = ascii -% @as(V, @splat('0'));
        const letters = (ascii | @as(V, @splat(0x20))) -% @as(V, @splat('a'));
        const invalid = (digits > @as(V, @splat(9))) & (letters > @as(V, @splat(5)));
        if (@reduce(.Or, invalid)) return error.InvalidParams;
        const values = @select(u8, digits <= @as(V, @splat(9)), digits, letters +% @as(V, @splat(10)));
        const high = @shuffle(u8, values, undefined, [16]i32{ 0, 2, 4, 6, 8, 10, 12, 14, 16, 18, 20, 22, 24, 26, 28, 30 });
        const low = @shuffle(u8, values, undefined, [16]i32{ 1, 3, 5, 7, 9, 11, 13, 15, 17, 19, 21, 23, 25, 27, 29, 31 });
        out[pos..][0..16].* = (high << @splat(4)) | low;
    }
    for (out[pos..], pos..) |*dst, i| {
        dst.* = decodeHexPair(hex[i * 2], hex[i * 2 + 1]) orelse return error.InvalidParams;
    }
}

pub fn parseHexDataBytes(allocator: std.mem.Allocator, value: std.json.Value) ![]u8 {
    const byte_len = try hexDataByteLen(value);
    const out = try allocator.alloc(u8, byte_len);
    errdefer allocator.free(out);
    try decodeHexDataInto(value, out);
    return out;
}

pub fn isBlockTagString(text: []const u8) bool {
    return std.mem.eql(u8, text, "latest") or
        std.mem.eql(u8, text, "earliest") or
        std.mem.eql(u8, text, "pending") or
        std.mem.eql(u8, text, "safe") or
        std.mem.eql(u8, text, "finalized");
}

pub fn isTrustedBlockSelectorString(text: []const u8) bool {
    return isBlockTagString(text) or isQuantityHex(text);
}

pub fn validateTrustedBlockSelectorValue(value: std.json.Value) !void {
    const text = switch (value) {
        .string => |s| s,
        else => return error.InvalidParams,
    };
    if (!isTrustedBlockSelectorString(text)) return error.InvalidParams;
}

pub fn resolveTrustedBlockSelector(head_block_number: u64, value: std.json.Value) !u64 {
    const text = switch (value) {
        .string => |s| s,
        else => return error.InvalidParams,
    };
    if (std.mem.eql(u8, text, "latest") or
        std.mem.eql(u8, text, "pending") or
        std.mem.eql(u8, text, "safe") or
        std.mem.eql(u8, text, "finalized"))
    {
        return head_block_number;
    }
    if (std.mem.eql(u8, text, "earliest")) return 0;
    return parseQuantityString(u64, text);
}

pub fn parseLightBlockSelectorValue(value: std.json.Value) !LightBlockSelector {
    const text = switch (value) {
        .string => |str| str,
        else => return error.InvalidParams,
    };
    if (std.mem.eql(u8, text, "latest")) return .latest;
    if (std.mem.eql(u8, text, "earliest")) return .earliest;
    if (std.mem.eql(u8, text, "pending")) return .pending;
    if (std.mem.eql(u8, text, "safe")) return .safe;
    if (std.mem.eql(u8, text, "finalized")) return .finalized;
    return .{ .number = try parseQuantityString(u64, text) };
}

test "QuantityHex rejects numbers uppercase prefixes and non-minimal strings" {
    try std.testing.expectEqual(@as(u64, 0), try parseQuantityString(u64, "0x0"));
    try std.testing.expectEqual(@as(u64, 0x3B), try parseQuantityString(u64, "0x3B"));
    try std.testing.expectError(error.InvalidParams, parseQuantityString(u64, "0X1"));
    try std.testing.expectError(error.InvalidParams, parseQuantityString(u64, "0x01"));
    try std.testing.expectError(error.InvalidParams, parseQuantityValue(u64, .{ .integer = 1 }));
}

test "fixed-width hex parsers require lowercase 0x prefix" {
    const address = try parseAddressString("0x0000000000000000000000000000000000000001");
    try std.testing.expectEqual(@as(u8, 1), address.bytes[19]);
    try std.testing.expectError(error.InvalidParams, parseAddressString("0X0000000000000000000000000000000000000001"));
    try std.testing.expectError(error.InvalidParams, parseHash32String("0X0000000000000000000000000000000000000000000000000000000000000000"));
}

test "light selector parses pending separately from numeric selectors" {
    const pending = try parseLightBlockSelectorValue(.{ .string = "pending" });
    try std.testing.expect(std.meta.activeTag(pending) == .pending);
    const selector = try parseLightBlockSelectorValue(.{ .string = "0xa" });
    try std.testing.expectEqual(@as(u64, 10), selector.number);
    try std.testing.expectError(error.InvalidParams, parseLightBlockSelectorValue(.{ .string = "0x0a" }));
}

test "QuantityHex rejects negative and non-string numbers instead of reinterpreting them (#44)" {
    // A negative JSON number must never be bit-cast into a huge unsigned value.
    try std.testing.expectError(error.InvalidParams, parseQuantityValue(u256, .{ .integer = -1 }));
    try std.testing.expectError(error.InvalidParams, parseQuantityValue(u64, .{ .integer = std.math.minInt(i64) }));
    try std.testing.expectError(error.InvalidParams, parseQuantityValue(u256, .{ .float = -1.0 }));
    try std.testing.expectError(error.InvalidParams, parseQuantityValue(u256, .{ .number_string = "-1" }));
    try std.testing.expectError(error.InvalidParams, parseQuantityString(u256, "-1"));
    try std.testing.expectError(error.InvalidParams, parseQuantityString(u256, "-0x1"));
    try std.testing.expectError(error.InvalidParams, parseQuantityString(u256, "0x-1"));
    try std.testing.expectError(error.InvalidParams, parseQuantityString(u256, "0x+1"));
    try std.testing.expectError(error.InvalidParams, parseQuantityString(u64, "0x1_0"));
    try std.testing.expectError(error.InvalidParams, parseQuantityString(u64, "0x"));
    try std.testing.expectError(error.InvalidParams, parseQuantityString(u64, "0x10000000000000000"));
    try std.testing.expectEqual(std.math.maxInt(u256), try parseQuantityString(u256, "0x" ++ (&@as([64]u8, @splat("f"[0])))));
    try std.testing.expectError(error.InvalidParams, parseQuantityString(u256, "0x1" ++ (&@as([64]u8, @splat("0"[0])))));
}

test "parseHexDataBytes matches scalar decoding at vector boundaries" {
    const text = "0x" ++ (std.mem.asBytes(&@as([8][16]u8, @splat("0aB1C2d3E4f56789".*))));
    for (0..65) |len| {
        const decoded = try parseHexDataBytes(std.testing.allocator, .{ .string = text[0 .. 2 + 2 * len] });
        defer std.testing.allocator.free(decoded);
        try std.testing.expectEqual(len, decoded.len);
        for (decoded, 0..) |byte, i| {
            try std.testing.expectEqual(decodeHexPair(text[2 + 2 * i], text[3 + 2 * i]).?, byte);
        }
    }
    for ([_][]const u8{ "", "0Xaa", "ab", "0x1", text[0 .. text.len - 1] }) |bad| {
        try std.testing.expectError(error.InvalidParams, parseHexDataBytes(std.testing.allocator, .{ .string = bad }));
    }
    try std.testing.expectError(error.InvalidParams, parseHexDataBytes(std.testing.allocator, .{ .string = "0x" ++ (std.mem.asBytes(&@as([31][2]u8, @splat("ff".*)))) ++ "fg" }));
}

test "parseHexDataBytes checks every byte value in each vector lane and tail" {
    var text = ("0x" ++ (std.mem.asBytes(&@as([33][2]u8, @splat("aB".*))))).*;
    for (text[2..], 0..) |*slot, index| {
        const original = slot.*;
        defer slot.* = original;
        for (0..256) |c| {
            slot.* = @intCast(c);
            var buf: [33]u8 = undefined;
            var fixed = std.heap.FixedBufferAllocator.init(&buf);
            const start = 2 + (index / 2) * 2;
            const result = parseHexDataBytes(fixed.allocator(), .{ .string = &text });
            if (decodeHexPair(text[start], text[start + 1])) |expected| {
                try std.testing.expectEqual(expected, (try result)[index / 2]);
            } else {
                try std.testing.expectError(error.InvalidParams, result);
            }
        }
    }
}

test "quantity and data differ on padded bytes and agree on full words (#44, #48)" {
    var text = @as([67]u8, @splat('f'));
    text[0] = '0';
    text[1] = 'x';
    for (1..66) |digits| {
        const value = text[0 .. digits + 2];
        if (digits <= 64) {
            const expected = @as(u256, std.math.maxInt(u256)) >> @as(u8, @intCast(4 * (64 - digits)));
            try std.testing.expectEqual(expected, try parseQuantityString(u256, value));
        } else {
            try std.testing.expectError(error.InvalidParams, parseQuantityString(u256, value));
        }
        if (digits % 2 == 0) {
            try validateHexData(value);
        } else {
            try std.testing.expectError(error.InvalidParams, validateHexData(value));
        }
    }
    text[2] = '0';
    try validateHexData(text[0..66]);
    try std.testing.expectError(error.InvalidParams, parseQuantityString(u256, text[0..66]));
}

test "history: simulation selectors retain exact heights independently of the current head" {
    const t = std.testing;
    var prng = std.Random.DefaultPrng.init(0xb9258d8);
    for (0..1024) |_| {
        const head = prng.random().int(u64);
        const height = prng.random().int(u64);
        var buf: [18]u8 = undefined;
        const text = try std.fmt.bufPrint(&buf, "0x{x}", .{height});
        // Admission of a future height belongs to readStateAtBlock. Never
        // clamp the value during parsing, or the caller cannot reject it.
        try t.expectEqual(height, try resolveTrustedBlockSelector(head, .{ .string = text }));
        try t.expectEqual(head, try resolveTrustedBlockSelector(head, .{ .string = "latest" }));
        try t.expectEqual(@as(u64, 0), try resolveTrustedBlockSelector(head, .{ .string = "earliest" }));
    }
    try t.expectError(error.InvalidParams, resolveTrustedBlockSelector(1, .{ .string = "0x10000000000000000" }));
    try t.expectError(error.InvalidParams, resolveTrustedBlockSelector(1, .{ .integer = 1 }));
}

test "display history: mixed-case data decodes across vector and scalar boundaries" {
    // 58bc33e and 93bd275: each chunk consumes 32 hex digits and emits
    // 16 bytes. Exercise all byte values at every lane and in the tail.
    const upper = "0123456789ABCDEF";
    const lower = "0123456789abcdef";
    var text: [2 + 2 * 65]u8 = undefined;
    @memcpy(text[0..2], "0x");
    var bytes: [65]u8 = undefined;
    var out: [66]u8 = undefined;
    for (0..256) |start| {
        for (&bytes, 0..) |*byte, i| {
            byte.* = @truncate(start + 37 * i);
            text[2 + 2 * i] = upper[byte.* >> 4];
            text[3 + 2 * i] = lower[byte.* & 15];
        }
        for ([_]usize{ 0, 1, 15, 16, 17, 31, 32, 33, 47, 48, 49, 63, 64, 65 }) |len| {
            const value = std.json.Value{ .string = text[0 .. 2 + 2 * len] };
            try std.testing.expectEqual(len, try hexDataByteLen(value));
            try decodeHexDataInto(value, out[1..][0..len]);
            try std.testing.expectEqualSlices(u8, bytes[0..len], out[1..][0..len]);
        }
    }
}
