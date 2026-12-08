//! Regression test for the block-building state root on `flat_lsm`: the
//! preview hook must not pass the caller's allocator to trie worker threads.
//! `engine_getPayload` builds blocks inside a single-threaded arena, and a
//! block touching 32 or more accounts fans the root out to the thread pool.
const std = @import("std");
const primitives = @import("primitives");
const runtime_full = @import("runtime_full.zig");
const fixtures = @import("runtime_full_fixtures_test.zig");

/// Forwards to `child` and records any call made off the creating thread.
const ThreadGuardAllocator = struct {
    child: std.mem.Allocator,
    owner: std.Thread.Id,
    foreign_calls: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),

    const vtable: std.mem.Allocator.VTable = .{ .alloc = alloc, .resize = resize, .remap = remap, .free = free };

    fn allocator(self: *ThreadGuardAllocator) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &vtable };
    }

    fn note(ptr: *anyopaque) *ThreadGuardAllocator {
        const self: *ThreadGuardAllocator = @ptrCast(@alignCast(ptr));
        if (std.Thread.getCurrentId() != self.owner) _ = self.foreign_calls.fetchAdd(1, .seq_cst);
        return self;
    }

    fn alloc(ptr: *anyopaque, len: usize, alignment: std.mem.Alignment, ra: usize) ?[*]u8 {
        return note(ptr).child.rawAlloc(len, alignment, ra);
    }

    fn resize(ptr: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ra: usize) bool {
        return note(ptr).child.rawResize(memory, alignment, new_len, ra);
    }

    fn remap(ptr: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ra: usize) ?[*]u8 {
        return note(ptr).child.rawRemap(memory, alignment, new_len, ra);
    }

    fn free(ptr: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ra: usize) void {
        note(ptr).child.rawFree(memory, alignment, ra);
    }
};

test "preview state root keeps the caller's allocator on the calling thread" {
    if (comptime !runtime_full.enabled) return;
    const allocator = std.testing.allocator;
    var datadir = try fixtures.TmpDatadir.init(allocator);
    defer datadir.deinit(allocator);
    var rt = try fixtures.openFull(allocator, datadir.path);
    defer rt.deinit();
    const host = rt.full.?;
    // One worker runs every task inline; there is no other thread to misuse.
    if (host.node.exec.parallelism() <= 1) return;

    try rt.state.checkpoint();
    defer rt.state.revert();
    // 256 dirty accounts: every top-level trie branch gets a batch, so the
    // root is computed by up to 16 tasks, 15 of them on pool threads.
    var index: u256 = 1;
    while (index <= 256) : (index += 1) {
        try rt.state.setBalance(primitives.Address.fromU256(0x5000_0000 + index), index);
    }

    var guard = ThreadGuardAllocator{ .child = allocator, .owner = std.Thread.getCurrentId() };
    var ctx = runtime_full.PreviewRootHookCtx{ .host = host, .parent_hash = host.node.head_hash, .prune_empty = true };
    defer ctx.deinit();
    const hook = ctx.hook();
    const root = try hook.compute(hook.ctx, guard.allocator(), &rt.state);

    try std.testing.expectEqual(@as(u32, 0), guard.foreign_calls.load(.seq_cst));
    // The same overlay through the commit path (thread-safe allocator) agrees.
    ctx.capture_layer = true;
    const committed_root = try hook.compute(hook.ctx, guard.allocator(), &rt.state);
    try std.testing.expectEqualSlices(u8, &committed_root, &root);
}
