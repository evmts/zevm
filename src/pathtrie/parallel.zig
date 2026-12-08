//! Parallel storage-trie & 16-way root-branch merkleizer for `PathTrie`.
//!
//! Pure OS-free module (`std.fs` and `std.Thread` forbidden). Computes dirty
//! contracts' storage trie roots and 16 top-level nibble subtrees concurrently
//! via `platform.Executor.runBatch`. Inline and multi-threaded executors
//! produce bit-for-bit identical roots and persisted trie nodes.
const std = @import("std");
const executor_mod = @import("../platform/executor.zig");
const path_key = @import("path_key.zig");
const node_codec = @import("node_codec.zig");
const trie = @import("trie.zig");

/// Minimum deduplicated mutation count before fanning out across up to 16 root
/// nibble subtrees in parallel.
pub const PARALLEL_ROOT_THRESHOLD: usize = 32;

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
    exec.runBatchStage(.storage_trie, tasks);
    for (batches) |b| {
        if (b.err) |e| return e;
    }
}

const StagedWrite = struct {
    nibbles: path_key.Nibbles,
    rlp: ?[]const u8,
};

/// Per-worker lock-free overlay over a thread-safe read-only base `trie.Store`.
/// All writes live inside the worker's own `ArenaAllocator` and are replayed
/// into the parent `Store` sequentially after `exec.runBatch` joins.
const SubtreeScratchStore = struct {
    arena: std.mem.Allocator,
    base: trie.Store,
    writes: std.ArrayListUnmanaged(StagedWrite) = .empty,
    index: std.StringHashMapUnmanaged(usize) = .empty,

    const vtable = trie.Store.VTable{ .get = getVTable, .put = putVTable };

    fn store(self: *SubtreeScratchStore) trie.Store {
        return .{ .ptr = @ptrCast(self), .vtable = &vtable };
    }

    fn getVTable(
        ptr: *anyopaque,
        nibbles: []const u8,
        out: *std.ArrayList(u8),
        allocator: std.mem.Allocator,
    ) anyerror!bool {
        const self: *const SubtreeScratchStore = @ptrCast(@alignCast(ptr));
        if (self.index.get(nibbles)) |idx| {
            out.clearRetainingCapacity();
            if (self.writes.items[idx].rlp) |bytes| {
                try out.appendSlice(allocator, bytes);
                return true;
            }
            return false;
        }
        return self.base.get(nibbles, out, allocator);
    }

    fn putVTable(ptr: *anyopaque, nibbles: []const u8, rlp: ?[]const u8) anyerror!void {
        const self: *SubtreeScratchStore = @ptrCast(@alignCast(ptr));
        const dup_rlp: ?[]const u8 = if (rlp) |b| try self.arena.dupe(u8, b) else null;
        if (self.index.get(nibbles)) |idx| {
            self.writes.items[idx].rlp = dup_rlp;
            return;
        }
        const idx = self.writes.items.len;
        const nib = path_key.Nibbles.fromSlice(nibbles);
        const key_dup = try self.arena.dupe(u8, nibbles);
        try self.writes.append(self.arena, .{ .nibbles = nib, .rlp = dup_rlp });
        try self.index.put(self.arena, key_dup, idx);
    }
};

const RootSubtreeJob = struct {
    parent_alloc: std.mem.Allocator,
    base_store: trie.Store,
    nibble: u8,
    child_ref: node_codec.ChildRef,
    batch: []const trie.SortedEntry,
    arena_state: std.heap.ArenaAllocator = undefined,
    arena_initialized: bool = false,
    scratch: SubtreeScratchStore = undefined,
    result_ref: node_codec.ChildRef = .empty,
    err: ?anyerror = null,

    fn deinit(self: *RootSubtreeJob) void {
        if (self.arena_initialized) self.arena_state.deinit();
    }

    fn run(raw: *anyopaque) void {
        const self: *RootSubtreeJob = @ptrCast(@alignCast(raw));
        self.arena_state = std.heap.ArenaAllocator.init(self.parent_alloc);
        self.arena_initialized = true;
        const arena = self.arena_state.allocator();
        self.scratch = .{ .arena = arena, .base = self.base_store };

        var path = path_key.Nibbles{};
        path = path.appendOne(self.nibble);
        const res = trie.updateSubtreeBatch(
            arena,
            self.scratch.store(),
            path,
            1,
            self.child_ref,
            self.batch,
        ) catch |e| {
            self.err = e;
            return;
        };
        self.result_ref = res.ref;
    }
};

/// Applies `mutations` across up to 16 top-level root branches concurrently via
/// `exec.runBatch` when `mutations.len >= PARALLEL_ROOT_THRESHOLD`, `exec` has
/// parallelism > 1, and the root is empty or already a branch node.
/// Caller guarantees `store.get` is safe for concurrent read-only calls.
pub fn applyMutationsParallel(
    allocator: std.mem.Allocator,
    exec: executor_mod.Executor,
    store: trie.Store,
    mutations: []const trie.Mutation,
) ![32]u8 {
    return applyMutationsParallelStage(allocator, exec, .account_trie, store, mutations);
}

/// `applyMutationsParallel` with its fork-join attributed to `stage`.
pub fn applyMutationsParallelStage(
    allocator: std.mem.Allocator,
    exec: executor_mod.Executor,
    stage: executor_mod.Stage,
    store: trie.Store,
    mutations: []const trie.Mutation,
) ![32]u8 {
    if (exec.parallelism() <= 1 or mutations.len < PARALLEL_ROOT_THRESHOLD) {
        return trie.applyMutations(allocator, store, mutations);
    }

    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var root_buf = std.ArrayList(u8){};
    const cur_root: ?[]const u8 = if (try store.get(&.{}, &root_buf, arena)) root_buf.items else null;
    var children = [_]node_codec.ChildRef{.empty} ** 16;
    if (cur_root) |rlp| {
        const decoded = try node_codec.decodeNode(arena, rlp);
        switch (decoded) {
            .branch => |b| children = b.children,
            .leaf, .extension => return trie.applyMutations(allocator, store, mutations),
        }
    }

    const entries = try trie.prepareEntries(arena, mutations);
    var jobs: [16]RootSubtreeJob = undefined;
    var tasks: [16]executor_mod.Task = undefined;
    var job_count: usize = 0;
    defer for (jobs[0..job_count]) |*j| j.deinit();

    var idx: usize = 0;
    while (idx < entries.len) {
        const nib = entries[idx].nibbles[0];
        var end = idx + 1;
        while (end < entries.len and entries[end].nibbles[0] == nib) : (end += 1) {}
        jobs[job_count] = .{
            .parent_alloc = allocator,
            .base_store = store,
            .nibble = nib,
            .child_ref = children[nib],
            .batch = entries[idx..end],
        };
        tasks[job_count] = .{ .ctx = @ptrCast(&jobs[job_count]), .run = RootSubtreeJob.run };
        job_count += 1;
        idx = end;
    }

    if (job_count <= 1) return trie.applyMutations(allocator, store, mutations);

    exec.runBatchStage(stage, tasks[0..job_count]);

    for (jobs[0..job_count]) |*j| {
        if (j.err) |e| return e;
        for (j.scratch.writes.items) |w| {
            try store.put(w.nibbles.slice(), w.rlp);
        }
        children[j.nibble] = j.result_ref;
    }
    return trie.finalizeRootBranch(arena, store, &children);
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

const FakeParallelExecutor = struct {
    const vtable = executor_mod.Executor.VTable{
        .runBatch = runBatch,
        .spawnAdvisory = spawnAdvisory,
        .drain = drain,
        .parallelism = parallelism,
    };

    fn executor() executor_mod.Executor {
        return .{ .ptr = undefined, .vtable = &vtable };
    }

    fn runBatch(_: *anyopaque, tasks: []const executor_mod.Task) void {
        for (tasks) |t| t.run(t.ctx);
    }

    fn spawnAdvisory(_: *anyopaque, _: executor_mod.Task) bool {
        return false;
    }

    fn drain(_: *anyopaque) void {}
    fn parallelism(_: *anyopaque) u32 {
        return 16;
    }
};

test "PathTrie incremental batch and 16-way parallel root match fresh rebuild across 150 rounds" {
    const allocator = std.testing.allocator;
    var batch_store = MemPathStore.init(allocator);
    defer batch_store.deinit();
    var par_store = MemPathStore.init(allocator);
    defer par_store.deinit();
    var single_store = MemPathStore.init(allocator);
    defer single_store.deinit();

    var prng = std.Random.DefaultPrng.init(0xcafebabe);
    const rand = prng.random();
    var keys: [96][32]u8 = undefined;
    for (&keys, 0..) |*k, i| {
        var pre: [4]u8 = undefined;
        std.mem.writeInt(u32, &pre, @intCast(i), .big);
        std.crypto.hash.sha3.Keccak256.hash(&pre, k, .{});
        if (i < 16) {
            k[0] = 0xAA;
            k[1] = @intCast(i / 4);
        }
    }

    var arena_vals = std.heap.ArenaAllocator.init(allocator);
    defer arena_vals.deinit();
    const va = arena_vals.allocator();

    for (0..150) |round| {
        const count = if (round % 3 == 0) 40 else (1 + rand.uintLessThan(usize, 24));
        const batch = try va.alloc(trie.Mutation, count);
        for (batch) |*m| {
            const idx = rand.uintLessThan(usize, keys.len);
            if (rand.uintLessThan(u8, 3) == 0) {
                m.* = .{ .key_hash = keys[idx], .value = null };
            } else {
                const len = 1 + rand.uintLessThan(usize, 48);
                const val = try va.alloc(u8, len);
                rand.bytes(val);
                m.* = .{ .key_hash = keys[idx], .value = val };
            }
        }
        const batch_root = try trie.applyMutations(allocator, batch_store.store(), batch);
        const par_root = try applyMutationsParallel(allocator, FakeParallelExecutor.executor(), par_store.store(), batch);
        var single_root = node_codec.empty_trie_root;
        for (batch) |m| {
            single_root = try trie.applyMutations(allocator, single_store.store(), &.{m});
        }
        try std.testing.expectEqualSlices(u8, &single_root, &batch_root);
        try std.testing.expectEqualSlices(u8, &single_root, &par_root);
        try std.testing.expectEqual(single_store.map.count(), batch_store.map.count());
        try std.testing.expectEqual(single_store.map.count(), par_store.map.count());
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
