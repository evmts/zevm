//! eth/68 announcement and receipt messages, split from eth68.zig for size.
//! Use them through `eth68.NewPooledTransactionHashes` and `eth68.Receipts`.
const std = @import("std");
const rlp = @import("eth68_rlp.zig");

/// NewPooledTransactionHashes (0x08), eth/68 form `[types, [size, ...], [hash, ...]]`.
/// `types` is one byte string with one type byte per announced transaction.
pub const NewPooledTransactionHashes = struct {
    types: []const u8,
    sizes: []const u32,
    hashes: []const [32]u8,

    pub fn encode(self: NewPooledTransactionHashes, allocator: std.mem.Allocator) ![]u8 {
        if (self.types.len != self.sizes.len or self.types.len != self.hashes.len) return error.InvalidMessage;
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(allocator);
        try rlp.appendString(&out, allocator, self.types);
        const sizes_start = rlp.beginList(&out);
        for (self.sizes) |size| try rlp.appendUint(&out, allocator, size);
        try rlp.endList(&out, allocator, sizes_start);
        try rlp.appendHashes(&out, allocator, self.hashes);
        try rlp.endList(&out, allocator, 0);
        return out.toOwnedSlice(allocator);
    }

    pub fn decode(allocator: std.mem.Allocator, data: []const u8) !NewPooledTransactionHashes {
        var iter = try rlp.openMessage(data);
        const types_item = try iter.need();
        if (types_item.is_list) return error.InvalidRlp;
        const types = try allocator.dupe(u8, types_item.payload(data));
        errdefer allocator.free(types);

        var size_iter = try rlp.ListIter.init(data, try iter.need());
        const sizes = try allocator.alloc(u32, try size_iter.count());
        errdefer allocator.free(sizes);
        for (sizes) |*size| size.* = try rlp.decodeUint(u32, data, try size_iter.need());

        const hashes = try rlp.decodeHashes(allocator, data, try iter.need());
        errdefer allocator.free(hashes);
        try iter.finish();
        if (types.len != sizes.len or types.len != hashes.len) return error.InvalidMessage;
        return .{ .types = types, .sizes = sizes, .hashes = hashes };
    }

    pub fn deinit(self: *NewPooledTransactionHashes, allocator: std.mem.Allocator) void {
        allocator.free(self.types);
        allocator.free(self.sizes);
        allocator.free(self.hashes);
        self.* = .{ .types = &.{}, .sizes = &.{}, .hashes = &.{} };
    }
};

/// Receipts (0x10): `[request_id, [[receipt, ...], ...]]`, one inner list per
/// requested block. Each receipt is an EIP-2718 envelope (see eth68.zig).
pub const Receipts = struct {
    request_id: u64,
    /// One slice of receipt envelopes per block.
    blocks: []const []const []const u8,
    /// Decode-only storage: `backing` owns the bytes, `flat` owns the slices.
    backing: []u8 = &.{},
    flat: []const []const u8 = &.{},

    pub fn encode(self: Receipts, allocator: std.mem.Allocator) ![]u8 {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(allocator);
        try rlp.appendUint(&out, allocator, self.request_id);
        const start = rlp.beginList(&out);
        for (self.blocks) |receipts| try rlp.appendItems(&out, allocator, receipts, .envelope);
        try rlp.endList(&out, allocator, start);
        try rlp.endList(&out, allocator, 0);
        return out.toOwnedSlice(allocator);
    }

    pub fn decode(allocator: std.mem.Allocator, data: []const u8) !Receipts {
        var iter = try rlp.openMessage(data);
        const request_id = try rlp.decodeUint(u64, data, try iter.need());
        const outer_item = try rlp.expectList(try iter.need());
        try iter.finish();

        const backing = try allocator.dupe(u8, outer_item.raw(data));
        errdefer allocator.free(backing);
        const outer = try rlp.single(backing);
        var block_iter = try rlp.ListIter.init(backing, outer);
        const blocks = try allocator.alloc([]const []const u8, try block_iter.count());
        errdefer allocator.free(blocks);
        var total: usize = 0;
        while (try block_iter.next()) |block| total += try (try rlp.ListIter.init(backing, block)).count();

        const flat = try allocator.alloc([]const u8, total);
        errdefer allocator.free(flat);
        var cursor: usize = 0;
        block_iter = try rlp.ListIter.init(backing, outer);
        for (blocks) |*slot| {
            var receipt_iter = try rlp.ListIter.init(backing, try block_iter.need());
            const first = cursor;
            while (try receipt_iter.next()) |receipt| : (cursor += 1) {
                flat[cursor] = try rlp.envelopeOf(backing, receipt);
            }
            slot.* = flat[first..cursor];
        }
        std.debug.assert(cursor == total);
        return .{ .request_id = request_id, .blocks = blocks, .backing = backing, .flat = flat };
    }

    pub fn deinit(self: *Receipts, allocator: std.mem.Allocator) void {
        allocator.free(self.blocks);
        allocator.free(self.flat);
        allocator.free(self.backing);
        self.* = .{ .request_id = 0, .blocks = &.{} };
    }
};
