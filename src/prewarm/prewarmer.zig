//! Nethermind-style parallel state prewarmer over `platform.Executor` + `platform.KvBackend`.
//!
//! Pure OS-free module (`std.fs` and `std.Thread` forbidden). Before/alongside
//! sequential Guillotine block execution, advisory worker tasks prefetch touched
//! hashed account, code, and storage keys into `KvBackend`'s thread-safe sharded
//! block cache, hiding SSD I/O latency without mutating canonical state.
//! On single-threaded / WASM hosts (`InlineExecutor`), `spawnAdvisory` returns
//! `false`, making prewarming a deterministic zero-cost no-op.
const std = @import("std");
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
