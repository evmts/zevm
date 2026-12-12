//! Little-endian binary payload codecs for disk-store WAL records.
//!
//! `Writer` appends fixed-width fields to an `ArrayList(u8)`; `Reader` reads
//! them back with bounds checks and returns `error.CorruptRecord` on any short
//! or malformed payload. Receipts (with logs) round-trip losslessly so a
//! restarted node serves identical `eth_getTransactionReceipt` and
//! `eth_getLogs` results without re-executing blocks.
const std = @import("std");
const primitives = @import("primitives");

pub const Writer = struct {
    allocator: std.mem.Allocator,
    out: *std.ArrayList(u8),

    pub fn bytes(self: Writer, data: []const u8) !void {
        try self.out.appendSlice(self.allocator, data);
    }

    pub fn int(self: Writer, comptime T: type, value: T) !void {
        var buf: [@sizeOf(T)]u8 = undefined;
        std.mem.writeInt(T, &buf, value, .little);
        try self.bytes(&buf);
    }

    pub fn flag(self: Writer, value: bool) !void {
        try self.out.append(self.allocator, @intFromBool(value));
    }

    /// Length-prefixed (u32) byte string.
    pub fn blob(self: Writer, data: []const u8) !void {
        const len = std.math.cast(u32, data.len) orelse return error.WalRecordTooLarge;
        try self.int(u32, len);
        try self.bytes(data);
    }

    pub fn optInt(self: Writer, comptime T: type, value: ?T) !void {
        try self.flag(value != null);
        try self.int(T, value orelse 0);
    }

    pub fn optHash(self: Writer, value: ?[32]u8) !void {
        try self.flag(value != null);
        try self.bytes(&(value orelse @as([32]u8, @splat(0))));
    }

    pub fn optAddress(self: Writer, value: ?primitives.Address) !void {
        try self.flag(value != null);
        try self.bytes(&(if (value) |a| a.bytes else @as([20]u8, @splat(0))));
    }
};

pub const Reader = struct {
    data: []const u8,
    pos: usize = 0,

    pub fn init(data: []const u8) Reader {
        return .{ .data = data };
    }

    pub fn take(self: *Reader, len: usize) ![]const u8 {
        if (self.data.len - self.pos < len) return error.CorruptRecord;
        const slice = self.data[self.pos .. self.pos + len];
        self.pos += len;
        return slice;
    }

    pub fn fixed(self: *Reader, comptime len: usize) ![len]u8 {
        const slice = try self.take(len);
        return slice[0..len].*;
    }

    pub fn int(self: *Reader, comptime T: type) !T {
        const raw = try self.fixed(@sizeOf(T));
        return std.mem.readInt(T, &raw, .little);
    }

    pub fn flag(self: *Reader) !bool {
        const raw = try self.fixed(1);
        return switch (raw[0]) {
            0 => false,
            1 => true,
            else => error.CorruptRecord,
        };
    }

    pub fn blob(self: *Reader) ![]const u8 {
        const len = try self.int(u32);
        return self.take(len);
    }

    pub fn optInt(self: *Reader, comptime T: type) !?T {
        const present = try self.flag();
        const value = try self.int(T);
        return if (present) value else null;
    }

    pub fn optHash(self: *Reader) !?[32]u8 {
        const present = try self.flag();
        const value = try self.fixed(32);
        return if (present) value else null;
    }

    pub fn optAddress(self: *Reader) !?primitives.Address {
        const present = try self.flag();
        const value = try self.fixed(20);
        return if (present) primitives.Address{ .bytes = value } else null;
    }

    pub fn address(self: *Reader) !primitives.Address {
        return .{ .bytes = try self.fixed(20) };
    }

    pub fn done(self: *const Reader) bool {
        return self.pos == self.data.len;
    }
};

pub fn encodeReceipts(w: Writer, receipts: []const primitives.Receipt.Receipt) !void {
    try w.int(u32, std.math.cast(u32, receipts.len) orelse return error.WalRecordTooLarge);
    for (receipts) |receipt| try encodeReceipt(w, receipt);
}

fn encodeReceipt(w: Writer, r: primitives.Receipt.Receipt) !void {
    try w.bytes(&r.transaction_hash);
    try w.int(u32, r.transaction_index);
    try w.bytes(&r.block_hash);
    try w.int(u64, r.block_number);
    try w.bytes(&r.sender.bytes);
    try w.optAddress(r.to);
    try w.int(u256, r.cumulative_gas_used);
    try w.int(u256, r.gas_used);
    try w.optAddress(r.contract_address);
    try w.int(u32, std.math.cast(u32, r.logs.len) orelse return error.WalRecordTooLarge);
    for (r.logs) |log| try encodeLog(w, log);
    try w.bytes(&r.logs_bloom);
    try w.flag(r.status != null);
    try w.flag(if (r.status) |s| s.success else false);
    try w.int(u256, if (r.status) |s| s.gas_used else 0);
    try w.optHash(r.root);
    try w.int(u256, r.effective_gas_price);
    try w.int(u8, @backingInt(r.type));
    try w.optInt(u256, r.blob_gas_used);
    try w.optInt(u256, r.blob_gas_price);
}

fn encodeLog(w: Writer, log: primitives.EventLog.EventLog) !void {
    try w.bytes(&log.address.bytes);
    try w.int(u32, std.math.cast(u32, log.topics.len) orelse return error.WalRecordTooLarge);
    for (log.topics) |topic| try w.bytes(&topic);
    try w.blob(log.data);
    try w.optInt(u64, log.block_number);
    try w.optHash(log.transaction_hash);
    try w.optInt(u32, log.transaction_index);
    try w.optInt(u32, log.log_index);
    try w.flag(log.removed);
}

/// Decodes receipts into allocator-owned memory. Free each with
/// `Receipt.deinit(allocator)` and the slice with `allocator.free`.
pub fn decodeReceipts(allocator: std.mem.Allocator, r: *Reader) ![]primitives.Receipt.Receipt {
    const count = try r.int(u32);
    // Each receipt needs far more than one byte; this bounds hostile counts.
    if (count > r.data.len - r.pos) return error.CorruptRecord;
    const receipts = try allocator.alloc(primitives.Receipt.Receipt, count);
    var filled: usize = 0;
    errdefer {
        for (receipts[0..filled]) |receipt| receipt.deinit(allocator);
        allocator.free(receipts);
    }
    while (filled < count) : (filled += 1) {
        receipts[filled] = try decodeReceipt(allocator, r);
    }
    return receipts;
}

pub fn freeReceipts(allocator: std.mem.Allocator, receipts: []primitives.Receipt.Receipt) void {
    for (receipts) |receipt| receipt.deinit(allocator);
    allocator.free(receipts);
}

fn decodeReceipt(allocator: std.mem.Allocator, r: *Reader) !primitives.Receipt.Receipt {
    const tx_hash = try r.fixed(32);
    const tx_index = try r.int(u32);
    const block_hash = try r.fixed(32);
    const block_number = try r.int(u64);
    const sender = try r.address();
    const to = try r.optAddress();
    const cumulative = try r.int(u256);
    const gas_used = try r.int(u256);
    const contract_address = try r.optAddress();
    const logs = try decodeLogs(allocator, r);
    errdefer {
        freeLogs(allocator, logs);
        allocator.free(logs);
    }
    const bloom = try r.fixed(256);
    const has_status = try r.flag();
    const success = try r.flag();
    const status_gas = try r.int(u256);
    const root = try r.optHash();
    const effective_gas_price = try r.int(u256);
    const type_byte = try r.int(u8);
    if (type_byte > @backingInt(primitives.Receipt.TransactionType.eip7702)) return error.CorruptRecord;
    return .{
        .transaction_hash = tx_hash,
        .transaction_index = tx_index,
        .block_hash = block_hash,
        .block_number = block_number,
        .sender = sender,
        .to = to,
        .cumulative_gas_used = cumulative,
        .gas_used = gas_used,
        .contract_address = contract_address,
        .logs = logs,
        .logs_bloom = bloom,
        .status = if (has_status) .{ .success = success, .gas_used = status_gas } else null,
        .root = root,
        .effective_gas_price = effective_gas_price,
        .type = @fromBackingInt(@intCast(type_byte)),
        .blob_gas_used = try r.optInt(u256),
        .blob_gas_price = try r.optInt(u256),
    };
}

fn decodeLogs(allocator: std.mem.Allocator, r: *Reader) ![]primitives.EventLog.EventLog {
    const count = try r.int(u32);
    if (count > r.data.len - r.pos) return error.CorruptRecord;
    const logs = try allocator.alloc(primitives.EventLog.EventLog, count);
    var filled: usize = 0;
    errdefer {
        freeLogs(allocator, logs[0..filled]);
        allocator.free(logs);
    }
    while (filled < count) : (filled += 1) {
        logs[filled] = try decodeLog(allocator, r);
    }
    return logs;
}

fn freeLogs(allocator: std.mem.Allocator, logs: []const primitives.EventLog.EventLog) void {
    for (logs) |log| {
        allocator.free(log.topics);
        allocator.free(log.data);
    }
}

fn decodeLog(allocator: std.mem.Allocator, r: *Reader) !primitives.EventLog.EventLog {
    const address = try r.address();
    const topic_count = try r.int(u32);
    if (topic_count > 4) return error.CorruptRecord;
    const topics = try allocator.alloc([32]u8, topic_count);
    errdefer allocator.free(topics);
    for (topics) |*topic| topic.* = try r.fixed(32);
    const data = try allocator.dupe(u8, try r.blob());
    errdefer allocator.free(data);
    return .{
        .address = address,
        .topics = topics,
        .data = data,
        .block_number = try r.optInt(u64),
        .transaction_hash = try r.optHash(),
        .transaction_index = try r.optInt(u32),
        .log_index = try r.optInt(u32),
        .removed = try r.flag(),
    };
}

test "disk codec receipts roundtrip with logs" {
    const allocator = std.testing.allocator;
    const topics = [_][32]u8{ @as([32]u8, @splat(0xaa)), @as([32]u8, @splat(0xbb)) };
    const logs = [_]primitives.EventLog.EventLog{.{
        .address = .{ .bytes = @as([20]u8, @splat(0x11)) },
        .topics = &topics,
        .data = "payload",
        .block_number = 7,
        .transaction_hash = @as([32]u8, @splat(0x22)),
        .transaction_index = 0,
        .log_index = 3,
        .removed = false,
    }};
    const receipts = [_]primitives.Receipt.Receipt{.{
        .transaction_hash = @as([32]u8, @splat(0x22)),
        .transaction_index = 0,
        .block_hash = @as([32]u8, @splat(0x33)),
        .block_number = 7,
        .sender = .{ .bytes = @as([20]u8, @splat(0x44)) },
        .to = null,
        .cumulative_gas_used = 21_000,
        .gas_used = 21_000,
        .contract_address = .{ .bytes = @as([20]u8, @splat(0x55)) },
        .logs = &logs,
        .logs_bloom = @as([256]u8, @splat(0x01)),
        .status = .{ .success = true, .gas_used = 21_000 },
        .root = null,
        .effective_gas_price = 7,
        .type = .eip1559,
        .blob_gas_used = null,
        .blob_gas_price = 9,
    }};
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(allocator);
    try encodeReceipts(.{ .allocator = allocator, .out = &buf }, &receipts);

    var reader = Reader.init(buf.items);
    const decoded = try decodeReceipts(allocator, &reader);
    defer freeReceipts(allocator, decoded);
    try std.testing.expect(reader.done());
    try std.testing.expectEqual(@as(usize, 1), decoded.len);
    try std.testing.expectEqualSlices(u8, "payload", decoded[0].logs[0].data);
    try std.testing.expectEqual(@as(?u32, 3), decoded[0].logs[0].log_index);
    try std.testing.expectEqual(@as(?u256, 9), decoded[0].blob_gas_price);
    try std.testing.expect(decoded[0].status.?.success);

    // Every strict prefix must be rejected without leaking.
    var cut: usize = 0;
    while (cut < buf.items.len) : (cut += 7) {
        var short = Reader.init(buf.items[0..cut]);
        try std.testing.expectError(error.CorruptRecord, decodeReceipts(allocator, &short));
    }
}
