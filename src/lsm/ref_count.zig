//! Atomic reference count of objects shared between the store and its readers.
const std = @import("std");

pub const RefCount = struct {
    count: std.atomic.Value(u32) = .init(1),

    pub fn retain(self: *RefCount) void {
        const before = self.count.fetchAdd(1, .monotonic);
        std.debug.assert(before > 0);
    }

    /// True when the caller dropped the last reference and must free the object.
    pub fn release(self: *RefCount) bool {
        const before = self.count.fetchSub(1, .acq_rel);
        std.debug.assert(before > 0);
        return before == 1;
    }
};

test "RefCount retain and release transitions to zero exactly once" {
    var rc = RefCount{};
    rc.retain();
    rc.retain();
    try std.testing.expect(!rc.release());
    try std.testing.expect(!rc.release());
    try std.testing.expect(rc.release());
}
