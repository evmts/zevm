//! Common-ancestor search between the local canonical chain and a peer's
//! chain. The caller probes the peer for one header per step and reports
//! whether its hash equals the local canonical hash at that number.
//!
//! The first probe is `min(local_head, remote_head)`: when it matches, the
//! peer simply extends our chain. Otherwise the search bisects `(0, top)`;
//! genesis always matches because the eth Status handshake checked it.
const std = @import("std");

pub const Search = struct {
    /// Highest number known to be common.
    lo: u64 = 0,
    /// Lowest number known to differ (exclusive bound for the ancestor).
    hi: u64,
    top: u64,
    top_probed: bool = false,
    done: bool = false,

    pub fn init(local_head: u64, remote_head: u64) Search {
        const top = @min(local_head, remote_head);
        return .{ .hi = top +| 1, .top = top, .done = top == 0 };
    }

    /// Block number to probe next, or null once the ancestor is known.
    pub fn next(self: *const Search) ?u64 {
        if (self.done) return null;
        if (!self.top_probed) return self.top;
        std.debug.assert(self.hi - self.lo > 1);
        return self.lo + (self.hi - self.lo) / 2;
    }

    pub fn onResult(self: *Search, number: u64, matches: bool) void {
        if (self.done) return;
        std.debug.assert(number > self.lo and number < self.hi);
        self.top_probed = true;
        if (matches) self.lo = number else self.hi = number;
        self.done = self.hi - self.lo <= 1;
    }

    /// The common ancestor number. Valid once `next()` returns null.
    pub fn result(self: *const Search) u64 {
        std.debug.assert(self.done);
        return self.lo;
    }
};

fn run(local_head: u64, remote_head: u64, fork_at: u64) struct { ancestor: u64, probes: u32 } {
    var search = Search.init(local_head, remote_head);
    var probes: u32 = 0;
    while (search.next()) |number| : (probes += 1) search.onResult(number, number <= fork_at);
    return .{ .ancestor = search.result(), .probes = probes };
}

test "p2p sync ancestor: extension needs one probe" {
    const r = run(100, 500, 100);
    try std.testing.expectEqual(@as(u64, 100), r.ancestor);
    try std.testing.expectEqual(@as(u32, 1), r.probes);
    try std.testing.expectEqual(@as(u64, 0), run(0, 9, 0).ancestor);
    try std.testing.expectEqual(@as(u32, 0), run(0, 9, 0).probes);
}

test "p2p sync ancestor: bisects every fork point in logarithmic probes" {
    var local: u64 = 1;
    while (local < 70) : (local += 1) {
        var fork: u64 = 0;
        while (fork <= local) : (fork += 1) {
            const r = run(local, local + 3, fork);
            try std.testing.expectEqual(fork, r.ancestor);
            try std.testing.expect(r.probes <= 8);
        }
    }
    try std.testing.expectEqual(@as(u64, 40), run(1000, 50, 40).ancestor);
    try std.testing.expectEqual(@as(u64, 50), run(1000, 50, 900).ancestor);
}
