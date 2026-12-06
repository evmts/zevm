//! Seeded account/storage mutation stream shared by every state-root engine.
//!
//! Round 0 creates the genesis set; later rounds update balances, nonces and
//! code, write and clear storage slots, delete accounts, create new accounts,
//! and resurrect deleted ones (with empty storage). Every engine consumes the
//! same op list, so any root difference is an engine difference.
const std = @import("std");
const primitives = @import("primitives");

pub const AccountOp = struct {
    address: primitives.Address,
    nonce: u64,
    balance: u256,
    /// Null keeps the current code.
    code: ?[]const u8 = null,
};

pub const Op = union(enum) {
    account: AccountOp,
    slot: struct { address: primitives.Address, slot: u256, value: u256 },
    delete: primitives.Address,
};

pub const Round = []const Op;

pub const Options = struct {
    seed: u64,
    genesis_accounts: usize = 256,
    ops_per_round: usize = 96,
};

/// Owns every round in `arena`.
pub const Stream = struct {
    arena: std.heap.ArenaAllocator,
    rounds: std.ArrayListUnmanaged(Round) = .empty,
    rng: std.Random.DefaultPrng,
    live: std.ArrayListUnmanaged(primitives.Address) = .empty,
    dead: std.ArrayListUnmanaged(primitives.Address) = .empty,
    next_id: u64 = 0,
    options: Options,

    pub fn init(allocator: std.mem.Allocator, options: Options) !Stream {
        var s = Stream{
            .arena = std.heap.ArenaAllocator.init(allocator),
            .rng = std.Random.DefaultPrng.init(options.seed),
            .options = options,
        };
        errdefer s.arena.deinit();
        try s.rounds.append(s.arena.allocator(), try s.genesis());
        return s;
    }

    pub fn deinit(self: *Stream) void {
        self.arena.deinit();
    }

    /// Round `i`, generating rounds up to `i` on demand.
    pub fn round(self: *Stream, i: usize) !Round {
        while (self.rounds.items.len <= i) {
            try self.rounds.append(self.arena.allocator(), try self.update());
        }
        return self.rounds.items[i];
    }

    fn newAddress(self: *Stream) primitives.Address {
        self.next_id += 1;
        var addr = primitives.Address.ZERO;
        std.mem.writeInt(u64, addr.bytes[12..20], 0x5000_0000 + self.next_id, .big);
        addr.bytes[0] = 0x5a;
        return addr;
    }

    fn randomCode(self: *Stream) ![]const u8 {
        const r = self.rng.random();
        const code = try self.arena.allocator().alloc(u8, r.intRangeAtMost(usize, 1, 200));
        r.bytes(code);
        return code;
    }

    fn slotKey(self: *Stream) u256 {
        const r = self.rng.random();
        return if (r.boolean()) r.uintLessThan(u64, 64) else r.int(u256);
    }

    fn accountOp(self: *Stream, address: primitives.Address, with_code: bool) !Op {
        const r = self.rng.random();
        return .{ .account = .{
            .address = address,
            .nonce = r.intRangeAtMost(u64, 1, 1000),
            .balance = @as(u256, r.int(u64)) + 1,
            .code = if (with_code) try self.randomCode() else null,
        } };
    }

    fn genesis(self: *Stream) !Round {
        const a = self.arena.allocator();
        var ops: std.ArrayListUnmanaged(Op) = .empty;
        const r = self.rng.random();
        for (0..self.options.genesis_accounts) |i| {
            const addr = self.newAddress();
            try self.live.append(a, addr);
            try ops.append(a, try self.accountOp(addr, i % 8 == 0));
            if (i % 3 != 0) continue;
            for (0..r.intRangeAtMost(usize, 1, 40)) |_| {
                try ops.append(a, .{ .slot = .{ .address = addr, .slot = self.slotKey(), .value = r.int(u256) | 1 } });
            }
        }
        return ops.toOwnedSlice(a);
    }

    fn update(self: *Stream) !Round {
        const a = self.arena.allocator();
        var ops: std.ArrayListUnmanaged(Op) = .empty;
        const r = self.rng.random();
        for (0..self.options.ops_per_round) |_| {
            const pick = r.uintLessThan(u8, 100);
            if (pick < 8 and self.live.items.len > 16) {
                const idx = r.uintLessThan(usize, self.live.items.len);
                const addr = self.live.swapRemove(idx);
                try self.dead.append(a, addr);
                try ops.append(a, .{ .delete = addr });
            } else if (pick < 16) {
                const addr = if (self.dead.items.len > 0 and r.boolean())
                    self.dead.swapRemove(r.uintLessThan(usize, self.dead.items.len))
                else
                    self.newAddress();
                try self.live.append(a, addr);
                try ops.append(a, try self.accountOp(addr, r.uintLessThan(u8, 4) == 0));
            } else if (pick < 50) {
                const addr = self.live.items[r.uintLessThan(usize, self.live.items.len)];
                try ops.append(a, try self.accountOp(addr, r.uintLessThan(u8, 16) == 0));
            } else {
                const addr = self.live.items[r.uintLessThan(usize, self.live.items.len)];
                const value: u256 = if (r.uintLessThan(u8, 4) == 0) 0 else r.int(u256) | 1;
                try ops.append(a, .{ .slot = .{ .address = addr, .slot = self.slotKey(), .value = value } });
            }
        }
        return ops.toOwnedSlice(a);
    }
};

/// Model account kept by the trie engines that are fed from ops, not from a
/// `StateManager`.
pub const ModelAccount = struct {
    nonce: u64,
    balance: u256,
    code_hash: [32]u8,
    slots: std.AutoHashMapUnmanaged(u256, u256) = .empty,
};

/// keccak256 of empty code.
pub const empty_code_hash: [32]u8 = .{
    0xc5, 0xd2, 0x46, 0x01, 0x86, 0xf7, 0x23, 0x3c, 0x92, 0x7e, 0x7d, 0xb2, 0xdc, 0xc7, 0x03, 0xc0,
    0xe5, 0x00, 0xb6, 0x53, 0xca, 0x82, 0x27, 0x3b, 0x7b, 0xfa, 0xd8, 0x04, 0x5d, 0x85, 0xa4, 0x70,
};

test "empty_code_hash is keccak256 of empty input" {
    var h: [32]u8 = undefined;
    std.crypto.hash.sha3.Keccak256.hash(&.{}, &h, .{});
    try std.testing.expectEqualSlices(u8, &h, &empty_code_hash);
}

/// Addresses an update touched, and whether each was deleted (so its storage
/// must be rebuilt from scratch) during the round.
pub const Dirty = struct {
    reset: bool = false,
    slots: std.AutoHashMapUnmanaged(u256, void) = .empty,
};

pub const Model = struct {
    allocator: std.mem.Allocator,
    accounts: std.AutoHashMapUnmanaged(primitives.Address, ModelAccount) = .empty,
    dirty: std.AutoArrayHashMapUnmanaged(primitives.Address, Dirty) = .empty,

    pub fn init(allocator: std.mem.Allocator) Model {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *Model) void {
        var it = self.accounts.valueIterator();
        while (it.next()) |acc| acc.slots.deinit(self.allocator);
        self.accounts.deinit(self.allocator);
        self.clearDirty();
        self.dirty.deinit(self.allocator);
    }

    pub fn clearDirty(self: *Model) void {
        for (self.dirty.values()) |*d| d.slots.deinit(self.allocator);
        self.dirty.clearRetainingCapacity();
    }

    fn markDirty(self: *Model, address: primitives.Address) !*Dirty {
        const gop = try self.dirty.getOrPut(self.allocator, address);
        if (!gop.found_existing) gop.value_ptr.* = .{};
        return gop.value_ptr;
    }

    pub fn apply(self: *Model, ops: Round) !void {
        for (ops) |op| switch (op) {
            .account => |acc| {
                _ = try self.markDirty(acc.address);
                const gop = try self.accounts.getOrPut(self.allocator, acc.address);
                if (!gop.found_existing) gop.value_ptr.* = .{ .nonce = 0, .balance = 0, .code_hash = empty_code_hash };
                gop.value_ptr.nonce = acc.nonce;
                gop.value_ptr.balance = acc.balance;
                if (acc.code) |code| std.crypto.hash.sha3.Keccak256.hash(code, &gop.value_ptr.code_hash, .{});
            },
            .slot => |s| {
                const d = try self.markDirty(s.address);
                try d.slots.put(self.allocator, s.slot, {});
                const acc = self.accounts.getPtr(s.address) orelse return error.SlotOnMissingAccount;
                if (s.value == 0) {
                    _ = acc.slots.remove(s.slot);
                } else {
                    try acc.slots.put(self.allocator, s.slot, s.value);
                }
            },
            .delete => |addr| {
                const d = try self.markDirty(addr);
                d.reset = true;
                d.slots.clearRetainingCapacity();
                if (self.accounts.fetchRemove(addr)) |kv| {
                    var slots = kv.value.slots;
                    slots.deinit(self.allocator);
                }
            },
        };
    }
};

/// RLP of a big-endian unsigned integer into `out`; returns bytes written.
pub fn rlpUint(out: []u8, value: u256) usize {
    if (value == 0) {
        out[0] = 0x80;
        return 1;
    }
    var be: [32]u8 = undefined;
    std.mem.writeInt(u256, &be, value, .big);
    const len: usize = (256 - @clz(value) + 7) / 8;
    if (len == 1 and be[31] < 0x80) {
        out[0] = be[31];
        return 1;
    }
    out[0] = 0x80 + @as(u8, @intCast(len));
    @memcpy(out[1 .. 1 + len], be[32 - len ..]);
    return 1 + len;
}

/// RLP `[nonce, balance, storage_root, code_hash]`, at most 110 bytes.
pub fn accountRlp(out: *[110]u8, nonce: u64, balance: u256, storage_root: [32]u8, code_hash: [32]u8) []const u8 {
    var payload: [108]u8 = undefined;
    var n = rlpUint(payload[0..], nonce);
    n += rlpUint(payload[n..], balance);
    payload[n] = 0xa0;
    @memcpy(payload[n + 1 .. n + 33], &storage_root);
    payload[n + 33] = 0xa0;
    @memcpy(payload[n + 34 .. n + 66], &code_hash);
    n += 66;
    var h: usize = 0;
    if (n <= 55) {
        out[0] = 0xc0 + @as(u8, @intCast(n));
        h = 1;
    } else {
        out[0] = 0xf8;
        out[1] = @intCast(n);
        h = 2;
    }
    @memcpy(out[h .. h + n], payload[0..n]);
    return out[0 .. h + n];
}

test "rlpUint encodes zero, single bytes, and multi-byte values" {
    var buf: [33]u8 = undefined;
    try std.testing.expectEqualSlices(u8, &.{0x80}, buf[0..rlpUint(&buf, 0)]);
    try std.testing.expectEqualSlices(u8, &.{0x7f}, buf[0..rlpUint(&buf, 0x7f)]);
    try std.testing.expectEqualSlices(u8, &.{ 0x81, 0x80 }, buf[0..rlpUint(&buf, 0x80)]);
    try std.testing.expectEqualSlices(u8, &.{ 0x82, 0x01, 0x00 }, buf[0..rlpUint(&buf, 0x100)]);
}

test "stream is deterministic for a seed" {
    var a = try Stream.init(std.testing.allocator, .{ .seed = 7, .genesis_accounts = 8, .ops_per_round = 8 });
    defer a.deinit();
    var b = try Stream.init(std.testing.allocator, .{ .seed = 7, .genesis_accounts = 8, .ops_per_round = 8 });
    defer b.deinit();
    const ra = try a.round(2);
    const rb = try b.round(2);
    try std.testing.expectEqual(ra.len, rb.len);
    for (ra, rb) |x, y| try std.testing.expectEqual(std.meta.activeTag(x), std.meta.activeTag(y));
}
