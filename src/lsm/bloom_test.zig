const std = @import("std");
const bloom = @import("bloom.zig");

test "bloom filter contains every added key and treats an empty filter as a match" {
    const allocator = std.testing.allocator;
    const filter = try bloom.build(allocator, &.{ bloom.hashKey("a"), bloom.hashKey("b") });
    defer allocator.free(filter);
    try std.testing.expect(bloom.mayContain(filter, "a"));
    try std.testing.expect(bloom.mayContain(filter, "b"));
    try std.testing.expect(!bloom.mayContain(filter, "absent"));
    try std.testing.expect(bloom.mayContain("", "absent"));
}
