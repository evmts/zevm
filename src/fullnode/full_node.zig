//! Composable, platform-injectable FullNode engine.
//!
//! Pure OS-free module (`std.fs` and `std.Thread` forbidden). Composes:
//! - `platform.KvBackend` (`NativeFlatKv` on native disk, `MemKv`/OPFS in browser/tests)
//! - `platform.Executor` (`NativeExecutor` thread pool or `InlineExecutor`)
//! - `flat.FlatDb` (hashed flat state + LayerTree + bounded ReadCache)
//! - `pathtrie` (on-disk HalfPath MPT)
//! - `chainstore.DiskChainStore` (disk-backed headers/bodies/receipts/tx_index/blooms)
//! - `prewarm.Prewarmer` (speculative advisory prefetching)
//! - `snapsync.FlatSnapSink` (zero-preimage-gap snap/1 adoption)
//!
//! Completely comptime-excluded from `zevm-light.wasm` (`light_only_build`).
const std = @import("std");
const primitives = @import("primitives");
const state_manager = @import("state-manager");
const kv_mod = @import("../platform/kv.zig");
const executor_mod = @import("../platform/executor.zig");
const flat_db = @import("../flat/flat_db.zig");
const flat_layer = @import("../flat/layer.zig");
const chain_store = @import("../chainstore/disk_chain_store.zig");
const prewarmer_mod = @import("../prewarm/prewarmer.zig");
const flat_sink = @import("../snapsync/flat_sink.zig");
const state_backend = @import("state_backend.zig");
const block_commit = @import("block_commit.zig");
const dao_fork = @import("dao_fork.zig");

pub const Options = struct {
    cache_bytes: usize = 64 * 1024 * 1024,
    history_retention: ?u64 = 10_064,
    /// Maximum unfinalized L1 block layers retained before flushing bottom layers to disk.
    max_unpersisted_layers: usize = 128,
    /// Unfinalized canonical tail kept in RAM across periodic flushes so
    /// shallow L1 reorgs never require rewinding persisted state.
    reorg_window: usize = 64,
};

pub const FullNode = struct {
    allocator: std.mem.Allocator,
    kv: kv_mod.KvBackend,
    exec: executor_mod.Executor,
    options: Options,
    flat: flat_db.FlatDb,
    chain: chain_store.DiskChainStore,
    prewarmer: prewarmer_mod.Prewarmer,
    snap_sink: flat_sink.FlatSnapSink,
    state_adapter: state_backend.FlatStateBackend,
    head_hash: [32]u8,
    head_number: u64,

    pub fn open(
        allocator: std.mem.Allocator,
        kv: kv_mod.KvBackend,
        exec: executor_mod.Executor,
        options: Options,
    ) !FullNode {
        var flat = try flat_db.FlatDb.open(allocator, kv, .{
            .cache_bytes = options.cache_bytes,
            .history_retention = options.history_retention,
        });
        errdefer flat.deinit();
        var chain = try chain_store.DiskChainStore.open(allocator, kv);
        errdefer chain.deinit();

        const persisted = flat.persistedMarker();
        return .{
            .allocator = allocator,
            .kv = kv,
            .exec = exec,
            .options = options,
            .flat = flat,
            .chain = chain,
            .prewarmer = prewarmer_mod.Prewarmer.init(allocator, kv, exec),
            .snap_sink = flat_sink.FlatSnapSink.init(allocator, kv),
            .state_adapter = state_backend.FlatStateBackend.init(&flat, persisted.hash),
            .head_hash = persisted.hash,
            .head_number = persisted.number,
        };
    }

    pub fn deinit(self: *FullNode) void {
        self.prewarmer.deinit();
        self.chain.deinit();
        self.flat.deinit();
    }

    /// Binds `sm` to read directly from `FlatDb` at `parent_hash` (zero hydration).
    pub fn attachStateManager(self: *FullNode, sm: *state_manager.StateManager, parent_hash: [32]u8) void {
        self.state_adapter = state_backend.FlatStateBackend.init(&self.flat, parent_hash);
        sm.attachBackend(self.state_adapter.backend());
    }

    /// A crash must leave either the resumable snap cursor or a complete head.
    pub fn adoptPivot(self: *FullNode, bundle: chain_store.BlockBundle, root: [32]u8, built: bool) !void {
        if (!bundle.canonical) return error.NonCanonicalPivot;
        const marker = @import("../flat/codec.zig").PersistedMarker{
            .number = bundle.number,
            .hash = bundle.hash,
            .state_root = root,
        };
        var commit = try self.snap_sink.preparePivot(marker, built);
        try self.chain.putBlockWithOps(bundle, &commit.ops(), true);
        self.flat.applyPersisted(marker, bundle.number);
        self.head_number = bundle.number;
        self.head_hash = bundle.hash;
        self.state_adapter.setTip(bundle.hash);
    }

    /// Commits one executed block's overlay into `FlatDb.layers`, updates
    /// `DiskChainStore`, resets `sm` overlay to 0 RAM, and flushes when the
    /// layer window is exceeded.
    pub fn commitBlock(
        self: *FullNode,
        sm: *state_manager.StateManager,
        commit_input: block_commit.CommitInput,
        bundle: chain_store.BlockBundle,
        durable: bool,
    ) ![32]u8 {
        const layer = try block_commit.buildBlockLayer(self.allocator, &self.flat, self.exec, sm, commit_input);
        return self.commitPreparedLayer(sm, layer, null, bundle, durable);
    }

    /// Commits a pre-built `BlockLayer` (eliminating duplicate PathTrie work on
    /// Engine API `newPayload`), updates `DiskChainStore`, and resets `sm`.
    pub fn commitPreparedLayer(
        self: *FullNode,
        sm: *state_manager.StateManager,
        layer: flat_layer.BlockLayer,
        expected_state_root: ?[32]u8,
        bundle: chain_store.BlockBundle,
        durable: bool,
    ) ![32]u8 {
        const block_hash = layer.block_hash;
        const block_number = layer.block_number;
        const root = layer.state_root;
        const inserted = try block_commit.stageLayer(&self.flat, layer, expected_state_root);
        // A layer signals a completed newPayload on retry. Undo only our insertion
        // if the bundle write fails and leave the caller's overlay intact.
        self.chain.putBlock(bundle, durable) catch |err| {
            if (inserted) self.flat.layers.removeLayer(block_hash);
            return err;
        };
        sm.resetOverlay();
        if (bundle.canonical) {
            self.head_hash = block_hash;
            self.head_number = block_number;
            self.state_adapter.setTip(self.head_hash);
        }
        if (self.flat.layers.count() >= self.options.max_unpersisted_layers) {
            try self.flushRetainingWindow(durable);
        }
        return root;
    }

    /// Flushes only the oldest canonical layers to disk while keeping the most
    /// recent `min(reorg_window, max_unpersisted_layers / 2)` blocks in RAM so
    /// unfinalized L1 reorgs execute in O(diff) without touching disk.
    pub fn flushRetainingWindow(self: *FullNode, durable: bool) !void {
        if (self.finalizedRetentionTarget()) |target| {
            return self.flat.flushTo(target, durable);
        }
        const keep = @min(self.options.reorg_window, self.options.max_unpersisted_layers / 2);
        if (keep == 0) {
            try self.flat.flushTo(self.head_hash, durable);
            return;
        }
        var cursor = self.head_hash;
        var steps: usize = 0;
        while (steps < keep) : (steps += 1) {
            if (std.mem.eql(u8, &cursor, &self.flat.layers.persisted.hash)) return;
            const node = self.flat.layers.layers.get(cursor) orelse return;
            cursor = node.parent_hash;
        }
        if (std.mem.eql(u8, &cursor, &self.flat.layers.persisted.hash)) return;
        try self.flat.flushTo(cursor, durable);
    }

    /// A burst of staged payloads can fill the window between forkchoices.
    /// Prefer the pending finalized prefix if it frees enough space by itself.
    /// Flushing past it could evict a valid competing child before promotion.
    fn finalizedRetentionTarget(self: *const FullNode) ?[32]u8 {
        const count = self.flat.layers.count();
        const limit = self.options.max_unpersisted_layers;
        if (count < limit) return null;
        const fin = self.chain.finalized orelse return null;
        const prefix = self.flat.layers.layers.get(fin.hash) orelse return null;
        if (count -| prefix.layer_depth >= limit) return null;

        // The target must be an ancestor of the current head, even during a head switch.
        var ancestor = self.flat.layers.layers.get(self.head_hash) orelse return null;
        while (ancestor.layer_depth > prefix.layer_depth) {
            ancestor = ancestor.parent_ptr orelse return null;
        }
        return if (ancestor == prefix) fin.hash else null;
    }

    pub fn flushHead(self: *FullNode, durable: bool) !void {
        try self.flat.flushTo(self.head_hash, durable);
    }

    /// Atomically rewinds one persisted block using `.history` reverse pre-images
    /// and verifies the restored `PathTrie` root equals `parent_state_root`.
    pub fn rewindPersistedOne(
        self: *FullNode,
        parent_hash: [32]u8,
        parent_state_root: [32]u8,
        durable: bool,
    ) !void {
        try block_commit.rewindPersistedBlock(
            self.allocator,
            &self.flat,
            self.exec,
            parent_hash,
            parent_state_root,
            durable,
        );
        self.head_hash = parent_hash;
        self.head_number = self.flat.persistedMarker().number;
        self.state_adapter.setTip(parent_hash);
    }
};

test "FullNode executes bounded-RAM blocks with exact TrieHash roots, reopens in O(1), and applies DAO fork" {
    const allocator = std.testing.allocator;
    var mem = kv_mod.MemKv.init(allocator);
    defer mem.deinit();

    var node = try FullNode.open(allocator, mem.backend(), executor_mod.InlineExecutor.executor(), .{
        .cache_bytes = 2048,
        .max_unpersisted_layers = 4,
    });
    defer node.deinit();

    var sm = try state_manager.StateManager.init(allocator, null);
    defer sm.deinit();

    const h0 = node.head_hash;
    const h1 = @as([32]u8, @splat(1));
    const h2 = @as([32]u8, @splat(2));
    const alice = primitives.Address{ .bytes = @as([20]u8, @splat(0xa1)) };
    const bob = primitives.Address{ .bytes = @as([20]u8, @splat(0xb2)) };

    // Block 1: fund alice + write storage + deploy code.
    node.attachStateManager(&sm, h0);
    try sm.setBalance(alice, 1_000_000);
    try sm.setNonce(alice, 1);
    try sm.setStorage(alice, 42, 9999);
    try sm.setCode(alice, "\x60\x2a\x60\x00\x52");
    const root1 = try node.commitBlock(&sm, .{
        .block_number = 1,
        .block_hash = h1,
        .parent_hash = h0,
    }, .{
        .number = 1,
        .hash = h1,
        .header_rlp = "h1",
        .body_rlp = "b1",
        .receipts_bytes = "r1",
    }, true);

    // StateManager overlay MUST be completely empty after commit (bounded RAM!).
    var dirty_after_b1 = sm.dirtyAccounts();
    try std.testing.expect(dirty_after_b1.next() == null);

    // Verify PathTrie root matches Voltaire's canonical TrieHash.secure_trie_root!
    const expected_root1 = try computeReferenceRoot(allocator, alice, 1, 1_000_000, "\x60\x2a\x60\x00\x52", 42, 9999);
    try std.testing.expectEqualSlices(u8, &expected_root1, &root1);

    // Block 2: transfer from alice to bob (alice read from FlatDb, never hydrated!).
    node.attachStateManager(&sm, h1);
    const alice_bal = try sm.getBalance(alice);
    try sm.setBalance(alice, alice_bal - 250_000);
    try sm.setBalance(bob, 250_000);
    const root2 = try node.commitBlock(&sm, .{
        .block_number = 2,
        .block_hash = h2,
        .parent_hash = h1,
    }, .{
        .number = 2,
        .hash = h2,
        .header_rlp = "h2",
        .body_rlp = "b2",
        .receipts_bytes = "r2",
    }, true);
    try std.testing.expect(!std.mem.eql(u8, &root1, &root2));

    // Flush and reopen on the same KvBackend in O(1) with ZERO hydration.
    try node.flushHead(true);
    var reopened = try FullNode.open(allocator, mem.backend(), executor_mod.InlineExecutor.executor(), .{
        .cache_bytes = 1024,
    });
    defer reopened.deinit();
    try std.testing.expectEqual(@as(u64, 2), reopened.head_number);
    try std.testing.expectEqualSlices(u8, &root2, &reopened.flat.persistedMarker().state_root);

    reopened.attachStateManager(&sm, h2);
    try std.testing.expectEqual(@as(u256, 750_000), try sm.getBalance(alice));
    try std.testing.expectEqual(@as(u256, 250_000), try sm.getBalance(bob));
    try std.testing.expectEqual(@as(u256, 9999), try sm.getStorage(alice, 42));
    try dao_fork.validateDaoExtraData(1, 1_920_000, "dao-hard-fork");
}

test "FullNode flushRetainingWindow preserves recent unfinalized layers for sibling reorgs" {
    const allocator = std.testing.allocator;
    var mem = kv_mod.MemKv.init(allocator);
    defer mem.deinit();

    var node = try FullNode.open(allocator, mem.backend(), executor_mod.InlineExecutor.executor(), .{
        .cache_bytes = 2048,
        .max_unpersisted_layers = 4,
        .reorg_window = 2,
    });
    defer node.deinit();

    var sm = try state_manager.StateManager.init(allocator, null);
    defer sm.deinit();

    const alice = primitives.Address{ .bytes = @as([20]u8, @splat(0xa1)) };
    var parent = node.head_hash;
    var hashes: [4][32]u8 = undefined;
    for (0..4) |i| {
        hashes[i] = @as([32]u8, @splat(@intCast(i + 1)));
        node.attachStateManager(&sm, parent);
        try sm.setBalance(alice, (@as(u256, i) + 1) * 100);
        _ = try node.commitBlock(&sm, .{
            .block_number = i + 1,
            .block_hash = hashes[i],
            .parent_hash = parent,
        }, .{
            .number = i + 1,
            .hash = hashes[i],
            .header_rlp = "h",
            .body_rlp = "b",
            .receipts_bytes = "r",
            .canonical = true,
        }, false);
        parent = hashes[i];
    }

    // Flushing at 4 layers with reorg_window=2 must persist only up to block 2,
    // retaining blocks 3 and 4 in RAM so a 1-block reorg on block 4 succeeds cleanly.
    try std.testing.expectEqual(@as(u64, 2), node.flat.persistedMarker().number);
    try std.testing.expectEqual(@as(usize, 2), node.flat.layers.count());
    try std.testing.expect(node.flat.layers.contains(hashes[2]));
    try std.testing.expect(node.flat.layers.contains(hashes[3]));

    const sibling4b = @as([32]u8, @splat(0x4b));
    node.attachStateManager(&sm, hashes[2]);
    try sm.setBalance(alice, 999);
    _ = try node.commitBlock(&sm, .{
        .block_number = 4,
        .block_hash = sibling4b,
        .parent_hash = hashes[2],
    }, .{
        .number = 4,
        .hash = sibling4b,
        .header_rlp = "h4b",
        .body_rlp = "b4b",
        .receipts_bytes = "r4b",
        .canonical = false,
    }, false);
    try std.testing.expect(node.flat.layers.contains(sibling4b));
}

fn computeReferenceRoot(
    allocator: std.mem.Allocator,
    addr: primitives.Address,
    nonce: u64,
    balance: u256,
    code: []const u8,
    slot: u256,
    slot_val: u256,
) ![32]u8 {
    var slot_be: [32]u8 = undefined;
    std.mem.writeInt(u256, &slot_be, slot, .big);
    var val_rlp_buf: [33]u8 = undefined;
    const val_rlp = @import("../flat/codec.zig").encodeSlotRlp(&val_rlp_buf, slot_val);
    const s_keys = [_][]const u8{&slot_be};
    const s_vals = [_][]const u8{val_rlp};
    const sroot = try primitives.TrieHash.secure_trie_root(allocator, &s_keys, &s_vals);

    var acct_buf: [@import("../flat/codec.zig").max_account_rlp_len]u8 = undefined;
    const acct_rlp = @import("../flat/codec.zig").encodeFullAccount(&acct_buf, .{
        .nonce = nonce,
        .balance = balance,
        .storage_root = sroot,
        .code_hash = @import("../flat/keys.zig").keccak256(code),
    });
    const a_keys = [_][]const u8{&addr.bytes};
    const a_vals = [_][]const u8{acct_rlp};
    return primitives.TrieHash.secure_trie_root(allocator, &a_keys, &a_vals);
}

test "failed block write preserves overlay and retry persists staged receipts" {
    const allocator = std.testing.allocator;
    var mem = kv_mod.MemKv.init(allocator);
    defer mem.deinit();
    var vtable = mem.backend().vtable.*;
    vtable.write = struct {
        fn fail(_: *anyopaque, _: []const kv_mod.Op, _: bool) kv_mod.Error!void {
            return error.Io;
        }
    }.fail;
    const backend = kv_mod.KvBackend{ .ptr = &mem, .vtable = &vtable };
    var node = try FullNode.open(allocator, backend, executor_mod.InlineExecutor.executor(), .{});
    defer node.deinit();
    var sm = try state_manager.StateManager.init(allocator, null);
    defer sm.deinit();
    node.attachStateManager(&sm, node.head_hash);
    const alice = primitives.Address.fromU256(300);
    try sm.setBalance(alice, 100);
    const hash = @as([32]u8, @splat(1));
    const input = block_commit.CommitInput{ .block_number = 1, .block_hash = hash, .parent_hash = node.head_hash };
    var bundle = chain_store.BlockBundle{
        .number = 1,
        .hash = hash,
        .header_rlp = "header",
        .body_rlp = "body",
        .receipts_bytes = "receipts",
    };
    try std.testing.expectError(error.Io, node.commitBlock(&sm, input, bundle, true));
    try std.testing.expectEqual(@as(u64, 0), node.head_number);
    bundle.canonical = false;
    const layer = try block_commit.buildBlockLayer(allocator, &node.flat, node.exec, &sm, input);
    try std.testing.expectError(error.Io, node.commitPreparedLayer(&sm, layer, layer.state_root, bundle, false));
    try std.testing.expect(!node.flat.layers.contains(hash));
    try std.testing.expectEqual(@as(usize, 0), node.flat.layers.total_bytes);
    try std.testing.expectEqual(@as(u256, 100), try sm.getBalance(alice));
    try std.testing.expect(try node.chain.getBlockNumberByHash(hash) == null);

    vtable.write = mem.backend().vtable.write;
    _ = try node.commitBlock(&sm, input, bundle, false);
    try std.testing.expect(node.flat.layers.contains(hash));
    const head = chain_store.BlockPointer{ .number = 1, .hash = hash };
    try node.chain.promoteCanonicalChain(&.{.{ .number = 1, .hash = hash }}, &.{}, 0, head, null, null, true);
    try node.flat.flushTo(hash, true);
    var reopened = try FullNode.open(allocator, backend, executor_mod.InlineExecutor.executor(), .{});
    defer reopened.deinit();
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(allocator);
    try std.testing.expect(try reopened.chain.getReceipts(1, hash, &out, allocator));
    try std.testing.expectEqualStrings("receipts", out.items);
    reopened.attachStateManager(&sm, hash);
    try std.testing.expectEqual(@as(u256, 100), try sm.getBalance(alice));
}

test "pivot adoption publishes block and cursor deletion together across restart" {
    const a = std.testing.allocator;
    var mem = kv_mod.MemKv.init(a);
    defer mem.deinit();
    var vt = mem.backend().vtable.*;
    var node = try FullNode.open(a, .{ .ptr = &mem, .vtable = &vt }, executor_mod.InlineExecutor.executor(), .{});
    defer node.deinit();
    const hash = @as([32]u8, @splat(7));
    const root = @import("../flat/codec.zig").empty_trie_root;
    const block = chain_store.BlockBundle{
        .number = 10,
        .hash = hash,
        .header_rlp = "header",
        .body_rlp = "body",
        .receipts_bytes = "receipts",
    };
    try node.snap_sink.writeAccountRange(&.{}, .{
        .pivot_number = 10,
        .pivot_hash = hash,
        .pivot_state_root = root,
        .accounts_complete = true,
    }, true);
    vt.write = struct {
        fn fail(_: *anyopaque, ops: []const kv_mod.Op, _: bool) kv_mod.Error!void {
            for (ops) |op| if (op.column == .bodies) return error.Io;
            return error.Corrupt;
        }
    }.fail;
    try std.testing.expectError(error.Io, node.adoptPivot(block, root, true));
    var resumed = try FullNode.open(a, mem.backend(), executor_mod.InlineExecutor.executor(), .{});
    defer resumed.deinit();
    try std.testing.expectEqual(@as(u64, 0), resumed.head_number);
    try std.testing.expectEqual(hash, (try resumed.snap_sink.loadCursor()).?.pivot_hash);
    try std.testing.expect(try resumed.chain.getBlockNumberByHash(hash) == null);

    try resumed.adoptPivot(block, root, true);
    var after = try FullNode.open(a, mem.backend(), executor_mod.InlineExecutor.executor(), .{});
    defer after.deinit();
    try std.testing.expectEqual(@as(u64, 10), after.head_number);
    try std.testing.expectEqual(hash, (try after.chain.getCanonicalHash(10)).?);
    try std.testing.expect(try after.snap_sink.loadCursor() == null);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(a);
    try std.testing.expect(try after.chain.getBody(10, hash, &out, a));
    try std.testing.expectEqualStrings("body", out.items);
}
