const std = @import("std");
const ref_count = @import("ref_count.zig");

test "only the last release frees" {
    var refs = ref_count.RefCount{};
    refs.retain();
    try std.testing.expect(!refs.release());
    try std.testing.expect(refs.release());
}
