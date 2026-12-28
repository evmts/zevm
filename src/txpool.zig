const std = @import("std");
const primitives = @import("primitives");
const tx_encoding = @import("transaction_encoding.zig");

/// Maximum number of transactions the pool stores.
pub const MAX_POOL_TXS: usize = 4096;
/// Maximum bytes the pool stores, counting raw envelopes, calldata copies,
/// blob versioned hashes, and blob sidecars.
pub const MAX_POOL_BYTES: usize = 64 * 1024 * 1024;
/// Maximum number of transactions one sender may hold in the pool.
pub const MAX_PER_SENDER: usize = 64;
/// Maximum distance between a transaction's nonce and its sender's base nonce.
pub const MAX_NONCE_GAP: u64 = 64;
/// Minimum fee bump, in percent, for a replacement transaction.
pub const REPLACEMENT_BUMP_PERCENT: u256 = 10;
/// Minimum fee bump, in percent, for a replacement blob transaction.
pub const BLOB_REPLACEMENT_BUMP_PERCENT: u256 = 100;

pub const AddError = error{
    /// The replacement does not raise every fee by the required bump, or it
    /// switches between a blob and a non-blob transaction.
    ReplacementUnderpriced,
    /// The pool holds `MAX_POOL_TXS` transactions or `MAX_POOL_BYTES` bytes.
    TxPoolFull,
    /// The sender already holds `MAX_PER_SENDER` transactions.
    SenderLimitExceeded,
    /// The nonce is more than `MAX_NONCE_GAP` above the sender's base nonce.
    NonceGapTooLarge,
    OutOfMemory,
};

pub const EntryStatus = enum {
    pending,
    queued,
};

pub const PooledTransaction = struct {
    sender: primitives.Address,
    nonce: u64,
    gas_limit: u64,
    max_fee_per_gas: u256,
    max_priority_fee_per_gas: u256 = 0,
    max_fee_per_blob_gas: ?u256 = null,
    receipt_type: primitives.Receipt.TransactionType = .legacy,
    hash: [32]u8,
    to: ?primitives.Address = null,
    value: u256 = 0,
    input: []const u8 = &.{},
    raw: []const u8 = &.{},
    blob_versioned_hashes: []const [32]u8 = &.{},
    blob_sidecars: []const tx_encoding.BlobSidecar = &.{},
    v: u64 = 0,
    r: [32]u8 = @as([32]u8, @splat(0)),
    s: [32]u8 = @as([32]u8, @splat(0)),
};

const SenderNonceKey = struct {
    sender: [20]u8,
    nonce: u64,
};

const BlobSidecarLocator = struct {
    tx_index: usize,
    sidecar_index: usize,
};

/// A sender's next executable nonce as the pool knows it.
const BaseNonce = struct {
    nonce: u64,
    /// True when the entry was created by `setNonce` or `add`, whose callers
    /// rely on the pool to remember the nonce between transactions. False
    /// when it was created by `addWithBaseNonce`, whose caller supplies the
    /// nonce on every insert; such an entry is dropped with the sender's last
    /// pooled transaction so it cannot outlive the transactions it describes.
    retained: bool,
    /// Number of transactions this sender currently holds in the pool (O(1) limit & drop check).
    tx_count: u32 = 0,
};

pub const TransactionPool = struct {
    allocator: std.mem.Allocator,
    transactions: std.ArrayList(PooledTransaction),
    base_nonces: std.AutoHashMapUnmanaged([20]u8, BaseNonce),
    sender_nonce_index: std.AutoHashMapUnmanaged(SenderNonceKey, usize),
    hash_index: std.AutoHashMapUnmanaged([32]u8, usize),
    blob_hash_index: std.AutoHashMapUnmanaged([32]u8, BlobSidecarLocator),
    duplicate_hash_count: usize = 0,
    /// Running total of `storedBytes(tx)` across all pooled transactions (O(1) accounting).
    total_bytes: usize = 0,

    pub fn init(allocator: std.mem.Allocator) TransactionPool {
        return .{
            .allocator = allocator,
            .transactions = .empty,
            .base_nonces = .{},
            .sender_nonce_index = .{},
            .hash_index = .{},
            .blob_hash_index = .{},
            .duplicate_hash_count = 0,
            .total_bytes = 0,
        };
    }

    pub fn deinit(self: *TransactionPool) void {
        self.clear();
        self.transactions.deinit(self.allocator);
        self.base_nonces.deinit(self.allocator);
        self.sender_nonce_index.deinit(self.allocator);
        self.hash_index.deinit(self.allocator);
        self.blob_hash_index.deinit(self.allocator);
    }

    pub fn clear(self: *TransactionPool) void {
        for (self.transactions.items) |tx| {
            self.freeStoredTransaction(tx);
        }
        self.transactions.clearRetainingCapacity();
        self.base_nonces.clearRetainingCapacity();
        self.sender_nonce_index.clearRetainingCapacity();
        self.hash_index.clearRetainingCapacity();
        self.blob_hash_index.clearRetainingCapacity();
        self.duplicate_hash_count = 0;
        self.total_bytes = 0;
    }

    pub fn clone(self: *const TransactionPool, allocator: std.mem.Allocator) !TransactionPool {
        var out = TransactionPool.init(allocator);
        errdefer out.deinit();

        try out.base_nonces.ensureTotalCapacity(allocator, self.base_nonces.count());
        var bn_it = self.base_nonces.iterator();
        while (bn_it.next()) |entry| {
            out.base_nonces.putAssumeCapacity(entry.key_ptr.*, entry.value_ptr.*);
        }

        try out.transactions.ensureTotalCapacity(allocator, self.transactions.items.len);
        try out.sender_nonce_index.ensureTotalCapacity(allocator, @intCast(self.transactions.items.len));
        try out.hash_index.ensureTotalCapacity(allocator, @intCast(self.transactions.items.len));
        if (self.blob_hash_index.count() > 0) {
            try out.blob_hash_index.ensureTotalCapacity(allocator, self.blob_hash_index.count());
        }
        out.duplicate_hash_count = self.duplicate_hash_count;
        out.total_bytes = self.total_bytes;

        for (self.transactions.items, 0..) |tx, idx| {
            const cloned = try cloneTransaction(allocator, tx);
            errdefer out.freeStoredTransaction(cloned);
            out.transactions.appendAssumeCapacity(cloned);
            out.sender_nonce_index.putAssumeCapacity(.{ .sender = cloned.sender.bytes, .nonce = cloned.nonce }, idx);
            if (!out.hash_index.contains(cloned.hash)) {
                out.hash_index.putAssumeCapacity(cloned.hash, idx);
            }
            const blob_count = @min(cloned.blob_versioned_hashes.len, cloned.blob_sidecars.len);
            for (0..blob_count) |si| {
                const vh = cloned.blob_versioned_hashes[si];
                if (!out.blob_hash_index.contains(vh)) {
                    out.blob_hash_index.putAssumeCapacity(vh, .{ .tx_index = idx, .sidecar_index = si });
                }
            }
        }

        return out;
    }

    /// Records `nonce` as the sender's base nonce and keeps the entry until
    /// `clear`. The entry is allocated whether or not the sender has pooled
    /// transactions, so never call this for an unauthenticated submission;
    /// use `addWithBaseNonce` there.
    pub fn setNonce(self: *TransactionPool, sender: primitives.Address, nonce: u64) !void {
        const gop = try self.base_nonces.getOrPut(self.allocator, sender.bytes);
        if (gop.found_existing) {
            gop.value_ptr.nonce = nonce;
            gop.value_ptr.retained = true;
        } else {
            gop.value_ptr.* = .{ .nonce = nonce, .retained = true, .tx_count = 0 };
        }
    }

    /// Adds `tx` using the base nonce the pool already holds for its sender
    /// (zero for an unknown sender).
    pub fn add(self: *TransactionPool, _: std.mem.Allocator, tx: PooledTransaction) AddError!void {
        return self.insert(tx, null);
    }

    /// Adds `tx` for a sender whose next executable nonce is `base_nonce`.
    /// A rejected transaction allocates nothing and leaves no per-sender
    /// state behind. The base-nonce entry this creates is removed together
    /// with the sender's last pooled transaction.
    pub fn addWithBaseNonce(self: *TransactionPool, tx: PooledTransaction, base_nonce: u64) AddError!void {
        return self.insert(tx, base_nonce);
    }

    fn insert(self: *TransactionPool, tx: PooledTransaction, caller_base_nonce: ?u64) AddError!void {
        if (caller_base_nonce) |bn| {
            if (tx.nonce < bn) return error.NonceGapTooLarge;
        }

        const key = SenderNonceKey{ .sender = tx.sender.bytes, .nonce = tx.nonce };
        const new_bytes = storedBytes(tx);
        const new_blob_count = @min(tx.blob_versioned_hashes.len, tx.blob_sidecars.len);
        if (self.sender_nonce_index.get(key)) |index| {
            const existing = self.transactions.items[index];
            if (sameHash(tx.hash, existing.hash)) {
                // Across the Osaka boundary the same signed blob tx may be
                // resubmitted with cell proofs; a bare resubmission preserves
                // existing sidecars. Downgrading from cell proofs to single
                // blob proofs is forbidden.
                if (tx.blob_sidecars.len == 0) {
                    if (caller_base_nonce) |nonce| {
                        if (self.base_nonces.getPtr(tx.sender.bytes)) |entry| {
                            const advanced = nonce > entry.nonce;
                            entry.nonce = nonce;
                            if (advanced) self.evictStale();
                        }
                    }
                    return;
                }
                if (existing.blob_sidecars.len != 0) {
                    const existing_tag = std.meta.activeTag(existing.blob_sidecars[0].proofs);
                    const new_tag = std.meta.activeTag(tx.blob_sidecars[0].proofs);
                    if (new_tag == existing_tag) {
                        if (caller_base_nonce) |nonce| {
                            if (self.base_nonces.getPtr(tx.sender.bytes)) |entry| {
                                const advanced = nonce > entry.nonce;
                                entry.nonce = nonce;
                                if (advanced) self.evictStale();
                            }
                        }
                        return;
                    }
                    if (existing_tag == .cells and new_tag == .blob) {
                        return error.ReplacementUnderpriced;
                    }
                }
            } else if (!isPriceReplacement(existing, tx)) {
                return error.ReplacementUnderpriced;
            }

            const old_bytes = storedBytes(existing);
            const remaining_bytes = self.total_bytes - old_bytes;
            if (new_bytes > MAX_POOL_BYTES - remaining_bytes) return error.TxPoolFull;

            const stored = try cloneTransaction(self.allocator, tx);
            errdefer self.freeStoredTransaction(stored);

            if (!sameHash(existing.hash, stored.hash)) {
                // Reclaim tombstones in-place before growing so repeated gas-price
                // replacements do not double hash_index capacity unboundedly.
                // Reserve before unlinking the old hash so a failed reservation
                // leaves the existing entry indexed.
                try ensureMapSlotNoTombstoneGrow([32]u8, usize, &self.hash_index, self.allocator);
            }
            if (new_blob_count > 0) {
                try self.blob_hash_index.ensureUnusedCapacity(self.allocator, @intCast(new_blob_count));
            }

            // Infallible from here: capacity is reserved.
            self.unlinkBlobSidecars(existing, index);
            if (!sameHash(existing.hash, stored.hash)) {
                self.unlinkHashAt(existing.hash, index);
                if (self.hash_index.contains(stored.hash)) {
                    self.duplicate_hash_count += 1;
                } else {
                    self.hash_index.putAssumeCapacity(stored.hash, index);
                }
            }

            self.total_bytes = remaining_bytes + new_bytes;
            self.freeStoredTransaction(existing);
            self.transactions.items[index] = stored;
            self.linkBlobSidecars(stored, index);

            if (caller_base_nonce) |nonce| {
                if (self.base_nonces.getPtr(tx.sender.bytes)) |entry| {
                    const advanced = nonce > entry.nonce;
                    entry.nonce = nonce;
                    if (advanced) self.evictStale();
                }
            }
            return;
        }

        const existing_bn = self.base_nonces.getPtr(tx.sender.bytes);
        const base_nonce = caller_base_nonce orelse if (existing_bn) |e| e.nonce else 0;
        if (tx.nonce > base_nonce and tx.nonce - base_nonce > MAX_NONCE_GAP) return error.NonceGapTooLarge;
        if (self.transactions.items.len >= MAX_POOL_TXS) return error.TxPoolFull;
        const sender_txs: usize = if (existing_bn) |e| e.tx_count else 0;
        if (sender_txs >= MAX_PER_SENDER) return error.SenderLimitExceeded;
        if (new_bytes > MAX_POOL_BYTES - self.total_bytes) return error.TxPoolFull;

        const stored = try cloneTransaction(self.allocator, tx);
        errdefer self.freeStoredTransaction(stored);

        try self.transactions.ensureUnusedCapacity(self.allocator, 1);
        try ensureMapSlotNoTombstoneGrow(SenderNonceKey, usize, &self.sender_nonce_index, self.allocator);
        try ensureMapSlotNoTombstoneGrow([32]u8, usize, &self.hash_index, self.allocator);
        if (new_blob_count > 0) {
            try self.blob_hash_index.ensureUnusedCapacity(self.allocator, @intCast(new_blob_count));
        }
        // Every pooled sender owns a base-nonce entry, so advancing the base
        // nonce when a transaction is mined never allocates and cannot fail.
        // Only capacity is reserved here: the entry is written below, after
        // the last fallible step, so a rejected transaction creates none.
        if (existing_bn == null) try ensureMapSlotNoTombstoneGrow([20]u8, BaseNonce, &self.base_nonces, self.allocator);

        var base_nonce_advanced = false;
        if (self.base_nonces.getPtr(tx.sender.bytes)) |entry| {
            if (caller_base_nonce) |nonce| {
                if (nonce > entry.nonce) base_nonce_advanced = true;
                entry.nonce = nonce;
            }
            entry.tx_count += 1;
        } else {
            self.base_nonces.putAssumeCapacity(tx.sender.bytes, .{
                .nonce = caller_base_nonce orelse 0,
                .retained = caller_base_nonce == null,
                .tx_count = 1,
            });
        }

        const new_index = self.transactions.items.len;
        self.transactions.appendAssumeCapacity(stored);
        self.total_bytes += new_bytes;
        self.sender_nonce_index.putAssumeCapacity(key, new_index);
        if (self.hash_index.contains(stored.hash)) {
            self.duplicate_hash_count += 1;
        } else {
            self.hash_index.putAssumeCapacity(stored.hash, new_index);
        }
        self.linkBlobSidecars(stored, new_index);
        if (base_nonce_advanced) self.evictStale();
    }

    /// O(1) lookup of a pooled blob sidecar by its EIP-4844 versioned hash.
    pub fn findBlobSidecarByVersionedHash(
        self: *const TransactionPool,
        versioned_hash: [32]u8,
    ) ?*const tx_encoding.BlobSidecar {
        const loc = self.blob_hash_index.get(versioned_hash) orelse return null;
        if (loc.tx_index >= self.transactions.items.len) return null;
        const sidecars = self.transactions.items[loc.tx_index].blob_sidecars;
        if (loc.sidecar_index >= sidecars.len) return null;
        return &sidecars[loc.sidecar_index];
    }

    /// Bytes the pool stores for all transactions (O(1)).
    pub fn totalBytes(self: *const TransactionPool) usize {
        return self.total_bytes;
    }

    pub fn items(self: *const TransactionPool) []const PooledTransaction {
        return self.transactions.items;
    }

    pub fn statusOf(self: *const TransactionPool, sender: primitives.Address, nonce: u64) EntryStatus {
        return if (self.isPending(sender, nonce)) .pending else .queued;
    }

    /// Contiguous run of executable nonces for one sender.
    pub const ReadyRange = struct {
        /// The sender's base nonce.
        start: u64,
        /// Number of pooled transactions at `start`, `start + 1`, ...
        count: u64,

        pub fn contains(self: ReadyRange, nonce: u64) bool {
            return nonce >= self.start and nonce - self.start < self.count;
        }
    };

    /// Returns the sender's pending nonce range. Costs one index lookup per
    /// pending transaction, so a caller that classifies every pooled
    /// transaction computes this once per sender instead of calling
    /// `statusOf` per transaction.
    pub fn readyRange(self: *const TransactionPool, sender: primitives.Address) ReadyRange {
        const start = self.baseNonce(sender);
        var count: u64 = 0;
        var next_nonce = start;
        while (self.findTransactionIndex(sender, next_nonce) != null) {
            count += 1;
            if (next_nonce == std.math.maxInt(u64)) break;
            next_nonce += 1;
        }
        return .{ .start = start, .count = count };
    }

    pub fn pendingCount(self: *const TransactionPool) usize {
        if (self.transactions.items.len == 0) return 0;
        var count: usize = 0;
        var it = self.base_nonces.iterator();
        while (it.next()) |entry| {
            if (entry.value_ptr.tx_count == 0) continue;
            var next_nonce = entry.value_ptr.nonce;
            const sender = entry.key_ptr.*;
            while (self.sender_nonce_index.contains(.{ .sender = sender, .nonce = next_nonce })) {
                count += 1;
                if (next_nonce == std.math.maxInt(u64)) break;
                next_nonce += 1;
            }
        }
        return count;
    }

    pub fn queuedCount(self: *const TransactionPool) usize {
        return self.transactions.items.len - self.pendingCount();
    }

    /// Returns the next usable nonce for `sender` given the committed `state_nonce`,
    /// i.e. the highest consecutive pending mempool nonce + 1, starting from
    /// `state_nonce`. Used to implement eth_getTransactionCount(addr, "pending"),
    /// which must reflect transactions already accepted into the pool but not yet
    /// mined (Geth/Anvil semantics). Returns `state_nonce` when no contiguous
    /// pending transaction exists for the sender at that nonce.
    pub fn pendingNonce(self: *const TransactionPool, sender: primitives.Address, state_nonce: u64) u64 {
        var next_nonce = state_nonce;
        while (self.findTransactionIndex(sender, next_nonce) != null) {
            if (next_nonce == std.math.maxInt(u64)) return next_nonce;
            next_nonce += 1;
        }
        return next_nonce;
    }

    /// Unpriced compatibility wrapper for `getReadyAtBaseFee` with a zero base
    /// fee: orders by `min(max_priority_fee_per_gas, max_fee_per_gas)`. Block
    /// builders must call `getReadyAtBaseFee` with the child block's base fee.
    pub fn getReady(self: *const TransactionPool, allocator: std.mem.Allocator) ![]PooledTransaction {
        return self.getReadyAtBaseFee(allocator, 0);
    }

    /// Returns the pending (ready-to-execute) transactions ordered by the
    /// effective tip at `base_fee` (the child block's base fee),
    /// `min(max_priority_fee_per_gas, max_fee_per_gas -| base_fee)`, then by
    /// max fee per gas, descending, while strictly preserving ascending nonce
    /// order within each sender.
    pub fn getReadyAtBaseFee(
        self: *const TransactionPool,
        allocator: std.mem.Allocator,
        base_fee: u256,
    ) ![]PooledTransaction {
        if (self.transactions.items.len == 0) return try allocator.alloc(PooledTransaction, 0);

        var ready = std.ArrayList(PooledTransaction).empty;
        errdefer ready.deinit(allocator);
        try ready.ensureTotalCapacity(allocator, self.transactions.items.len);

        // Max-heap of each sender's current executable head transaction index.
        var heap = std.ArrayList(usize).empty;
        defer heap.deinit(allocator);

        for (self.transactions.items, 0..) |tx, idx| {
            if (tx.nonce != self.baseNonce(tx.sender)) continue;
            try heap.append(allocator, idx);
            readyHeapSiftUp(self.transactions.items, heap.items, heap.items.len - 1, base_fee);
        }

        while (heap.items.len > 0) {
            const top_idx = heap.items[0];
            const tx = self.transactions.items[top_idx];
            ready.appendAssumeCapacity(tx);

            const next_idx: ?usize = if (tx.nonce < std.math.maxInt(u64))
                self.sender_nonce_index.get(.{ .sender = tx.sender.bytes, .nonce = tx.nonce + 1 })
            else
                null;

            if (next_idx) |n_idx| {
                heap.items[0] = n_idx;
                readyHeapSiftDown(self.transactions.items, heap.items, 0, base_fee);
            } else {
                const last = heap.pop().?;
                if (heap.items.len > 0) {
                    heap.items[0] = last;
                    readyHeapSiftDown(self.transactions.items, heap.items, 0, base_fee);
                }
            }
        }

        return ready.toOwnedSlice(allocator);
    }

    pub fn pruneBelowNonce(self: *TransactionPool, sender: primitives.Address, state_nonce: u64) void {
        const entry = self.base_nonces.getPtr(sender.bytes) orelse return;
        if (state_nonce <= entry.nonce) return;
        entry.nonce = state_nonce;
        self.evictStale();
    }

    pub fn revalidateAgainstState(
        self: *TransactionPool,
        senders: []const primitives.Address,
        state_nonces: []const u64,
    ) void {
        for (senders, state_nonces) |sender, nonce| {
            const entry = self.base_nonces.getPtr(sender.bytes) orelse continue;
            if (nonce == entry.nonce) continue;
            entry.nonce = nonce;
        }
        self.evictStale();
    }

    pub fn removeMined(self: *TransactionPool, hashes: []const [32]u8) void {
        if (hashes.len == 0 or self.transactions.items.len == 0) return;

        if (self.duplicate_hash_count == 0) {
            for (hashes) |hash| {
                const idx = self.hash_index.get(hash) orelse continue;
                const tx = self.transactions.items[idx];
                self.advanceSenderNonce(tx.sender, tx.nonce);
                self.removeAtSwap(idx);
            }
        } else {
            var index: usize = 0;
            while (index < self.transactions.items.len) {
                const tx = self.transactions.items[index];
                if (!containsHash(hashes, tx.hash)) {
                    index += 1;
                    continue;
                }
                self.advanceSenderNonce(tx.sender, tx.nonce);
                self.removeAtSwap(index);
            }
        }
        self.evictStale();
    }

    /// Removes every transaction whose nonce is below its sender's base nonce.
    /// Such a transaction can never execute: a different transaction with the
    /// same nonce was mined, or the base nonce moved past it.
    fn evictStale(self: *TransactionPool) void {
        var index: usize = 0;
        while (index < self.transactions.items.len) {
            const tx = self.transactions.items[index];
            if (tx.nonce < self.baseNonce(tx.sender)) {
                self.removeAtSwap(index);
            } else {
                index += 1;
            }
        }
    }

    pub fn removeByHash(self: *TransactionPool, hash: [32]u8) bool {
        if (self.duplicate_hash_count == 0) {
            const idx = self.hash_index.get(hash) orelse return false;
            self.removeAtSwap(idx);
            return true;
        }

        for (self.transactions.items, 0..) |tx, index| {
            if (!sameHash(tx.hash, hash)) continue;
            self.removeAtSwap(index);
            return true;
        }
        return false;
    }

    pub fn removeManyByHash(self: *TransactionPool, hashes: []const [32]u8) usize {
        var removed: usize = 0;
        for (hashes) |hash| {
            if (self.removeByHash(hash)) removed += 1;
        }
        return removed;
    }

    fn unlinkHashAt(self: *TransactionPool, hash: [32]u8, index: usize) void {
        if (self.hash_index.getPtr(hash)) |ptr| {
            if (ptr.* == index) {
                if (self.duplicate_hash_count > 0) {
                    for (self.transactions.items, 0..) |candidate, j| {
                        if (j != index and sameHash(candidate.hash, hash)) {
                            ptr.* = j;
                            self.duplicate_hash_count -= 1;
                            return;
                        }
                    }
                }
                _ = self.hash_index.remove(hash);
            } else if (self.duplicate_hash_count > 0) {
                self.duplicate_hash_count -= 1;
            }
        }
    }

    fn linkBlobSidecars(self: *TransactionPool, tx: PooledTransaction, tx_index: usize) void {
        const count = @min(tx.blob_versioned_hashes.len, tx.blob_sidecars.len);
        for (0..count) |si| {
            self.blob_hash_index.putAssumeCapacity(tx.blob_versioned_hashes[si], .{
                .tx_index = tx_index,
                .sidecar_index = si,
            });
        }
    }

    fn unlinkBlobSidecars(self: *TransactionPool, tx: PooledTransaction, tx_index: usize) void {
        const count = @min(tx.blob_versioned_hashes.len, tx.blob_sidecars.len);
        for (0..count) |si| {
            const vh = tx.blob_versioned_hashes[si];
            if (self.blob_hash_index.get(vh)) |loc| {
                if (loc.tx_index == tx_index) _ = self.blob_hash_index.remove(vh);
            }
        }
    }

    fn relinkMovedBlobSidecars(self: *TransactionPool, tx: PooledTransaction, old_tx_index: usize, new_tx_index: usize) void {
        const count = @min(tx.blob_versioned_hashes.len, tx.blob_sidecars.len);
        for (0..count) |si| {
            const vh = tx.blob_versioned_hashes[si];
            if (self.blob_hash_index.getPtr(vh)) |loc| {
                if (loc.tx_index == old_tx_index) loc.tx_index = new_tx_index;
            }
        }
    }

    fn removeAtSwap(self: *TransactionPool, index: usize) void {
        const removed = self.transactions.items[index];
        const last_index = self.transactions.items.len - 1;

        self.unlinkHashAt(removed.hash, index);
        self.unlinkBlobSidecars(removed, index);
        _ = self.sender_nonce_index.remove(.{ .sender = removed.sender.bytes, .nonce = removed.nonce });

        _ = self.transactions.swapRemove(index);
        self.total_bytes -= storedBytes(removed);

        if (index < self.transactions.items.len) {
            const moved = self.transactions.items[index];
            // The moved transaction is already indexed, so its entries are
            // updated in place. An insert could allocate and fail.
            const moved_key: SenderNonceKey = .{ .sender = moved.sender.bytes, .nonce = moved.nonce };
            if (self.sender_nonce_index.getPtr(moved_key)) |ptr| ptr.* = index;
            if (self.hash_index.getPtr(moved.hash)) |ptr| {
                if (ptr.* == last_index) ptr.* = index;
            }
            self.relinkMovedBlobSidecars(moved, last_index, index);
        }
        self.dropUnretainedBaseNonce(removed.sender);
        self.freeStoredTransaction(removed);
    }

    /// Decrements the sender's pooled count and drops its base-nonce entry in O(1)
    /// once its last pooled transaction is gone, unless `setNonce`/`add` retained it.
    fn dropUnretainedBaseNonce(self: *TransactionPool, sender: primitives.Address) void {
        const entry = self.base_nonces.getPtr(sender.bytes) orelse return;
        if (entry.tx_count > 0) entry.tx_count -= 1;
        if (entry.tx_count == 0 and !entry.retained) {
            _ = self.base_nonces.remove(sender.bytes);
        }
    }

    fn isPending(self: *const TransactionPool, sender: primitives.Address, nonce: u64) bool {
        var next_nonce = self.baseNonce(sender);
        while (next_nonce <= nonce) : (next_nonce += 1) {
            if (self.findTransactionIndex(sender, next_nonce) == null) return false;
            if (next_nonce == nonce) return true;
            if (next_nonce == std.math.maxInt(u64)) return false;
        }
        return false;
    }

    fn baseNonce(self: *const TransactionPool, sender: primitives.Address) u64 {
        const entry = self.base_nonces.get(sender.bytes) orelse return 0;
        return entry.nonce;
    }

    fn advanceSenderNonce(self: *TransactionPool, sender: primitives.Address, mined_nonce: u64) void {
        const next_nonce = mined_nonce +| 1;
        // `add` creates the base-nonce entry for every pooled sender, so the
        // entry exists for any transaction that reaches this point.
        const entry = self.base_nonces.getPtr(sender.bytes) orelse return;
        if (next_nonce > entry.nonce) entry.nonce = next_nonce;
    }

    fn findTransactionIndex(self: *const TransactionPool, sender: primitives.Address, nonce: u64) ?usize {
        return self.sender_nonce_index.get(.{ .sender = sender.bytes, .nonce = nonce });
    }

    fn freeStoredTransaction(self: *TransactionPool, tx: PooledTransaction) void {
        if (tx.input.len > 0) self.allocator.free(tx.input);
        if (tx.raw.len > 0) self.allocator.free(tx.raw);
        if (tx.blob_versioned_hashes.len > 0) self.allocator.free(tx.blob_versioned_hashes);
        if (tx.blob_sidecars.len > 0) self.allocator.free(tx.blob_sidecars);
    }
};

fn ensureMapSlotNoTombstoneGrow(
    comptime K: type,
    comptime V: type,
    map: *std.AutoHashMapUnmanaged(K, V),
    allocator: std.mem.Allocator,
) !void {
    if (map.capacity() > 0 and map.available == 0 and @as(usize, map.count()) * 2 < @as(usize, map.capacity())) {
        map.rehash(std.hash_map.AutoContext(K){});
        if (map.available >= 1) return;
    }
    try map.ensureUnusedCapacity(allocator, 1);
}

fn cloneTransaction(
    allocator: std.mem.Allocator,
    tx: PooledTransaction,
) !PooledTransaction {
    var cloned = tx;
    cloned.input = if (tx.input.len > 0) try allocator.dupe(u8, tx.input) else &.{};
    errdefer if (cloned.input.len > 0) allocator.free(cloned.input);
    cloned.raw = if (tx.raw.len > 0) try allocator.dupe(u8, tx.raw) else &.{};
    errdefer if (cloned.raw.len > 0) allocator.free(cloned.raw);
    cloned.blob_versioned_hashes = if (tx.blob_versioned_hashes.len > 0)
        try allocator.dupe([32]u8, tx.blob_versioned_hashes)
    else
        &.{};
    errdefer if (cloned.blob_versioned_hashes.len > 0) allocator.free(cloned.blob_versioned_hashes);
    cloned.blob_sidecars = if (tx.blob_sidecars.len > 0)
        try allocator.dupe(tx_encoding.BlobSidecar, tx.blob_sidecars)
    else
        &.{};
    errdefer if (cloned.blob_sidecars.len > 0) allocator.free(cloned.blob_sidecars);
    return cloned;
}

/// Bytes the pool allocates to store `tx`.
fn storedBytes(tx: PooledTransaction) usize {
    return tx.input.len + tx.raw.len +
        tx.blob_versioned_hashes.len * @sizeOf([32]u8) +
        tx.blob_sidecars.len * @sizeOf(tx_encoding.BlobSidecar);
}

fn isBlobTransaction(tx: PooledTransaction) bool {
    return tx.receipt_type == .eip4844 or tx.max_fee_per_blob_gas != null;
}

/// Smallest fee that bumps `fee` by `percent`: `fee * (100 + percent) / 100`,
/// saturating at the maximum u256.
fn bumpedFee(fee: u256, percent: u256) u256 {
    const scaled = std.math.mul(u256, fee, 100 + percent) catch return std.math.maxInt(u256);
    return scaled / 100;
}

/// EIP-1559 effective tip a transaction pays in a block with `base_fee`.
fn effectiveTipAtBaseFee(tx: PooledTransaction, base_fee: u256) u256 {
    return @min(tx.max_priority_fee_per_gas, tx.max_fee_per_gas -| base_fee);
}

fn readyHigherPriority(txs: []const PooledTransaction, a_idx: usize, b_idx: usize, base_fee: u256) bool {
    const a = txs[a_idx];
    const b = txs[b_idx];
    const a_tip = effectiveTipAtBaseFee(a, base_fee);
    const b_tip = effectiveTipAtBaseFee(b, base_fee);
    if (a_tip != b_tip) return a_tip > b_tip;
    if (a.max_fee_per_gas != b.max_fee_per_gas) return a.max_fee_per_gas > b.max_fee_per_gas;
    return a_idx < b_idx;
}

fn readyHeapSiftUp(txs: []const PooledTransaction, heap: []usize, start: usize, base_fee: u256) void {
    var pos = start;
    while (pos > 0) {
        const parent = (pos - 1) / 2;
        if (!readyHigherPriority(txs, heap[pos], heap[parent], base_fee)) break;
        std.mem.swap(usize, &heap[pos], &heap[parent]);
        pos = parent;
    }
}

fn readyHeapSiftDown(txs: []const PooledTransaction, heap: []usize, start: usize, base_fee: u256) void {
    var pos = start;
    while (true) {
        const left = pos * 2 + 1;
        if (left >= heap.len) break;
        const right = left + 1;
        var best = left;
        if (right < heap.len and readyHigherPriority(txs, heap[right], heap[left], base_fee)) {
            best = right;
        }
        if (!readyHigherPriority(txs, heap[best], heap[pos], base_fee)) break;
        std.mem.swap(usize, &heap[pos], &heap[best]);
        pos = best;
    }
}

/// Returns true if `replacement` may evict `existing` (same sender and nonce).
/// The fee cap must strictly increase and reach the bump threshold (10% for
/// execution transactions, 100% for blob transactions). When the existing
/// transaction had a nonzero priority fee, the priority fee must likewise meet
/// the bump threshold; when the existing priority fee was 0, any priority fee
/// >= 0 is accepted as long as the fee cap bump is satisfied. A blob
/// transaction must also bump its blob fee cap by 100%. A blob transaction
/// cannot replace a non-blob transaction, or the reverse.
fn isPriceReplacement(existing: PooledTransaction, replacement: PooledTransaction) bool {
    const is_blob = isBlobTransaction(existing);
    if (is_blob != isBlobTransaction(replacement)) return false;
    const percent = if (is_blob) BLOB_REPLACEMENT_BUMP_PERCENT else REPLACEMENT_BUMP_PERCENT;

    if (replacement.max_fee_per_gas <= existing.max_fee_per_gas) return false;
    if (replacement.max_fee_per_gas < bumpedFee(existing.max_fee_per_gas, percent)) return false;
    if (existing.max_priority_fee_per_gas > 0) {
        if (replacement.max_priority_fee_per_gas <= existing.max_priority_fee_per_gas) return false;
        if (replacement.max_priority_fee_per_gas < bumpedFee(existing.max_priority_fee_per_gas, percent)) return false;
    }

    if (is_blob) {
        const existing_blob_fee = existing.max_fee_per_blob_gas orelse 0;
        const replacement_blob_fee = replacement.max_fee_per_blob_gas orelse return false;
        if (replacement_blob_fee <= existing_blob_fee) return false;
        if (replacement_blob_fee < bumpedFee(existing_blob_fee, percent)) return false;
    }

    return true;
}

fn containsHash(hashes: []const [32]u8, hash: [32]u8) bool {
    for (hashes) |candidate| {
        if (sameHash(candidate, hash)) return true;
    }
    return false;
}

fn sameHash(a: [32]u8, b: [32]u8) bool {
    return std.mem.eql(u8, &a, &b);
}

fn sameAddress(a: primitives.Address, b: primitives.Address) bool {
    return std.mem.eql(u8, &a.bytes, &b.bytes);
}

const testing = std.testing;
const byte_input = @import("fuzz/byte_input.zig");

fn testTx(sender: primitives.Address, nonce: u64, hash_byte: u8, max_fee: u256, max_priority: u256) PooledTransaction {
    return .{
        .sender = sender,
        .nonce = nonce,
        .gas_limit = 21000,
        .max_fee_per_gas = max_fee,
        .max_priority_fee_per_gas = max_priority,
        .hash = @as([32]u8, @splat(hash_byte)),
    };
}

test "txpool getReady orders pending txs by ascending nonce per sender" {
    // Regression for finding #4: getReady must emit a sender's transactions in
    // ascending nonce order even when the higher nonce was submitted first.
    const allocator = testing.allocator;
    var pool = TransactionPool.init(allocator);
    defer pool.deinit();

    const sender = primitives.Address{ .bytes = [_]u8{0x01} ++ @as([19]u8, @splat(0)) };

    // Submit nonce=1 first (queued), then nonce=0. Both become pending once nonce=0
    // exists, and storage order is [nonce1, nonce0].
    try pool.add(allocator, testTx(sender, 1, 0xb1, 100, 1));
    try pool.add(allocator, testTx(sender, 0, 0xb0, 100, 1));

    const ready = try pool.getReady(allocator);
    defer allocator.free(ready);

    try testing.expectEqual(@as(usize, 2), ready.len);
    try testing.expectEqual(@as(u64, 0), ready[0].nonce);
    try testing.expectEqual(@as(u64, 1), ready[1].nonce);
}

test "txpool getReady groups multiple senders each in nonce order" {
    const allocator = testing.allocator;
    var pool = TransactionPool.init(allocator);
    defer pool.deinit();

    const a = primitives.Address{ .bytes = [_]u8{0x0a} ++ @as([19]u8, @splat(0)) };
    const b = primitives.Address{ .bytes = [_]u8{0x0b} ++ @as([19]u8, @splat(0)) };

    // Interleaved, out-of-nonce submission across two senders.
    try pool.add(allocator, testTx(a, 1, 0xa1, 100, 1));
    try pool.add(allocator, testTx(b, 1, 0xb1, 100, 1));
    try pool.add(allocator, testTx(a, 0, 0xa0, 100, 1));
    try pool.add(allocator, testTx(b, 0, 0xb0, 100, 1));

    const ready = try pool.getReady(allocator);
    defer allocator.free(ready);

    try testing.expectEqual(@as(usize, 4), ready.len);
    // Each sender's two txs must appear in ascending nonce order; senders may be in
    // any group order, so verify per-sender contiguity and ordering.
    var seen_a_nonce: ?u64 = null;
    var seen_b_nonce: ?u64 = null;
    for (ready) |tx| {
        if (sameAddress(tx.sender, a)) {
            if (seen_a_nonce) |prev| try testing.expect(tx.nonce > prev);
            seen_a_nonce = tx.nonce;
        } else {
            if (seen_b_nonce) |prev| try testing.expect(tx.nonce > prev);
            seen_b_nonce = tx.nonce;
        }
    }
    try testing.expectEqual(@as(?u64, 1), seen_a_nonce);
    try testing.expectEqual(@as(?u64, 1), seen_b_nonce);
}

test "txpool replacement requires bump on both fee cap and priority fee" {
    // Regression for finding #31: a replacement must not pay a lower tip nor be a
    // sub-bump nudge. Existing tx: cap=100, tip=50.
    const allocator = testing.allocator;
    var pool = TransactionPool.init(allocator);
    defer pool.deinit();

    const sender = primitives.Address{ .bytes = [_]u8{0x07} ++ @as([19]u8, @splat(0)) };
    try pool.add(allocator, testTx(sender, 0, 0x01, 100, 50));

    // Cap nudged up by 1 wei but tip slashed to 1: must be rejected.
    try testing.expectError(error.ReplacementUnderpriced, pool.add(allocator, testTx(sender, 0, 0x02, 101, 1)));

    // Cap bumped >=10% but tip unchanged (no tip bump): must be rejected.
    try testing.expectError(error.ReplacementUnderpriced, pool.add(allocator, testTx(sender, 0, 0x03, 110, 50)));

    // Both bumped by >=10%: accepted.
    try pool.add(allocator, testTx(sender, 0, 0x04, 110, 55));
    const stored = pool.items()[0];
    try testing.expectEqual(@as(u256, 110), stored.max_fee_per_gas);
    try testing.expectEqual(@as(u256, 55), stored.max_priority_fee_per_gas);
}

test "txpool replacement of blob tx requires blob fee bump" {
    const allocator = testing.allocator;
    var pool = TransactionPool.init(allocator);
    defer pool.deinit();

    const sender = primitives.Address{ .bytes = [_]u8{0x08} ++ @as([19]u8, @splat(0)) };
    var blob_tx = testTx(sender, 0, 0x01, 100, 50);
    blob_tx.max_fee_per_blob_gas = 100;
    try pool.add(allocator, blob_tx);

    // Cap and tip doubled, but blob fee not bumped: rejected.
    var replacement = testTx(sender, 0, 0x02, 200, 100);
    replacement.max_fee_per_blob_gas = 100;
    try testing.expectError(error.ReplacementUnderpriced, pool.add(allocator, replacement));

    // A 10% bump on every fee is below the 100% blob threshold: rejected.
    replacement = testTx(sender, 0, 0x03, 110, 55);
    replacement.max_fee_per_blob_gas = 110;
    try testing.expectError(error.ReplacementUnderpriced, pool.add(allocator, replacement));

    // All three doubled: accepted.
    replacement = testTx(sender, 0, 0x04, 200, 100);
    replacement.max_fee_per_blob_gas = 200;
    try pool.add(allocator, replacement);
    try testing.expectEqual(@as(u256, 200), pool.items()[0].max_fee_per_gas);
}

test "txpool replacement requires a 10% bump, not a 1 wei nudge" {
    const allocator = testing.allocator;
    var pool = TransactionPool.init(allocator);
    defer pool.deinit();

    const sender = primitives.Address{ .bytes = [_]u8{0x09} ++ @as([19]u8, @splat(0)) };
    try pool.add(allocator, testTx(sender, 0, 0x01, 1000, 1000));
    try testing.expectError(error.ReplacementUnderpriced, pool.add(allocator, testTx(sender, 0, 0x02, 1001, 1001)));
    try testing.expectError(error.ReplacementUnderpriced, pool.add(allocator, testTx(sender, 0, 0x03, 1099, 1099)));
    try pool.add(allocator, testTx(sender, 0, 0x04, 1100, 1100));
    try testing.expectEqual(@as(usize, 1), pool.items().len);

    // A fee near the u256 maximum must not overflow the threshold computation.
    const huge = std.math.maxInt(u256) - 1;
    try pool.add(allocator, testTx(sender, 1, 0x05, huge, huge));
    try testing.expectError(error.ReplacementUnderpriced, pool.add(allocator, testTx(sender, 1, 0x06, huge, huge)));
}

test "txpool rejects replacing a blob tx with a non-blob tx and the reverse" {
    const allocator = testing.allocator;
    var pool = TransactionPool.init(allocator);
    defer pool.deinit();

    const sender = primitives.Address{ .bytes = [_]u8{0x0c} ++ @as([19]u8, @splat(0)) };
    var blob_tx = testTx(sender, 0, 0x01, 100, 50);
    blob_tx.receipt_type = .eip4844;
    blob_tx.max_fee_per_blob_gas = 100;
    try pool.add(allocator, blob_tx);
    try testing.expectError(error.ReplacementUnderpriced, pool.add(allocator, testTx(sender, 0, 0x02, 1000, 1000)));

    try pool.add(allocator, testTx(sender, 1, 0x03, 100, 50));
    var blob_replacement = testTx(sender, 1, 0x04, 1000, 1000);
    blob_replacement.receipt_type = .eip4844;
    blob_replacement.max_fee_per_blob_gas = 1000;
    try testing.expectError(error.ReplacementUnderpriced, pool.add(allocator, blob_replacement));
}

test "txpool enforces the per-sender limit and the nonce gap" {
    const allocator = testing.allocator;
    var pool = TransactionPool.init(allocator);
    defer pool.deinit();

    const sender = primitives.Address{ .bytes = [_]u8{0x0d} ++ @as([19]u8, @splat(0)) };
    try pool.setNonce(sender, 10);
    try testing.expectError(error.NonceGapTooLarge, pool.add(allocator, testTxWithHash(sender, 10 + MAX_NONCE_GAP + 1, 9999)));
    try pool.add(allocator, testTxWithHash(sender, 10 + MAX_NONCE_GAP, 9998));

    var nonce: u64 = 10;
    while (pool.items().len < MAX_PER_SENDER) : (nonce += 1) {
        try pool.add(allocator, testTxWithHash(sender, nonce, nonce));
    }
    try testing.expectError(error.SenderLimitExceeded, pool.add(allocator, testTxWithHash(sender, nonce, nonce)));

    // A replacement does not add a transaction, so the limit does not block it.
    var replacement = testTxWithHash(sender, 10, 7777);
    replacement.max_fee_per_gas = 1000;
    replacement.max_priority_fee_per_gas = 1000;
    try pool.add(allocator, replacement);
    try testing.expectEqual(MAX_PER_SENDER, pool.items().len);
}

test "txpool enforces the transaction count limit" {
    const allocator = testing.allocator;
    var pool = TransactionPool.init(allocator);
    defer pool.deinit();

    var id: u64 = 0;
    while (id < MAX_POOL_TXS) : (id += 1) {
        try pool.add(allocator, testTxWithHash(testSender(id / MAX_PER_SENDER), id % MAX_PER_SENDER, id));
    }
    try testing.expectEqual(MAX_POOL_TXS, pool.items().len);
    try testing.expectError(error.TxPoolFull, pool.add(allocator, testTxWithHash(testSender(1_000_000), 0, id)));
}

test "txpool enforces the byte limit including calldata and raw bytes" {
    const allocator = testing.allocator;
    var pool = TransactionPool.init(allocator);
    defer pool.deinit();

    const payload = try allocator.alloc(u8, 4 * 1024 * 1024);
    defer allocator.free(payload);
    @memset(payload, 0xaa);

    // Each transaction stores the payload twice: once as input, once as raw.
    const per_tx = 2 * payload.len;
    var id: u64 = 0;
    while ((id + 1) * per_tx <= MAX_POOL_BYTES) : (id += 1) {
        var tx = testTxWithHash(testSender(id), 0, id);
        tx.input = payload;
        tx.raw = payload;
        try pool.add(allocator, tx);
    }
    try testing.expectEqual(MAX_POOL_BYTES, pool.totalBytes());

    var overflow = testTxWithHash(testSender(id), 0, id);
    overflow.input = payload[0..1];
    try testing.expectError(error.TxPoolFull, pool.add(allocator, overflow));
}

test "txpool removeMined evicts stale lower-nonce entries" {
    const allocator = testing.allocator;
    var pool = TransactionPool.init(allocator);
    defer pool.deinit();

    const sender = primitives.Address{ .bytes = [_]u8{0x0e} ++ @as([19]u8, @splat(0)) };
    const other = primitives.Address{ .bytes = [_]u8{0x0f} ++ @as([19]u8, @splat(0)) };
    try pool.add(allocator, testTx(sender, 0, 0xa0, 100, 1));
    try pool.add(allocator, testTx(sender, 1, 0xa1, 100, 1));
    try pool.add(allocator, testTx(sender, 2, 0xa2, 100, 1));
    try pool.add(allocator, testTx(other, 0, 0xb0, 100, 1));

    // Mining nonce 1 moves the base nonce to 2, so nonce 0 can never execute.
    pool.removeMined(&.{@as([32]u8, @splat(0xa1))});

    try testing.expectEqual(@as(usize, 2), pool.items().len);
    try testing.expectEqual(@as(usize, 2), pool.pendingCount());
    try testing.expect(!pool.removeByHash(@as([32]u8, @splat(0xa0))));
    try testing.expect(pool.removeByHash(@as([32]u8, @splat(0xa2))));
    try testing.expect(pool.removeByHash(@as([32]u8, @splat(0xb0))));
    try testing.expectEqual(@as(usize, 0), pool.items().len);
}

fn testSender(id: u64) primitives.Address {
    var bytes = @as([20]u8, @splat(0));
    std.mem.writeInt(u64, bytes[12..20], id, .big);
    bytes[0] = 0xf0;
    return .{ .bytes = bytes };
}

fn testTxWithHash(sender: primitives.Address, nonce: u64, id: u64) PooledTransaction {
    var hash = @as([32]u8, @splat(0));
    std.mem.writeInt(u64, hash[24..32], id, .big);
    hash[0] = 0x77;
    return .{
        .sender = sender,
        .nonce = nonce,
        .gas_limit = 21000,
        .max_fee_per_gas = 100,
        .max_priority_fee_per_gas = 1,
        .hash = hash,
    };
}

test "txpool readyRange matches statusOf for pending, queued, and stale nonces" {
    const allocator = testing.allocator;
    var pool = TransactionPool.init(allocator);
    defer pool.deinit();

    const sender = primitives.Address{ .bytes = [_]u8{0x1a} ++ @as([19]u8, @splat(0)) };
    try pool.setNonce(sender, 2);
    for ([_]u64{ 1, 2, 3, 5 }) |nonce| {
        try pool.add(allocator, testTxWithHash(sender, nonce, nonce));
    }

    const range = pool.readyRange(sender);
    try testing.expectEqual(@as(u64, 2), range.start);
    try testing.expectEqual(@as(u64, 2), range.count);
    for ([_]u64{ 1, 2, 3, 5 }) |nonce| {
        try testing.expectEqual(pool.statusOf(sender, nonce) == .pending, range.contains(nonce));
    }

    const unknown = primitives.Address{ .bytes = [_]u8{0x1b} ++ @as([19]u8, @splat(0)) };
    try testing.expectEqual(@as(u64, 0), pool.readyRange(unknown).count);
}

test "txpool addWithBaseNonce leaves no sender entry for a rejected transaction" {
    const allocator = testing.allocator;
    var pool = TransactionPool.init(allocator);
    defer pool.deinit();

    // One rejected transaction per sender: a distinct key each time must not
    // grow the pool's per-sender state.
    for (0..32) |id| {
        const sender = testSender(id);
        try testing.expectError(
            error.NonceGapTooLarge,
            pool.addWithBaseNonce(testTxWithHash(sender, MAX_NONCE_GAP + 8, id), 7),
        );
    }
    try testing.expectEqual(@as(usize, 0), pool.items().len);
    try testing.expectEqual(@as(u32, 0), pool.base_nonces.count());
}

test "txpool addWithBaseNonce drops the sender entry with its last transaction" {
    const allocator = testing.allocator;
    var pool = TransactionPool.init(allocator);
    defer pool.deinit();

    const sender = testSender(1);
    try pool.addWithBaseNonce(testTxWithHash(sender, 5, 50), 5);
    try pool.addWithBaseNonce(testTxWithHash(sender, 6, 60), 5);
    try testing.expectEqual(EntryStatus.pending, pool.statusOf(sender, 6));
    try testing.expectEqual(@as(u32, 1), pool.base_nonces.count());

    // Mining nonce 5 advances the base nonce and keeps the entry: nonce 6
    // still needs it.
    pool.removeMined(&.{testTxWithHash(sender, 5, 50).hash});
    try testing.expectEqual(@as(u64, 6), pool.readyRange(sender).start);
    try testing.expectEqual(@as(u32, 1), pool.base_nonces.count());

    try testing.expect(pool.removeByHash(testTxWithHash(sender, 6, 60).hash));
    try testing.expectEqual(@as(u32, 0), pool.base_nonces.count());

    // A later submission supplies the state nonce again.
    try pool.addWithBaseNonce(testTxWithHash(sender, 7, 70), 7);
    try testing.expectEqual(EntryStatus.pending, pool.statusOf(sender, 7));
}

test "txpool pruneBelowNonce evicts consumed-nonce txs" {
    const allocator = testing.allocator;
    var pool = TransactionPool.init(allocator);
    defer pool.deinit();

    const sender = testSender(10);
    try pool.setNonce(sender, 0);
    try pool.add(allocator, testTxWithHash(sender, 0, 100));
    try pool.add(allocator, testTxWithHash(sender, 1, 101));
    try pool.add(allocator, testTxWithHash(sender, 2, 102));
    try testing.expectEqual(@as(usize, 3), pool.items().len);

    pool.pruneBelowNonce(sender, 2);
    try testing.expectEqual(@as(usize, 1), pool.items().len);
    try testing.expectEqual(@as(u64, 2), pool.items()[0].nonce);

    pool.pruneBelowNonce(sender, 2);
    try testing.expectEqual(@as(usize, 1), pool.items().len);
}

test "txpool pruneBelowNonce is a no-op for unknown senders" {
    const allocator = testing.allocator;
    var pool = TransactionPool.init(allocator);
    defer pool.deinit();

    const unknown = testSender(99);
    pool.pruneBelowNonce(unknown, 5);
    try testing.expectEqual(@as(usize, 0), pool.items().len);
}

test "txpool revalidateAgainstState prunes multiple senders" {
    const allocator = testing.allocator;
    var pool = TransactionPool.init(allocator);
    defer pool.deinit();

    const a = testSender(20);
    const b = testSender(21);
    try pool.setNonce(a, 0);
    try pool.setNonce(b, 0);
    try pool.add(allocator, testTxWithHash(a, 0, 200));
    try pool.add(allocator, testTxWithHash(a, 1, 201));
    try pool.add(allocator, testTxWithHash(b, 0, 300));
    try pool.add(allocator, testTxWithHash(b, 1, 301));
    try testing.expectEqual(@as(usize, 4), pool.items().len);

    pool.revalidateAgainstState(
        &[_]primitives.Address{ a, b },
        &[_]u64{ 1, 2 },
    );
    try testing.expectEqual(@as(usize, 1), pool.items().len);
    try testing.expectEqual(@as(u64, 1), pool.items()[0].nonce);
    try testing.expect(sameAddress(pool.items()[0].sender, a));
}

test "txpool setNonce and add keep the sender entry after its last transaction" {
    const allocator = testing.allocator;
    var pool = TransactionPool.init(allocator);
    defer pool.deinit();

    const pinned = testSender(2);
    try pool.setNonce(pinned, 3);
    try pool.add(allocator, testTxWithHash(pinned, 3, 30));
    pool.removeMined(&.{testTxWithHash(pinned, 3, 30).hash});
    try pool.add(allocator, testTxWithHash(pinned, 4, 40));
    try testing.expectEqual(EntryStatus.pending, pool.statusOf(pinned, 4));

    const implicit = testSender(3);
    try pool.add(allocator, testTxWithHash(implicit, 0, 100));
    pool.removeMined(&.{testTxWithHash(implicit, 0, 100).hash});
    try pool.add(allocator, testTxWithHash(implicit, 1, 101));
    try testing.expectEqual(EntryStatus.pending, pool.statusOf(implicit, 1));
}

test "txpool getReady orders high-fee senders ahead of low-fee senders while preserving per-sender nonce order" {
    const allocator = testing.allocator;
    var pool = TransactionPool.init(allocator);
    defer pool.deinit();

    const low = testSender(101);
    const high = testSender(102);

    try pool.add(allocator, testTx(low, 0, 0x01, 100, 1));
    try pool.add(allocator, testTx(low, 1, 0x02, 500, 500));
    try pool.add(allocator, testTx(high, 0, 0x03, 200, 50));
    try pool.add(allocator, testTx(high, 1, 0x04, 150, 10));

    const ready = try pool.getReady(allocator);
    defer allocator.free(ready);

    try testing.expectEqual(@as(usize, 4), ready.len);
    // high:0 (tip 50) -> high:1 (tip 10) -> low:0 (tip 1) -> low:1 (tip 500, unlocked after low:0)
    try testing.expectEqual(@as(u8, 0x03), ready[0].hash[0]);
    try testing.expectEqual(@as(u8, 0x04), ready[1].hash[0]);
    try testing.expectEqual(@as(u8, 0x01), ready[2].hash[0]);
    try testing.expectEqual(@as(u8, 0x02), ready[3].hash[0]);
}

test "txpool getReadyAtBaseFee ranks by child-block effective tip and keeps nonce order" {
    const allocator = testing.allocator;
    var pool = TransactionPool.init(allocator);
    defer pool.deinit();

    const capped = testSender(105);
    const roomy = testSender(106);

    // At base fee 100: capped pays min(100, 101 - 100) = 1, roomy pays
    // min(10, 150 - 100) = 10. capped:1 has a huge tip but must stay after
    // capped:0.
    try pool.add(allocator, testTx(capped, 0, 0x21, 101, 100));
    try pool.add(allocator, testTx(capped, 1, 0x22, 1000, 900));
    try pool.add(allocator, testTx(roomy, 0, 0x23, 150, 10));

    const priced = try pool.getReadyAtBaseFee(allocator, 100);
    defer allocator.free(priced);
    try testing.expectEqual(@as(usize, 3), priced.len);
    try testing.expectEqual(@as(u8, 0x23), priced[0].hash[0]);
    try testing.expectEqual(@as(u8, 0x21), priced[1].hash[0]);
    try testing.expectEqual(@as(u8, 0x22), priced[2].hash[0]);

    // Unpriced callers keep the base-fee-zero ordering: tip 100 beats tip 10.
    const unpriced = try pool.getReady(allocator);
    defer allocator.free(unpriced);
    try testing.expectEqual(@as(usize, 3), unpriced.len);
    try testing.expectEqual(@as(u8, 0x21), unpriced[0].hash[0]);
    try testing.expectEqual(@as(u8, 0x22), unpriced[1].hash[0]);
    try testing.expectEqual(@as(u8, 0x23), unpriced[2].hash[0]);
}

test "txpool allows 0-tip replacement when fee cap meets bump threshold" {
    const allocator = testing.allocator;
    var pool = TransactionPool.init(allocator);
    defer pool.deinit();

    const sender = testSender(103);
    try pool.add(allocator, testTx(sender, 0, 0x11, 100, 0));

    // Fee cap below 10% bump still rejected.
    try testing.expectError(error.ReplacementUnderpriced, pool.add(allocator, testTx(sender, 0, 0x12, 109, 0)));
    // Fee cap >= 10% bump with 0 tip accepted.
    try pool.add(allocator, testTx(sender, 0, 0x13, 110, 0));
    try testing.expectEqual(@as(u256, 110), pool.items()[0].max_fee_per_gas);
    try testing.expectEqual(@as(u256, 0), pool.items()[0].max_priority_fee_per_gas);
}

test "txpool allows blob-to-cells proof upgrade and forbids cells-to-blob downgrade" {
    const allocator = testing.allocator;
    var pool = TransactionPool.init(allocator);
    defer pool.deinit();

    const sender = testSender(104);
    const vh = [_]u8{0x01} ++ @as([31]u8, @splat(0xaa));
    var sidecar = tx_encoding.BlobSidecar{
        .blob = @as([primitives.Blob.BYTES_PER_BLOB]u8, @splat(0)),
        .commitment = @as([tx_encoding.BYTES_PER_COMMITMENT]u8, @splat(0x11)),
        .proofs = .{ .blob = @as([tx_encoding.BYTES_PER_PROOF]u8, @splat(0x22)) },
    };

    var blob_tx = testTx(sender, 0, 0x55, 100, 10);
    blob_tx.receipt_type = .eip4844;
    blob_tx.max_fee_per_blob_gas = 10;
    blob_tx.blob_versioned_hashes = &.{vh};
    blob_tx.blob_sidecars = (&sidecar)[0..1];
    try pool.add(allocator, blob_tx);
    try testing.expect(pool.findBlobSidecarByVersionedHash(vh).?.proofs == .blob);

    // Upgrade .blob -> .cells succeeds.
    sidecar.proofs = .{ .cells = @as([tx_encoding.CELLS_PER_EXT_BLOB][tx_encoding.BYTES_PER_PROOF]u8, @splat(@as([tx_encoding.BYTES_PER_PROOF]u8, @splat(0x33)))) };
    blob_tx.blob_sidecars = (&sidecar)[0..1];
    try pool.add(allocator, blob_tx);
    try testing.expect(pool.findBlobSidecarByVersionedHash(vh).?.proofs == .cells);

    // Downgrade .cells -> .blob is rejected and preserves cell proofs.
    sidecar.proofs = .{ .blob = @as([tx_encoding.BYTES_PER_PROOF]u8, @splat(0x22)) };
    blob_tx.blob_sidecars = (&sidecar)[0..1];
    try testing.expectError(error.ReplacementUnderpriced, pool.add(allocator, blob_tx));
    try testing.expect(pool.findBlobSidecarByVersionedHash(vh).?.proofs == .cells);

    // Removing the tx drops the versioned-hash index entry.
    try testing.expect(pool.removeByHash(blob_tx.hash));
    try testing.expect(pool.findBlobSidecarByVersionedHash(vh) == null);
}

test "txpool resets duplicate_hash_count when duplicates are removed" {
    const allocator = testing.allocator;
    var pool = TransactionPool.init(allocator);
    defer pool.deinit();

    const a = testSender(105);
    const b = testSender(106);
    try pool.add(allocator, testTx(a, 0, 0x77, 100, 10));
    try pool.add(allocator, testTx(b, 0, 0x77, 100, 10));
    try testing.expectEqual(@as(usize, 1), pool.duplicate_hash_count);

    try testing.expect(pool.removeByHash(@as([32]u8, @splat(0x77))));
    try testing.expectEqual(@as(usize, 0), pool.duplicate_hash_count);
    try testing.expect(pool.removeByHash(@as([32]u8, @splat(0x77))));
    try testing.expectEqual(@as(usize, 0), pool.duplicate_hash_count);
    try testing.expectEqual(@as(usize, 0), pool.items().len);
}

test "txpool addWithBaseNonce rejects stale nonces and evicts stale queued txs on advance" {
    const allocator = testing.allocator;
    var pool = TransactionPool.init(allocator);
    defer pool.deinit();

    const sender = testSender(107);
    try testing.expectError(error.NonceGapTooLarge, pool.addWithBaseNonce(testTx(sender, 2, 0x20, 100, 10), 3));
    try testing.expectEqual(@as(usize, 0), pool.items().len);

    try pool.addWithBaseNonce(testTx(sender, 3, 0x21, 100, 10), 3);
    try pool.addWithBaseNonce(testTx(sender, 5, 0x22, 100, 10), 5);
    try testing.expectEqual(@as(usize, 1), pool.items().len);
    try testing.expectEqual(@as(u64, 5), pool.items()[0].nonce);
}

test "child fee history: effective tip equals price less burn at full width" {
    const max = std.math.maxInt(u256);
    const tx = testTx(testSender(1), 0, 1, max - 1, max - 2);
    try testing.expectEqual(@as(u256, max - 2), effectiveTipAtBaseFee(tx, 0));
    try testing.expectEqual(@as(u256, 1), effectiveTipAtBaseFee(tx, max - 2));
    try testing.expectEqual(@as(u256, 0), effectiveTipAtBaseFee(tx, max - 1));
    try testing.expectEqual(@as(u256, 0), effectiveTipAtBaseFee(tx, max));
}

test "child fee history: heap agrees with a scan of executable sender heads" {
    const allocator = testing.allocator;
    var prng = std.Random.DefaultPrng.init(0xc20f142);
    const random = prng.random();
    const senders = 8;
    const depth = 4;

    for (0..32) |_| {
        var pool = TransactionPool.init(allocator);
        defer pool.deinit();
        var insertion: [senders * depth]u8 = undefined;
        for (&insertion, 0..) |*id, i| id.* = @intCast(i);
        random.shuffle(u8, &insertion);
        for (insertion) |id| {
            const cap = random.intRangeAtMost(u64, 1, 16);
            const priority = random.intRangeAtMost(u64, 0, cap);
            try pool.add(allocator, testTx(testSender(id / depth), id % depth, id, cap, priority));
        }

        // Independent model: scan insertion order to break ties. Compare
        // prices after burning the base fee, without using heap operations.
        for ([_]u256{ 0, 1, 7, 8, 15, 16 }) |base| {
            var next = @as([senders]u64, @splat(0));
            const ready = try pool.getReadyAtBaseFee(allocator, base);
            defer allocator.free(ready);
            try testing.expectEqual(insertion.len, ready.len);
            for (ready) |actual| {
                var best: ?u8 = null;
                var best_tip: u256 = 0;
                var best_cap: u256 = 0;
                for (pool.items()) |tx| {
                    const id = tx.hash[0];
                    if (tx.nonce != next[id / depth]) continue;
                    const price = @min(tx.max_fee_per_gas, base + tx.max_priority_fee_per_gas);
                    const tip = if (price > base) price - base else 0;
                    if (best == null or tip > best_tip or (tip == best_tip and tx.max_fee_per_gas > best_cap)) {
                        best = id;
                        best_tip = tip;
                        best_cap = tx.max_fee_per_gas;
                    }
                }
                try testing.expectEqual(best.?, actual.hash[0]);
                next[best.? / depth] += 1;
            }
        }
    }
}

fn checkChildTip(_: void, input: []const u8) !void {
    // Interleave little-endian bytes so even a three-byte seed selects
    // base, cap and priority independently. Widen before adding the tip.
    var words = @as([3][32]u8, @splat(@as([32]u8, @splat(0))));
    for (input[0..@min(input.len, 96)], 0..) |byte, i| words[i % 3][i / 3] = byte;
    const base = std.mem.readInt(u256, &words[0], .little);
    const cap = std.mem.readInt(u256, &words[1], .little);
    const priority = std.mem.readInt(u256, &words[2], .little);
    const price = @min(@as(u257, base) + priority, cap);
    const tip: u256 = if (price > base) @intCast(price - base) else 0;
    try testing.expectEqual(tip, effectiveTipAtBaseFee(testTx(testSender(1), 0, 1, cap, priority), base));
}

test "child fee history: fuzz effective tip against widened execution price" {
    try byte_input.fuzz({}, checkChildTip, .{ .corpus = &.{
        "\x64\x65\x64",
        "\x64\x78\x0a",
        "\x65\x64\x01",
        (&@as([96]u8, @splat("\xff"[0]))),
        "\xfe\xff\xff" ++ (&@as([93]u8, @splat("\xff"[0]))),
    } });
}
