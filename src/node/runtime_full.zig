//! Native full-node host bridge binding `NodeRuntime` to `fullnode.FullNode`,
//! `lsm.NativeFlatKv`, and `platform.native.NativeExecutor`.
//!
//! Unlike `runtime_disk.zig`, this engine NEVER hydrates world state into
//! `StateManager` RAM on startup: `StateManager` reads directly through
//! `FlatStateBackend` -> `FlatDb` -> `NativeFlatKv` (bounded LRU + Bloom
//! SSTables), and every committed block resets `StateManager`'s overlay to 0.
const std = @import("std");
const platform_kv = @import("../platform/kv.zig");
const flat_db_mod = @import("../flat/flat_db.zig");
const builtin = @import("builtin");
const primitives = @import("primitives");
const zevm_build_options = @import("zevm_build_options");
const log = @import("../log.zig");
const runtime_mod = @import("runtime.zig");

pub const enabled = !zevm_build_options.light_only_wasm and !builtin.target.cpu.arch.isWasm();

const lsm = if (enabled) @import("../lsm/root.zig") else struct {};
const executor_mod = if (enabled) @import("../platform/executor.zig") else struct {};
const native_exec = if (enabled) @import("../platform/native/executor.zig") else struct {};
const fullnode = if (enabled) @import("../fullnode/root.zig") else struct {};
const flat_layer = if (enabled) @import("../flat/layer.zig") else struct {};
const chain_store = if (enabled) @import("../chainstore/disk_chain_store.zig") else struct {};
const prewarmer_mod = if (enabled) @import("../prewarm/prewarmer.zig") else struct {};
const evm_backend = if (enabled) @import("../evm_backend.zig") else struct {};
const block_builder = if (enabled) @import("../block_builder.zig") else struct {};
const blob_fee = if (enabled) @import("../blob_fee.zig") else struct {};
const chain_import = if (enabled) @import("../chain_import.zig") else struct {};
const state_manager = if (enabled) @import("state-manager") else struct {};
const parallel_exec = if (enabled) @import("parallel_exec.zig") else struct {};
pub const queries = if (enabled) @import("runtime_full_queries.zig") else struct {};
pub const state_backend = if (enabled) @import("../fullnode/state_backend.zig") else struct {};
pub const StateRootPrep = if (enabled) fullnode.block_commit.StateRootPrep else struct {};
const identity = @import("runtime_full_identity.zig");

pub const AttachOptions = struct {
    cache_mb: u32 = 2048,
    history_retention: ?u64 = 10_064,
    era1_dir: ?[]const u8 = null,
    /// Optional override for LSM memtable/block cache sizing in tests.
    lsm_cache_bytes_override: ?u64 = null,
    flat_cache_bytes_override: ?usize = null,
};

const min_cache_mb: u32 = 16;
/// Caches, memtables, thread stacks and, under Node, V8 share the 2 to 4 GiB
/// address space of a 32-bit process. The 64-bit default alone can fill it.
const max_cache_mb_32bit: u32 = 512;

/// The cache budget a process with `pointer_bits`-wide addresses can hold.
fn effectiveCacheMb(requested: u32, pointer_bits: u16) u32 {
    const floored = @max(requested, min_cache_mb);
    return if (pointer_bits < 64) @min(floored, max_cache_mb_32bit) else floored;
}

/// Keep one validated payload's transaction hashes for the usual newPayload
/// followed by forkchoice. The block hash commits to the transaction root.
/// A miss (including a restart or a larger block) uses the canonical envelopes.
const StagedHashes = struct {
    block_hash: ?[32]u8 = null,
    count: usize = 0,
    hashes: [1024][32]u8 = undefined,

    fn remember(self: *StagedHashes, block: *const primitives.Block.Block, receipts: []const primitives.Receipt.Receipt) void {
        self.block_hash = null;
        if (receipts.len != block.body.transactions.len or receipts.len > self.hashes.len) return;
        for (receipts, 0..) |*receipt, i| {
            if (receipt.transaction_index != i or receipt.block_number != block.header.number or
                !std.mem.eql(u8, &receipt.block_hash, &block.hash)) return;
            self.hashes[i] = receipt.transaction_hash;
        }
        self.count = receipts.len;
        self.block_hash = block.hash;
    }

    pub fn lookup(self: *const StagedHashes, block: *const primitives.Block.Block) ?[]const [32]u8 {
        const hash = self.block_hash orelse return null;
        if (self.count != block.body.transactions.len or !std.mem.eql(u8, &hash, &block.hash)) return null;
        return self.hashes[0..self.count];
    }
};



/// Persistent single-thread asynchronous `.tx_index` writer for `FullNodeHost`.
///
/// Normal non-durable `engine_forkchoiceUpdated` extensions write only the tiny
/// `headers`/`log_blooms`/`meta` batch synchronously (~10 us) and enqueue the
/// 200-1000 `.tx_index` entries here. The background worker commits `.tx_index`
/// concurrently via `NativeFlatKv.commitConcurrent` (disjoint column!), while
/// `pending` provides linearizable O(1) read-your-writes for `getTxLocation`.
/// Drained synchronously before any reorg, durable checkpoint, rewind, or close.
const BgTxIndexState = struct {
    const Item = struct {
        hash: [32]u8,
        loc: chain_store.TxLocation,
    };

    allocator: std.mem.Allocator = undefined,
    kv: platform_kv.KvBackend = undefined,
    initialized: bool = false,
    mutex: std.Thread.Mutex = .{},
    cond: std.Thread.Condition = .{},
    drained_cond: std.Thread.Condition = .{},
    thread: ?std.Thread = null,
    stopping: bool = false,
    in_flight: bool = false,
    err: ?anyerror = null,
    queue: std.ArrayListUnmanaged(Item) = .empty,
    pending: std.AutoHashMapUnmanaged([32]u8, chain_store.TxLocation) = .empty,

    pub fn init(self: *BgTxIndexState, allocator: std.mem.Allocator, kv: platform_kv.KvBackend) void {
        self.allocator = allocator;
        self.kv = kv;
        self.initialized = true;
    }

    pub fn lookupHook(self: *const BgTxIndexState) chain_store.PendingTxLookup {
        return .{ .ctx = @ptrCast(self), .get = lookupOpaque };
    }

    fn lookupOpaque(raw: *const anyopaque, tx_hash: [32]u8) ?chain_store.TxLocation {
        const self: *BgTxIndexState = @constCast(@ptrCast(@alignCast(raw)));
        self.mutex.lock();
        defer self.mutex.unlock();
        return self.pending.get(tx_hash);
    }

    fn encodeTxLoc(loc: chain_store.TxLocation) [12]u8 {
        var out: [12]u8 = undefined;
        std.mem.writeInt(u64, out[0..8], loc.block_number, .big);
        std.mem.writeInt(u32, out[8..12], loc.tx_index, .big);
        return out;
    }

    fn worker(self: *BgTxIndexState) void {
        var batch = std.ArrayListUnmanaged(Item).empty;
        defer batch.deinit(self.allocator);
        var ops = std.ArrayListUnmanaged(platform_kv.Op).empty;
        defer ops.deinit(self.allocator);
        var locs = std.ArrayListUnmanaged([12]u8).empty;
        defer locs.deinit(self.allocator);

        while (true) {
            self.mutex.lock();
            while (self.queue.items.len == 0 and !self.stopping) {
                self.cond.wait(&self.mutex);
            }
            if (self.queue.items.len == 0 and self.stopping) {
                self.mutex.unlock();
                return;
            }
            std.mem.swap(std.ArrayListUnmanaged(Item), &self.queue, &batch);
            self.in_flight = true;
            self.mutex.unlock();

            var write_err: ?anyerror = null;
            ops.clearRetainingCapacity();
            locs.clearRetainingCapacity();
            if (ops.ensureTotalCapacity(self.allocator, batch.items.len)) |_| {
                if (locs.ensureTotalCapacity(self.allocator, batch.items.len)) |_| {
                    for (batch.items, 0..) |*item, i| {
                        locs.appendAssumeCapacity(encodeTxLoc(item.loc));
                        ops.appendAssumeCapacity(.{
                            .column = .tx_index,
                            .key = &item.hash,
                            .value = &locs.items[i],
                        });
                    }
                    self.kv.write(ops.items, false) catch |e| {
                        write_err = e;
                    };
                } else |e| {
                    write_err = e;
                }
            } else |e| {
                write_err = e;
            }

            self.mutex.lock();
            if (write_err) |e| {
                if (self.err == null) self.err = e;
            } else {
                for (batch.items) |item| {
                    if (self.pending.get(item.hash)) |cur| {
                        if (cur.block_number == item.loc.block_number and cur.tx_index == item.loc.tx_index) {
                            _ = self.pending.remove(item.hash);
                        }
                    }
                }
            }
            if (self.pending.count() == 0) {
                self.pending.clearRetainingCapacity();
            }
            batch.clearRetainingCapacity();
            self.in_flight = false;
            if (self.queue.items.len == 0) {
                self.drained_cond.broadcast();
            }
            self.mutex.unlock();
        }
    }

    pub fn enqueue(self: *BgTxIndexState, block_number: u64, tx_hashes: []const [32]u8) !void {
        if (!self.initialized or tx_hashes.len == 0) return;
        self.mutex.lock();
        defer self.mutex.unlock();
        if (self.err) |e| {
            self.err = null;
            return e;
        }
        // Bound pending memory if disk stalls.
        while (self.queue.items.len >= 65536 and self.thread != null) {
            self.drained_cond.wait(&self.mutex);
        }
        if (self.thread == null) {
            self.stopping = false;
            self.thread = try std.Thread.spawn(.{}, worker, .{self});
        }
        try self.queue.ensureUnusedCapacity(self.allocator, tx_hashes.len);
        try self.pending.ensureUnusedCapacity(self.allocator, @intCast(tx_hashes.len));
        for (tx_hashes, 0..) |h, i| {
            const loc = chain_store.TxLocation{ .block_number = block_number, .tx_index = @intCast(i) };
            self.queue.appendAssumeCapacity(.{ .hash = h, .loc = loc });
            self.pending.putAssumeCapacity(h, loc);
        }
        self.cond.signal();
    }

    pub fn drain(self: *BgTxIndexState) !void {
        if (!self.initialized) return;
        self.mutex.lock();
        defer self.mutex.unlock();
        while (self.queue.items.len > 0 or self.in_flight) {
            self.drained_cond.wait(&self.mutex);
        }
        if (self.err) |e| {
            self.err = null;
            return e;
        }
    }

    pub fn deinit(self: *BgTxIndexState) void {
        if (!self.initialized) return;
        self.mutex.lock();
        self.stopping = true;
        self.cond.broadcast();
        const th = self.thread;
        self.thread = null;
        self.mutex.unlock();
        if (th) |t| t.join();
        self.queue.deinit(self.allocator);
        self.pending.deinit(self.allocator);
        self.initialized = false;
    }
};


/// Persistent single-thread asynchronous staged-block writer for `FullNodeHost`.
///
/// `stageEngineBlock` commits the `BlockLayer` to `FlatDb.layers` synchronously
/// (~3 us), then transfers ownership of `header_rlp`/`body_rlp`/`receipts_bytes`
/// here (zero copy). The background worker writes the 5 non-canonical `.headers`,
/// `.bodies`, `.receipts` keys via `NativeFlatKv.commitConcurrent` while the
/// Engine API HTTP round-trip runs; `promoteEngineHead` drains before writing
/// canonical `head` so strict WAL ordering and crash-recovery safety are preserved.
const BgBlockPersistState = struct {
    const PendingItem = struct {
        number: u64,
        hash: [32]u8,
        total_difficulty: u256,
        header_rlp: []u8,
        body_rlp: []u8,
        receipts_bytes: []u8,

        fn deinit(self: *PendingItem, allocator: std.mem.Allocator) void {
            allocator.free(self.header_rlp);
            allocator.free(self.body_rlp);
            allocator.free(self.receipts_bytes);
        }
    };

    allocator: std.mem.Allocator = undefined,
    kv: platform_kv.KvBackend = undefined,
    initialized: bool = false,
    mutex: std.Thread.Mutex = .{},
    cond: std.Thread.Condition = .{},
    drained_cond: std.Thread.Condition = .{},
    thread: ?std.Thread = null,
    stopping: bool = false,
    in_flight: bool = false,
    err: ?anyerror = null,
    queue: std.ArrayListUnmanaged(*PendingItem) = .empty,
    pending: std.AutoHashMapUnmanaged([32]u8, *PendingItem) = .empty,

    pub fn init(self: *BgBlockPersistState, allocator: std.mem.Allocator, kv: platform_kv.KvBackend) void {
        self.allocator = allocator;
        self.kv = kv;
        self.initialized = true;
    }

    pub fn lookupHook(self: *const BgBlockPersistState) chain_store.PendingBlockLookup {
        return .{
            .ctx = @ptrCast(self),
            .getNumber = getNumberOpaque,
            .getTd = getTdOpaque,
            .copyField = copyFieldOpaque,
        };
    }

    fn getNumberOpaque(raw: *const anyopaque, hash: [32]u8) ?u64 {
        const self: *BgBlockPersistState = @constCast(@ptrCast(@alignCast(raw)));
        self.mutex.lock();
        defer self.mutex.unlock();
        if (self.pending.get(hash)) |item| return item.number;
        return null;
    }

    fn getTdOpaque(raw: *const anyopaque, number: u64, hash: [32]u8) ?u256 {
        const self: *BgBlockPersistState = @constCast(@ptrCast(@alignCast(raw)));
        self.mutex.lock();
        defer self.mutex.unlock();
        if (self.pending.get(hash)) |item| {
            if (item.number == number) return item.total_difficulty;
        }
        return null;
    }

    fn copyFieldOpaque(
        raw: *const anyopaque,
        field: chain_store.PendingBlockField,
        number: u64,
        hash: [32]u8,
        out: *std.ArrayList(u8),
        allocator: std.mem.Allocator,
    ) anyerror!bool {
        const self: *BgBlockPersistState = @constCast(@ptrCast(@alignCast(raw)));
        self.mutex.lock();
        defer self.mutex.unlock();
        const item = self.pending.get(hash) orelse return false;
        if (item.number != number) return false;
        const src: []const u8 = switch (field) {
            .header => item.header_rlp,
            .body => item.body_rlp,
            .receipts => item.receipts_bytes,
        };
        out.clearRetainingCapacity();
        try out.appendSlice(allocator, src);
        return true;
    }

    fn encodeHeaderKey(number: u64, hash: [32]u8) [41]u8 {
        var out: [41]u8 = undefined;
        out[0] = 'h';
        std.mem.writeInt(u64, out[1..9], number, .big);
        out[9..41].* = hash;
        return out;
    }

    fn encodeHashToNumKey(hash: [32]u8) [33]u8 {
        var out: [33]u8 = undefined;
        out[0] = 'n';
        out[1..33].* = hash;
        return out;
    }

    fn encodeTdKey(number: u64, hash: [32]u8) [41]u8 {
        var out: [41]u8 = undefined;
        out[0] = 't';
        std.mem.writeInt(u64, out[1..9], number, .big);
        out[9..41].* = hash;
        return out;
    }

    fn encodeBlockDataKey(number: u64, hash: [32]u8) [40]u8 {
        var out: [40]u8 = undefined;
        std.mem.writeInt(u64, out[0..8], number, .big);
        out[8..40].* = hash;
        return out;
    }

    fn worker(self: *BgBlockPersistState) void {
        var batch = std.ArrayListUnmanaged(*PendingItem).empty;
        defer batch.deinit(self.allocator);

        while (true) {
            self.mutex.lock();
            while (self.queue.items.len == 0 and !self.stopping) {
                self.cond.wait(&self.mutex);
            }
            if (self.queue.items.len == 0 and self.stopping) {
                self.mutex.unlock();
                return;
            }
            std.mem.swap(std.ArrayListUnmanaged(*PendingItem), &self.queue, &batch);
            self.in_flight = true;
            self.mutex.unlock();

            var write_err: ?anyerror = null;
            for (batch.items) |item| {
                if (write_err != null) break;
                const hk = encodeHeaderKey(item.number, item.hash);
                const nk = encodeHashToNumKey(item.hash);
                var num_be: [8]u8 = undefined;
                std.mem.writeInt(u64, &num_be, item.number, .big);
                const tk = encodeTdKey(item.number, item.hash);
                var td_be: [32]u8 = undefined;
                std.mem.writeInt(u256, &td_be, item.total_difficulty, .big);
                const bk = encodeBlockDataKey(item.number, item.hash);
                const ops = [_]platform_kv.Op{
                    .{ .column = .headers, .key = &hk, .value = item.header_rlp },
                    .{ .column = .headers, .key = &nk, .value = &num_be },
                    .{ .column = .headers, .key = &tk, .value = &td_be },
                    .{ .column = .bodies, .key = &bk, .value = item.body_rlp },
                    .{ .column = .receipts, .key = &bk, .value = item.receipts_bytes },
                };
                self.kv.write(&ops, false) catch |e| {
                    write_err = e;
                };
            }

            self.mutex.lock();
            if (write_err) |e| {
                if (self.err == null) self.err = e;
            }
            for (batch.items) |item| {
                if (self.pending.get(item.hash)) |cur| {
                    if (cur == item) _ = self.pending.remove(item.hash);
                }
            }
            if (self.pending.count() == 0) {
                self.pending.clearRetainingCapacity();
            }
            self.in_flight = false;
            if (self.queue.items.len == 0) {
                self.drained_cond.broadcast();
            }
            self.mutex.unlock();

            for (batch.items) |item| {
                item.deinit(self.allocator);
                self.allocator.destroy(item);
            }
            batch.clearRetainingCapacity();
        }
    }

    pub fn enqueue(
        self: *BgBlockPersistState,
        number: u64,
        hash: [32]u8,
        total_difficulty: u256,
        header_rlp: []u8,
        body_rlp: []u8,
        receipts_bytes: []u8,
    ) !void {
        if (!self.initialized) return error.NotInitialized;
        const item = try self.allocator.create(PendingItem);
        errdefer self.allocator.destroy(item);
        item.* = .{
            .number = number,
            .hash = hash,
            .total_difficulty = total_difficulty,
            .header_rlp = header_rlp,
            .body_rlp = body_rlp,
            .receipts_bytes = receipts_bytes,
        };

        self.mutex.lock();
        defer self.mutex.unlock();
        if (self.err) |e| {
            self.err = null;
            return e;
        }
        while (self.queue.items.len >= 32 and self.thread != null) {
            self.drained_cond.wait(&self.mutex);
        }
        if (self.thread == null) {
            self.stopping = false;
            self.thread = try std.Thread.spawn(.{}, worker, .{self});
        }
        try self.queue.ensureUnusedCapacity(self.allocator, 1);
        try self.pending.ensureUnusedCapacity(self.allocator, 1);
        self.queue.appendAssumeCapacity(item);
        self.pending.putAssumeCapacity(hash, item);
        self.cond.signal();
    }

    pub fn drain(self: *BgBlockPersistState) !void {
        if (!self.initialized) return;
        self.mutex.lock();
        defer self.mutex.unlock();
        while (self.queue.items.len > 0 or self.in_flight) {
            self.drained_cond.wait(&self.mutex);
        }
        if (self.err) |e| {
            self.err = null;
            return e;
        }
    }

    pub fn deinit(self: *BgBlockPersistState) void {
        if (!self.initialized) return;
        self.mutex.lock();
        self.stopping = true;
        self.cond.broadcast();
        const th = self.thread;
        self.thread = null;
        self.mutex.unlock();
        if (th) |t| t.join();
        for (self.queue.items) |item| {
            item.deinit(self.allocator);
            self.allocator.destroy(item);
        }
        self.queue.deinit(self.allocator);
        self.pending.deinit(self.allocator);
        self.initialized = false;
    }
};

/// Single-slot asynchronous FlatDb persistence worker.
///
/// The main thread builds `PreparedFlush` using warm `ReadCache` pre-images
/// (zero cache misses, zero `LayerTree`/`ReadCache` locking), hands only the
/// immutable `ops` slice to the background thread for `kv.write(..., false)`,
/// and joins/finalizes (`refreshCache` + `applyAdvance`) on the main thread
/// once `done` is set or before any durable checkpoint, rewind, or shutdown.
const BgFlushState = struct {
    thread: ?std.Thread = null,
    prepared: ?*flat_db_mod.FlatDb.PreparedFlush = null,
    kv: platform_kv.KvBackend = undefined,
    target_number: u64 = 0,
    done: std.atomic.Value(bool) = .init(false),
    err: ?anyerror = null,

    fn worker(self: *BgFlushState) void {
        const prep = self.prepared.?;
        flat_db_mod.FlatDb.buildAsyncFlushOps(prep) catch |e| {
            self.err = e;
            self.done.store(true, .release);
            return;
        };
        self.kv.write(prep.ops.items, false) catch |e| {
            self.err = e;
            self.done.store(true, .release);
            return;
        };
        self.done.store(true, .release);
    }

    pub fn isActive(self: *const BgFlushState) bool {
        return self.thread != null;
    }

    pub fn isDone(self: *const BgFlushState) bool {
        return self.thread != null and self.done.load(.acquire);
    }

    pub fn targetNumber(self: *const BgFlushState) u64 {
        return if (self.thread != null) self.target_number else 0;
    }

    pub fn start(self: *BgFlushState, kv: platform_kv.KvBackend, prep: *flat_db_mod.FlatDb.PreparedFlush, target_num: u64) !void {
        std.debug.assert(self.thread == null);
        self.prepared = prep;
        self.kv = kv;
        self.target_number = target_num;
        self.err = null;
        self.done.store(false, .release);
        self.thread = try std.Thread.spawn(.{}, worker, .{self});
    }

    pub fn joinAndFinish(self: *BgFlushState, db: *flat_db_mod.FlatDb) !void {
        const th = self.thread orelse return;
        th.join();
        self.thread = null;
        self.target_number = 0;
        const prep = self.prepared.?;
        self.prepared = null;
        if (self.err) |e| {
            self.err = null;
            db.abortFlush(prep);
            return e;
        }
        try db.finishFlush(prep);
    }
};

pub const FullNodeHost = if (enabled) struct {
    allocator: std.mem.Allocator,
    kv: *lsm.NativeFlatKv,
    exec: *native_exec.NativeExecutor,
    node: fullnode.FullNode,
    staged_hashes: StagedHashes = .{},
    parallel_pool: if (evm_backend.guillotine_supported) parallel_exec.WorkerPool else void,
    prep_join: native_exec.NativeExecutor.Join = .{},
    state_root_prep: fullnode.block_commit.StateRootPrep,
    /// Reusable per-block import StateManager (keeps account/storage map capacities warm).
    import_sm: ?state_manager.StateManager = null,
    /// In-flight non-durable background FlatDb flush.
    bg_flush: BgFlushState = .{},
    /// Persistent background `.tx_index` writer for non-durable FCU extensions.
    bg_tx_index: BgTxIndexState = .{},
    /// Persistent background staged-block writer for `stageEngineBlock`.
    bg_block_persist: BgBlockPersistState = .{},
    /// O(1) cache of the most recently staged block's total difficulty.
    last_staged_hash: ?[32]u8 = null,
    last_staged_td: u256 = 0,
    /// Ordinary layer writes move the persisted marker without syncing the
    /// log. Only a successful durable checkpoint advances this height.
    /// Start conservatively after reopen, even if forkchoice survived.
    synced_finalized: u64 = 0,
    /// Skip the head flush on recovery failure or simulated abrupt shutdown.
    flush_on_close: bool = true,

    pub fn open(allocator: std.mem.Allocator, datadir: []const u8, options: AttachOptions) !*FullNodeHost {
        const host = try allocator.create(FullNodeHost);
        errdefer allocator.destroy(host);

        const kv_ptr = try allocator.create(lsm.NativeFlatKv);
        errdefer allocator.destroy(kv_ptr);

        const cache_mb = effectiveCacheMb(options.cache_mb, @bitSizeOf(usize));
        if (cache_mb < options.cache_mb) {
            log.warn(.startup, "fullnode_cache_reduced requested_mb={} used_mb={}", .{ options.cache_mb, cache_mb });
        }
        const total_cache: u64 = @as(u64, cache_mb) * 1024 * 1024;
        const lsm_cache = options.lsm_cache_bytes_override orelse (total_cache / 2);
        const flat_cache: usize = options.flat_cache_bytes_override orelse (std.math.cast(usize, total_cache / 4) orelse return error.InvalidCacheBudget);

        const mib: u64 = 1024 * 1024;
        const lsm_opts: lsm.Options = if (options.lsm_cache_bytes_override == null and cache_mb >= 512) .{
            // Scale LSM geometry for Mainnet-size state (100+ GB) with lock-free
            // background compaction so multi-shard snap sync and live blocks never
            // stall behind L0->L4 table rewrites.
            .memtable_bytes = if (cache_mb >= 2048) 128 * 1024 * 1024 else 64 * 1024 * 1024,
            .cache_bytes = lsm_cache,
            .level_bytes = .{ 512 * mib, 2048 * mib, 16384 * mib, 65536 * mib, 524288 * mib },
            .table_bytes = .{ 0, 32 * mib, 64 * mib, 128 * mib, 256 * mib },
            .level0_tables = 8,
            .background_compaction = true,
        } else .{
            .cache_bytes = lsm_cache,
        };
        try kv_ptr.init(allocator, datadir, lsm_opts);
        errdefer kv_ptr.deinit();

        const exec_ptr = try allocator.create(native_exec.NativeExecutor);
        errdefer allocator.destroy(exec_ptr);
        try exec_ptr.init(allocator, null);
        errdefer exec_ptr.deinit();

        const node = try fullnode.FullNode.open(allocator, kv_ptr.backend(), exec_ptr.executor(), .{
            .cache_bytes = flat_cache,
            .history_retention = options.history_retention,
        });
        host.* = .{
            .allocator = allocator,
            .kv = kv_ptr,
            .exec = exec_ptr,
            .node = node,
            .parallel_pool = if (evm_backend.guillotine_supported) parallel_exec.WorkerPool.init(allocator) else {},
            .state_root_prep = fullnode.block_commit.StateRootPrep.init(allocator),
        };
        if (comptime !@import("builtin").single_threaded) {
            host.bg_tx_index.init(allocator, kv_ptr.backend());
            host.node.chain.pending_tx_lookup = host.bg_tx_index.lookupHook();
            host.bg_block_persist.init(allocator, kv_ptr.backend());
            host.node.chain.pending_block_lookup = host.bg_block_persist.lookupHook();
        }
        return host;
    }

    pub fn pollBackgroundFlush(self: *FullNodeHost) !void {
        if (self.bg_flush.isDone()) {
            try self.bg_flush.joinAndFinish(&self.node.flat);
        }
    }

    pub fn drainBackgroundFlush(self: *FullNodeHost) !void {
        if (self.bg_flush.isActive()) {
            try self.bg_flush.joinAndFinish(&self.node.flat);
        }
    }

    pub fn drainBackgroundTxIndex(self: *FullNodeHost) !void {
        try self.bg_tx_index.drain();
    }

    pub fn drainBackgroundBlockPersist(self: *FullNodeHost) !void {
        try self.bg_block_persist.drain();
    }

    pub fn acquireImportStateManager(self: *FullNodeHost) !*state_manager.StateManager {
        if (self.import_sm == null) {
            self.import_sm = try state_manager.StateManager.init(self.allocator, null);
        }
        self.import_sm.?.resetOverlay();
        return &self.import_sm.?;
    }

    pub fn deinit(self: *FullNodeHost) void {
        self.bg_block_persist.deinit();
        self.node.chain.pending_block_lookup = null;
        self.bg_tx_index.deinit();
        self.node.chain.pending_tx_lookup = null;
        self.drainBackgroundFlush() catch |err| {
            log.err(.startup, "fullnode_bg_flush_drain_failed error={s}", .{@errorName(err)});
        };
        if (self.import_sm) |*sm| {
            sm.detachBackend();
            sm.deinit();
            self.import_sm = null;
        }
        self.state_root_prep.deinit();
        if (self.flush_on_close) {
            self.node.flushHead(true) catch |err| {
                log.err(.startup, "fullnode_final_flush_failed error={s}", .{@errorName(err)});
            };
        }
        if (comptime evm_backend.guillotine_supported) self.parallel_pool.deinit();
        self.node.deinit();
        self.exec.deinit();
        self.allocator.destroy(self.exec);
        self.kv.deinit();
        self.allocator.destroy(self.kv);
        self.allocator.destroy(self);
    }

    fn spawnPrepTask(raw: *anyopaque, task: executor_mod.Task) bool {
        const self: *FullNodeHost = @ptrCast(@alignCast(raw));
        return self.exec.spawnJoined(&self.prep_join, task);
    }

    fn joinPrepTask(raw: *anyopaque) void {
        const self: *FullNodeHost = @ptrCast(@alignCast(raw));
        self.prep_join.wait();
    }

    pub fn beginStateRootPrep(self: *FullNodeHost, parent_hash: [32]u8) ?*fullnode.block_commit.StateRootPrep {
        if (self.exec.executor().parallelism() <= 1) return null;
        self.state_root_prep.begin(
            &self.node.flat,
            .{
                .ptr = @ptrCast(self),
                .spawn = spawnPrepTask,
                .join = joinPrepTask,
            },
            parent_hash,
        ) catch return null;
        return &self.state_root_prep;
    }

    pub fn activeStateRootPrep(self: *FullNodeHost) ?*fullnode.block_commit.StateRootPrep {
        return if (self.state_root_prep.active_block) &self.state_root_prep else null;
    }

    pub fn prepareCommitInput(self: *FullNodeHost, parent_hash: [32]u8) ?*fullnode.block_commit.StateRootPrep {
        self.state_root_prep.stopAndJoin();
        return if (self.state_root_prep.isValidFor(parent_hash)) &self.state_root_prep else null;
    }

    pub fn finishStateRootPrep(self: *FullNodeHost) void {
        self.state_root_prep.finish();
    }
} else struct {};

pub fn attach(rt: *runtime_mod.NodeRuntime, datadir: []const u8, options: AttachOptions) !void {
    if (comptime !enabled) return error.DataDirUnsupportedMode;
    std.debug.assert(rt.full == null);

    const host = try FullNodeHost.open(rt.allocator, datadir, options);
    errdefer host.deinit();

    const persisted = host.node.flat.persistedMarker();
    const is_fresh = persisted.number == 0 and std.mem.allEqual(u8, &persisted.hash, 0);
    if (is_fresh) {
        try seedGenesisFromRuntime(rt, host);
    } else {
        try identity.verify(rt, host);
        // Cold reopen in O(1): drop in-memory genesis overlay, restore head
        // metadata/header from DiskChainStore, and attach disk directly.
        rt.state.resetOverlay();
        try restoreHeadOnReopen(rt, host);
        log.info(.startup, "fullnode_opened path={s} head_block_number={}", .{ datadir, host.node.head_number });
    }

    host.node.attachStateManager(&rt.state, host.node.head_hash);
    rt.full = host;

    if (options.era1_dir) |dir_path| {
        try importEra1Directory(rt, host, dir_path);
    }
}

pub fn detach(rt: *runtime_mod.NodeRuntime) void {
    if (comptime !enabled) return;
    const host = rt.full orelse return;
    rt.state.detachBackend();
    host.deinit();
    rt.full = null;
}

/// Commits `rt.state`'s dirty overlay into `FullNode` in O(diff) with parallel
/// `PathTrie` hashing and resets `rt.state` overlay RAM back to zero.
pub fn commitBlock(
    rt: *runtime_mod.NodeRuntime,
    commit_input: if (enabled) fullnode.CommitInput else void,
    bundle: if (enabled) chain_store.BlockBundle else void,
    durable: bool,
) ![32]u8 {
    if (comptime !enabled) return error.DataDirUnsupportedMode;
    const host = rt.full orelse return error.DataDirUnsupportedMode;
    const root = try host.node.commitBlock(&rt.state, commit_input, bundle, durable);
    if (bundle.canonical) {
        rt.head_block_number = commit_input.block_number;
    }
    return root;
}

/// Prewarms accounts and storage slots for upcoming block transactions in the
/// background via `NativeExecutor` into `NativeFlatKv`'s sharded block cache.
pub fn prewarmBlock(rt: *runtime_mod.NodeRuntime, hints: if (enabled) prewarmer_mod.BlockHints else void) void {
    if (comptime !enabled) return;
    const host = rt.full orelse return;
    _ = host.node.prewarmer.start(hints) catch |err| {
        log.debug(.startup, "prewarm_start_failed error={s}", .{@errorName(err)});
    };
}

/// Cancels and drains any in-flight advisory prewarming jobs.
pub fn stopPrewarm(rt: *runtime_mod.NodeRuntime) void {
    if (comptime !enabled) return;
    const host = rt.full orelse return;
    host.node.prewarmer.cancelAndDrain();
}

/// Callback context wiring `block_builder.StateRootHook` to `FullNode`'s
/// O(diff) parallel `PathTrie` preview root computer. When `capture_layer` is
/// true, the built `BlockLayer` is retained in `staged_layer` (allocated with
/// `host.allocator`) so `stageEngineBlock` commits it without merkleizing twice.
pub const PreviewRootHookCtx = if (enabled) struct {
    host: *FullNodeHost,
    parent_hash: [32]u8,
    prune_empty: bool,
    capture_layer: bool = false,
    block_number: u64 = 0,
    block_hash: [32]u8 = [_]u8{0} ** 32,
    staged_layer: ?flat_layer.BlockLayer = null,

    pub fn deinit(self: *PreviewRootHookCtx) void {
        if (self.staged_layer) |*layer| {
            layer.deinit();
            self.staged_layer = null;
        }
    }

    pub fn takeLayer(self: *PreviewRootHookCtx) ?flat_layer.BlockLayer {
        const layer = self.staged_layer;
        self.staged_layer = null;
        return layer;
    }

    pub fn hook(self: *PreviewRootHookCtx) block_builder.StateRootHook {
        return .{ .ctx = @ptrCast(self), .compute = compute };
    }

    fn compute(raw: *anyopaque, allocator: std.mem.Allocator, sm: *state_manager.StateManager) anyerror![32]u8 {
        const self: *PreviewRootHookCtx = @ptrCast(@alignCast(raw));
        if (self.capture_layer) {
            const layer = try fullnode.block_commit.buildBlockLayer(
                self.host.allocator,
                &self.host.node.flat,
                self.host.node.exec,
                sm,
                .{
                    .block_number = self.block_number,
                    .block_hash = self.block_hash,
                    .parent_hash = self.parent_hash,
                    .prune_empty = self.prune_empty,
                    .prepared = self.host.prepareCommitInput(self.parent_hash),
                },
            );
            const root = layer.state_root;
            if (self.staged_layer) |*old| old.deinit();
            self.staged_layer = layer;
            return root;
        }
        // Trie workers allocate from this allocator on pool threads. Callers
        // pass a per-request arena, which is not thread-safe, so the preview
        // uses the host's allocator like the commit path above.
        _ = allocator;
        return fullnode.block_commit.computePreviewStateRoot(
            self.host.allocator,
            &self.host.node.flat,
            self.host.node.exec,
            sm,
            self.parent_hash,
            self.prune_empty,
        );
    }
} else struct {};

pub const PreEncodedStageBytes = struct {
    header_rlp: ?[]u8 = null,
    body_rlp: ?[]u8 = null,
    receipts_bytes: ?[]u8 = null,

    pub fn deinit(self: *PreEncodedStageBytes, allocator: std.mem.Allocator) void {
        if (self.header_rlp) |b| allocator.free(b);
        if (self.body_rlp) |b| allocator.free(b);
        if (self.receipts_bytes) |b| allocator.free(b);
        self.* = .{};
    }
};

test "StateRootPrep pipelines hashing and immutable parent trie reads on NativeExecutor" {
    if (comptime !enabled) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    const kv_mod = @import("../platform/kv.zig");
    const flat_db = @import("../flat/flat_db.zig");
    const flat_keys = @import("../flat/keys.zig");
    const path_key = @import("../pathtrie/path_key.zig");

    var mem = kv_mod.MemKv.init(allocator);
    defer mem.deinit();
    var db = try flat_db.FlatDb.open(allocator, mem.backend(), .{});
    defer db.deinit();

    var native: native_exec.NativeExecutor = undefined;
    try native.init(allocator, 2);
    defer native.deinit();

    var sm = try state_manager.StateManager.init(allocator, null);
    defer sm.deinit();

    const h0 = db.persistedMarker().hash;
    const h1 = [_]u8{0x51} ** 32;
    const h2 = [_]u8{0x52} ** 32;
    const alice = primitives.Address{ .bytes = [_]u8{0xa1} ** 20 };
    const contract = primitives.Address{ .bytes = [_]u8{0xc2} ** 20 };
    const late_addr = primitives.Address{ .bytes = [_]u8{0xd3} ** 20 };

    // Block 1: seed accounts and storage trie, flush to persisted KV.
    var adapter = state_backend.FlatStateBackend.init(&db, h0);
    sm.attachBackend(adapter.backend());
    try sm.setBalance(alice, 5_000);
    try sm.setBalance(contract, 1_000);
    for (0..32) |i| try sm.setStorage(contract, i, i + 100);
    _ = try fullnode.block_commit.commitBlock(allocator, &db, native.executor(), &sm, .{
        .block_number = 1,
        .block_hash = h1,
        .parent_hash = h0,
    });
    try db.flushTo(h1, true);

    // Block 2: stream dirty writes asynchronously via spawnJoined while an
    // independent advisory task also runs and drains on the same NativeExecutor.
    adapter = state_backend.FlatStateBackend.init(&db, h1);
    sm.attachBackend(adapter.backend());

    const JoinedHarness = struct {
        pool: *native_exec.NativeExecutor,
        join: native_exec.NativeExecutor.Join = .{},

        fn spawn(raw: *anyopaque, task: executor_mod.Task) bool {
            const self: *@This() = @ptrCast(@alignCast(raw));
            return self.pool.spawnJoined(&self.join, task);
        }

        fn joinFn(raw: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.join.wait();
        }
    };
    const AdvisoryProbe = struct {
        ran: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
        fn run(raw: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.ran.store(true, .release);
        }
    };

    var harness = JoinedHarness{ .pool = &native };
    var prep = fullnode.block_commit.StateRootPrep.init(allocator);
    defer prep.deinit();
    try prep.begin(&db, .{
        .ptr = @ptrCast(&harness),
        .spawn = JoinedHarness.spawn,
        .join = JoinedHarness.joinFn,
    }, h1);

    try sm.setBalance(alice, 4_500);
    prep.pushAccount(alice.bytes);
    for (0..16) |i| {
        try sm.setStorage(contract, i, i + 900);
        prep.pushStorage(contract.bytes, i);
    }
    prep.wakeWorker();

    var probe = AdvisoryProbe{};
    try std.testing.expect(native.executor().spawnAdvisory(.{
        .ctx = @ptrCast(&probe),
        .run = AdvisoryProbe.run,
    }));
    native.executor().drain();
    try std.testing.expect(probe.ran.load(.acquire));

    while (prep.processedCount() < 17) std.atomic.spinLoopHint();
    try sm.setBalance(late_addr, 777);

    var prepared_layer = try fullnode.block_commit.buildBlockLayer(allocator, &db, native.executor(), &sm, .{
        .block_number = 2,
        .block_hash = h2,
        .parent_hash = h1,
        .prepared = &prep,
    });
    defer prepared_layer.deinit();

    try std.testing.expectEqual(flat_keys.accountHash(alice.bytes), prep.getAccountHash(alice.bytes).?);
    try std.testing.expectEqual(flat_keys.slotHash(7), prep.getSlotHash(7).?);
    const root_pk = path_key.encodePath(&.{});
    try std.testing.expect(prep.getTrieAccount(root_pk.slice()) != null);
    const stor_root_sk = path_key.encodeStoragePath(flat_keys.accountHash(contract.bytes), &.{});
    try std.testing.expect(prep.getTrieStorage(stor_root_sk.slice()) != null);

    var baseline_layer = try fullnode.block_commit.buildBlockLayer(allocator, &db, native.executor(), &sm, .{
        .block_number = 2,
        .block_hash = h2,
        .parent_hash = h1,
    });
    defer baseline_layer.deinit();

    try std.testing.expectEqualSlices(u8, &baseline_layer.state_root, &prepared_layer.state_root);
    try std.testing.expectEqual(baseline_layer.approx_bytes, prepared_layer.approx_bytes);
    try std.testing.expectEqual(baseline_layer.trie_accounts.count(), prepared_layer.trie_accounts.count());
    try std.testing.expectEqual(baseline_layer.trie_storage.count(), prepared_layer.trie_storage.count());
}

/// Commits a validated Engine/P2P block overlay as a non-canonical `BlockLayer`
/// in `FlatDb.layers` and persists its RLP header/body and lossless receipts
/// in `DiskChainStore`. Only promotion publishes transaction locations.
pub fn stageEngineBlock(
    rt: *runtime_mod.NodeRuntime,
    sm: *if (enabled) state_manager.StateManager else void,
    block: primitives.Block.Block,
    parent_hash: [32]u8,
    receipts: []const primitives.Receipt.Receipt,
    prune_empty: bool,
    prepared_layer: if (enabled) ?flat_layer.BlockLayer else void,
    pre_encoded: ?*PreEncodedStageBytes,
) !void {
    if (comptime !enabled) return;
    var owned_layer = prepared_layer;
    errdefer if (owned_layer) |*l| l.deinit();
    const host = rt.full orelse return;
    const alloc = host.allocator;

    var header_rlp: ?[]u8 = if (pre_encoded) |pe| blk: {
        const b = pe.header_rlp;
        pe.header_rlp = null;
        break :blk b;
    } else null;
    if (header_rlp == null) header_rlp = try primitives.BlockHeader.rlpEncode(&block.header, alloc);
    errdefer if (header_rlp) |b| alloc.free(b);

    var body_rlp: ?[]u8 = if (pre_encoded) |pe| blk: {
        const b = pe.body_rlp;
        pe.body_rlp = null;
        break :blk b;
    } else null;
    if (body_rlp == null) body_rlp = try queries.encodeBlockBodyRlp(alloc, &block);
    errdefer if (body_rlp) |b| alloc.free(b);

    var receipts_bytes: ?[]u8 = if (pre_encoded) |pe| blk: {
        const b = pe.receipts_bytes;
        pe.receipts_bytes = null;
        break :blk b;
    } else null;
    if (receipts_bytes == null) receipts_bytes = try queries.encodeBlockReceipts(alloc, receipts);
    errdefer if (receipts_bytes) |b| alloc.free(b);

    const parent_td: u256 = if (block.header.number > 0) blk: {
        if (host.last_staged_hash) |lh| {
            if (std.mem.eql(u8, &lh, &parent_hash)) break :blk host.last_staged_td;
        }
        break :blk (try host.node.chain.getTotalDifficulty(block.header.number - 1, parent_hash)) orelse 0;
    } else 0;
    const total_difficulty = parent_td +| block.header.difficulty;

    const async_block_persist = (comptime !@import("builtin").single_threaded) and host.bg_block_persist.initialized;
    if (async_block_persist) {
        const layer = if (owned_layer) |l| blk: {
            owned_layer = null;
            break :blk l;
        } else try fullnode.block_commit.buildBlockLayer(host.node.allocator, &host.node.flat, host.node.exec, sm, .{
            .block_number = block.header.number,
            .block_hash = block.hash,
            .parent_hash = parent_hash,
            .expected_state_root = block.header.state_root,
            .prune_empty = prune_empty,
        });
        const inserted = try fullnode.block_commit.stageLayer(&host.node.flat, layer, block.header.state_root);
        host.bg_block_persist.enqueue(
            block.header.number,
            block.hash,
            total_difficulty,
            header_rlp.?,
            body_rlp.?,
            receipts_bytes.?,
        ) catch |err| {
            if (inserted) host.node.flat.layers.removeLayer(block.hash);
            return err;
        };
        header_rlp = null;
        body_rlp = null;
        receipts_bytes = null;
        sm.resetOverlay();
        if (host.node.flat.layers.count() >= host.node.options.max_unpersisted_layers) {
            try host.drainBackgroundFlush();
            try host.node.flushRetainingWindow(false);
        }
    } else {
        defer if (header_rlp) |b| alloc.free(b);
        defer if (body_rlp) |b| alloc.free(b);
        defer if (receipts_bytes) |b| alloc.free(b);
        const bundle = chain_store.BlockBundle{
            .number = block.header.number,
            .hash = block.hash,
            .header_rlp = header_rlp.?,
            .body_rlp = body_rlp.?,
            .receipts_bytes = receipts_bytes.?,
            .canonical = false,
            .logs_bloom = block.header.logs_bloom,
            .total_difficulty = total_difficulty,
            .tx_hashes = &.{},
        };
        if (owned_layer) |layer| {
            owned_layer = null;
            _ = try host.node.commitPreparedLayer(sm, layer, block.header.state_root, bundle, false);
        } else {
            _ = try host.node.commitBlock(sm, .{
                .block_number = block.header.number,
                .block_hash = block.hash,
                .parent_hash = parent_hash,
                .expected_state_root = block.header.state_root,
                .prune_empty = prune_empty,
            }, bundle, false);
        }
    }
    host.last_staged_hash = block.hash;
    host.last_staged_td = total_difficulty;
    host.staged_hashes.remember(&block, receipts);
}

pub const PromoteFinality = struct {
    apply: bool = false,
    safe_hash: ?[32]u8 = null,
    finalized_hash: ?[32]u8 = null,
};

/// Switches `FullNode` canonical head atomically (both extension and reorgs),
/// updates canonical pointers / `tx_index` / `log_blooms` in `DiskChainStore`,
/// and re-attaches `rt.state` to the new tip with zero RAM hydration.
pub fn promoteEngineHead(
    rt: *runtime_mod.NodeRuntime,
    head_hash: [32]u8,
    head_number: u64,
    previous_head_hash: ?[32]u8,
    previous_head_number: u64,
    finality: PromoteFinality,
) !void {
    if (comptime !enabled) return;
    const host = rt.full orelse return;
    // After an unclean shutdown the runtime head restarts at the persisted
    // marker while `DiskChainStore` still holds canonical pointers above it.
    // Those heights are part of the old canonical chain too: a reorg must
    // disconnect them, or stale canonical hashes survive above the new head.
    const old_canonical_max = if (host.node.chain.head) |disk_head|
        @max(previous_head_number, disk_head.number)
    else
        previous_head_number;

    var arena_state = std.heap.ArenaAllocator.init(rt.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Collect newly canonical blocks walking back from `head_hash` to the fork point.
    var rev_new = std.ArrayListUnmanaged(chain_store.CanonicalBlockMeta).empty;
    var cursor_hash = head_hash;
    var cursor_num = head_number;
    var common_ancestor_num: ?u64 = null;
    while (true) {
        if (try host.node.chain.getCanonicalHash(cursor_num)) |existing| {
            if (std.mem.eql(u8, &existing, &cursor_hash)) {
                common_ancestor_num = cursor_num;
                break;
            }
        }
        const blk = try loadLocalOrDiskBlock(arena, rt, host, cursor_num, cursor_hash) orelse break;
        // Promotion consumes the borrowed slice synchronously. No payload
        // can replace it while we walk the ancestry and write the batch.
        const tx_hashes = host.staged_hashes.lookup(&blk) orelse try queries.collectTxHashes(arena, &blk);
        try rev_new.append(arena, .{
            .number = blk.header.number,
            .hash = blk.hash,
            .logs_bloom = blk.header.logs_bloom,
            .tx_hashes = tx_hashes,
        });
        if (blk.header.number == 0) break;
        cursor_hash = blk.header.parent_hash;
        cursor_num = blk.header.number - 1;
    }

    // Reverse into ascending order.
    std.mem.reverse(chain_store.CanonicalBlockMeta, rev_new.items);

    // Collect disconnected tx hashes from old canonical heights above the fork point.
    var disconnected = std.ArrayListUnmanaged([32]u8).empty;
    if (previous_head_hash != null) {
        const start_num = if (common_ancestor_num) |ca| ca + 1 else 0;
        var n = start_num;
        while (n <= old_canonical_max) : (n += 1) {
            const old_hash = (try host.node.chain.getCanonicalHash(n)) orelse continue;
            if (try loadLocalOrDiskBlock(arena, rt, host, n, old_hash)) |old_blk| {
                const old_txs = try queries.collectTxHashes(arena, &old_blk);
                try disconnected.appendSlice(arena, old_txs);
            }
        }
    }

    // Reject any reorg that would disconnect the finalized canonical block.
    if (host.node.chain.finalized) |fin| {
        if (head_number < fin.number) return error.FinalizedRewindForbidden;
        if (common_ancestor_num) |ca| {
            if (ca < fin.number) return error.FinalizedRewindForbidden;
        }
    }

    const next_safe: ?chain_store.BlockPointer = if (finality.apply)
        resolveBlockPointer(rt, host, finality.safe_hash)
    else if (host.node.chain.safe) |s| blk: {
        const safe_disconnected = if (common_ancestor_num) |ca|
            s.number > ca and (s.number > head_number or !std.mem.eql(u8, &s.hash, &head_hash))
        else
            s.number > head_number;
        break :blk if (safe_disconnected) host.node.chain.finalized else s;
    } else null;

    const next_finalized: ?chain_store.BlockPointer = if (finality.apply)
        resolveBlockPointer(rt, host, finality.finalized_hash)
    else
        host.node.chain.finalized;

    // Payloads staged between two forkchoices can finalize more blocks than
    // startup replays. Then write head, state and finality in that order: a
    // stop after any of the three batches leaves a datadir that opens.
    const new_head = chain_store.BlockPointer{ .number = head_number, .hash = head_hash };
    const state_first = try rewind.finalityNeedsState(host, head_hash, next_finalized);
    const is_reorg_or_shorten = disconnected.items.len > 0 or (previous_head_hash != null and old_canonical_max > head_number);
    const async_tx_index = comptime !@import("builtin").single_threaded;
    // Guarantee strict WAL ordering (staged header/body/receipts always land
    // before canonical head metadata). By the time FCU arrives over Engine RPC,
    // bg_block_persist has usually already finished during the HTTP gap (~0 us).
    try host.drainBackgroundBlockPersist();
    const defer_tx_index = async_tx_index and !is_reorg_or_shorten and !state_first and rev_new.items.len == 1 and rev_new.items[0].tx_hashes.len > 0;
    if (is_reorg_or_shorten or state_first) {
        try host.drainBackgroundTxIndex();
    }
    if (defer_tx_index) {
        try host.node.chain.promoteCanonicalChainMetaOnly(
            rev_new.items,
            disconnected.items,
            if (previous_head_hash != null) old_canonical_max else null,
            new_head,
            next_safe,
            next_finalized,
            false,
        );
        try host.bg_tx_index.enqueue(rev_new.items[0].number, rev_new.items[0].tx_hashes);
    } else {
        try host.node.chain.promoteCanonicalChain(
            rev_new.items,
            disconnected.items,
            if (previous_head_hash != null) old_canonical_max else null,
            new_head,
            next_safe,
            if (state_first) null else next_finalized,
            false,
        );
    }

    host.node.head_hash = head_hash;
    host.node.head_number = head_number;
    rt.state.resetOverlay();
    overrides.discardHead(rt);
    host.node.attachStateManager(&rt.state, head_hash);
    // Once promotion committed, both in-memory views must follow the disk
    // head even when the next batch fails. Retrying that head completes it.
    try host.pollBackgroundFlush();
    if (state_first) {
        try host.drainBackgroundFlush();
        try host.node.flat.flushTo(next_finalized.?.hash, false);
        try host.node.chain.setForkchoice(new_head, next_safe, next_finalized, false);
        log.info(.rpc, "fullnode_finality_recorded_after_state finalized={} head={}", .{
            next_finalized.?.number,
            head_number,
        });
    }
    if (host.node.flat.layers.count() >= host.node.options.max_unpersisted_layers) {
        try host.drainBackgroundFlush();
        if (host.node.flat.layers.count() >= host.node.options.max_unpersisted_layers) {
            try host.node.flushRetainingWindow(false);
        }
    }
    pruneRamBlocks(rt, host);
}

/// A repeated forkchoice can advance finality without moving the head.
pub fn prepareCurrentFinality(rt: *runtime_mod.NodeRuntime, finality: PromoteFinality) !void {
    if (comptime !enabled) return;
    const host = rt.full orelse return;
    if (!finality.apply) return;
    const fin = resolveBlockPointer(rt, host, finality.finalized_hash) orelse return;
    try host.pollBackgroundFlush();
    if (try rewind.finalityNeedsState(host, host.node.head_hash, fin)) {
        try host.drainBackgroundFlush();
        try host.node.flat.flushTo(fin.hash, false);
    }
}

pub const rewind = @import("runtime_full_rewind.zig");
/// Dev state overrides, which no block layer carries.
pub const overrides = @import("runtime_full_overrides.zig");
pub const PersistedRewindSnapshot = rewind.PersistedRewindSnapshot;
pub const beginPersistedRewind = rewind.beginPersistedRewind;
pub const rollbackPersistedRewind = rewind.rollbackPersistedRewind;
pub const resyncHeadToPersisted = rewind.resyncHeadToPersisted;
pub const pruneRamBlocks = rewind.pruneRamBlocks;
pub const ram_recent_window = rewind.ram_recent_window;
pub const ram_block_retention_bound = rewind.ram_block_retention_bound;

/// Persists `safe` and `finalized` forkchoice pointers in `DiskChainStore` and
/// batches finalized `FlatDb` writes at 16 layers, or four when a long
/// unfinalized chain keeps the layer count high. At that threshold,
/// branches, staged descendants and retention pressure force a flush.
/// In the meantime,
/// `hasExecutableState` immediately enforces the finalized floor. Periodic
/// durable checkpoints cover each 256-block boundary, including jumps.
pub fn syncFinalityHeads(
    rt: *runtime_mod.NodeRuntime,
    safe_hash: ?[32]u8,
    finalized_hash: ?[32]u8,
) void {
    if (comptime !enabled) return;
    const host = rt.full orelse return;

    const safe_ptr = resolveBlockPointer(rt, host, safe_hash);
    const fin_ptr = resolveBlockPointer(rt, host, finalized_hash);
    const head_ptr = chain_store.BlockPointer{ .number = host.node.head_number, .hash = host.node.head_hash };
    if (!forkchoiceMatches(host.node.chain.head, head_ptr) or
        !optPointerEql(host.node.chain.safe, safe_ptr) or
        !optPointerEql(host.node.chain.finalized, fin_ptr))
    {
        host.node.chain.setForkchoice(head_ptr, safe_ptr, fin_ptr, false) catch |err| {
            log.warn(.startup, "fullnode_forkchoice_persist_failed error={s}", .{@errorName(err)});
            return;
        };
    }

    const fin = host.node.chain.finalized orelse return;
    checkpointFinality(host, fin) catch |err| {
        log.warn(.startup, "fullnode_finalized_flush_failed error={s}", .{@errorName(err)});
    };
}

const delayed_batch_threshold = 32;

fn checkpointFinality(host: *FullNodeHost, fin: chain_store.BlockPointer) !void {
    const db = &host.node.flat;
    try host.pollBackgroundFlush();
    const durable = fin.number / 256 > host.synced_finalized / 256;
    if (durable) {
        try host.drainBackgroundBlockPersist();
        try host.drainBackgroundTxIndex();
        try host.drainBackgroundFlush();
    } else if (host.bg_flush.isActive() and db.layers.count() < host.node.options.max_unpersisted_layers -| 4) {
        // Let the in-flight non-durable background flush finish asynchronously
        // instead of stalling block N+1 synchronously!
        return;
    }
    if (fin.number <= @max(db.persistedMarker().number, host.bg_flush.targetNumber())) {
        // Retention pressure can write the state before it is finalized.
        // Sync the existing log, including the new forkchoice pointers.
        if (!durable) return;
        try db.kv.write(&.{}, true);
    } else {
        const layer = db.layers.layers.get(fin.hash) orelse return;
        const count = db.layers.count();
        const has_sibling = std.mem.eql(u8, &fin.hash, &host.node.head_hash) and count > layer.layer_depth;
        const has_branch = if (db.layers.layers.get(host.node.head_hash)) |head| head.layer_depth != count else true;
        const retention_pressure = count >= host.node.options.max_unpersisted_layers -| 1;
        if (!durable and layer.layer_depth < 16 and !has_sibling) {
            if (count < delayed_batch_threshold) return;
            // A straight chain can have many descendants above finality.
            // Only the finalized prefix is flushable. Keep that batch short
            // and leave room for the next import before the retention limit.
            if (layer.layer_depth < 4 and !retention_pressure and !has_branch) {
                return;
            }
        }
        // Flush synchronously on durable checkpoints, side-branch eviction,
        // retention pressure, or small partial-prefix batches (< 16 layers).
        // Full 16+ layer epoch flushes run asynchronously off the critical path.
        if (durable or has_sibling or has_branch or retention_pressure or layer.layer_depth < 16 or @import("builtin").single_threaded) {
            try host.drainBackgroundFlush();
            try db.flushTo(fin.hash, durable);
        } else {
            // Drain any previous in-flight flush before preparing the next epoch.
            try host.drainBackgroundFlush();
            if (fin.number > db.persistedMarker().number) {
                if (try db.beginAsyncFlushTo(fin.hash)) |prep| {
                    host.bg_flush.start(db.kv, prep, fin.number) catch {
                        // Fall back to synchronous flush if thread spawn fails.
                        db.abortFlush(prep);
                        try db.flushTo(fin.hash, false);
                    };
                }
            }
        }
    }
    if (durable) host.synced_finalized = fin.number;
}

fn forkchoiceMatches(existing: ?chain_store.BlockPointer, target: chain_store.BlockPointer) bool {
    const cur = existing orelse return false;
    return cur.number == target.number and std.mem.eql(u8, &cur.hash, &target.hash);
}

fn optPointerEql(a: ?chain_store.BlockPointer, b: ?chain_store.BlockPointer) bool {
    if (a == null and b == null) return true;
    if (a == null or b == null) return false;
    return a.?.number == b.?.number and std.mem.eql(u8, &a.?.hash, &b.?.hash);
}

/// Commits a locally mined block from `rt.state` into `FullNode` with real
/// body/receipts/tx_index and resets `rt.state` overlay RAM back to zero.
pub fn commitMinedBlock(
    rt: *runtime_mod.NodeRuntime,
    block: primitives.Block.Block,
    parent_hash: [32]u8,
    receipts: []const primitives.Receipt.Receipt,
    prune_empty: bool,
) !void {
    if (comptime !enabled) return;
    const host = rt.full orelse return;
    const header_rlp = try primitives.BlockHeader.rlpEncode(&block.header, rt.allocator);
    defer rt.allocator.free(header_rlp);
    const body_rlp = try queries.encodeBlockBodyRlp(rt.allocator, &block);
    defer rt.allocator.free(body_rlp);
    const receipts_bytes = try queries.encodeBlockReceipts(rt.allocator, receipts);
    defer rt.allocator.free(receipts_bytes);
    const tx_hashes = try queries.collectTxHashes(rt.allocator, &block);
    defer rt.allocator.free(tx_hashes);

    const parent_td: u256 = if (block.header.number > 0)
        (try host.node.chain.getTotalDifficulty(block.header.number - 1, parent_hash)) orelse 0
    else
        0;

    _ = try host.node.commitBlock(&rt.state, .{
        .block_number = block.header.number,
        .block_hash = block.hash,
        .parent_hash = parent_hash,
        .expected_state_root = block.header.state_root,
        .prune_empty = prune_empty,
    }, .{
        .number = block.header.number,
        .hash = block.hash,
        .header_rlp = header_rlp,
        .body_rlp = body_rlp,
        .receipts_bytes = receipts_bytes,
        .canonical = true,
        .logs_bloom = block.header.logs_bloom,
        .total_difficulty = parent_td +| block.header.difficulty,
        .tx_hashes = tx_hashes,
    }, true);
    rt.head_block_number = block.header.number;
    // The block consumed the overrides, and its own record now keeps them.
    rt.historical_prestate_dirty = false;
    rt.flat_overrides_unsaved = false;
    rt.flat_block_unsaved = true;
}

/// Writes locally mined blocks and dev overrides to the datadir. Runs after
/// each request or interval tick that made one. A consensus client sends
/// Engine API blocks again after a crash, so those may wait in memory. Nothing
/// can send a locally mined block again.
pub fn persistLocalHead(rt: *runtime_mod.NodeRuntime) !void {
    if (comptime !enabled) return;
    const host = rt.full orelse return;
    // Blocks first: the override record names the head it applies to. An
    // override alone must not flush, because a flush drops every sibling of an
    // unfinalized Engine API head.
    if (rt.flat_block_unsaved) try host.node.flushHead(true);
    rt.flat_block_unsaved = false;
    if (rt.flat_overrides_unsaved) try overrides.saveHead(rt);
    rt.flat_overrides_unsaved = false;
}

/// Fills up to 256 ancestor canonical hashes from `DiskChainStore` so
/// `BLOCKHASH` works immediately after cold reopen or snap pivot adoption.
pub fn fillRecentBlockHashes(
    rt: *runtime_mod.NodeRuntime,
    execution_block_number: u64,
    out: *[256][32]u8,
) !?[]const [32]u8 {
    if (comptime !enabled) return null;
    const host = rt.full orelse return null;
    const hashes = try queries.fillRecentCanonicalHashes(&host.node.chain, execution_block_number, out);
    if (hashes.len == 0 and execution_block_number > 0) return null;
    return hashes;
}

/// Fills up to 256 ancestor hashes ending at `tip_hash` (canonical or side-branch)
/// across RAM and `DiskChainStore` in oldest-to-newest order.
pub fn fillRecentBlockHashesFromTip(
    rt: *runtime_mod.NodeRuntime,
    tip_hash: [32]u8,
    out: *[256][32]u8,
) !?[]const [32]u8 {
    if (comptime !enabled) return null;
    const host = rt.full orelse return null;
    return try queries.fillRecentBlockHashesFromTip(rt.allocator, &host.node.chain, &rt.blockchain, tip_hash, out);
}

/// Ensures a persisted block in `DiskChainStore` is present in `rt.blockchain`
/// when an Engine API payload or reorg references an ancestor below the
/// cold-reopened head.
pub fn ensureLocalBlock(rt: *runtime_mod.NodeRuntime, hash: [32]u8) !?primitives.Block.Block {
    if (comptime !enabled) return null;
    if (rt.blockchain.getBlockLocal(hash)) |blk| return blk;
    const host = rt.full orelse return null;
    var decoded = (queries.loadBlockByHash(rt.allocator, &host.node.chain, hash) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => null,
    }) orelse return null;
    var transferred = false;
    defer if (!transferred) decoded.deinit(rt.allocator);

    try rt.owned_block_bodies.ensureUnusedCapacity(rt.allocator, 1);
    try rt.blockchain.block_store.blocks.put(decoded.block.hash, decoded.block);
    _ = rt.blockchain.block_store.orphans.remove(decoded.block.hash);
    if (try host.node.chain.getCanonicalHash(decoded.block.header.number)) |canon| {
        if (std.mem.eql(u8, &canon, &decoded.block.hash)) {
            try rt.blockchain.block_store.canonical_chain.put(decoded.block.header.number, decoded.block.hash);
        }
    }
    rt.owned_block_bodies.appendAssumeCapacity(decoded.owned_body);
    transferred = true;
    return decoded.block;
}

/// Adopts a pivot after streaming trie construction and healing.
pub fn adoptVerifiedSnapPivot(
    rt: *runtime_mod.NodeRuntime,
    pivot_number: u64,
    pivot_hash: [32]u8,
    pivot_state_root: [32]u8,
    header_rlp: []const u8,
    body_rlp: []const u8,
    receipts_bytes: []const u8,
    total_difficulty: u256,
) !void {
    if (comptime !enabled) return error.DataDirUnsupportedMode;
    try adoptPivotBundle(rt, .{
        .number = pivot_number,
        .hash = pivot_hash,
        .header_rlp = header_rlp,
        .body_rlp = body_rlp,
        .receipts_bytes = receipts_bytes,
        .total_difficulty = total_difficulty,
    }, pivot_state_root, true);
}

/// Adopts a verified `FlatSnapSink` pivot directly into `FullNode` and binds
/// `rt.state` to execute `pivot + 1` with zero preimage gap.
pub fn adoptSnapPivot(
    rt: *runtime_mod.NodeRuntime,
    pivot_number: u64,
    pivot_hash: [32]u8,
    pivot_state_root: [32]u8,
    header_rlp: []const u8,
    body_rlp: []const u8,
    receipts_bytes: []const u8,
    total_difficulty: u256,
) !void {
    if (comptime !enabled) return error.DataDirUnsupportedMode;
    try adoptPivotBundle(rt, .{
        .number = pivot_number,
        .hash = pivot_hash,
        .header_rlp = header_rlp,
        .body_rlp = body_rlp,
        .receipts_bytes = receipts_bytes,
        .total_difficulty = total_difficulty,
    }, pivot_state_root, false);
}

pub fn adoptPivotBundle(
    rt: *runtime_mod.NodeRuntime,
    bundle: if (enabled) chain_store.BlockBundle else void,
    root: [32]u8,
    built: bool,
) !void {
    if (comptime !enabled) return error.DataDirUnsupportedMode;
    const host = rt.full orelse return error.DataDirUnsupportedMode;
    try host.node.adoptPivot(bundle, root, built);
    rt.state.resetOverlay();
    host.node.attachStateManager(&rt.state, bundle.hash);
    try restoreHeadOnReopen(rt, host);
}

fn restoreHeader(rt: *runtime_mod.NodeRuntime, hdr: *const primitives.BlockHeader.BlockHeader) void {
    rt.head_block_timestamp = hdr.timestamp;
    if (!rt.dev_runtime.config.block_gas_limit_overridden and hdr.gas_limit > 0) {
        rt.dev_runtime.config.block_gas_limit = hdr.gas_limit;
    }
    if (hdr.base_fee_per_gas) |bf| {
        const child_fork = rt.hardforkAt(hdr.number + 1, hdr.timestamp + 1);
        rt.base_fee = if (child_fork.isAtLeast(.LONDON))
            block_builder.expectedBaseFeePerGas(hdr) catch bf
        else
            bf;
    }
    if (hdr.excess_blob_gas) |excess| {
        rt.blob_base_fee = blob_fee.blobBaseFeeAt(rt.hardfork_config, hdr.number, hdr.timestamp, excess);
    }
}

/// A delayed batch can leave a few finalized layers behind after a crash.
/// Finish only the verified prefix before accepting new payloads. The saved
/// canonical index stays in place until forkchoice validates a new head.
pub fn finishRecoveredBatch(rt: *runtime_mod.NodeRuntime) !void {
    if (comptime !enabled) return;
    const host = rt.full orelse return;
    const node = &host.node;
    const saved = node.chain.head orelse return;
    const marker = node.flat.persistedMarker();
    // Below the delayed-write threshold preserve the short-window restart
    // contract: the marker remains the head with finalized layers in RAM.
    if (saved.number -| marker.number < delayed_batch_threshold) return;
    const fin = node.chain.finalized orelse return;
    if (node.head_number >= fin.number or fin.number <= marker.number) return;
    const block = rt.blockchain.getBlockLocal(fin.hash) orelse return error.MissingCanonicalBlock;
    try node.flat.flushTo(fin.hash, false);
    node.head_hash = fin.hash;
    node.head_number = fin.number;
    rt.state.resetOverlay();
    node.attachStateManager(&rt.state, fin.hash);
    rt.head_block_number = fin.number;
    restoreHeader(rt, &block.header);
    rt.blockchain.block_store.cached_head = fin.number;
    rt.blockchain.block_store.cached_head_count = rt.blockchain.block_store.canonical_chain.count();
}

fn restoreHeadOnReopen(rt: *runtime_mod.NodeRuntime, host: *FullNodeHost) !void {
    rt.head_block_number = host.node.head_number;
    if (host.node.chain.safe) |s| rt.engine_safe_hash = s.hash;
    if (host.node.chain.finalized) |f| rt.engine_finalized_hash = f.hash;

    // Load persisted head block (O(1): single block, never hydrating 1..head-1).
    var decoded = queries.loadBlockByNumberAndHash(
        rt.allocator,
        &host.node.chain,
        host.node.head_number,
        host.node.head_hash,
    ) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => blk: {
            log.warn(.startup, "fullnode_restore_head_decode_failed number={} error={s}", .{
                host.node.head_number,
                @errorName(err),
            });
            break :blk null;
        },
    };
    if (decoded) |*d| {
        var owned_transferred = false;
        defer if (!owned_transferred) d.deinit(rt.allocator);

        restoreHeader(rt, &d.block.header);

        // Seed head block cleanly into `rt.blockchain` without orphan status so
        // `getBlockByNumber(head)` and parent lookups work immediately in O(1).
        try rt.owned_block_bodies.ensureUnusedCapacity(rt.allocator, 1);
        try rt.blockchain.block_store.blocks.put(d.block.hash, d.block);
        _ = rt.blockchain.block_store.orphans.remove(d.block.hash);
        try rt.blockchain.block_store.canonical_chain.put(d.block.header.number, d.block.hash);
        rt.blockchain.block_store.cached_head = d.block.header.number;
        rt.blockchain.block_store.cached_head_count = rt.blockchain.block_store.canonical_chain.count();
        rt.owned_block_bodies.appendAssumeCapacity(d.owned_body);
        owned_transferred = true;
    }
}

pub fn loadLocalOrDiskBlock(
    arena: std.mem.Allocator,
    rt: *runtime_mod.NodeRuntime,
    host: *FullNodeHost,
    number: u64,
    hash: [32]u8,
) !?primitives.Block.Block {
    if (rt.blockchain.getBlockLocal(hash)) |blk| return blk;
    const decoded = queries.loadBlockByNumberAndHash(arena, &host.node.chain, number, hash) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return null,
    };
    return if (decoded) |d| d.block else null;
}

fn resolveBlockPointer(
    rt: *runtime_mod.NodeRuntime,
    host: *FullNodeHost,
    maybe_hash: ?[32]u8,
) ?chain_store.BlockPointer {
    const hash = maybe_hash orelse return null;
    if (rt.blockchain.getBlockLocal(hash)) |blk| {
        return .{ .number = blk.header.number, .hash = hash };
    }
    const num = (host.node.chain.getBlockNumberByHash(hash) catch return null) orelse return null;
    return .{ .number = num, .hash = hash };
}

fn seedGenesisFromRuntime(rt: *runtime_mod.NodeRuntime, host: *FullNodeHost) !void {
    try identity.record(rt, host);
    const genesis_block = (try rt.blockchain.getBlockByNumber(0)) orelse return error.MissingGenesisBlock;
    const header_rlp = try primitives.BlockHeader.rlpEncode(&genesis_block.header, rt.allocator);
    defer rt.allocator.free(header_rlp);
    const body_rlp = try queries.encodeBlockBodyRlp(rt.allocator, &genesis_block);
    defer rt.allocator.free(body_rlp);
    const receipts_bytes = try queries.encodeBlockReceipts(rt.allocator, &.{});
    defer rt.allocator.free(receipts_bytes);

    const parent_zero = [_]u8{0} ** 32;
    _ = try host.node.commitBlock(&rt.state, .{
        .block_number = 0,
        .block_hash = genesis_block.hash,
        .parent_hash = parent_zero,
        .prune_empty = false,
    }, .{
        .number = 0,
        .hash = genesis_block.hash,
        .header_rlp = header_rlp,
        .body_rlp = body_rlp,
        .receipts_bytes = receipts_bytes,
        .logs_bloom = genesis_block.header.logs_bloom,
        .total_difficulty = genesis_block.header.difficulty,
    }, true);
    try host.node.flushHead(true);
    log.info(.startup, "fullnode_genesis_seeded head_hash=0x{x}", .{genesis_block.hash});
}

test {
    if (comptime enabled) _ = @import("runtime_full_queries.zig");
}

fn importEra1Directory(rt: *runtime_mod.NodeRuntime, host: *FullNodeHost, dir_path: []const u8) !void {
    var dir = try std.fs.cwd().openDir(dir_path, .{ .iterate = true });
    defer dir.close();

    var names = std.ArrayList([]u8){};
    defer {
        for (names.items) |n| rt.allocator.free(n);
        names.deinit(rt.allocator);
    }
    var it = dir.iterate();
    while (try it.next()) |entry| {
        if (entry.kind != .file) continue;
        if (!std.mem.endsWith(u8, entry.name, ".era1")) continue;
        try names.append(rt.allocator, try rt.allocator.dupe(u8, entry.name));
    }
    std.mem.sort([]u8, names.items, {}, struct {
        fn less(_: void, a: []u8, b: []u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.less);

    for (names.items) |name| {
        const bytes = try dir.readFileAlloc(rt.allocator, name, 256 * 1024 * 1024);
        defer rt.allocator.free(bytes);
        const rep = try fullnode.era1_import.importEra1Bytes(rt.allocator, &host.node, bytes, .{
            .chain_id = rt.chain_id,
            .hardfork_config = rt.hardfork_config,
            .backend = evm_backend.default_backend,
        });
        rt.head_block_number = host.node.head_number;
        log.info(.startup, "era1_epoch_imported file={s} blocks={} head={}", .{
            name,
            rep.blocks_imported,
            rep.last_block,
        });
    }
}

test "cache budget is bounded by the address space of the process" {
    for ([_][3]u32{
        // requested, 64-bit, 32-bit
        .{ 0, 16, 16 },
        .{ 32, 32, 32 },
        .{ 512, 512, 512 },
        .{ 513, 513, 512 },
        .{ 2048, 2048, 512 },
        .{ std.math.maxInt(u32), std.math.maxInt(u32), 512 },
    }) |case| {
        try std.testing.expectEqual(case[1], effectiveCacheMb(case[0], 64));
        try std.testing.expectEqual(case[2], effectiveCacheMb(case[0], 32));
    }
}

test "staged transaction hashes invalidate on mismatched or oversized captures" {
    var cache = StagedHashes{};
    var block: primitives.Block.Block = undefined;
    block.header.number = 1;
    block.hash = [_]u8{1} ** 32;
    const txs = try std.testing.allocator.alloc(primitives.BlockBody.TransactionData, cache.hashes.len + 1);
    defer std.testing.allocator.free(txs);
    const receipts = try std.testing.allocator.alloc(primitives.Receipt.Receipt, txs.len);
    defer std.testing.allocator.free(receipts);
    for (receipts, 0..) |*receipt, i| {
        receipt.block_hash = block.hash;
        receipt.block_number = block.header.number;
        receipt.transaction_index = @intCast(i);
        receipt.transaction_hash = [_]u8{@truncate(i)} ** 32;
    }
    const n = cache.hashes.len;
    block.body.transactions = txs[0..n];
    cache.remember(&block, receipts[0..n]);
    try std.testing.expectEqual(receipts[n - 1].transaction_hash, cache.lookup(&block).?[n - 1]);
    block.body.transactions = txs;
    try std.testing.expect(cache.lookup(&block) == null);
    cache.remember(&block, receipts);
    block.body.transactions = txs[0..n];
    try std.testing.expect(cache.lookup(&block) == null);

    cache.remember(&block, receipts[0..n]);
    receipts[n - 1].transaction_index = 0;
    cache.remember(&block, receipts[0..n]);
    try std.testing.expect(cache.lookup(&block) == null);
    cache.remember(&block, receipts[0..1]);
    try std.testing.expect(cache.lookup(&block) == null);
}
