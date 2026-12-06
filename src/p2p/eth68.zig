//! eth/68 wire protocol messages and RLP codecs.
//!
//! Message codes are relative to the eth capability offset: the RLPx base
//! protocol reserves 0x00..0x0f, so on the wire a code is `message_id_offset +
//! code` when eth is the only capability. Every `encode` returns RLP bytes the
//! caller owns. Every `decode` validates the full input, rejects trailing
//! bytes, and returns `error.InvalidRlp` or `error.InvalidMessage` instead of
//! crashing. Decoded messages that hold slices own them; call `deinit`.
//!
//! Transactions and receipts travel as EIP-2718 envelopes: a typed item is an
//! RLP string holding `type || payload`, a legacy item is an RLP list. Decoded
//! envelope slices are `type || payload` for typed items and the full list
//! encoding for legacy items, which is the form `primitives` transaction and
//! receipt decoders take. Headers, bodies, and blocks are kept as raw RLP items.
//! Spec: https://github.com/ethereum/devp2p/blob/master/caps/eth.md
const std = @import("std");
const rlp = @import("eth68_rlp.zig");
const forkid = @import("forkid.zig");
const messages = @import("eth68_messages.zig");

pub const message_id_offset: u64 = 0x10;
pub const protocol_version: u32 = 68;
/// Number of message codes the capability reserves (0x00..0x10).
pub const protocol_length: u64 = 17;

pub const MessageCode = enum(u8) {
    status = 0x00,
    new_block_hashes = 0x01,
    transactions = 0x02,
    get_block_headers = 0x03,
    block_headers = 0x04,
    get_block_bodies = 0x05,
    block_bodies = 0x06,
    new_block = 0x07,
    new_pooled_transaction_hashes = 0x08,
    get_pooled_transactions = 0x09,
    pooled_transactions = 0x0a,
    get_receipts = 0x0f,
    receipts = 0x10,

    /// Absolute RLPx message ID when eth directly follows the base protocol.
    pub fn wireId(self: MessageCode) u64 {
        return message_id_offset + @intFromEnum(self);
    }
};

pub const Error = rlp.Error;
pub const ItemKind = rlp.ItemKind;
pub const RawItems = rlp.RawItems;
pub const NewPooledTransactionHashes = messages.NewPooledTransactionHashes;
pub const Receipts = messages.Receipts;

pub const Status = struct {
    version: u32 = protocol_version,
    network_id: u64,
    total_difficulty: u256,
    best_hash: [32]u8,
    genesis_hash: [32]u8,
    fork_id: forkid.ForkId,

    pub fn encode(self: Status, allocator: std.mem.Allocator) ![]u8 {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(allocator);
        try rlp.appendUint(&out, allocator, self.version);
        try rlp.appendUint(&out, allocator, self.network_id);
        try rlp.appendUint(&out, allocator, self.total_difficulty);
        try rlp.appendString(&out, allocator, &self.best_hash);
        try rlp.appendString(&out, allocator, &self.genesis_hash);
        const fork_start = rlp.beginList(&out);
        try rlp.appendString(&out, allocator, &self.fork_id.hash);
        try rlp.appendUint(&out, allocator, self.fork_id.next);
        try rlp.endList(&out, allocator, fork_start);
        try rlp.endList(&out, allocator, 0);
        return out.toOwnedSlice(allocator);
    }

    pub fn decode(data: []const u8) Error!Status {
        var iter = try rlp.openMessage(data);
        var status: Status = undefined;
        status.version = try rlp.decodeUint(u32, data, try iter.need());
        status.network_id = try rlp.decodeUint(u64, data, try iter.need());
        status.total_difficulty = try rlp.decodeUint(u256, data, try iter.need());
        status.best_hash = try rlp.decodeFixed(32, data, try iter.need());
        status.genesis_hash = try rlp.decodeFixed(32, data, try iter.need());
        var fork_iter = try rlp.ListIter.init(data, try iter.need());
        status.fork_id.hash = try rlp.decodeFixed(4, data, try fork_iter.need());
        status.fork_id.next = try rlp.decodeUint(u64, data, try fork_iter.need());
        try fork_iter.finish();
        try iter.finish();
        return status;
    }
};

pub const BlockHashNumber = struct { hash: [32]u8, number: u64 };

pub const NewBlockHashes = struct {
    entries: []const BlockHashNumber,

    pub fn encode(self: NewBlockHashes, allocator: std.mem.Allocator) ![]u8 {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(allocator);
        for (self.entries) |entry| {
            const start = rlp.beginList(&out);
            try rlp.appendString(&out, allocator, &entry.hash);
            try rlp.appendUint(&out, allocator, entry.number);
            try rlp.endList(&out, allocator, start);
        }
        try rlp.endList(&out, allocator, 0);
        return out.toOwnedSlice(allocator);
    }

    pub fn decode(allocator: std.mem.Allocator, data: []const u8) !NewBlockHashes {
        var iter = try rlp.openMessage(data);
        const entries = try allocator.alloc(BlockHashNumber, try iter.countMin(rlp.hash_pair_item_len));
        errdefer allocator.free(entries);
        for (entries) |*entry| {
            var pair = try rlp.ListIter.init(data, try iter.need());
            entry.hash = try rlp.decodeFixed(32, data, try pair.need());
            entry.number = try rlp.decodeUint(u64, data, try pair.need());
            try pair.finish();
        }
        return .{ .entries = entries };
    }

    pub fn deinit(self: *NewBlockHashes, allocator: std.mem.Allocator) void {
        allocator.free(self.entries);
        self.entries = &.{};
    }
};

/// Transactions (0x02): a bare list of transaction envelopes.
pub const Transactions = struct {
    txs: RawItems,

    pub fn encode(self: Transactions, allocator: std.mem.Allocator) ![]u8 {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(allocator);
        try rlp.appendItems(&out, allocator, self.txs.items, .envelope);
        return out.toOwnedSlice(allocator);
    }

    pub fn decode(allocator: std.mem.Allocator, data: []const u8) !Transactions {
        return .{ .txs = try rlp.decodeRawItems(allocator, data, try rlp.single(data), .envelope) };
    }

    pub fn deinit(self: *Transactions, allocator: std.mem.Allocator) void {
        self.txs.deinit(allocator);
    }
};

pub const HeaderOrigin = union(enum) { hash: [32]u8, number: u64 };

pub const GetBlockHeaders = struct {
    request_id: u64,
    origin: HeaderOrigin,
    amount: u64,
    skip: u64,
    reverse: bool,

    pub fn encode(self: GetBlockHeaders, allocator: std.mem.Allocator) ![]u8 {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(allocator);
        try rlp.appendUint(&out, allocator, self.request_id);
        const start = rlp.beginList(&out);
        switch (self.origin) {
            .hash => |*hash| try rlp.appendString(&out, allocator, hash),
            .number => |number| try rlp.appendUint(&out, allocator, number),
        }
        try rlp.appendUint(&out, allocator, self.amount);
        try rlp.appendUint(&out, allocator, self.skip);
        try rlp.appendBool(&out, allocator, self.reverse);
        try rlp.endList(&out, allocator, start);
        try rlp.endList(&out, allocator, 0);
        return out.toOwnedSlice(allocator);
    }

    pub fn decode(data: []const u8) Error!GetBlockHeaders {
        var iter = try rlp.openMessage(data);
        var request: GetBlockHeaders = undefined;
        request.request_id = try rlp.decodeUint(u64, data, try iter.need());
        var query = try rlp.ListIter.init(data, try iter.need());
        const origin = try query.need();
        request.origin = if (!origin.is_list and origin.payload_len == 32)
            .{ .hash = try rlp.decodeFixed(32, data, origin) }
        else
            .{ .number = try rlp.decodeUint(u64, data, origin) };
        request.amount = try rlp.decodeUint(u64, data, try query.need());
        request.skip = try rlp.decodeUint(u64, data, try query.need());
        request.reverse = try rlp.decodeBool(data, try query.need());
        try query.finish();
        try iter.finish();
        return request;
    }
};

/// `[request_id, [hash, ...]]` requests: GetBlockBodies, GetPooledTransactions, GetReceipts.
pub fn HashRequest(comptime code: MessageCode) type {
    return struct {
        const Self = @This();
        pub const message_code = code;

        request_id: u64,
        hashes: []const [32]u8,

        pub fn encode(self: Self, allocator: std.mem.Allocator) ![]u8 {
            var out: std.ArrayList(u8) = .empty;
            errdefer out.deinit(allocator);
            try rlp.appendUint(&out, allocator, self.request_id);
            try rlp.appendHashes(&out, allocator, self.hashes);
            try rlp.endList(&out, allocator, 0);
            return out.toOwnedSlice(allocator);
        }

        pub fn decode(allocator: std.mem.Allocator, data: []const u8) !Self {
            var iter = try rlp.openMessage(data);
            const request_id = try rlp.decodeUint(u64, data, try iter.need());
            const hashes = try rlp.decodeHashes(allocator, data, try iter.need());
            errdefer allocator.free(hashes);
            try iter.finish();
            return .{ .request_id = request_id, .hashes = hashes };
        }

        pub fn deinit(self: *Self, allocator: std.mem.Allocator) void {
            allocator.free(self.hashes);
            self.hashes = &.{};
        }
    };
}

/// `[request_id, [item, ...]]` responses: BlockHeaders, BlockBodies, PooledTransactions.
pub fn RequestItems(comptime code: MessageCode, comptime kind: ItemKind) type {
    return struct {
        const Self = @This();
        pub const message_code = code;

        request_id: u64,
        items: RawItems,

        pub fn encode(self: Self, allocator: std.mem.Allocator) ![]u8 {
            var out: std.ArrayList(u8) = .empty;
            errdefer out.deinit(allocator);
            try rlp.appendUint(&out, allocator, self.request_id);
            try rlp.appendItems(&out, allocator, self.items.items, kind);
            try rlp.endList(&out, allocator, 0);
            return out.toOwnedSlice(allocator);
        }

        pub fn decode(allocator: std.mem.Allocator, data: []const u8) !Self {
            var iter = try rlp.openMessage(data);
            const request_id = try rlp.decodeUint(u64, data, try iter.need());
            var items = try rlp.decodeRawItems(allocator, data, try iter.need(), kind);
            errdefer items.deinit(allocator);
            try iter.finish();
            return .{ .request_id = request_id, .items = items };
        }

        pub fn deinit(self: *Self, allocator: std.mem.Allocator) void {
            self.items.deinit(allocator);
        }
    };
}

pub const GetBlockBodies = HashRequest(.get_block_bodies);
pub const GetPooledTransactions = HashRequest(.get_pooled_transactions);
pub const GetReceipts = HashRequest(.get_receipts);
/// Items are raw header RLP lists, ready for `primitives.BlockHeader.rlpDecode`.
pub const BlockHeaders = RequestItems(.block_headers, .raw);
/// Items are raw body RLP lists `[txs, uncles, withdrawals?]`; see `splitBody`.
pub const BlockBodies = RequestItems(.block_bodies, .raw);
/// Items are transaction envelopes.
pub const PooledTransactions = RequestItems(.pooled_transactions, .envelope);

/// NewBlock (0x07): `[block, td]` with the block kept as raw RLP.
pub const NewBlock = struct {
    block: []const u8,
    total_difficulty: u256,

    pub fn encode(self: NewBlock, allocator: std.mem.Allocator) ![]u8 {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(allocator);
        if (!(try rlp.single(self.block)).is_list) return error.InvalidMessage;
        try out.appendSlice(allocator, self.block);
        try rlp.appendUint(&out, allocator, self.total_difficulty);
        try rlp.endList(&out, allocator, 0);
        return out.toOwnedSlice(allocator);
    }

    pub fn decode(allocator: std.mem.Allocator, data: []const u8) !NewBlock {
        var iter = try rlp.openMessage(data);
        const block = try rlp.expectList(try iter.need());
        const total_difficulty = try rlp.decodeUint(u256, data, try iter.need());
        try iter.finish();
        return .{ .block = try allocator.dupe(u8, block.raw(data)), .total_difficulty = total_difficulty };
    }

    pub fn deinit(self: *NewBlock, allocator: std.mem.Allocator) void {
        allocator.free(self.block);
        self.block = &.{};
    }
};

/// The three raw lists inside a block body.
pub const BodyParts = struct {
    transactions: []const u8,
    uncles: []const u8,
    withdrawals: ?[]const u8,
};

const BodyItems = struct { txs: rlp.Item, uncles: rlp.Item, withdrawals: ?rlp.Item };

fn bodyItems(body: []const u8) Error!BodyItems {
    var iter = try rlp.openMessage(body);
    var items = BodyItems{
        .txs = try rlp.expectList(try iter.need()),
        .uncles = try rlp.expectList(try iter.need()),
        .withdrawals = null,
    };
    if (try iter.next()) |withdrawals| items.withdrawals = try rlp.expectList(withdrawals);
    try iter.finish();
    return items;
}

/// Splits a raw body `[txs, uncles, withdrawals?]` into raw list slices.
pub fn splitBody(body: []const u8) Error!BodyParts {
    const items = try bodyItems(body);
    return .{
        .transactions = items.txs.raw(body),
        .uncles = items.uncles.raw(body),
        .withdrawals = if (items.withdrawals) |w| w.raw(body) else null,
    };
}

/// Returns the transaction envelopes of a raw body as slices into `body`.
/// The caller frees the returned outer slice.
pub fn bodyTransactions(allocator: std.mem.Allocator, body: []const u8) ![]const []const u8 {
    const items = try bodyItems(body);
    return rlp.collectItems(allocator, body, items.txs, .envelope);
}

test {
    _ = @import("eth68_rlp.zig");
    _ = @import("eth68_messages.zig");
    _ = @import("eth68_test.zig");
}
