//! The process-wide `NativeExecutor`: one worker budget for every node and
//! host-less caller in the process.
const std = @import("std");
const executor_mod = @import("../executor.zig");
const native_executor = @import("executor.zig");

var shared_once = std.once(initShared);
var shared_storage: native_executor.NativeExecutor = undefined;
var shared_ready = false;

fn initShared() void {
    shared_storage.init(std.heap.page_allocator, null) catch return;
    shared_ready = true;
}

/// Created on first use and kept for the process lifetime, so its idle helper
/// threads outlive any single node. Null when it cannot start.
pub fn shared() ?executor_mod.Executor {
    shared_once.call();
    return if (shared_ready) shared_storage.executor() else null;
}

test "the shared executor is one instance with a budget of at least one" {
    const first = shared() orelse return error.SkipZigTest;
    const second = shared() orelse return error.SkipZigTest;
    try std.testing.expectEqual(first.ptr, second.ptr);
    try std.testing.expect(first.parallelism() >= 1);
}
