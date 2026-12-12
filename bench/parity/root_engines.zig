//! Every independent state-root path in ZEVM behind one `apply`/`root` seam:
//!
//! - `sm_rebuild`: `block_builder.computeStateRootWithCaches` full rebuild over
//!   a `StateManager` (reference).
//! - `sm_caches`: the same entry point with `AccountTrieCache` +
//!   `StorageTrieCache` (incremental, observer-driven).
//! - `incremental_trie`: `incremental_trie.IncrementalSecureTrie` account and
//!   storage tries fed from the op stream.
//! - `pathtrie`: `pathtrie.applyMutations` over `MemPathStore`s fed from the
//!   op stream.
//! - `fullnode_memkv` / `fullnode_lsm`: `fullnode.FullNode.commitBlock`
//!   (FlatDb layers + parallel PathTrie) over `MemKv` / native LSM.
const std = @import("std");
const harness = @import("harness");
const primitives = @import("primitives");
const state_manager = @import("state-manager");
const zevm = @import("zevm");
const model_mod = @import("root_model.zig");

pub const Kind = enum { sm_rebuild, sm_caches, incremental_trie, pathtrie, fullnode_memkv, fullnode_lsm };

pub const Engine = union(Kind) {
    sm_rebuild: *SmEngine,
    sm_caches: *SmEngine,
    incremental_trie: *IstEngine,
    pathtrie: *PathEngine,
    fullnode_memkv: *FullNodeEngine,
    fullnode_lsm: *FullNodeEngine,

    pub fn create(allocator: std.mem.Allocator, kind: Kind) !Engine {
        return switch (kind) {
            .sm_rebuild => .{ .sm_rebuild = try SmEngine.create(allocator, false) },
            .sm_caches => .{ .sm_caches = try SmEngine.create(allocator, true) },
            .incremental_trie => .{ .incremental_trie = try IstEngine.create(allocator) },
            .pathtrie => .{ .pathtrie = try PathEngine.create(allocator) },
            .fullnode_memkv => .{ .fullnode_memkv = try FullNodeEngine.create(allocator, false) },
            .fullnode_lsm => .{ .fullnode_lsm = try FullNodeEngine.create(allocator, true) },
        };
    }

    pub fn destroy(self: Engine) void {
        switch (self) {
            inline else => |e| e.destroy(),
        }
    }

    pub fn apply(self: Engine, ops: model_mod.Round) !void {
        switch (self) {
            inline else => |e| try e.apply(ops),
        }
    }

    pub fn root(self: Engine) ![32]u8 {
        return switch (self) {
            inline else => |e| e.root(),
        };
    }

    /// Storage root of `address` after the last `root`, when the engine
    /// exposes per-account storage roots.
    pub fn storageRoot(self: Engine, address: primitives.Address) !?[32]u8 {
        return switch (self) {
            .sm_rebuild => |e| try zevm.block_builder.computeStorageRoot(e.allocator, &e.sm, address),
            .incremental_trie => |e| e.storageRoot(address),
            .pathtrie => |e| e.storageRoot(address),
            else => null,
        };
    }
};

fn applyToStateManager(sm: *state_manager.StateManager, ops: model_mod.Round) !void {
    for (ops) |op| switch (op) {
        .account => |acc| {
            try sm.setNonce(acc.address, acc.nonce);
            try sm.setBalance(acc.address, acc.balance);
            if (acc.code) |code| try sm.setCode(acc.address, code);
        },
        .slot => |s| try sm.setStorage(s.address, s.slot, s.value),
        .delete => |addr| try sm.deleteAccount(addr),
    };
}

pub const SmEngine = struct {
    allocator: std.mem.Allocator,
    sm: state_manager.StateManager,
    use_caches: bool,
    account_cache: zevm.account_trie_cache.AccountTrieCache,
    storage_cache: zevm.block_builder.StorageTrieCache,

    fn create(allocator: std.mem.Allocator, use_caches: bool) !*SmEngine {
        const self = try allocator.create(SmEngine);
        errdefer allocator.destroy(self);
        self.* = .{
            .allocator = allocator,
            .sm = try state_manager.StateManager.init(allocator, null),
            .use_caches = use_caches,
            .account_cache = zevm.account_trie_cache.AccountTrieCache.init(allocator),
            .storage_cache = zevm.block_builder.StorageTrieCache.init(allocator),
        };
        if (use_caches) self.sm.journaled_state.storage_cache.observer = self.storage_cache.observer();
        return self;
    }

    fn destroy(self: *SmEngine) void {
        self.sm.deinit();
        self.account_cache.deinit();
        self.storage_cache.deinit();
        self.allocator.destroy(self);
    }

    fn apply(self: *SmEngine, ops: model_mod.Round) !void {
        try applyToStateManager(&self.sm, ops);
    }

    fn root(self: *SmEngine) ![32]u8 {
        if (!self.use_caches) return zevm.block_builder.computeStateRootWithCaches(self.allocator, &self.sm, .{});
        return zevm.block_builder.computeStateRootWithCaches(self.allocator, &self.sm, .{
            .storage_trie_cache = &self.storage_cache,
            .account_trie_cache = &self.account_cache,
        });
    }
};

fn slotKey(slot: u256) [32]u8 {
    var k: [32]u8 = undefined;
    std.mem.writeInt(u256, &k, slot, .big);
    return k;
}

fn keccak(bytes: []const u8) [32]u8 {
    var h: [32]u8 = undefined;
    std.crypto.hash.sha3.Keccak256.hash(bytes, &h, .{});
    return h;
}

pub const IstEngine = struct {
    allocator: std.mem.Allocator,
    model: model_mod.Model,
    accounts: zevm.incremental_trie.IncrementalSecureTrie,
    storage: std.AutoHashMapUnmanaged(primitives.Address, *zevm.incremental_trie.IncrementalSecureTrie) = .empty,

    fn create(allocator: std.mem.Allocator) !*IstEngine {
        const self = try allocator.create(IstEngine);
        self.* = .{
            .allocator = allocator,
            .model = model_mod.Model.init(allocator),
            .accounts = zevm.incremental_trie.IncrementalSecureTrie.init(allocator),
        };
        return self;
    }

    fn dropStorage(self: *IstEngine, address: primitives.Address) void {
        if (self.storage.fetchRemove(address)) |kv| {
            kv.value.deinit();
            self.allocator.destroy(kv.value);
        }
    }

    fn destroy(self: *IstEngine) void {
        var it = self.storage.valueIterator();
        while (it.next()) |t| {
            t.*.deinit();
            self.allocator.destroy(t.*);
        }
        self.storage.deinit(self.allocator);
        self.accounts.deinit();
        self.model.deinit();
        self.allocator.destroy(self);
    }

    fn apply(self: *IstEngine, ops: model_mod.Round) !void {
        try self.model.apply(ops);
    }

    fn storageTrie(self: *IstEngine, address: primitives.Address, reset: bool) !struct {
        trie: *zevm.incremental_trie.IncrementalSecureTrie,
        fresh: bool,
    } {
        if (reset) self.dropStorage(address);
        const gop = try self.storage.getOrPut(self.allocator, address);
        if (gop.found_existing) return .{ .trie = gop.value_ptr.*, .fresh = false };
        errdefer _ = self.storage.remove(address);
        const t = try self.allocator.create(zevm.incremental_trie.IncrementalSecureTrie);
        t.* = zevm.incremental_trie.IncrementalSecureTrie.init(self.allocator);
        gop.value_ptr.* = t;
        return .{ .trie = t, .fresh = true };
    }

    fn syncStorage(
        self: *IstEngine,
        address: primitives.Address,
        acc: *const model_mod.ModelAccount,
        d: *const model_mod.Dirty,
    ) ![32]u8 {
        const st = try self.storageTrie(address, d.reset);
        var val_buf: [33]u8 = undefined;
        if (st.fresh) {
            var it = acc.slots.iterator();
            while (it.next()) |e| {
                const key = slotKey(e.key_ptr.*);
                try st.trie.put(&key, val_buf[0..model_mod.rlpUint(&val_buf, e.value_ptr.*)]);
            }
        } else {
            var it = d.slots.keyIterator();
            while (it.next()) |slot| {
                const key = slotKey(slot.*);
                const value = acc.slots.get(slot.*) orelse 0;
                if (value == 0) {
                    try st.trie.remove(&key);
                } else {
                    try st.trie.put(&key, val_buf[0..model_mod.rlpUint(&val_buf, value)]);
                }
            }
        }
        return st.trie.rootHash();
    }

    fn root(self: *IstEngine) ![32]u8 {
        for (self.model.dirty.keys(), self.model.dirty.values()) |address, *d| {
            if (self.model.accounts.getPtr(address)) |acc| {
                const storage_root = try self.syncStorage(address, acc, d);
                var buf: [110]u8 = undefined;
                const rlp = model_mod.accountRlp(&buf, acc.nonce, acc.balance, storage_root, acc.code_hash);
                try self.accounts.put(&address.bytes, rlp);
            } else {
                self.dropStorage(address);
                try self.accounts.remove(&address.bytes);
            }
        }
        self.model.clearDirty();
        return self.accounts.rootHash();
    }

    fn storageRoot(self: *IstEngine, address: primitives.Address) !?[32]u8 {
        const t = self.storage.get(address) orelse return primitives.State.EMPTY_TRIE_ROOT;
        return try t.rootHash();
    }
};

const PathStorage = struct {
    store: *zevm.pathtrie.parallel.MemPathStore,
    root: [32]u8,
};

pub const PathEngine = struct {
    allocator: std.mem.Allocator,
    model: model_mod.Model,
    accounts: zevm.pathtrie.parallel.MemPathStore,
    storage: std.AutoHashMapUnmanaged(primitives.Address, PathStorage) = .empty,
    last_root: [32]u8 = primitives.State.EMPTY_TRIE_ROOT,

    fn create(allocator: std.mem.Allocator) !*PathEngine {
        const self = try allocator.create(PathEngine);
        self.* = .{
            .allocator = allocator,
            .model = model_mod.Model.init(allocator),
            .accounts = zevm.pathtrie.parallel.MemPathStore.init(allocator),
        };
        return self;
    }

    fn dropStorage(self: *PathEngine, address: primitives.Address) void {
        if (self.storage.fetchRemove(address)) |kv| {
            kv.value.store.deinit();
            self.allocator.destroy(kv.value.store);
        }
    }

    fn destroy(self: *PathEngine) void {
        var it = self.storage.valueIterator();
        while (it.next()) |s| {
            s.store.deinit();
            self.allocator.destroy(s.store);
        }
        self.storage.deinit(self.allocator);
        self.accounts.deinit();
        self.model.deinit();
        self.allocator.destroy(self);
    }

    fn apply(self: *PathEngine, ops: model_mod.Round) !void {
        try self.model.apply(ops);
    }

    fn storageEntry(
        self: *PathEngine,
        address: primitives.Address,
        reset: bool,
    ) !struct { entry: *PathStorage, fresh: bool } {
        if (reset) self.dropStorage(address);
        const gop = try self.storage.getOrPut(self.allocator, address);
        if (gop.found_existing) return .{ .entry = gop.value_ptr, .fresh = false };
        errdefer _ = self.storage.remove(address);
        const store = try self.allocator.create(zevm.pathtrie.parallel.MemPathStore);
        store.* = zevm.pathtrie.parallel.MemPathStore.init(self.allocator);
        gop.value_ptr.* = .{ .store = store, .root = primitives.State.EMPTY_TRIE_ROOT };
        return .{ .entry = gop.value_ptr, .fresh = true };
    }

    fn syncStorage(
        self: *PathEngine,
        arena: std.mem.Allocator,
        address: primitives.Address,
        acc: *const model_mod.ModelAccount,
        d: *const model_mod.Dirty,
    ) ![32]u8 {
        const se = try self.storageEntry(address, d.reset);
        var muts: std.ArrayListUnmanaged(zevm.pathtrie.Mutation) = .empty;
        if (se.fresh) {
            var it = acc.slots.iterator();
            while (it.next()) |e| try muts.append(arena, try slotMutation(arena, e.key_ptr.*, e.value_ptr.*));
        } else {
            var it = d.slots.keyIterator();
            while (it.next()) |slot| {
                try muts.append(arena, try slotMutation(arena, slot.*, acc.slots.get(slot.*) orelse 0));
            }
        }
        if (muts.items.len > 0 or se.fresh) {
            se.entry.root = try zevm.pathtrie.applyMutations(self.allocator, se.entry.store.store(), muts.items);
        }
        return se.entry.root;
    }

    fn root(self: *PathEngine) ![32]u8 {
        var arena_state = std.heap.ArenaAllocator.init(self.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var muts: std.ArrayListUnmanaged(zevm.pathtrie.Mutation) = .empty;
        for (self.model.dirty.keys(), self.model.dirty.values()) |address, *d| {
            if (self.model.accounts.getPtr(address)) |acc| {
                const storage_root = try self.syncStorage(arena, address, acc, d);
                const buf = try arena.create([110]u8);
                const rlp = model_mod.accountRlp(buf, acc.nonce, acc.balance, storage_root, acc.code_hash);
                try muts.append(arena, .{ .key_hash = keccak(&address.bytes), .value = rlp });
            } else {
                self.dropStorage(address);
                try muts.append(arena, .{ .key_hash = keccak(&address.bytes), .value = null });
            }
        }
        self.model.clearDirty();
        if (muts.items.len > 0) {
            self.last_root = try zevm.pathtrie.applyMutations(self.allocator, self.accounts.store(), muts.items);
        }
        return self.last_root;
    }

    fn storageRoot(self: *PathEngine, address: primitives.Address) !?[32]u8 {
        const s = self.storage.get(address) orelse return primitives.State.EMPTY_TRIE_ROOT;
        return s.root;
    }
};

fn slotMutation(arena: std.mem.Allocator, slot: u256, value: u256) !zevm.pathtrie.Mutation {
    const key = slotKey(slot);
    if (value == 0) return .{ .key_hash = keccak(&key), .value = null };
    const buf = try arena.alloc(u8, 33);
    return .{ .key_hash = keccak(&key), .value = buf[0..model_mod.rlpUint(buf, value)] };
}

pub const FullNodeEngine = struct {
    allocator: std.mem.Allocator,
    exec: zevm.platform.native.executor.NativeExecutor,
    mem: zevm.platform.kv.MemKv,
    lsm: zevm.lsm.NativeFlatKv = undefined,
    use_lsm: bool,
    dir: ?[]u8 = null,
    node: zevm.fullnode.FullNode = undefined,
    sm: state_manager.StateManager,
    next_block: u64 = 0,

    fn create(allocator: std.mem.Allocator, use_lsm: bool) !*FullNodeEngine {
        const self = try allocator.create(FullNodeEngine);
        errdefer allocator.destroy(self);
        self.* = .{
            .allocator = allocator,
            .exec = undefined,
            .mem = zevm.platform.kv.MemKv.init(allocator),
            .use_lsm = use_lsm,
            .sm = try state_manager.StateManager.init(allocator, null),
        };
        errdefer self.sm.deinit();
        errdefer self.mem.deinit();
        try self.exec.init(allocator, null);
        errdefer self.exec.deinit();
        const kv = if (use_lsm) blk: {
            self.dir = try tempDir(allocator, "fullnode");
            try self.lsm.init(allocator, self.dir.?, .{ .memtable_bytes = 256 * 1024, .full_sync = false });
            break :blk self.lsm.backend();
        } else self.mem.backend();
        self.node = try zevm.fullnode.FullNode.open(allocator, kv, self.exec.executor(), .{
            .cache_bytes = 16 * 1024 * 1024,
            .max_unpersisted_layers = 2,
        });
        return self;
    }

    fn destroy(self: *FullNodeEngine) void {
        self.node.deinit();
        self.sm.deinit();
        if (self.use_lsm) self.lsm.deinit();
        self.mem.deinit();
        self.exec.deinit();
        if (self.dir) |d| {
            removeTempDir(d);
            self.allocator.free(d);
        }
        self.allocator.destroy(self);
    }

    fn apply(self: *FullNodeEngine, ops: model_mod.Round) !void {
        self.node.attachStateManager(&self.sm, self.node.head_hash);
        try applyToStateManager(&self.sm, ops);
    }

    fn root(self: *FullNodeEngine) ![32]u8 {
        const number = self.next_block;
        self.next_block += 1;
        var number_be: [8]u8 = undefined;
        std.mem.writeInt(u64, &number_be, number, .big);
        const hash = keccak(&number_be);
        return self.node.commitBlock(&self.sm, .{
            .block_number = number,
            .block_hash = hash,
            .parent_hash = self.node.head_hash,
        }, .{
            .number = number,
            .hash = hash,
            .header_rlp = "hdr",
            .body_rlp = "body",
            .receipts_bytes = "rcpt",
            .canonical = true,
        }, false);
    }
};

pub fn removeTempDir(dir: []const u8) void {
    std.Io.Dir.cwd().deleteTree(harness.io(), dir) catch |err| {
        std.debug.print("warning: cannot delete {s}: {s}\n", .{ dir, @errorName(err) });
    };
}

/// Unique scratch directory under `$TMPDIR` (default `/tmp`); caller frees.
pub fn tempDir(allocator: std.mem.Allocator, tag: []const u8) ![]u8 {
    const base = if (std.c.getenv("TMPDIR")) |value| std.mem.span(value) else "/tmp";
    const ts: u64 = @intCast(@max(0, std.Io.Clock.real.now(harness.io()).nanoseconds));
    const dir = try std.fmt.allocPrint(allocator, "{s}/zevm-parity-{s}-{x}", .{ base, tag, ts });
    errdefer allocator.free(dir);
    try std.Io.Dir.cwd().createDirPath(harness.io(), dir);
    return dir;
}
