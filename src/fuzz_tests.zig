const std = @import("std");

// Keep fuzz test output quiet so high-throughput coverage-guided runs are not
// bottlenecked on stderr logging.
pub const std_options: std.Options = .{
    .log_level = .err,
};

test {
    _ = @import("console_log_fuzz_test.zig");
    _ = @import("safety_rpc_fuzz_test.zig");
    _ = @import("fuzz/root.zig");
}
