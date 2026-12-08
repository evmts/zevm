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

pub const PrefetchJob = struct {
    allocator: std.mem.Allocator,
    kv: kv_mod.KvBackend,
    addresses: []const [20]u8,
    slots: []const SlotHint,
    cancelled: *const std.atomic.Value(bool),

    fn run(raw: *anyopaque) void {
        const self: *PrefetchJob = @ptrCast(@alignCast(raw));
        var scratch = std.ArrayList(u8){};
        defer scratch.deinit(self.allocator);

        for (self.addresses) |addr| {
            if (self.cancelled.load(.acquire)) return;
            var ah: [32]u8 = undefined;
            std.crypto.hash.sha3.Keccak256.hash(&addr, &ah, .{});
            _ = self.kv.get(.accounts, &ah, &scratch, self.allocator) catch return;
        }
        for (self.slots) |s| {
            if (self.cancelled.load(.acquire)) return;
            var sk: [64]u8 = undefined;
            std.crypto.hash.sha3.Keccak256.hash(&s.address, sk[0..32], .{});
            var be: [32]u8 = undefined;
            std.mem.writeInt(u256, &be, s.slot, .big);
            std.crypto.hash.sha3.Keccak256.hash(&be, sk[32..64], .{});
            _ = self.kv.get(.storage, &sk, &scratch, self.allocator) catch return;
        }
    }
};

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
            if (self.exec.spawnAdvisoryStage(.prewarm, 0, .{ .ctx = @ptrCast(job_ptr), .run = PrefetchJob.run })) {
                spawned += 1;
            }
        }
        return spawned;
    }

    /// Allows prefetch jobs to run again after `cancelAndDrain`. `start` does
    /// the same; callers that only use `spawnAddresses` call this first.
    pub fn arm(self: *Prewarmer) void {
        self.cancelled.store(false, .release);
    }

    /// Schedules an advisory account prefetch of `addresses` in the
    /// caller-owned `job`. `job` and `addresses` must stay valid until
    /// `cancelAndDrain` returns. Safe to call from executor tasks.
    pub fn spawnAddresses(self: *Prewarmer, job: *PrefetchJob, addresses: []const [20]u8, distance: u32) bool {
        job.* = .{
            .allocator = self.allocator,
            .kv = self.kv,
            .addresses = addresses,
            .slots = &.{},
            .cancelled = &self.cancelled,
        };
        return self.exec.spawnAdvisoryStage(.prewarm, distance, .{ .ctx = @ptrCast(job), .run = PrefetchJob.run });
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
