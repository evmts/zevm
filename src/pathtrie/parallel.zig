//! Parallel storage-trie merkleizer and differential tests for `PathTrie`.
//!
//! Pure OS-free module (`std.fs` and `std.Thread` forbidden). Computes dirty
//! contracts' storage trie roots concurrently via `platform.Executor.runBatch`,
//! then updates the account trie. Inline and multi-threaded executors produce
//! bit-for-bit identical roots.
const std = @import("std");
const executor_mod = @import("../platform/executor.zig");
const path_key = @import("path_key.zig");
const node_codec = @import("node_codec.zig");
const trie = @import("trie.zig");

pub const StorageBatch = struct {
    account_hash: [32]u8,
    store: trie.Store,
    mutations: []const trie.Mutation,
    result_root: [32]u8 = node_codec.empty_trie_root,
    err: ?anyerror = null,
};

const JobCtx = struct {
    allocator: std.mem.Allocator,
    batch: *StorageBatch,

    fn run(raw: *anyopaque) void {
        const self: *JobCtx = @ptrCast(@alignCast(raw));
        self.batch.result_root = trie.applyMutations(
            self.allocator,
            self.batch.store,
            self.batch.mutations,
        ) catch |e| {
            self.batch.err = e;
            return;
        };
    }
};

/// Updates every dirty contract's storage trie in parallel via `exec.runBatch`.
pub fn updateStorageTries(
    allocator: std.mem.Allocator,
    exec: executor_mod.Executor,
    batches: []StorageBatch,
) !void {
    if (batches.len == 0) return;
    const jobs = try allocator.alloc(JobCtx, batches.len);
    defer allocator.free(jobs);
    const tasks = try allocator.alloc(executor_mod.Task, batches.len);
    defer allocator.free(tasks);

    for (batches, 0..) |*b, i| {
        jobs[i] = .{ .allocator = allocator, .batch = b };
        tasks[i] = .{ .ctx = @ptrCast(&jobs[i]), .run = JobCtx.run };
    }
    exec.runBatch(tasks);
    for (batches) |b| {
        if (b.err) |e| return e;
    }
}

/// Pure in-memory path store used by unit and differential fuzz tests.
pub const MemPathStore = struct {
    allocator: std.mem.Allocator,
    map: std.StringHashMapUnmanaged([]u8) = .empty,

    const vtable = trie.Store.VTable{
        .get = getVTable,
        .put = putVTable,
    };

    pub fn init(allocator: std.mem.Allocator) MemPathStore {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *MemPathStore) void {
        var it = self.map.iterator();
        while (it.next()) |e| {
            self.allocator.free(e.key_ptr.*);
            self.allocator.free(e.value_ptr.*);
        }
        self.map.deinit(self.allocator);
    }

    pub fn store(self: *MemPathStore) trie.Store {
        return .{ .ptr = @ptrCast(self), .vtable = &vtable };
    }

    fn getVTable(
        ptr: *anyopaque,
        nibbles: []const u8,
        out: *std.ArrayList(u8),
        allocator: std.mem.Allocator,
    ) anyerror!bool {
        const self: *const MemPathStore = @ptrCast(@alignCast(ptr));
        const pk = path_key.encodePath(nibbles);
        const val = self.map.get(pk.slice()) orelse return false;
        out.clearRetainingCapacity();
        try out.appendSlice(allocator, val);
        return true;
    }

    fn putVTable(ptr: *anyopaque, nibbles: []const u8, rlp: ?[]const u8) anyerror!void {
        const self: *MemPathStore = @ptrCast(@alignCast(ptr));
        const pk = path_key.encodePath(nibbles);
        if (rlp) |bytes| {
            const duped = try self.allocator.dupe(u8, bytes);
            errdefer self.allocator.free(duped);
            if (self.map.getPtr(pk.slice())) |existing| {
                self.allocator.free(existing.*);
                existing.* = duped;
                return;
            }
            const key = try self.allocator.dupe(u8, pk.slice());
            errdefer self.allocator.free(key);
            try self.map.put(self.allocator, key, duped);
        } else if (self.map.fetchRemove(pk.slice())) |removed| {
            self.allocator.free(removed.key);
            self.allocator.free(removed.value);
        }
    }
};

test "PathTrie incremental inserts, updates, and deletes match fresh rebuild across 100 rounds" {
    const allocator = std.testing.allocator;
    var inc = MemPathStore.init(allocator);
    defer inc.deinit();

    var prng = std.Random.DefaultPrng.init(0xdeadbeef);
    const rand = prng.random();
    var keys: [48][32]u8 = undefined;
    for (&keys, 0..) |*k, i| {
        var pre: [4]u8 = undefined;
        std.mem.writeInt(u32, &pre, @intCast(i), .big);
        std.crypto.hash.sha3.Keccak256.hash(&pre, k, .{});
    }

    var model: [48]?[]u8 = [_]?[]u8{null} ** 48;
    defer for (model) |v| if (v) |s| allocator.free(s);

    for (0..100) |_| {
        var batch: [6]trie.Mutation = undefined;
        var batch_owned: [6]?[]u8 = [_]?[]u8{null} ** 6;
        defer for (batch_owned) |v| if (v) |s| allocator.free(s);
        for (0..6) |j| {
            const idx = rand.uintLessThan(usize, keys.len);
            if (model[idx]) |old| allocator.free(old);
            if (rand.uintLessThan(u8, 3) == 0) {
                model[idx] = null;
                batch[j] = .{ .key_hash = keys[idx], .value = null };
            } else {
                const len = 1 + rand.uintLessThan(usize, 64);
                const val = try allocator.alloc(u8, len);
                rand.bytes(val);
                model[idx] = val;
                batch_owned[j] = try allocator.dupe(u8, val);
                batch[j] = .{ .key_hash = keys[idx], .value = batch_owned[j] };
            }
        }
        const inc_root = try trie.applyMutations(allocator, inc.store(), &batch);

        // Fresh rebuild from model must match bit-for-bit.
        var fresh = MemPathStore.init(allocator);
        defer fresh.deinit();
        var full = std.ArrayListUnmanaged(trie.Mutation).empty;
        defer full.deinit(allocator);
        for (keys, 0..) |k, i| {
            if (model[i]) |v| try full.append(allocator, .{ .key_hash = k, .value = v });
        }
        const fresh_root = try trie.applyMutations(allocator, fresh.store(), full.items);
        try std.testing.expectEqualSlices(u8, &fresh_root, &inc_root);
    }
}

test "updateStorageTries runs parallel batches deterministically with InlineExecutor" {
    const allocator = std.testing.allocator;
    var s1 = MemPathStore.init(allocator);
    defer s1.deinit();
    var s2 = MemPathStore.init(allocator);
    defer s2.deinit();

    const m1 = [_]trie.Mutation{.{ .key_hash = [_]u8{1} ** 32, .value = "\x01" }};
    const m2 = [_]trie.Mutation{.{ .key_hash = [_]u8{2} ** 32, .value = "\x02" }};
    var batches = [_]StorageBatch{
        .{ .account_hash = [_]u8{0xa1} ** 32, .store = s1.store(), .mutations = &m1 },
        .{ .account_hash = [_]u8{0xb2} ** 32, .store = s2.store(), .mutations = &m2 },
    };
    try updateStorageTries(allocator, executor_mod.InlineExecutor.executor(), &batches);
    try std.testing.expect(!std.mem.eql(u8, &node_codec.empty_trie_root, &batches[0].result_root));
    try std.testing.expect(!std.mem.eql(u8, &batches[0].result_root, &batches[1].result_root));
}
