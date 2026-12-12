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
