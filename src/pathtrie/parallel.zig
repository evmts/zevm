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
    /// Called sequentially on the submitting thread after all workers have
    /// joined, before replaying a split contract's subtree writes. The store
    /// must retain read-after-write behavior for root collapse.
    before_merge: ?*const fn (*anyopaque, usize) anyerror!void = null,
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

/// Optional read-only prefetch hook run only by workers after every storage-trie
/// work item has been claimed, cancelling immediately once all storage-trie
/// tasks finish (`remaining_work.load(.acquire) == 0`).
pub const IdlePrefetch = struct {
    ctx: *anyopaque,
    count: usize,
    run_item: *const fn (
        ctx: *anyopaque,
        index: usize,
        scratch: *std.ArrayList(u8),
        allocator: std.mem.Allocator,
        remaining_work: *const std.atomic.Value(usize),
    ) void,
};

const WorkKind = enum { whole, subtree };

const WorkItem = struct {
    kind: WorkKind,
    idx: usize,
    weight: usize,

    fn greaterWeight(_: void, a: WorkItem, b: WorkItem) bool {
        if (a.weight != b.weight) return a.weight > b.weight;
        if (a.kind != b.kind) return @intFromEnum(a.kind) < @intFromEnum(b.kind);
        return a.idx < b.idx;
    }
};

const SplitContract = struct {
    batch_idx: usize,
    children: [16]node_codec.ChildRef,
    first_job: usize,
    job_count: usize,
};

const WorkCoordinator = struct {
    allocator: std.mem.Allocator,
    work: []const WorkItem,
    whole_jobs: []JobCtx,
    subtree_jobs: []RootSubtreeJob,
    next_work: std.atomic.Value(usize),
    remaining_work: std.atomic.Value(usize),
    prefetch: ?IdlePrefetch,
    next_prefetch: std.atomic.Value(usize),

    fn runWorker(raw: *anyopaque) void {
        const self: *WorkCoordinator = @ptrCast(@alignCast(raw));
        while (true) {
            const wi = self.next_work.fetchAdd(1, .monotonic);
            if (wi >= self.work.len) break;
            const item = self.work[wi];
            switch (item.kind) {
                .whole => JobCtx.run(@ptrCast(&self.whole_jobs[item.idx])),
                .subtree => RootSubtreeJob.run(@ptrCast(&self.subtree_jobs[item.idx])),
            }
            _ = self.remaining_work.fetchSub(1, .release);
        }
        if (self.prefetch) |pf| {
            if (self.remaining_work.load(.acquire) > 0) {
                var pf_buf = std.ArrayList(u8){};
                defer pf_buf.deinit(self.allocator);
                while (self.remaining_work.load(.acquire) > 0) {
                    const pi = self.next_prefetch.fetchAdd(1, .monotonic);
                    if (pi >= pf.count) break;
                    pf.run_item(pf.ctx, pi, &pf_buf, self.allocator, &self.remaining_work);
                }
            }
        }
    }
};

/// Updates every dirty contract's storage trie in parallel via `exec.runBatch`,
/// automatically splitting heavy contracts (`>= PARALLEL_ROOT_THRESHOLD` unique
/// slots across `> 1` root nibbles) into up to 16 top-level nibble subtrees
/// scheduled largest-first (LPT) in one flattened work-stealing batch.
pub fn updateStorageTries(
    allocator: std.mem.Allocator,
    exec: executor_mod.Executor,
    batches: []StorageBatch,
) !void {
    return updateStorageTriesWithPrefetch(allocator, exec, batches, null);
}

/// Same as `updateStorageTries`, additionally letting workers that finish their
/// storage-trie tasks early execute cancellable read-only `prefetch` items while
/// remaining storage-trie stragglers complete.
pub fn updateStorageTriesWithPrefetch(
    allocator: std.mem.Allocator,
    exec: executor_mod.Executor,
    batches: []StorageBatch,
    prefetch: ?IdlePrefetch,
) !void {
    if (batches.len == 0) return;

    if (exec.parallelism() <= 1) {
        for (batches) |*b| {
            b.result_root = trie.applyMutations(allocator, b.store, b.mutations) catch |e| {
                b.err = e;
                return e;
            };
        }
        return;
    }
    const has_prefetch = if (prefetch) |pf| pf.count > 0 else false;
    if (!has_prefetch and canUseSmallFastPath(batches)) return runSmallWholeBatches(allocator, exec, batches);

    var plan_arena_state = std.heap.ArenaAllocator.init(allocator);
    defer plan_arena_state.deinit();
    const plan_arena = plan_arena_state.allocator();

    var whole_jobs = std.ArrayListUnmanaged(JobCtx).empty;
    var split_contracts = std.ArrayListUnmanaged(SplitContract).empty;
    var subtree_jobs = std.ArrayListUnmanaged(RootSubtreeJob).empty;
    defer for (subtree_jobs.items) |*j| j.deinit();
    var work = std.ArrayListUnmanaged(WorkItem).empty;
    try work.ensureTotalCapacity(plan_arena, batches.len);

    var root_buf = std.ArrayList(u8){};
    for (batches, 0..) |*b, batch_idx| {
        if (try trySplitContract(
            allocator,
            plan_arena,
            b,
            batch_idx,
            &root_buf,
            &subtree_jobs,
            &work,
            &split_contracts,
        )) continue;
        const job_idx = whole_jobs.items.len;
        try whole_jobs.append(plan_arena, .{ .allocator = allocator, .batch = b });
        try work.append(plan_arena, .{ .kind = .whole, .idx = job_idx, .weight = b.mutations.len });
    }

    if (work.items.len > 1) std.mem.sortUnstable(WorkItem, work.items, {}, WorkItem.greaterWeight);
    const max_par: usize = @intCast(exec.parallelism());
    const worker_count = if (has_prefetch) max_par else @min(max_par, work.items.len);

    var coord = WorkCoordinator{
        .allocator = allocator,
        .work = work.items,
        .whole_jobs = whole_jobs.items,
        .subtree_jobs = subtree_jobs.items,
        .next_work = std.atomic.Value(usize).init(0),
        .remaining_work = std.atomic.Value(usize).init(work.items.len),
        .prefetch = if (has_prefetch) prefetch else null,
        .next_prefetch = std.atomic.Value(usize).init(0),
    };
    const tasks = try plan_arena.alloc(executor_mod.Task, worker_count);
    for (tasks) |*t| t.* = .{ .ctx = @ptrCast(&coord), .run = WorkCoordinator.runWorker };
    exec.runBatch(tasks);

    return finishSplitContracts(plan_arena, batches, split_contracts.items, subtree_jobs.items);
}

fn trySplitContract(
    allocator: std.mem.Allocator,
    plan_arena: std.mem.Allocator,
    b: *StorageBatch,
    batch_idx: usize,
    root_buf: *std.ArrayList(u8),
    subtree_jobs: *std.ArrayListUnmanaged(RootSubtreeJob),
    work: *std.ArrayListUnmanaged(WorkItem),
    split_contracts: *std.ArrayListUnmanaged(SplitContract),
) !bool {
    if (b.mutations.len < PARALLEL_ROOT_THRESHOLD) return false;
    root_buf.clearRetainingCapacity();
    const has_root = b.store.get(&.{}, root_buf, plan_arena) catch |e| {
        b.err = e;
        return e;
    };
    var children = [_]node_codec.ChildRef{.empty} ** 16;
    if (has_root) {
        const peeked = node_codec.peekNode(root_buf.items) catch |e| {
            b.err = e;
            return e;
        };
        switch (peeked) {
            .branch => |br| node_codec.decodeBranchChildrenBody(br.body, &children) catch |e| {
                b.err = e;
                return e;
            },
            .leaf, .extension => return false,
        }
    }
    const entries = try trie.prepareCompactEntries(plan_arena, allocator, b.mutations);
    if (entries.len < PARALLEL_ROOT_THRESHOLD) return false;
    var nibble_groups: usize = 0;
    var scan: usize = 0;
    while (scan < entries.len) : (nibble_groups += 1) {
        scan = nextTopNibbleEnd(entries, scan);
    }
    if (nibble_groups <= 1) return false;

    const first_job = subtree_jobs.items.len;
    try subtree_jobs.ensureUnusedCapacity(plan_arena, nibble_groups);
    try work.ensureUnusedCapacity(plan_arena, nibble_groups);
    var idx: usize = 0;
    while (idx < entries.len) {
        const nib = path_key.nibbleAt(&entries[idx].key_hash, 0);
        const end = nextTopNibbleEnd(entries, idx);
        const job_idx = subtree_jobs.items.len;
        subtree_jobs.appendAssumeCapacity(.{
            .parent_alloc = allocator,
            .base_store = b.store,
            .nibble = nib,
            .child_ref = children[nib],
            .batch = entries[idx..end],
        });
        work.appendAssumeCapacity(.{ .kind = .subtree, .idx = job_idx, .weight = end - idx });
        idx = end;
    }
    try split_contracts.append(plan_arena, .{
        .batch_idx = batch_idx,
        .children = children,
        .first_job = first_job,
        .job_count = nibble_groups,
    });
    return true;
}

fn nextTopNibbleEnd(entries: []const trie.CompactEntry, start: usize) usize {
    const nib = path_key.nibbleAt(&entries[start].key_hash, 0);
    var end = start + 1;
    while (end < entries.len and path_key.nibbleAt(&entries[end].key_hash, 0) == nib) : (end += 1) {}
    return end;
}

fn finishSplitContracts(
    plan_arena: std.mem.Allocator,
    batches: []StorageBatch,
    split_contracts: []SplitContract,
    subtree_jobs: []RootSubtreeJob,
) !void {
    for (split_contracts) |sc| {
        for (subtree_jobs[sc.first_job .. sc.first_job + sc.job_count]) |*j| {
            if (j.err) |e| {
                batches[sc.batch_idx].err = e;
                break;
            }
        }
    }
    for (batches) |b| if (b.err) |e| return e;

    for (split_contracts) |*sc| {
        const b = &batches[sc.batch_idx];
        if (b.before_merge) |begin| {
            var count: usize = 0;
            for (subtree_jobs[sc.first_job .. sc.first_job + sc.job_count]) |*j| count += j.scratch.writes.items.len;
            try begin(b.store.ptr, count);
        }
        for (subtree_jobs[sc.first_job .. sc.first_job + sc.job_count]) |*j| {
            for (j.scratch.writes.items) |w| try b.store.put(w.nibbles, w.rlp);
            sc.children[j.nibble] = j.result_ref;
        }
        b.result_root = try trie.finalizeRootBranch(plan_arena, b.store, &sc.children);
    }
}

fn canUseSmallFastPath(batches: []const StorageBatch) bool {
    if (batches.len > 16) return false;
    for (batches) |b| if (b.mutations.len >= PARALLEL_ROOT_THRESHOLD) return false;
    return true;
}

fn runSmallWholeBatches(
    allocator: std.mem.Allocator,
    exec: executor_mod.Executor,
    batches: []StorageBatch,
) !void {
    var whole_jobs: [16]JobCtx = undefined;
    var work: [16]WorkItem = undefined;
    for (batches, 0..) |*b, i| {
        whole_jobs[i] = .{ .allocator = allocator, .batch = b };
        work[i] = .{ .kind = .whole, .idx = i, .weight = b.mutations.len };
    }
    const work_slice = work[0..batches.len];
    if (work_slice.len > 1) {
        std.mem.sortUnstable(WorkItem, work_slice, {}, WorkItem.greaterWeight);
    }
    const max_par: usize = @intCast(exec.parallelism());
    const worker_count = @min(max_par, work_slice.len);
    var coord = WorkCoordinator{
        .allocator = allocator,
        .work = work_slice,
        .whole_jobs = whole_jobs[0..batches.len],
        .subtree_jobs = &.{},
        .next_work = std.atomic.Value(usize).init(0),
        .remaining_work = std.atomic.Value(usize).init(work_slice.len),
        .prefetch = null,
        .next_prefetch = std.atomic.Value(usize).init(0),
    };
    var tasks: [16]executor_mod.Task = undefined;
    for (tasks[0..worker_count]) |*t| {
        t.* = .{ .ctx = @ptrCast(&coord), .run = WorkCoordinator.runWorker };
    }
    exec.runBatch(tasks[0..worker_count]);
    for (batches) |b| {
        if (b.err) |e| return e;
    }
}

const StagedWrite = struct {
    nibbles: []const u8,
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
        if (self.writes.items.len > 0) {
            if (self.index.get(nibbles)) |idx| {
                out.clearRetainingCapacity();
                if (self.writes.items[idx].rlp) |bytes| {
                    try out.appendSlice(allocator, bytes);
                    return true;
                }
                return false;
            }
        }
        return self.base.get(nibbles, out, allocator);
    }

    fn putVTable(ptr: *anyopaque, nibbles: []const u8, rlp: ?[]const u8) anyerror!void {
        const self: *SubtreeScratchStore = @ptrCast(@alignCast(ptr));
        const dup_rlp: ?[]const u8 = if (rlp) |b| try self.arena.dupe(u8, b) else null;
        if (self.writes.items.len > 0) {
            if (self.index.get(nibbles)) |idx| {
                self.writes.items[idx].rlp = dup_rlp;
                return;
            }
        }
        const idx = self.writes.items.len;
        const key_dup = try self.arena.dupe(u8, nibbles);
        try self.writes.append(self.arena, .{ .nibbles = key_dup, .rlp = dup_rlp });
        try self.index.put(self.arena, key_dup, idx);
    }
};

const RootSubtreeJob = struct {
    parent_alloc: std.mem.Allocator,
    base_store: trie.Store,
    nibble: u8,
    child_ref: node_codec.ChildRef,
    batch: []const trie.CompactEntry,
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
        const est: usize = @min(self.batch.len * 2 + 4, 512);
        self.scratch.writes.ensureTotalCapacity(arena, est) catch |e| {
            self.err = e;
            return;
        };
        self.scratch.index.ensureTotalCapacity(arena, @intCast(est)) catch |e| {
            self.err = e;
            return;
        };

        const res = trie.updateSubtreeCompact(
            arena,
            self.scratch.store(),
            self.nibble,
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
    if (exec.parallelism() <= 1 or mutations.len < PARALLEL_ROOT_THRESHOLD) {
        return trie.applyMutations(allocator, store, mutations);
    }

    var root_buf = std.ArrayList(u8){};
    defer root_buf.deinit(allocator);
    const has_root = try store.get(&.{}, &root_buf, allocator);
    var children = [_]node_codec.ChildRef{.empty} ** 16;
    if (has_root) {
        switch (try node_codec.peekNode(root_buf.items)) {
            .branch => |br| try node_codec.decodeBranchChildrenBody(br.body, &children),
            .leaf, .extension => return trie.applyMutations(allocator, store, mutations),
        }
    }

    const entries = try trie.prepareCompactEntries(allocator, allocator, mutations);
    defer allocator.free(entries.ptr[0..mutations.len]);
    if (entries.len < PARALLEL_ROOT_THRESHOLD) return trie.applyMutations(allocator, store, mutations);
    var jobs: [16]RootSubtreeJob = undefined;
    var tasks: [16]executor_mod.Task = undefined;
    var job_count: usize = 0;
    defer for (jobs[0..job_count]) |*j| j.deinit();

    var idx: usize = 0;
    while (idx < entries.len) {
        const nib = path_key.nibbleAt(&entries[idx].key_hash, 0);
        const end = nextTopNibbleEnd(entries, idx);
        jobs[job_count] = .{
            .parent_alloc = allocator,
            .base_store = store,
            .nibble = nib,
            .child_ref = children[nib],
            .batch = entries[idx..end],
        };
        job_count += 1;
        idx = end;
    }
    if (job_count <= 1) return trie.applyMutations(allocator, store, mutations);

    var order: [16]usize = undefined;
    for (0..job_count) |i| order[i] = i;
    const SortCtx = struct {
        jobs: []const RootSubtreeJob,
        fn lessThan(ctx: @This(), a: usize, b: usize) bool {
            if (ctx.jobs[a].batch.len != ctx.jobs[b].batch.len) return ctx.jobs[a].batch.len > ctx.jobs[b].batch.len;
            return a < b;
        }
    };
    std.mem.sortUnstable(usize, order[0..job_count], SortCtx{ .jobs = jobs[0..job_count] }, SortCtx.lessThan);
    for (order[0..job_count], 0..) |ji, ti| tasks[ti] = .{ .ctx = @ptrCast(&jobs[ji]), .run = RootSubtreeJob.run };
    exec.runBatch(tasks[0..job_count]);

    for (jobs[0..job_count]) |*j| {
        if (j.err) |e| return e;
        for (j.scratch.writes.items) |w| try store.put(w.nibbles, w.rlp);
        children[j.nibble] = j.result_ref;
    }
    return trie.finalizeRootBranch(allocator, store, &children);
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

test "updateStorageTries splits heavy multi-contract batches identically to sequential applyMutations" {
    const allocator = std.testing.allocator;
    const n_contracts = 6;
    var par_stores: [n_contracts]MemPathStore = undefined;
    var seq_stores: [n_contracts]MemPathStore = undefined;
    for (0..n_contracts) |c| {
        par_stores[c] = MemPathStore.init(allocator);
        seq_stores[c] = MemPathStore.init(allocator);
    }
    defer for (0..n_contracts) |c| {
        par_stores[c].deinit();
        seq_stores[c].deinit();
    };

    var prng = std.Random.DefaultPrng.init(0x51a7e001);
    const rand = prng.random();
    var arena_vals = std.heap.ArenaAllocator.init(allocator);
    defer arena_vals.deinit();
    const va = arena_vals.allocator();

    // Skewed workload: contract 0 gets 128 mutations, contract 1 gets 64, others get 1..6.
    const counts = [n_contracts]usize{ 128, 64, 6, 4, 2, 1 };
    var keys: [n_contracts][128][32]u8 = undefined;
    for (0..n_contracts) |c| {
        for (0..counts[c]) |i| {
            var seed: [8]u8 = undefined;
            std.mem.writeInt(u32, seed[0..4], @intCast(c), .big);
            std.mem.writeInt(u32, seed[4..8], @intCast(i), .big);
            std.crypto.hash.sha3.Keccak256.hash(&seed, &keys[c][i], .{});
        }
    }

    for (0..12) |round| {
        var batches: [n_contracts]StorageBatch = undefined;
        for (0..n_contracts) |c| {
            const m_slice = try va.alloc(trie.Mutation, counts[c]);
            for (m_slice, 0..) |*m, i| {
                const key_idx = if (i % 7 == 0 and i > 0) i - 1 else i;
                if (round >= 6 and rand.uintLessThan(u8, 3) == 0) {
                    m.* = .{ .key_hash = keys[c][key_idx], .value = null };
                } else {
                    const vlen = 1 + rand.uintLessThan(usize, 32);
                    const val = try va.alloc(u8, vlen);
                    rand.bytes(val);
                    m.* = .{ .key_hash = keys[c][key_idx], .value = val };
                }
            }
            var ah = [_]u8{0} ** 32;
            ah[0] = @intCast(c + 1);
            batches[c] = .{
                .account_hash = ah,
                .store = par_stores[c].store(),
                .mutations = m_slice,
            };
        }

        try updateStorageTries(allocator, FakeParallelExecutor.executor(), &batches);

        for (0..n_contracts) |c| {
            const seq_root = try trie.applyMutations(allocator, seq_stores[c].store(), batches[c].mutations);
            try std.testing.expectEqualSlices(u8, &seq_root, &batches[c].result_root);
            try std.testing.expectEqual(seq_stores[c].map.count(), par_stores[c].map.count());
            var it = seq_stores[c].map.iterator();
            while (it.next()) |e| {
                const par_val = par_stores[c].map.get(e.key_ptr.*) orelse return error.MissingNode;
                try std.testing.expectEqualSlices(u8, e.value_ptr.*, par_val);
            }
        }
    }
}
