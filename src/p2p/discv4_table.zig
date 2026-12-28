//! Kademlia routing table for Discovery v4: 256 buckets of k = 16 nodes keyed by
//! log2 of the XOR distance between keccak256(node id) values.
const std = @import("std");
const discv4 = @import("discv4.zig");

pub const bucket_size: usize = 16;
pub const bucket_count: usize = 256;

pub const Entry = struct {
    id: [64]u8,
    hash: [32]u8,
    endpoint: discv4.Endpoint,
    /// True once the node answered one of our pings (endpoint proof).
    proven: bool = false,
};

pub const AddResult = enum { added, updated, full, self };

pub fn idHash(id: [64]u8) [32]u8 {
    var out: [32]u8 = undefined;
    std.crypto.hash.sha3.Keccak256.hash(&id, &out, .{});
    return out;
}

/// log2(a XOR b) + 1, or 0 when equal. Bucket i holds nodes at log distance i + 1.
pub fn logDistance(a: [32]u8, b: [32]u8) u16 {
    for (a, b, 0..) |left, right, index| {
        const x = left ^ right;
        if (x != 0) return @intCast(256 - index * 8 - @clz(x));
    }
    return 0;
}

/// Returns true when `a` is closer to `target` than `b` under XOR distance.
pub fn closer(target: [32]u8, a: [32]u8, b: [32]u8) bool {
    for (target, a, b) |t, left, right| {
        const da = t ^ left;
        const db = t ^ right;
        if (da != db) return da < db;
    }
    return false;
}

pub const Table = struct {
    self_hash: [32]u8,
    buckets: [bucket_count]std.ArrayList(Entry),

    pub fn init(self_id: [64]u8) Table {
        var table: Table = .{ .self_hash = idHash(self_id), .buckets = undefined };
        for (&table.buckets) |*bucket| bucket.* = .empty;
        return table;
    }

    pub fn deinit(self: *Table, allocator: std.mem.Allocator) void {
        for (&self.buckets) |*bucket| bucket.deinit(allocator);
    }

    fn bucketFor(self: *Table, hash: [32]u8) ?*std.ArrayList(Entry) {
        const distance = logDistance(self.self_hash, hash);
        if (distance == 0) return null;
        return &self.buckets[distance - 1];
    }

    /// Inserts or refreshes a node. A refreshed node moves to the bucket tail (most recently seen).
    pub fn add(self: *Table, allocator: std.mem.Allocator, entry: Entry) !AddResult {
        std.debug.assert(std.mem.eql(u8, &entry.hash, &idHash(entry.id)));
        const bucket = self.bucketFor(entry.hash) orelse return .self;
        for (bucket.items, 0..) |existing, index| {
            if (!std.mem.eql(u8, &existing.id, &entry.id)) continue;
            var updated = entry;
            updated.proven = entry.proven or existing.proven;
            _ = bucket.orderedRemove(index);
            bucket.appendAssumeCapacity(updated);
            return .updated;
        }
        if (bucket.items.len >= bucket_size) {
            if (entry.proven) {
                for (bucket.items, 0..) |existing, idx| {
                    if (!existing.proven) {
                        _ = bucket.orderedRemove(idx);
                        bucket.appendAssumeCapacity(entry);
                        return .added;
                    }
                }
            }
            return .full;
        }
        try bucket.ensureTotalCapacity(allocator, bucket_size);
        bucket.appendAssumeCapacity(entry);
        std.debug.assert(bucket.items.len <= bucket_size);
        return .added;
    }

    pub fn newEntry(id: [64]u8, endpoint: discv4.Endpoint, proven: bool) Entry {
        return .{ .id = id, .hash = idHash(id), .endpoint = endpoint, .proven = proven };
    }

    pub fn find(self: *Table, id: [64]u8) ?*Entry {
        const bucket = self.bucketFor(idHash(id)) orelse return null;
        for (bucket.items) |*existing| {
            if (std.mem.eql(u8, &existing.id, &id)) return existing;
        }
        return null;
    }

    pub fn remove(self: *Table, id: [64]u8) bool {
        const bucket = self.bucketFor(idHash(id)) orelse return false;
        for (bucket.items, 0..) |existing, index| {
            if (!std.mem.eql(u8, &existing.id, &id)) continue;
            _ = bucket.orderedRemove(index);
            return true;
        }
        return false;
    }

    pub fn len(self: *const Table) usize {
        var total: usize = 0;
        for (self.buckets) |bucket| total += bucket.items.len;
        return total;
    }

    /// Returns up to `n` entries closest to `target_id`, nearest first. Caller owns the slice.
    pub fn closest(self: *const Table, allocator: std.mem.Allocator, target_id: [64]u8, n: usize) ![]Entry {
        var all: std.ArrayList(Entry) = .empty;
        defer all.deinit(allocator);
        for (self.buckets) |bucket| try all.appendSlice(allocator, bucket.items);
        const target = idHash(target_id);
        std.sort.pdq(Entry, all.items, target, lessThan);
        return allocator.dupe(Entry, all.items[0..@min(n, all.items.len)]);
    }

    fn lessThan(target: [32]u8, a: Entry, b: Entry) bool {
        return closer(target, a.hash, b.hash);
    }
};

fn addTest(table: *Table, allocator: std.mem.Allocator, id: [64]u8, proven: bool) !AddResult {
    return table.add(allocator, Table.newEntry(id, test_endpoint, proven));
}

const test_endpoint: discv4.Endpoint = .{ .ip = .{ .v4 = .{ 127, 0, 0, 1 } }, .udp_port = 30303, .tcp_port = 30303 };

fn testId(seed: u8) [64]u8 {
    var id: [64]u8 = undefined;
    for (&id, 0..) |*byte, index| byte.* = seed +% @as(u8, @truncate(index));
    return id;
}

test "p2p discv4 log distance" {
    const zero = @as([32]u8, @splat(0));
    try std.testing.expectEqual(@as(u16, 0), logDistance(zero, zero));
    var one = zero;
    one[31] = 1;
    try std.testing.expectEqual(@as(u16, 1), logDistance(zero, one));
    var high = zero;
    high[0] = 0x80;
    try std.testing.expectEqual(@as(u16, 256), logDistance(zero, high));
    var mid = zero;
    mid[30] = 0x10;
    try std.testing.expectEqual(@as(u16, 13), logDistance(zero, mid));
    try std.testing.expect(closer(zero, one, mid));
    try std.testing.expect(!closer(zero, high, mid));
}

test "p2p discv4 table add, refresh, remove, closest" {
    const allocator = std.testing.allocator;
    var table = Table.init(testId(0));
    defer table.deinit(allocator);
    try std.testing.expectEqual(AddResult.self, try addTest(&table, allocator, testId(0), false));
    var seed: u8 = 1;
    while (seed <= 20) : (seed += 1) {
        try std.testing.expectEqual(AddResult.added, try addTest(&table, allocator, testId(seed), false));
    }
    try std.testing.expectEqual(@as(usize, 20), table.len());
    try std.testing.expectEqual(AddResult.updated, try addTest(&table, allocator, testId(5), true));
    try std.testing.expect(table.find(testId(5)).?.proven);
    try std.testing.expect(table.remove(testId(5)));
    try std.testing.expect(!table.remove(testId(5)));
    try std.testing.expectEqual(@as(usize, 19), table.len());

    const nearest = try table.closest(allocator, testId(7), 5);
    defer allocator.free(nearest);
    try std.testing.expectEqual(@as(usize, 5), nearest.len);
    try std.testing.expectEqualSlices(u8, &testId(7), &nearest[0].id);
    const target = idHash(testId(7));
    for (nearest[0 .. nearest.len - 1], nearest[1..]) |a, b| try std.testing.expect(!closer(target, b.hash, a.hash));
}

test "p2p discv4 table bucket holds at most k entries" {
    const allocator = std.testing.allocator;
    var table = Table.init(testId(0));
    defer table.deinit(allocator);
    // Half of all random ids land in the farthest bucket (log distance 256).
    var full_seen = false;
    var seed: u16 = 1;
    while (seed < 200) : (seed += 1) {
        var id = @as([64]u8, @splat(0));
        std.mem.writeInt(u16, id[0..2], seed, .big);
        const result = try addTest(&table, allocator, id, false);
        if (result == .full) full_seen = true;
    }
    try std.testing.expect(full_seen);
    for (table.buckets) |bucket| try std.testing.expect(bucket.items.len <= bucket_size);
    try std.testing.expectEqual(@as(usize, bucket_size), table.buckets[255].items.len);
}
