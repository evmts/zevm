//! snap/1 server: answers the four snap requests from the node's state.
//!
//! A full node (`rt.full != null`) answers straight from its on-disk `FlatDb`
//! (`snap_flat_serve.zig`) and never builds a snapshot. Otherwise zevm keeps
//! state flat and address-keyed, so the server materializes a hashed snapshot
//! (`snap_state.build`) of the head state the first time a root is requested
//! and keeps the most recent few. Roots it cannot reproduce get an empty
//! reply, which the snap spec defines as "state not available" and which
//! tells a syncing client to pick a newer pivot.
const std = @import("std");
const portable_atomic = @import("../portable_atomic.zig");
const snap_messages = @import("snap_messages.zig");
const snap_store = @import("snap_store.zig");
const snap_state = @import("snap_state.zig");
const snap_trie = @import("snap_trie.zig");
const snap_reply = @import("snap_reply.zig");
const snap_flat_serve = @import("snap_flat_serve.zig");
const runtime_mod = @import("../node/runtime.zig");
const log = @import("../log.zig");

pub const max_snapshots: usize = 4;

const Snapshot = struct {
    root: [32]u8,
    store: snap_store.Store,
    last_used: u64,
};

pub const Server = struct {
    allocator: std.mem.Allocator,
    /// Serializes snap serving and guards `snapshots`.
    mutex: std.Thread.Mutex = .{},
    snapshots: std.ArrayListUnmanaged(Snapshot) = .empty,
    clock: u64 = 0,
    snapshots_built: u64 = 0,
    requests_served: portable_atomic.Value(u64) = portable_atomic.Value(u64).init(0),

    pub fn init(allocator: std.mem.Allocator) Server {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *Server) void {
        for (self.snapshots.items) |*snapshot| snapshot.store.deinit(self.allocator);
        self.snapshots.deinit(self.allocator);
    }

    /// Decodes a snap request and returns the encoded reply (caller frees).
    /// `runtime_busy` is set while the runtime lock is held by a thread that
    /// itself waits for a peer reply; the server then answers "unavailable"
    /// instead of blocking on the lock.
    pub fn handle(
        self: *Server,
        rt: *runtime_mod.NodeRuntime,
        code: snap_messages.MessageCode,
        data: []const u8,
        runtime_busy: *const std.atomic.Value(bool),
    ) ![]u8 {
        self.mutex.lock();
        defer self.mutex.unlock();
        _ = self.requests_served.fetchAdd(1, .seq_cst);
        const allocator = self.allocator;
        if (snap_flat_serve.sourceOf(rt)) |source| {
            // The flat columns are only stable under the runtime lock.
            const locked = lockRuntime(rt, runtime_busy);
            defer if (locked) rt.runtime_mutex.unlock();
            return snap_flat_serve.handle(allocator, if (locked) source else null, code, data);
        }
        switch (code) {
            .get_account_range => {
                const req = try snap_messages.GetAccountRange.decode(data);
                return snap_reply.accountRange(allocator, self.snapshotFor(rt, req.root, runtime_busy), req);
            },
            .get_storage_ranges => {
                var req = try snap_messages.GetStorageRanges.decode(allocator, data);
                defer req.deinit(allocator);
                return snap_reply.storageRanges(allocator, self.snapshotFor(rt, req.root, runtime_busy), req);
            },
            .get_byte_codes => {
                var req = try snap_messages.GetByteCodes.decode(allocator, data);
                defer req.deinit(allocator);
                self.anySnapshot(rt, runtime_busy);
                var stores: [max_snapshots]*const snap_store.Store = undefined;
                for (self.snapshots.items, 0..) |*snapshot, index| stores[index] = &snapshot.store;
                return snap_reply.byteCodes(allocator, stores[0..self.snapshots.items.len], req);
            },
            .get_trie_nodes => {
                var req = try snap_messages.GetTrieNodes.decode(allocator, data);
                defer req.deinit(allocator);
                return snap_reply.trieNodes(allocator, self.snapshotFor(rt, req.root, runtime_busy), req);
            },
            else => return error.NotASnapRequest,
        }
    }

    fn cached(self: *Server, root: [32]u8) ?*snap_store.Store {
        for (self.snapshots.items) |*snapshot| {
            if (!std.mem.eql(u8, &snapshot.root, &root)) continue;
            self.clock += 1;
            snapshot.last_used = self.clock;
            return &snapshot.store;
        }
        return null;
    }

    /// The snapshot whose state root is `root`, or null when unavailable.
    fn snapshotFor(
        self: *Server,
        rt: *runtime_mod.NodeRuntime,
        root: [32]u8,
        runtime_busy: *const std.atomic.Value(bool),
    ) ?*const snap_store.Store {
        if (self.cached(root)) |store| return store;
        const built = self.buildHead(rt, runtime_busy) catch |err| {
            log.debug(.p2p, "snap_snapshot_failed error={s}", .{@errorName(err)});
            return null;
        } orelse return null;
        return if (std.mem.eql(u8, &built.root, &root)) &built.store else null;
    }

    /// Bytecode is root-independent: make sure the head snapshot exists.
    fn anySnapshot(self: *Server, rt: *runtime_mod.NodeRuntime, runtime_busy: *const std.atomic.Value(bool)) void {
        _ = self.buildHead(rt, runtime_busy) catch |err| {
            log.debug(.p2p, "snap_snapshot_failed error={s}", .{@errorName(err)});
        };
    }

    /// Snapshots the head state unless it is already cached.
    fn buildHead(self: *Server, rt: *runtime_mod.NodeRuntime, runtime_busy: *const std.atomic.Value(bool)) !?*Snapshot {
        if (!lockRuntime(rt, runtime_busy)) return null;
        defer rt.runtime_mutex.unlock();
        const head = (try rt.blockchain.getBlockByNumber(rt.head_block_number)) orelse return null;
        const head_root = head.header.state_root;
        for (self.snapshots.items) |*snapshot| {
            if (std.mem.eql(u8, &snapshot.root, &head_root)) return snapshot;
        }
        var store = try snap_state.build(self.allocator, &rt.state);
        errdefer store.deinit(self.allocator);
        const root = try store.stateRoot(self.allocator);
        if (!std.mem.eql(u8, &root, &head_root)) {
            // Never serve data that would not verify against the header.
            log.warn(.p2p, "snap_snapshot_root_mismatch head={}", .{rt.head_block_number});
            store.deinit(self.allocator);
            return null;
        }
        if (self.snapshots.items.len >= max_snapshots) self.evictOldest();
        self.clock += 1;
        try self.snapshots.append(self.allocator, .{ .root = root, .store = store, .last_used = self.clock });
        self.snapshots_built += 1;
        return &self.snapshots.items[self.snapshots.items.len - 1];
    }

    fn evictOldest(self: *Server) void {
        var oldest: usize = 0;
        for (self.snapshots.items, 0..) |snapshot, index| {
            if (snapshot.last_used < self.snapshots.items[oldest].last_used) oldest = index;
        }
        var evicted = self.snapshots.swapRemove(oldest);
        evicted.store.deinit(self.allocator);
    }
};

/// Takes the runtime lock; false when its holder is waiting on a peer reply.
fn lockRuntime(rt: *runtime_mod.NodeRuntime, runtime_busy: *const std.atomic.Value(bool)) bool {
    while (!rt.runtime_mutex.tryLock()) {
        if (runtime_busy.load(.seq_cst)) return false;
        std.Thread.sleep(100 * std.time.ns_per_us);
    }
    return true;
}
