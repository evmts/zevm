//! Nethermind-style parallel state prewarmer over `platform.Executor` + `platform.KvBackend`.
//!
//! Pure OS-free module (`std.fs` and `std.Thread` forbidden). Before/alongside
//! sequential Guillotine block execution, advisory worker tasks prefetch touched
//! hashed account, code, and storage keys into `KvBackend`'s thread-safe sharded
//! block cache, hiding SSD I/O latency without mutating canonical state.
//! On single-threaded / WASM hosts (`InlineExecutor`), `spawnAdvisory` returns
//! `false`, making prewarming a deterministic zero-cost no-op.
const std = @import("std");
const primitives = @import("primitives");
const tx_encoding = @import("../transaction_encoding.zig");
const kv_mod = @import("../platform/kv.zig");
const executor_mod = @import("../platform/executor.zig");
const flat_codec = @import("../flat/codec.zig");
const path_key = @import("../pathtrie/path_key.zig");
const node_codec = @import("../pathtrie/node_codec.zig");

pub const SlotHint = struct {
    address: [20]u8,
    slot: u256,
};

pub const BlockHints = struct {
    addresses: []const [20]u8 = &.{},
    slots: []const SlotHint = &.{},
};

pub const OwnedBlockHints = struct {
    addresses: [][20]u8 = &.{},
    slots: []SlotHint = &.{},

    pub fn deinit(self: *OwnedBlockHints, allocator: std.mem.Allocator) void {
        if (self.addresses.len > 0) allocator.free(self.addresses);
        if (self.slots.len > 0) allocator.free(self.slots);
        self.* = .{};
    }

    pub fn asHints(self: *const OwnedBlockHints) BlockHints {
        return .{ .addresses = self.addresses, .slots = self.slots };
    }
};

/// Extracts deduplicated Nethermind-style account and storage prefetch hints
/// from a block header and body (beneficiary, withdrawals, tx recipients,
/// EIP-2930/1559/4844/7702 access lists, EIP-7702 delegation targets, and
/// optional pre-recovered tx senders) without running ECDSA on the hot path.
pub fn extractBlockHints(
    allocator: std.mem.Allocator,
    block: *const primitives.Block.Block,
    extra_senders: []const [20]u8,
) !OwnedBlockHints {
    var seen_addrs = std.AutoHashMapUnmanaged([20]u8, void).empty;
    defer seen_addrs.deinit(allocator);
    var seen_slots = std.AutoHashMapUnmanaged(SlotHint, void).empty;
    defer seen_slots.deinit(allocator);

    var addrs = std.ArrayListUnmanaged([20]u8).empty;
    errdefer addrs.deinit(allocator);
    var slots = std.ArrayListUnmanaged(SlotHint).empty;
    errdefer slots.deinit(allocator);

    try addUniqueAddr(allocator, &seen_addrs, &addrs, block.header.beneficiary.bytes);
    for (extra_senders) |sender| {
        try addUniqueAddr(allocator, &seen_addrs, &addrs, sender);
    }
    if (block.body.withdrawals) |withdrawals| {
        for (withdrawals) |w| {
            try addUniqueAddr(allocator, &seen_addrs, &addrs, w.address.bytes);
        }
    }

    var tx_arena = std.heap.ArenaAllocator.init(allocator);
    defer tx_arena.deinit();
    for (block.body.transactions) |tx_data| {
        _ = tx_arena.reset(.retain_capacity);
        const decoded = tx_encoding.decodeEnvelope(tx_arena.allocator(), tx_data.raw) catch continue;
        try addEnvelopeHints(allocator, &seen_addrs, &addrs, &seen_slots, &slots, decoded);
    }

    return .{
        .addresses = try addrs.toOwnedSlice(allocator),
        .slots = try slots.toOwnedSlice(allocator),
    };
}

/// Extracts deduplicated prefetch hints directly from already-decoded
/// transactions and parallel-recovered senders, avoiding duplicate RLP parsing
/// and prewarming every cold sender account before EVM execution starts.
pub fn extractPreparedHints(
    allocator: std.mem.Allocator,
    block: *const primitives.Block.Block,
    envelopes: []const tx_encoding.DecodedEnvelope,
    senders: []const primitives.Address,
) !OwnedBlockHints {
    var seen_addrs = std.AutoHashMapUnmanaged([20]u8, void).empty;
    defer seen_addrs.deinit(allocator);
    var seen_slots = std.AutoHashMapUnmanaged(SlotHint, void).empty;
    defer seen_slots.deinit(allocator);

    var addrs = std.ArrayListUnmanaged([20]u8).empty;
    errdefer addrs.deinit(allocator);
    var slots = std.ArrayListUnmanaged(SlotHint).empty;
    errdefer slots.deinit(allocator);

    try addUniqueAddr(allocator, &seen_addrs, &addrs, block.header.beneficiary.bytes);
    for (senders) |sender| {
        try addUniqueAddr(allocator, &seen_addrs, &addrs, sender.bytes);
    }
    if (block.body.withdrawals) |withdrawals| {
        for (withdrawals) |w| {
            try addUniqueAddr(allocator, &seen_addrs, &addrs, w.address.bytes);
        }
    }
    for (envelopes) |decoded| {
        try addEnvelopeHints(allocator, &seen_addrs, &addrs, &seen_slots, &slots, decoded);
    }

    return .{
        .addresses = try addrs.toOwnedSlice(allocator),
        .slots = try slots.toOwnedSlice(allocator),
    };
}

fn addEnvelopeHints(
    allocator: std.mem.Allocator,
    seen_addrs: *std.AutoHashMapUnmanaged([20]u8, void),
    addrs: *std.ArrayListUnmanaged([20]u8),
    seen_slots: *std.AutoHashMapUnmanaged(SlotHint, void),
    slots: *std.ArrayListUnmanaged(SlotHint),
    decoded: tx_encoding.DecodedEnvelope,
) !void {
    switch (decoded) {
        .legacy => |tx| {
            if (tx.to) |to| try addUniqueAddr(allocator, seen_addrs, addrs, to.bytes);
        },
        .eip2930 => |tx| {
            if (tx.to) |to| try addUniqueAddr(allocator, seen_addrs, addrs, to.bytes);
            try addAccessListHints(allocator, seen_addrs, addrs, seen_slots, slots, tx.access_list);
        },
        .eip1559 => |tx| {
            if (tx.to) |to| try addUniqueAddr(allocator, seen_addrs, addrs, to.bytes);
            try addAccessListHints(allocator, seen_addrs, addrs, seen_slots, slots, tx.access_list);
        },
        .eip4844 => |tx| {
            try addUniqueAddr(allocator, seen_addrs, addrs, tx.to.bytes);
            try addAccessListHints(allocator, seen_addrs, addrs, seen_slots, slots, tx.access_list);
        },
        .eip7702 => |tx| {
            try addUniqueAddr(allocator, seen_addrs, addrs, tx.to.bytes);
            try addAccessListHints(allocator, seen_addrs, addrs, seen_slots, slots, tx.access_list);
            for (tx.authorization_list) |auth| {
                try addUniqueAddr(allocator, seen_addrs, addrs, auth.address.bytes);
            }
        },
    }
}

fn addUniqueAddr(
    allocator: std.mem.Allocator,
    seen: *std.AutoHashMapUnmanaged([20]u8, void),
    out: *std.ArrayListUnmanaged([20]u8),
    addr: [20]u8,
) !void {
    const gop = try seen.getOrPut(allocator, addr);
    if (!gop.found_existing) try out.append(allocator, addr);
}

fn addAccessListHints(
    allocator: std.mem.Allocator,
    seen_addrs: *std.AutoHashMapUnmanaged([20]u8, void),
    addrs: *std.ArrayListUnmanaged([20]u8),
    seen_slots: *std.AutoHashMapUnmanaged(SlotHint, void),
    slots: *std.ArrayListUnmanaged(SlotHint),
    access_list: []const primitives.Transaction.AccessListItem,
) !void {
    for (access_list) |item| {
        try addUniqueAddr(allocator, seen_addrs, addrs, item.address.bytes);
        for (item.storage_keys) |slot_be| {
            const hint = SlotHint{
                .address = item.address.bytes,
                .slot = std.mem.readInt(u256, &slot_be, .big),
            };
            const gop = try seen_slots.getOrPut(allocator, hint);
            if (!gop.found_existing) try slots.append(allocator, hint);
        }
    }
}

const PrefetchJob = struct {
    allocator: std.mem.Allocator,
    kv: kv_mod.KvBackend,
    addresses: []const [20]u8,
    slots: []const SlotHint,
    cancelled: *const std.atomic.Value(bool),

    fn run(raw: *anyopaque) void {
        const self: *PrefetchJob = @ptrCast(@alignCast(raw));
        var scratch = std.ArrayList(u8){};
        defer scratch.deinit(self.allocator);

        var acct_hashes = std.ArrayListUnmanaged([32]u8).empty;
        defer acct_hashes.deinit(self.allocator);
        acct_hashes.ensureTotalCapacity(self.allocator, self.addresses.len) catch {};

        // Phase 1: Prefetch accounts, contract bytecodes, and access-list storage slots
        // for the sequential EVM execution thread.
        for (self.addresses) |addr| {
            if (self.cancelled.load(.acquire)) return;
            var ah: [32]u8 = undefined;
            std.crypto.hash.sha3.Keccak256.hash(&addr, &ah, .{});
            acct_hashes.append(self.allocator, ah) catch {};
            scratch.clearRetainingCapacity();
            const found = self.kv.get(.accounts, &ah, &scratch, self.allocator) catch return;
            if (found) {
                if (flat_codec.decodeAccount(scratch.items)) |acct| {
                    if (!std.mem.eql(u8, &acct.code_hash, &flat_codec.empty_code_hash)) {
                        if (self.cancelled.load(.acquire)) return;
                        scratch.clearRetainingCapacity();
                        _ = self.kv.get(.code, &acct.code_hash, &scratch, self.allocator) catch return;
                    }
                } else |_| {}
            }
        }

        var slot_keys = std.ArrayListUnmanaged([64]u8).empty;
        defer slot_keys.deinit(self.allocator);
        slot_keys.ensureTotalCapacity(self.allocator, self.slots.len) catch {};
        for (self.slots) |s| {
            if (self.cancelled.load(.acquire)) return;
            var sk: [64]u8 = undefined;
            std.crypto.hash.sha3.Keccak256.hash(&s.address, sk[0..32], .{});
            var be: [32]u8 = undefined;
            std.mem.writeInt(u256, &be, s.slot, .big);
            std.crypto.hash.sha3.Keccak256.hash(&be, sk[32..64], .{});
            slot_keys.append(self.allocator, sk) catch {};
            scratch.clearRetainingCapacity();
            _ = self.kv.get(.storage, &sk, &scratch, self.allocator) catch return;
        }

        // Phase 2: While sequential EVM execution runs on the main thread, walk
        // read-only HalfPath `.trie_accounts` and `.trie_storage` paths so cold
        // deep SSTable blocks are resident in `BlockCache` before merkleization.
        if (acct_hashes.items.len > 0) {
            if (self.cancelled.load(.acquire)) return;
            var root_buf = std.ArrayList(u8){};
            defer root_buf.deinit(self.allocator);
            const root_pk = path_key.encodePath(&.{});
            const has_root = self.kv.get(.trie_accounts, root_pk.slice(), &root_buf, self.allocator) catch false;
            if (has_root) {
                for (acct_hashes.items) |ah| {
                    if (self.cancelled.load(.acquire)) return;
                    prefetchAccountTriePath(
                        self.allocator,
                        self.kv,
                        root_buf.items,
                        ah,
                        &scratch,
                        self.cancelled,
                    );
                }
            }
        }
        for (slot_keys.items) |sk| {
            if (self.cancelled.load(.acquire)) return;
            prefetchStorageTriePath(
                self.allocator,
                self.kv,
                sk[0..32].*,
                sk[32..64].*,
                &scratch,
                self.cancelled,
            );
        }
    }
};

fn prefetchAccountTriePath(
    allocator: std.mem.Allocator,
    kv: kv_mod.KvBackend,
    root_rlp: []const u8,
    account_hash: [32]u8,
    scratch: *std.ArrayList(u8),
    cancelled: *const std.atomic.Value(bool),
) void {
    const nibs = path_key.Nibbles.fromHash(account_hash);
    const first_step = node_codec.nextChildOnPath(root_rlp, &nibs.buf, 0) catch return;
    var depth: usize = switch (first_step) {
        .done => return,
        .descend => |next_depth| next_depth,
    };
    while (depth < path_key.max_nibbles) {
        if (cancelled.load(.acquire)) return;
        const pk = path_key.encodePath(nibs.buf[0..depth]);
        scratch.clearRetainingCapacity();
        const found = kv.get(.trie_accounts, pk.slice(), scratch, allocator) catch return;
        if (!found) return;
        const step = node_codec.nextChildOnPath(scratch.items, &nibs.buf, depth) catch return;
        switch (step) {
            .done => return,
            .descend => |next_depth| depth = next_depth,
        }
    }
}

fn prefetchStorageTriePath(
    allocator: std.mem.Allocator,
    kv: kv_mod.KvBackend,
    account_hash: [32]u8,
    slot_hash: [32]u8,
    scratch: *std.ArrayList(u8),
    cancelled: *const std.atomic.Value(bool),
) void {
    const nibs = path_key.Nibbles.fromHash(slot_hash);
    var depth: usize = 0;
    while (depth < path_key.max_nibbles) {
        if (cancelled.load(.acquire)) return;
        const sk = path_key.encodeStoragePath(account_hash, nibs.buf[0..depth]);
        scratch.clearRetainingCapacity();
        const found = kv.get(.trie_storage, sk.slice(), scratch, allocator) catch return;
        if (!found) return;
        const step = node_codec.nextChildOnPath(scratch.items, &nibs.buf, depth) catch return;
        switch (step) {
            .done => return,
            .descend => |next_depth| depth = next_depth,
        }
    }
}

/// Coordinates advisory prewarming jobs for one block execution.
pub const Prewarmer = struct {
    allocator: std.mem.Allocator,
    kv: kv_mod.KvBackend,
    exec: executor_mod.Executor,
    cancelled: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    jobs: std.ArrayListUnmanaged(PrefetchJob) = .empty,

    pub fn init(allocator: std.mem.Allocator, kv: kv_mod.KvBackend, exec: executor_mod.Executor) Prewarmer {
        return .{ .allocator = allocator, .kv = kv, .exec = exec };
    }

    pub fn deinit(self: *Prewarmer) void {
        self.cancelAndDrain();
        self.jobs.deinit(self.allocator);
    }

    /// Splits `hints` across worker shards and schedules advisory KV prefetches.
    /// Returns the number of advisory tasks accepted by `exec`.
    pub fn start(self: *Prewarmer, hints: BlockHints) !usize {
        const workers: usize = @max(@as(usize, 1), @as(usize, self.exec.parallelism()));
        if (workers <= 1) return 0;
        const total = hints.addresses.len + hints.slots.len;
        if (total == 0) return 0;

        self.cancelled.store(false, .release);
        self.jobs.clearRetainingCapacity();
        try self.jobs.ensureTotalCapacity(self.allocator, workers);

        var spawned: usize = 0;
        const addr_chunk = (hints.addresses.len + workers - 1) / workers;
        const slot_chunk = (hints.slots.len + workers - 1) / workers;
        for (0..workers) |w| {
            const a_start = @min(w * addr_chunk, hints.addresses.len);
            const a_end = @min(a_start + addr_chunk, hints.addresses.len);
            const s_start = @min(w * slot_chunk, hints.slots.len);
            const s_end = @min(s_start + slot_chunk, hints.slots.len);
            if (a_start == a_end and s_start == s_end) continue;

            self.jobs.appendAssumeCapacity(.{
                .allocator = self.allocator,
                .kv = self.kv,
                .addresses = hints.addresses[a_start..a_end],
                .slots = hints.slots[s_start..s_end],
                .cancelled = &self.cancelled,
            });
            const job_ptr = &self.jobs.items[self.jobs.items.len - 1];
            if (self.exec.spawnAdvisory(.{ .ctx = @ptrCast(job_ptr), .run = PrefetchJob.run })) {
                spawned += 1;
            }
        }
        return spawned;
    }

    /// Signals in-flight prefetch jobs to stop and waits for them to exit.
    pub fn cancelAndDrain(self: *Prewarmer) void {
        self.cancelled.store(true, .release);
        self.exec.drain();
    }
};

test "Prewarmer is a clean no-op on InlineExecutor and drains cleanly" {
    const allocator = std.testing.allocator;
    var mem = kv_mod.MemKv.init(allocator);
    defer mem.deinit();

    var pw = Prewarmer.init(allocator, mem.backend(), executor_mod.InlineExecutor.executor());
    defer pw.deinit();

    const addrs = [_][20]u8{ [_]u8{1} ** 20, [_]u8{2} ** 20 };
    const slots = [_]SlotHint{.{ .address = addrs[0], .slot = 9 }};
    try std.testing.expectEqual(@as(usize, 0), try pw.start(.{ .addresses = &addrs, .slots = &slots }));
    pw.cancelAndDrain();
}

test "extractBlockHints deduplicates beneficiary, withdrawals, senders, and access-list slots" {
    const allocator = std.testing.allocator;
    const beneficiary = primitives.Address{ .bytes = [_]u8{0x11} ** 20 };
    const w_addr = primitives.Address{ .bytes = [_]u8{0x22} ** 20 };
    const sender = [_]u8{0x33} ** 20;
    const target = primitives.Address{ .bytes = [_]u8{0x44} ** 20 };
    const al_addr = primitives.Address{ .bytes = [_]u8{0x55} ** 20 };
    var slot_be: [32]u8 = [_]u8{0} ** 32;
    slot_be[31] = 0x2a;

    // Build a real EIP-1559 envelope (0x02 || RLP([chain_id, nonce, tip, ...])).
    const wrapList = struct {
        fn call(a: std.mem.Allocator, items: []const []const u8) ![]u8 {
            var total: usize = 0;
            for (items) |it| total += it.len;
            var out = std.ArrayList(u8){};
            if (total <= 55) {
                try out.append(a, @intCast(0xc0 + total));
            } else {
                const len_bytes = try primitives.Rlp.encodeLength(a, total);
                try out.append(a, @intCast(0xf7 + len_bytes.len));
                try out.appendSlice(a, len_bytes);
            }
            for (items) |it| try out.appendSlice(a, it);
            return out.toOwnedSlice(a);
        }
    }.call;

    var rlp_arena = std.heap.ArenaAllocator.init(allocator);
    defer rlp_arena.deinit();
    const a = rlp_arena.allocator();
    const enc_slot = try primitives.Rlp.encodeBytes(a, &slot_be);
    const slot_list = try wrapList(a, &.{ enc_slot, enc_slot });
    const al_entry = try wrapList(a, &.{ try primitives.Rlp.encodeBytes(a, &al_addr.bytes), slot_list });
    const al_list = try wrapList(a, &.{al_entry});
    const r_bytes = [_]u8{1} ** 32;
    const s_bytes = [_]u8{1} ** 32;
    const tx_body = try wrapList(a, &.{
        try primitives.Rlp.encode(a, @as(u64, 1)),
        try primitives.Rlp.encode(a, @as(u64, 0)),
        try primitives.Rlp.encode(a, @as(u64, 1)),
        try primitives.Rlp.encode(a, @as(u64, 2)),
        try primitives.Rlp.encode(a, @as(u64, 21_000)),
        try primitives.Rlp.encodeBytes(a, &target.bytes),
        try primitives.Rlp.encode(a, @as(u64, 0)),
        try primitives.Rlp.encodeBytes(a, &.{}),
        al_list,
        try primitives.Rlp.encode(a, @as(u8, 0)),
        try primitives.Rlp.encodeBytes(a, &r_bytes),
        try primitives.Rlp.encodeBytes(a, &s_bytes),
    });
    const raw_tx = try allocator.alloc(u8, 1 + tx_body.len);
    defer allocator.free(raw_tx);
    raw_tx[0] = 0x02;
    @memcpy(raw_tx[1..], tx_body);

    var header = primitives.BlockHeader.BlockHeader{};
    header.beneficiary = beneficiary;
    const withdrawals = [_]primitives.BlockBody.Withdrawal{
        .{ .index = 0, .validator_index = 1, .address = w_addr, .amount = 100 },
        .{ .index = 1, .validator_index = 2, .address = beneficiary, .amount = 50 },
    };
    const block_txs = [_]primitives.BlockBody.TransactionData{.{ .raw = raw_tx }};
    const block = primitives.Block.Block{
        .header = header,
        .body = .{
            .transactions = &block_txs,
            .ommers = &.{},
            .withdrawals = &withdrawals,
        },
        .hash = [_]u8{0} ** 32,
        .size = 0,
    };

    var hints = try extractBlockHints(allocator, &block, &.{ sender, sender });
    defer hints.deinit(allocator);
    // beneficiary + sender + w_addr + target + al_addr = 5 unique addresses
    try std.testing.expectEqual(@as(usize, 5), hints.addresses.len);
    // Duplicate slot_be deduplicated to 1 slot hint
    try std.testing.expectEqual(@as(usize, 1), hints.slots.len);
    try std.testing.expectEqualSlices(u8, &al_addr.bytes, &hints.slots[0].address);
    try std.testing.expectEqual(@as(u256, 0x2a), hints.slots[0].slot);
}

test "Prewarmer prefetches contract bytecode and walks HalfPath account and storage tries" {
    const allocator = std.testing.allocator;
    var mem = kv_mod.MemKv.init(allocator);
    defer mem.deinit();

    const CountingKv = struct {
        inner: kv_mod.KvBackend,
        reads: [kv_mod.Column.count]usize = [_]usize{0} ** kv_mod.Column.count,

        const vtable = kv_mod.KvBackend.VTable{
            .get = getFn,
            .write = writeFn,
            .iterate = iterateFn,
            .deleteRange = deleteRangeFn,
            .setCacheBudget = setCacheBudgetFn,
        };

        fn backend(self: *@This()) kv_mod.KvBackend {
            return .{ .ptr = @ptrCast(self), .vtable = &vtable };
        }

        fn getFn(
            ptr: *anyopaque,
            col: kv_mod.Column,
            key: []const u8,
            out: *std.ArrayList(u8),
            alloc: std.mem.Allocator,
        ) kv_mod.Error!bool {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            self.reads[@intFromEnum(col)] += 1;
            return self.inner.get(col, key, out, alloc);
        }

        fn writeFn(ptr: *anyopaque, ops: []const kv_mod.Op, durable: bool) kv_mod.Error!void {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            return self.inner.write(ops, durable);
        }

        fn iterateFn(
            ptr: *anyopaque,
            alloc: std.mem.Allocator,
            col: kv_mod.Column,
            start: []const u8,
        ) kv_mod.Error!kv_mod.Iterator {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            return self.inner.iterate(alloc, col, start);
        }

        fn deleteRangeFn(
            ptr: *anyopaque,
            col: kv_mod.Column,
            start: []const u8,
            end: []const u8,
        ) kv_mod.Error!void {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            return self.inner.deleteRange(col, start, end);
        }

        fn setCacheBudgetFn(ptr: *anyopaque, col: kv_mod.Column, bytes: u64) void {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            self.inner.setCacheBudget(col, bytes);
        }
    };

    const RunNowExec = struct {
        const vtable = executor_mod.Executor.VTable{
            .parallelism = parallelismFn,
            .runBatch = runBatchFn,
            .spawnAdvisory = spawnAdvisoryFn,
            .drain = drainFn,
        };
        fn executor() executor_mod.Executor {
            return .{ .ptr = undefined, .vtable = &vtable };
        }
        fn parallelismFn(_: *anyopaque) u32 {
            return 2;
        }
        fn runBatchFn(_: *anyopaque, tasks: []const executor_mod.Task) void {
            for (tasks) |t| t.run(t.ctx);
        }
        fn spawnAdvisoryFn(_: *anyopaque, task: executor_mod.Task) bool {
            task.run(task.ctx);
            return true;
        }
        fn drainFn(_: *anyopaque) void {}
    };

    const addr = [_]u8{0xaa} ** 20;
    var ah: [32]u8 = undefined;
    std.crypto.hash.sha3.Keccak256.hash(&addr, &ah, .{});
    const code_bytes = [_]u8{ 0x60, 0x00, 0x60, 0x00, 0xf3 };
    var code_hash: [32]u8 = undefined;
    std.crypto.hash.sha3.Keccak256.hash(&code_bytes, &code_hash, .{});

    var acct_buf: [flat_codec.max_account_rlp_len]u8 = undefined;
    const acct_rlp = flat_codec.encodeSlimAccount(&acct_buf, .{
        .nonce = 3,
        .balance = 1000,
        .code_hash = code_hash,
    });

    // Build a 2-level branch -> leaf account trie and storage trie along `ah` and `sh`.
    const acct_nibs = path_key.Nibbles.fromHash(ah);
    var leaf_val = [_]u8{0x42} ** 40;
    const acct_leaf = node_codec.Node{ .leaf = .{
        .suffix = path_key.Nibbles.fromSlice(acct_nibs.buf[1..]),
        .value = &leaf_val,
    } };
    const acct_leaf_rlp = try node_codec.encodeNode(allocator, &acct_leaf);
    defer allocator.free(acct_leaf_rlp);

    var acct_root = node_codec.Node{ .branch = .{} };
    acct_root.branch.children[acct_nibs.buf[0]] = node_codec.ChildRef.fromNodeRlp(acct_leaf_rlp);
    acct_root.branch.children[(acct_nibs.buf[0] + 1) % 16] = .{ .hash = [_]u8{0x11} ** 32 };
    const acct_root_rlp = try node_codec.encodeNode(allocator, &acct_root);
    defer allocator.free(acct_root_rlp);

    var slot_be: [32]u8 = [_]u8{0} ** 32;
    slot_be[31] = 7;
    var sh: [32]u8 = undefined;
    std.crypto.hash.sha3.Keccak256.hash(&slot_be, &sh, .{});
    const slot_nibs = path_key.Nibbles.fromHash(sh);
    const stor_leaf = node_codec.Node{ .leaf = .{
        .suffix = path_key.Nibbles.fromSlice(slot_nibs.buf[1..]),
        .value = &leaf_val,
    } };
    const stor_leaf_rlp = try node_codec.encodeNode(allocator, &stor_leaf);
    defer allocator.free(stor_leaf_rlp);

    var stor_root = node_codec.Node{ .branch = .{} };
    stor_root.branch.children[slot_nibs.buf[0]] = node_codec.ChildRef.fromNodeRlp(stor_leaf_rlp);
    stor_root.branch.children[(slot_nibs.buf[0] + 1) % 16] = .{ .hash = [_]u8{0x22} ** 32 };
    const stor_root_rlp = try node_codec.encodeNode(allocator, &stor_root);
    defer allocator.free(stor_root_rlp);

    const root_pk = path_key.encodePath(&.{});
    const child_pk = path_key.encodePath(acct_nibs.buf[0..1]);
    const stor_root_sk = path_key.encodeStoragePath(ah, &.{});
    const stor_child_sk = path_key.encodeStoragePath(ah, slot_nibs.buf[0..1]);

    const ops = [_]kv_mod.Op{
        .{ .column = .accounts, .key = &ah, .value = acct_rlp },
        .{ .column = .code, .key = &code_hash, .value = &code_bytes },
        .{ .column = .trie_accounts, .key = root_pk.slice(), .value = acct_root_rlp },
        .{ .column = .trie_accounts, .key = child_pk.slice(), .value = acct_leaf_rlp },
        .{ .column = .trie_storage, .key = stor_root_sk.slice(), .value = stor_root_rlp },
        .{ .column = .trie_storage, .key = stor_child_sk.slice(), .value = stor_leaf_rlp },
    };
    try mem.backend().write(&ops, false);

    var counting = CountingKv{ .inner = mem.backend() };
    var pw = Prewarmer.init(allocator, counting.backend(), RunNowExec.executor());
    defer pw.deinit();

    const spawned = try pw.start(.{
        .addresses = &.{addr},
        .slots = &.{.{ .address = addr, .slot = 7 }},
    });
    try std.testing.expectEqual(@as(usize, 1), spawned);
    pw.cancelAndDrain();

    try std.testing.expectEqual(@as(usize, 1), counting.reads[@intFromEnum(kv_mod.Column.accounts)]);
    try std.testing.expectEqual(@as(usize, 1), counting.reads[@intFromEnum(kv_mod.Column.code)]);
    try std.testing.expectEqual(@as(usize, 1), counting.reads[@intFromEnum(kv_mod.Column.storage)]);
    // root + depth-1 child leaf
    try std.testing.expectEqual(@as(usize, 2), counting.reads[@intFromEnum(kv_mod.Column.trie_accounts)]);
    // storage root + depth-1 child leaf
    try std.testing.expectEqual(@as(usize, 2), counting.reads[@intFromEnum(kv_mod.Column.trie_storage)]);
}
