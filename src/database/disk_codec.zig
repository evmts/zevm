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

    /// Compact big-endian u256: 1-byte length (0..32) + minimal non-zero bytes.
    pub fn compactU256(self: Writer, value: u256) !void {
        if (value == 0) {
            try self.out.append(self.allocator, 0);
            return;
        }
        var be: [32]u8 = undefined;
        std.mem.writeInt(u256, &be, value, .big);
        var start: usize = 0;
        while (start < 32 and be[start] == 0) : (start += 1) {}
        const len: u8 = @intCast(32 - start);
        try self.out.append(self.allocator, len);
        try self.bytes(be[start..32]);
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

    pub fn compactU256(self: *Reader) !u256 {
        const len = try self.int(u8);
        if (len > 32) return error.CorruptRecord;
        const slice = try self.take(len);
        var val: u256 = 0;
        for (slice) |b| val = (val << 8) | b;
        return val;
    }

    pub fn skipCompactU256(self: *Reader) !void {
        const len = try self.int(u8);
        if (len > 32) return error.CorruptRecord;
        _ = try self.take(len);
    }

    pub fn done(self: *const Reader) bool {
        return self.pos == self.data.len;
    }
};

/// Sentinel leading `u32` distinguishing compact v2 payloads from legacy v1
/// payloads (a v1 payload's leading `u32` is its receipt count, bounded by len).
const RECEIPTS_V2_MAGIC: u32 = 0xFFFF_FFFF;
const RECEIPTS_V2_VERSION: u8 = 2;

const RF_HAS_BLOOM: u8 = 1 << 0;
const RF_HAS_TO: u8 = 1 << 1;
const RF_HAS_CONTRACT: u8 = 1 << 2;
const RF_HAS_ROOT: u8 = 1 << 3;
const RF_HAS_BLOB_GAS_USED: u8 = 1 << 4;
const RF_HAS_BLOB_GAS_PRICE: u8 = 1 << 5;
const RF_HAS_STATUS: u8 = 1 << 6;
const RF_STATUS_SUCCESS: u8 = 1 << 7;

const RE_TYPE_MASK: u8 = 0x07;
const RE_BLOCK_OVERRIDE: u8 = 1 << 3;
const RE_STATUS_GAS_OVERRIDE: u8 = 1 << 4;

const LF_TOPICS_MASK: u8 = 0x07;
const LF_REMOVED: u8 = 1 << 3;
const LF_HAS_LOG_INDEX: u8 = 1 << 4;
const LF_CUSTOM_BLK: u8 = 1 << 5;
const LF_CUSTOM_TXH: u8 = 1 << 6;
const LF_CUSTOM_TXI: u8 = 1 << 7;

/// Encodes receipts in compact v2 lossless binary format with pre-allocated
/// capacity (omitting zero blooms, null optionals, and repeated block headers).
pub fn encodeReceipts(w: Writer, receipts: []const primitives.Receipt.Receipt) !void {
    const count = std.math.cast(u32, receipts.len) orelse return error.WalRecordTooLarge;
    var est: usize = 9 + (if (count > 0) @as(usize, 40) else 0);
    for (receipts) |r| {
        est += 112;
        if (r.logs.len > 0) est += 256;
        for (r.logs) |lg| est += 32 + lg.topics.len * 32 + lg.data.len;
    }
    try w.out.ensureUnusedCapacity(w.allocator, est);

    try w.int(u32, RECEIPTS_V2_MAGIC);
    try w.int(u8, RECEIPTS_V2_VERSION);
    try w.int(u32, count);
    if (count == 0) return;

    const hdr_hash = receipts[0].block_hash;
    const hdr_num = receipts[0].block_number;
    try w.bytes(&hdr_hash);
    try w.int(u64, hdr_num);
    for (receipts) |receipt| try encodeReceiptV2(w, receipt, hdr_hash, hdr_num);
}

/// Legacy v1 encoder retained for backward-compatibility test coverage.
fn encodeReceiptsV1(w: Writer, receipts: []const primitives.Receipt.Receipt) !void {
    try w.int(u32, std.math.cast(u32, receipts.len) orelse return error.WalRecordTooLarge);
    for (receipts) |receipt| try encodeReceipt(w, receipt);
}

fn encodeReceiptV2(
    w: Writer,
    r: primitives.Receipt.Receipt,
    hdr_hash: [32]u8,
    hdr_num: u64,
) !void {
    const has_bloom = !std.mem.allEqual(u8, &r.logs_bloom, 0);
    const block_override = !std.mem.eql(u8, &r.block_hash, &hdr_hash) or r.block_number != hdr_num;
    const status_gas_override = r.status != null and r.status.?.gas_used != r.gas_used;
    var flags: u8 = 0;
    if (has_bloom) flags |= RF_HAS_BLOOM;
    if (r.to != null) flags |= RF_HAS_TO;
    if (r.contract_address != null) flags |= RF_HAS_CONTRACT;
    if (r.root != null) flags |= RF_HAS_ROOT;
    if (r.blob_gas_used != null) flags |= RF_HAS_BLOB_GAS_USED;
    if (r.blob_gas_price != null) flags |= RF_HAS_BLOB_GAS_PRICE;
    if (r.status) |st| {
        flags |= RF_HAS_STATUS;
        if (st.success) flags |= RF_STATUS_SUCCESS;
    }
    var extra: u8 = @backingInt(r.type) & RE_TYPE_MASK;
    if (block_override) extra |= RE_BLOCK_OVERRIDE;
    if (status_gas_override) extra |= RE_STATUS_GAS_OVERRIDE;

    try w.int(u8, flags);
    try w.int(u8, extra);
    try w.bytes(&r.transaction_hash);
    try w.int(u32, r.transaction_index);
    if (block_override) {
        try w.bytes(&r.block_hash);
        try w.int(u64, r.block_number);
    }
    try w.bytes(&r.sender.bytes);
    if (r.to) |to| try w.bytes(&to.bytes);
    try w.compactU256(r.cumulative_gas_used);
    try w.compactU256(r.gas_used);
    if (r.contract_address) |ca| try w.bytes(&ca.bytes);

    try w.int(u32, std.math.cast(u32, r.logs.len) orelse return error.WalRecordTooLarge);
    for (r.logs) |lg| try encodeLogV2(w, lg, r);

    if (has_bloom) try w.bytes(&r.logs_bloom);
    if (status_gas_override) try w.compactU256(r.status.?.gas_used);
    if (r.root) |root| try w.bytes(&root);
    try w.compactU256(r.effective_gas_price);
    if (r.blob_gas_used) |bgu| try w.compactU256(bgu);
    if (r.blob_gas_price) |bgp| try w.compactU256(bgp);
}

fn encodeLogV2(w: Writer, lg: primitives.EventLog.EventLog, r: primitives.Receipt.Receipt) !void {
    if (lg.topics.len > 4) return error.WalRecordTooLarge;
    const custom_blk = lg.block_number == null or lg.block_number.? != r.block_number;
    const custom_txh = lg.transaction_hash == null or !std.mem.eql(u8, &lg.transaction_hash.?, &r.transaction_hash);
    const custom_txi = lg.transaction_index == null or lg.transaction_index.? != r.transaction_index;
    var lflags: u8 = @intCast(lg.topics.len);
    if (lg.removed) lflags |= LF_REMOVED;
    if (lg.log_index != null) lflags |= LF_HAS_LOG_INDEX;
    if (custom_blk) lflags |= LF_CUSTOM_BLK;
    if (custom_txh) lflags |= LF_CUSTOM_TXH;
    if (custom_txi) lflags |= LF_CUSTOM_TXI;

    try w.int(u8, lflags);
    try w.bytes(&lg.address.bytes);
    for (lg.topics) |topic| try w.bytes(&topic);
    try w.blob(lg.data);
    if (lg.log_index) |li| try w.int(u32, li);
    if (custom_blk) try w.optInt(u64, lg.block_number);
    if (custom_txh) try w.optHash(lg.transaction_hash);
    if (custom_txi) try w.optInt(u32, lg.transaction_index);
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

/// Decodes receipts (v2 compact or legacy v1) into allocator-owned memory.
/// Free each with `Receipt.deinit(allocator)` and the slice with `allocator.free`.
pub fn decodeReceipts(allocator: std.mem.Allocator, r: *Reader) ![]primitives.Receipt.Receipt {
    const lead = try r.int(u32);
    if (lead == RECEIPTS_V2_MAGIC) {
        return decodeReceiptsV2(allocator, r);
    }
    const count = lead;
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

fn decodeReceiptsV2(allocator: std.mem.Allocator, r: *Reader) ![]primitives.Receipt.Receipt {
    const ver = try r.int(u8);
    if (ver != RECEIPTS_V2_VERSION) return error.CorruptRecord;
    const count = try r.int(u32);
    if (count == 0) return allocator.alloc(primitives.Receipt.Receipt, 0);
    if (count > r.data.len - r.pos) return error.CorruptRecord;
    const hdr_hash = try r.fixed(32);
    const hdr_num = try r.int(u64);
    const receipts = try allocator.alloc(primitives.Receipt.Receipt, count);
    var filled: usize = 0;
    errdefer {
        for (receipts[0..filled]) |receipt| receipt.deinit(allocator);
        allocator.free(receipts);
    }
    while (filled < count) : (filled += 1) {
        receipts[filled] = try decodeReceiptV2(allocator, r, hdr_hash, hdr_num);
    }
    return receipts;
}

fn decodeReceiptV2(
    allocator: std.mem.Allocator,
    r: *Reader,
    hdr_hash: [32]u8,
    hdr_num: u64,
) !primitives.Receipt.Receipt {
    const flags = try r.int(u8);
    const extra = try r.int(u8);
    const type_byte = extra & RE_TYPE_MASK;
    if (type_byte > @backingInt(primitives.Receipt.TransactionType.eip7702)) return error.CorruptRecord;
    if ((extra & ~@as(u8, RE_TYPE_MASK | RE_BLOCK_OVERRIDE | RE_STATUS_GAS_OVERRIDE)) != 0) return error.CorruptRecord;

    const tx_hash = try r.fixed(32);
    const tx_index = try r.int(u32);
    const block_hash = if ((extra & RE_BLOCK_OVERRIDE) != 0) try r.fixed(32) else hdr_hash;
    const block_number = if ((extra & RE_BLOCK_OVERRIDE) != 0) try r.int(u64) else hdr_num;
    const sender = try r.address();
    const to: ?primitives.Address = if ((flags & RF_HAS_TO) != 0) try r.address() else null;
    const cumulative = try r.compactU256();
    const gas_used = try r.compactU256();
    const contract_address: ?primitives.Address = if ((flags & RF_HAS_CONTRACT) != 0) try r.address() else null;

    const log_count = try r.int(u32);
    if (log_count > r.data.len - r.pos) return error.CorruptRecord;
    const logs = try allocator.alloc(primitives.EventLog.EventLog, log_count);
    var filled: usize = 0;
    errdefer {
        freeLogs(allocator, logs[0..filled]);
        allocator.free(logs);
    }
    while (filled < log_count) : (filled += 1) {
        logs[filled] = try decodeLogV2(allocator, r, block_number, tx_hash, tx_index);
    }

    const bloom = if ((flags & RF_HAS_BLOOM) != 0) try r.fixed(256) else @as([256]u8, @splat(0));
    const status_gas = if ((extra & RE_STATUS_GAS_OVERRIDE) != 0) try r.compactU256() else gas_used;
    const root: ?[32]u8 = if ((flags & RF_HAS_ROOT) != 0) try r.fixed(32) else null;
    const effective_gas_price = try r.compactU256();
    const blob_gas_used: ?u256 = if ((flags & RF_HAS_BLOB_GAS_USED) != 0) try r.compactU256() else null;
    const blob_gas_price: ?u256 = if ((flags & RF_HAS_BLOB_GAS_PRICE) != 0) try r.compactU256() else null;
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
        .status = if ((flags & RF_HAS_STATUS) != 0)
            .{ .success = (flags & RF_STATUS_SUCCESS) != 0, .gas_used = status_gas }
        else
            null,
        .root = root,
        .effective_gas_price = effective_gas_price,
        .type = @fromBackingInt(@intCast(type_byte)),
        .blob_gas_used = blob_gas_used,
        .blob_gas_price = blob_gas_price,
    };
}

fn decodeLogV2(
    allocator: std.mem.Allocator,
    r: *Reader,
    default_blk: u64,
    default_txh: [32]u8,
    default_txi: u32,
) !primitives.EventLog.EventLog {
    const lflags = try r.int(u8);
    const topic_count: usize = lflags & LF_TOPICS_MASK;
    if (topic_count > 4) return error.CorruptRecord;
    const addr = try r.address();
    const topics = try allocator.alloc([32]u8, topic_count);
    errdefer allocator.free(topics);
    for (topics) |*topic| topic.* = try r.fixed(32);
    const data = try allocator.dupe(u8, try r.blob());
    errdefer allocator.free(data);
    const log_index: ?u32 = if ((lflags & LF_HAS_LOG_INDEX) != 0) try r.int(u32) else null;
    const blk_num: ?u64 = if ((lflags & LF_CUSTOM_BLK) != 0) try r.optInt(u64) else default_blk;
    const tx_hash: ?[32]u8 = if ((lflags & LF_CUSTOM_TXH) != 0) try r.optHash() else default_txh;
    const tx_idx: ?u32 = if ((lflags & LF_CUSTOM_TXI) != 0) try r.optInt(u32) else default_txi;
    return .{
        .address = addr,
        .topics = topics,
        .data = data,
        .block_number = blk_num,
        .transaction_hash = tx_hash,
        .transaction_index = tx_idx,
        .log_index = log_index,
        .removed = (lflags & LF_REMOVED) != 0,
    };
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

/// Zero-copy view of one log record inside an encoded `.receipts` payload,
/// allowing `eth_getLogs` to filter logs directly on raw bytes without
/// decoding non-log receipt fields or allocating non-matching logs.
pub const RawScannedLog = struct {
    address: primitives.Address,
    topics_bytes: []const u8,
    topic_count: u32,
    data: []const u8,
    block_number: u64,
    block_hash: [32]u8,
    transaction_hash: [32]u8,
    transaction_index: u32,
    log_index: ?u32,
    removed: bool,
};

/// Fixed byte length of receipt fields encoded immediately after `logs`:
/// bloom(256) + has_status(1) + success(1) + status_gas(32) + opt_root(33) +
/// effective_gas_price(32) + type(1) + opt_blob_gas_used(33) + opt_blob_gas_price(33).
const receipt_trailer_len: usize = 256 + 1 + 1 + 32 + 33 + 32 + 1 + 33 + 33;

/// Fixed byte length between `block_number` and `logs.len` in an encoded receipt:
/// sender(20) + opt_to(21) + cumulative(32) + gas_used(32) + opt_contract(21).
const receipt_mid_skip_len: usize = 20 + 21 + 32 + 32 + 21;

/// Streams every log in an encoded `.receipts` buffer (v2 compact or legacy v1)
/// to `callback` without decoding full `Receipt` structs or allocating skipped logs.
/// Returning `false` from `callback` stops scanning early (e.g. result limit).
pub fn scanReceiptLogs(
    bytes: []const u8,
    ctx: anytype,
    comptime onLog: fn (@TypeOf(ctx), RawScannedLog) anyerror!bool,
) !void {
    var r = Reader.init(bytes);
    const lead = try r.int(u32);
    if (lead == RECEIPTS_V2_MAGIC) {
        return scanReceiptLogsV2(&r, ctx, onLog);
    }
    const count = lead;
    if (count > r.data.len - r.pos) return error.CorruptRecord;
    var i: u32 = 0;
    while (i < count) : (i += 1) {
        const tx_hash = try r.fixed(32);
        const tx_index = try r.int(u32);
        const block_hash = try r.fixed(32);
        const block_number = try r.int(u64);
        _ = try r.take(receipt_mid_skip_len);

        const log_count = try r.int(u32);
        if (log_count > r.data.len - r.pos) return error.CorruptRecord;
        var li: u32 = 0;
        while (li < log_count) : (li += 1) {
            const addr = try r.address();
            const topic_count = try r.int(u32);
            if (topic_count > 4) return error.CorruptRecord;
            const topics_bytes = try r.take(@as(usize, topic_count) * 32);
            const data = try r.blob();
            const ev_blk = try r.optInt(u64);
            const ev_txh = try r.optHash();
            const ev_txi = try r.optInt(u32);
            const ev_lgi = try r.optInt(u32);
            const removed = try r.flag();

            const keep_going = try onLog(ctx, .{
                .address = addr,
                .topics_bytes = topics_bytes,
                .topic_count = topic_count,
                .data = data,
                .block_number = ev_blk orelse block_number,
                .block_hash = block_hash,
                .transaction_hash = ev_txh orelse tx_hash,
                .transaction_index = ev_txi orelse tx_index,
                .log_index = ev_lgi,
                .removed = removed,
            });
            if (!keep_going) return;
        }
        _ = try r.take(receipt_trailer_len);
    }
    if (!r.done()) return error.CorruptRecord;
}

fn scanReceiptLogsV2(
    r: *Reader,
    ctx: anytype,
    comptime onLog: fn (@TypeOf(ctx), RawScannedLog) anyerror!bool,
) !void {
    if ((try r.int(u8)) != RECEIPTS_V2_VERSION) return error.CorruptRecord;
    const count = try r.int(u32);
    if (count == 0) {
        if (!r.done()) return error.CorruptRecord;
        return;
    }
    if (count > r.data.len - r.pos) return error.CorruptRecord;
    const hdr_hash = try r.fixed(32);
    const hdr_num = try r.int(u64);

    var i: u32 = 0;
    while (i < count) : (i += 1) {
        const flags = try r.int(u8);
        const extra = try r.int(u8);
        const tx_hash = try r.fixed(32);
        const tx_index = try r.int(u32);
        const block_hash = if ((extra & RE_BLOCK_OVERRIDE) != 0) try r.fixed(32) else hdr_hash;
        const block_number = if ((extra & RE_BLOCK_OVERRIDE) != 0) try r.int(u64) else hdr_num;
        _ = try r.take(20 + (if ((flags & RF_HAS_TO) != 0) @as(usize, 20) else 0));
        try r.skipCompactU256();
        try r.skipCompactU256();
        if ((flags & RF_HAS_CONTRACT) != 0) _ = try r.take(20);

        const log_count = try r.int(u32);
        if (log_count > r.data.len - r.pos) return error.CorruptRecord;
        var li: u32 = 0;
        while (li < log_count) : (li += 1) {
            const lflags = try r.int(u8);
            const topic_count: u32 = lflags & LF_TOPICS_MASK;
            if (topic_count > 4) return error.CorruptRecord;
            const addr = try r.address();
            const topics_bytes = try r.take(@as(usize, topic_count) * 32);
            const data = try r.blob();
            const ev_lgi: ?u32 = if ((lflags & LF_HAS_LOG_INDEX) != 0) try r.int(u32) else null;
            const ev_blk: u64 = if ((lflags & LF_CUSTOM_BLK) != 0) (try r.optInt(u64)) orelse block_number else block_number;
            const ev_txh: [32]u8 = if ((lflags & LF_CUSTOM_TXH) != 0) (try r.optHash()) orelse tx_hash else tx_hash;
            const ev_txi: u32 = if ((lflags & LF_CUSTOM_TXI) != 0) (try r.optInt(u32)) orelse tx_index else tx_index;

            const keep_going = try onLog(ctx, .{
                .address = addr,
                .topics_bytes = topics_bytes,
                .topic_count = topic_count,
                .data = data,
                .block_number = ev_blk,
                .block_hash = block_hash,
                .transaction_hash = ev_txh,
                .transaction_index = ev_txi,
                .log_index = ev_lgi,
                .removed = (lflags & LF_REMOVED) != 0,
            });
            if (!keep_going) return;
        }
        if ((flags & RF_HAS_BLOOM) != 0) _ = try r.take(256);
        if ((extra & RE_STATUS_GAS_OVERRIDE) != 0) try r.skipCompactU256();
        if ((flags & RF_HAS_ROOT) != 0) _ = try r.take(32);
        try r.skipCompactU256();
        if ((flags & RF_HAS_BLOB_GAS_USED) != 0) try r.skipCompactU256();
        if ((flags & RF_HAS_BLOB_GAS_PRICE) != 0) try r.skipCompactU256();
    }
    if (!r.done()) return error.CorruptRecord;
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

test "scanReceiptLogs matches decodeReceipts across multi-receipt payloads" {
    const allocator = std.testing.allocator;
    const topics_a = [_][32]u8{ @as([32]u8, @splat(0xaa)), @as([32]u8, @splat(0xbb)) };
    const topics_b = [_][32]u8{@as([32]u8, @splat(0xcc))};
    const logs0 = [_]primitives.EventLog.EventLog{.{
        .address = .{ .bytes = @as([20]u8, @splat(0x11)) },
        .topics = &topics_a,
        .data = "first",
        .block_number = 7,
        .transaction_hash = @as([32]u8, @splat(0x22)),
        .transaction_index = 0,
        .log_index = 0,
        .removed = false,
    }};
    const logs1 = [_]primitives.EventLog.EventLog{.{
        .address = .{ .bytes = @as([20]u8, @splat(0x66)) },
        .topics = &topics_b,
        .data = "second-log",
        .block_number = null,
        .transaction_hash = null,
        .transaction_index = null,
        .log_index = 1,
        .removed = true,
    }};
    const receipts = [_]primitives.Receipt.Receipt{
        .{
            .transaction_hash = @as([32]u8, @splat(0x22)),
            .transaction_index = 0,
            .block_hash = @as([32]u8, @splat(0x33)),
            .block_number = 7,
            .sender = .{ .bytes = @as([20]u8, @splat(0x44)) },
            .to = .{ .bytes = @as([20]u8, @splat(0x77)) },
            .cumulative_gas_used = 21_000,
            .gas_used = 21_000,
            .contract_address = null,
            .logs = &logs0,
            .logs_bloom = @as([256]u8, @splat(0x01)),
            .status = .{ .success = true, .gas_used = 21_000 },
            .root = null,
            .effective_gas_price = 7,
            .type = .eip1559,
            .blob_gas_used = null,
            .blob_gas_price = null,
        },
        .{
            .transaction_hash = @as([32]u8, @splat(0x88)),
            .transaction_index = 1,
            .block_hash = @as([32]u8, @splat(0x33)),
            .block_number = 7,
            .sender = .{ .bytes = @as([20]u8, @splat(0x99)) },
            .to = null,
            .cumulative_gas_used = 63_000,
            .gas_used = 42_000,
            .contract_address = .{ .bytes = @as([20]u8, @splat(0x55)) },
            .logs = &logs1,
            .logs_bloom = @as([256]u8, @splat(0x02)),
            .status = null,
            .root = @as([32]u8, @splat(0xab)),
            .effective_gas_price = 12,
            .type = .eip4844,
            .blob_gas_used = 131_072,
            .blob_gas_price = 9,
        },
    };
    var buf = std.ArrayList(u8).empty;
    defer buf.deinit(allocator);
    try encodeReceipts(.{ .allocator = allocator, .out = &buf }, &receipts);

    const Collector = struct {
        seen: usize = 0,
        fn onLog(self: *@This(), item: RawScannedLog) !bool {
            if (self.seen == 0) {
                try std.testing.expectEqual(@as([20]u8, @splat(0x11)), item.address.bytes);
                try std.testing.expectEqual(@as(u32, 2), item.topic_count);
                try std.testing.expectEqualSlices(u8, "first", item.data);
                try std.testing.expectEqual(@as(u64, 7), item.block_number);
                try std.testing.expectEqual(@as([32]u8, @splat(0x22)), item.transaction_hash);
                try std.testing.expectEqual(@as(u32, 0), item.transaction_index);
                try std.testing.expect(!item.removed);
            } else if (self.seen == 1) {
                try std.testing.expectEqual(@as([20]u8, @splat(0x66)), item.address.bytes);
                try std.testing.expectEqual(@as(u32, 1), item.topic_count);
                try std.testing.expectEqualSlices(u8, "second-log", item.data);
                try std.testing.expectEqual(@as(u64, 7), item.block_number);
                try std.testing.expectEqual(@as([32]u8, @splat(0x88)), item.transaction_hash);
                try std.testing.expectEqual(@as(u32, 1), item.transaction_index);
                try std.testing.expect(item.removed);
            }
            self.seen += 1;
            return true;
        }
    };
    var col = Collector{};
    try scanReceiptLogs(buf.items, &col, Collector.onLog);
    try std.testing.expectEqual(@as(usize, 2), col.seen);

    // Early stop must terminate after the first log.
    const StopEarly = struct {
        seen: usize = 0,
        fn onLog(self: *@This(), _: RawScannedLog) !bool {
            self.seen += 1;
            return false;
        }
    };
    var stop = StopEarly{};
    try scanReceiptLogs(buf.items, &stop, StopEarly.onLog);
    try std.testing.expectEqual(@as(usize, 1), stop.seen);

    // Legacy v1 encoded payloads must still decode and scan identically.
    var v1_buf = std.ArrayList(u8).empty;
    defer v1_buf.deinit(allocator);
    try encodeReceiptsV1(.{ .allocator = allocator, .out = &v1_buf }, &receipts);
    var v1_reader = Reader.init(v1_buf.items);
    const v1_decoded = try decodeReceipts(allocator, &v1_reader);
    defer freeReceipts(allocator, v1_decoded);
    try std.testing.expect(v1_reader.done());
    try std.testing.expectEqual(@as(usize, 2), v1_decoded.len);
    var v1_col = Collector{};
    try scanReceiptLogs(v1_buf.items, &v1_col, Collector.onLog);
    try std.testing.expectEqual(@as(usize, 2), v1_col.seen);
}
