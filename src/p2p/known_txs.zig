//! Bounded set of transaction hashes a peer already knows (sent by it or
//! announced to it). Every insert path goes through `insertIfNew`, so the
//! set never holds more than `max_entries` hashes for the life of a peer.
const std = @import("std");

pub const max_entries: usize = 10_000;

pub const KnownTxs = struct {
    hashes: std.AutoHashMapUnmanaged([32]u8, void) = .empty,

    pub fn deinit(self: *KnownTxs, allocator: std.mem.Allocator) void {
        self.hashes.deinit(allocator);
    }

    pub fn count(self: *const KnownTxs) usize {
        return self.hashes.count();
    }

    /// Records `hash`. Returns true when the peer did not know it yet. A full
    /// set is cleared first: forgetting only causes a redundant announcement.
    pub fn insertIfNew(self: *KnownTxs, allocator: std.mem.Allocator, hash: [32]u8) !bool {
        if (self.hashes.contains(hash)) return false;
        if (self.hashes.count() >= max_entries) self.hashes.clearRetainingCapacity();
        try self.hashes.put(allocator, hash, {});
        std.debug.assert(self.hashes.count() <= max_entries);
        return true;
    }
};

test "KnownTxs never exceeds its bound and reports duplicates" {
    const allocator = std.testing.allocator;
    var known = KnownTxs{};
    defer known.deinit(allocator);

    var hash = @as([32]u8, @splat(0));
    var i: u64 = 0;
    while (i < 3 * max_entries + 7) : (i += 1) {
        std.mem.writeInt(u64, hash[0..8], i, .big);
        try std.testing.expect(try known.insertIfNew(allocator, hash));
        try std.testing.expect(known.count() <= max_entries);
        try std.testing.expect(!try known.insertIfNew(allocator, hash));
    }
    try std.testing.expect(known.count() > 0);
}

test "history: eth68 announcements and local inserts share a bounded allocation-free rollover" {
    const Message = @import("eth68_messages.zig").NewPooledTransactionHashes;
    const allocator = std.testing.allocator;
    var counting = std.testing.FailingAllocator.init(allocator, .{});
    var known = KnownTxs{};
    defer known.deinit(counting.allocator());
    var prng = std.Random.DefaultPrng.init(0xbccf2ce);
    const random = prng.random();

    // Each serial maps to a unique test hash. The retained set is the
    // contiguous suffix since the last rollover, with repeats interspersed.
    var serial: u64 = 0;
    var previous: u64 = 0;
    var last = @as([32]u8, @splat(0));
    var frozen: ?usize = null;
    while (serial < 2 * max_entries + 1) {
        var hashes: [64][32]u8 = undefined;
        var sizes: [64]u32 = undefined;
        var types: [64]u8 = undefined;
        const length = 1 + random.uintLessThan(usize, hashes.len);
        for (0..length) |i| {
            if (serial == 0 or random.boolean()) {
                serial += 1;
                std.mem.writeInt(u64, last[24..], serial, .big);
            }
            hashes[i] = last;
            sizes[i] = random.intRangeAtMost(u32, 1, 131_072);
            types[i] = random.uintLessThan(u8, 4);
        }
        const message = Message{ .hashes = hashes[0..length], .types = types[0..length], .sizes = sizes[0..length] };
        const wire = try message.encode(allocator);
        defer allocator.free(wire);
        var decoded = try Message.decode(allocator, wire);
        defer decoded.deinit(allocator);
        try std.testing.expectEqualSlices([32]u8, message.hashes, decoded.hashes);
        for (decoded.hashes) |hash| {
            const id = std.mem.readInt(u64, hash[24..], .big);
            const count = (id - 1) % max_entries + 1;
            const is_new = id != previous;
            previous = id;
            try std.testing.expectEqual(is_new, try known.insertIfNew(counting.allocator(), hash));
            // The other path observes the just-announced transaction as known,
            // including when the set is full. Only a new hash may reset it.
            try std.testing.expect(!try known.insertIfNew(counting.allocator(), hash));
            try std.testing.expectEqual(count, known.count());
            if (count == max_entries and frozen == null) {
                frozen = counting.alloc_index;
                counting.fail_index = counting.alloc_index;
            }
        }
    }
    try std.testing.expectEqual(frozen.?, counting.alloc_index);
    try std.testing.expect(!counting.has_induced_failure);
}
