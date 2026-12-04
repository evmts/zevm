const std = @import("std");
const compaction = @import("compaction.zig");
const version_mod = @import("version.zig");

test "an empty column needs no compaction" {
    const version = try version_mod.Version.create(std.testing.allocator);
    defer version.release();
    const options = compaction.Options{};
    try std.testing.expect(compaction.pick(version, &options) == null);
}
