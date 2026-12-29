//! Token source for `std.json` that parses large request bodies in place.
//!
//! `std.json.Value` asks its source for owned strings, and the standard scanner
//! examines them one byte at a time. A block payload is almost entirely long hex
//! strings, so both costs grow with calldata. `BorrowingSource` skips runs of
//! plain ASCII a vector at a time and returns unescaped strings as slices of the
//! body. `std.json.Scanner` still decides what is valid: it resumes at the first
//! byte that is not plain.
const std = @import("std");

const lanes = std.simd.suggestVectorLength(u8) orelse 0;

fn indexOfFirst(comptime match: anytype, bytes: []const u8, start: usize) usize {
    var index = start;
    if (comptime lanes > 0) {
        const Mask = std.meta.Int(.unsigned, lanes);
        while (bytes.len - index >= lanes) : (index += lanes) {
            const block: @Vector(lanes, u8) = bytes[index..][0..lanes].*;
            const mask: Mask = @bitCast(match.vector(block));
            if (mask != 0) return index + @ctz(mask);
        }
    }
    while (index < bytes.len) : (index += 1) {
        if (match.byte(bytes[index])) return index;
    }
    return bytes.len;
}

const Delimiter = struct {
    fn vector(block: @Vector(lanes, u8)) @Vector(lanes, bool) {
        return (block == @as(@Vector(lanes, u8), @splat('"'))) |
            (block == @as(@Vector(lanes, u8), @splat('\\')));
    }
    fn byte(value: u8) bool {
        return value == '"' or value == '\\';
    }
};

/// Everything the scanner treats differently from printable ASCII in a string:
/// the two delimiters, control characters and UTF-8 sequences.
const NotPlain = struct {
    fn vector(block: @Vector(lanes, u8)) @Vector(lanes, bool) {
        return Delimiter.vector(block) |
            (block < @as(@Vector(lanes, u8), @splat(0x20))) |
            (block > @as(@Vector(lanes, u8), @splat(0x7f)));
    }
    fn byte(value: u8) bool {
        return Delimiter.byte(value) or value < 0x20 or value > 0x7f;
    }
};

/// Index of the first quote or backslash at or after `start`, else `bytes.len`.
pub fn indexOfDelimiter(bytes: []const u8, start: usize) usize {
    return indexOfFirst(Delimiter, bytes, start);
}

/// Parses `body` into a `std.json.Value`. Unescaped strings and numbers borrow
/// from `body`, which must outlive the value. The rest belongs to `arena`.
pub fn parseBorrowed(arena: std.mem.Allocator, body: []const u8) std.json.ParseError(BorrowingSource)!std.json.Value {
    var source = BorrowingSource{ .scanner = .initCompleteInput(arena, body) };
    defer source.scanner.deinit();
    // The standard limit for sources other than its own scanner is 4 MiB.
    // Callers have already bounded the body.
    return std.json.parseFromTokenSourceLeaky(std.json.Value, arena, &source, .{
        .max_value_len = body.len,
        .allocate = .alloc_if_needed,
    });
}

pub const BorrowingSource = struct {
    scanner: std.json.Scanner,

    pub const NextError = std.json.Scanner.NextError;
    pub const PeekError = std.json.Scanner.PeekError;
    pub const AllocError = std.json.Scanner.AllocError;

    pub fn next(self: *BorrowingSource) NextError!std.json.Token {
        return self.scanner.next();
    }

    pub fn peekNextTokenType(self: *BorrowingSource) PeekError!std.json.TokenType {
        return self.scanner.peekNextTokenType();
    }

    /// Reports borrowed strings and numbers as allocated, because
    /// `std.json.Value` accepts no other form. It stores them as constants.
    pub fn nextAllocMax(
        self: *BorrowingSource,
        allocator: std.mem.Allocator,
        _: std.json.AllocWhen,
        max_value_len: usize,
    ) AllocError!std.json.Token {
        const kind = self.scanner.peekNextTokenType() catch |err| switch (err) {
            // Only a source with more input to come reports this.
            error.BufferUnderrun => return error.UnexpectedEndOfInput,
            else => |other| return other,
        };
        if (kind == .string) self.skipPlainPrefix();
        const token = try self.scanner.nextAllocMax(allocator, .alloc_if_needed, max_value_len);
        return switch (token) {
            .string => |text| .{ .allocated_string = @constCast(text) },
            .number => |text| .{ .allocated_number = @constCast(text) },
            else => token,
        };
    }

    /// Performs the scanner's own transition into a string, then advances past
    /// the bytes for which its string state does nothing but advance.
    fn skipPlainPrefix(self: *BorrowingSource) void {
        const scanner = &self.scanner;
        scanner.string_is_object_key = switch (scanner.state) {
            .value => false,
            .object_start, .object_post_comma => true,
            else => return,
        };
        std.debug.assert(scanner.input[scanner.cursor] == '"');
        scanner.cursor += 1;
        scanner.value_start = scanner.cursor;
        scanner.state = .string;
        scanner.cursor = indexOfFirst(NotPlain, scanner.input, scanner.cursor);
    }
};

fn expectSameParse(body: []const u8) !void {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const expected = std.json.parseFromSliceLeaky(std.json.Value, arena, body, .{
        .allocate = .alloc_if_needed,
    });
    const actual = parseBorrowed(arena, body);
    if (expected) |want| {
        const got = try actual;
        try std.testing.expectEqualStrings(
            try std.json.Stringify.valueAlloc(arena, want, .{}),
            try std.json.Stringify.valueAlloc(arena, got, .{}),
        );
    } else |err| {
        try std.testing.expectError(err, actual);
    }
}

test "borrowed JSON parsing agrees with std.json for a special byte at every vector offset" {
    const specials = [_][]const u8{
        "",       "\\n",     "\\\"",      "\\\\",     "\\u0041",      "\\ud83d\\ude00",
        "\\ud83", "\\x",     "\x00",      "\x1f",     "\x7f",         "\u{80}",
        "é",     "\u{800}", "\u{1f600}", "\xc0\xaf", "\xed\xa0\x80", "\xff",
        "\"",     "\",\"",
    };
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(std.testing.allocator);
    for (0..2 * @max(lanes, 16) + 2) |offset| {
        for (specials) |special| {
            for ([_]usize{ 0, 1, 40 }) |tail| {
                body.clearRetainingCapacity();
                try body.appendSlice(std.testing.allocator, "[{\"k\":1,\"");
                try body.appendNTimes(std.testing.allocator, 'a', offset);
                try body.appendSlice(std.testing.allocator, special);
                try body.appendSlice(std.testing.allocator, "\" : \"");
                try body.appendNTimes(std.testing.allocator, 'b', offset);
                try body.appendSlice(std.testing.allocator, special);
                try body.appendNTimes(std.testing.allocator, 'c', tail);
                try body.appendSlice(std.testing.allocator, "\"},-1.5e3,true,null,\"\"]");
                try expectSameParse(body.items);
            }
        }
    }
}

test "borrowed JSON parsing agrees with std.json for truncated and corrupted requests" {
    const request =
        \\ {"jsonrpc":"2.0","id":7,"method":"engine_newPayloadV3","params":[{"extraData":"0x",
        \\ "logsBloom":"0x0000000000000000000000000000000000000000000000000000000000000000","n":[1,2.5,{}],
        \\ "transactions":["0x02f8b20181ff84773594008477359400825208940000000000000000000000000000000000001002","0x01"],
        \\ "escaped":"0x\u0030\tabc\/déf"},[],"0x00000000000000000000000000000000000000000000000000000000000000ff"]}
    ;
    for (0..request.len + 1) |end| try expectSameParse(request[0..end]);

    var prng = std.Random.DefaultPrng.init(0x5a45564d);
    const random = prng.random();
    var mutated: [request.len]u8 = undefined;
    for (0..4096) |_| {
        mutated = request.*;
        for (0..random.intRangeAtMost(usize, 1, 3)) |_| {
            const alphabet = "\"\\{}[]:,0x \x01\xc3\xa9\xff";
            mutated[random.uintLessThan(usize, mutated.len)] = alphabet[random.uintLessThan(usize, alphabet.len)];
        }
        try expectSameParse(&mutated);
    }
}

test "large unescaped payload strings borrow the request body" {
    const allocator = std.testing.allocator;
    // Exceeds the 4 MiB limit that std.json applies to sources it does not know.
    const body = try allocator.alloc(u8, 5 * 1024 * 1024);
    defer allocator.free(body);
    @memset(body, 'a');
    @memcpy(body[0..2], "[\"");
    @memcpy(body[body.len - 2 ..], "\"]");

    var storage: [4096]u8 = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(&storage);
    const value = try parseBorrowed(fixed.allocator(), body);
    const text = value.array.items[0].string;
    try std.testing.expectEqual(@intFromPtr(body.ptr) + 2, @intFromPtr(text.ptr));
    try std.testing.expectEqual(body.len - 4, text.len);
}

test "delimiter search agrees with a byte scan at every offset" {
    var bytes: [3 * @max(lanes, 16) + 5]u8 = undefined;
    for (0..bytes.len) |position| {
        for ([_]u8{ '"', '\\', 0x00, 0xff }) |special| {
            @memset(&bytes, 'f');
            bytes[position] = special;
            for (0..bytes.len + 1) |start| {
                const expected = std.mem.indexOfAnyPos(u8, &bytes, start, "\"\\") orelse bytes.len;
                try std.testing.expectEqual(expected, indexOfDelimiter(&bytes, start));
            }
        }
    }
}
