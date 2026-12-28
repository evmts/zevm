//! Host snapshot differential test and paired microbenchmark. No GPU required.
const std = @import("std");
const snapshot = @import("snapshot");
const abi = snapshot.abi;

const Address = struct { bytes: abi.Address };
const State = struct { nonce: u64 = 0, balance: u256 = 0, code_hash: abi.Word = @splat(0), storage_root: abi.Word = @splat(0) };
const Slots = std.AutoHashMap(u256, u256);
const Shape = enum { accounts, mixed, overlapping, disjoint };
const Fixture = struct {
    accounts: std.AutoHashMap(Address, State),
    codes: std.AutoHashMap(Address, []const u8),
    stores: std.AutoHashMap(Address, Slots),

    fn init(a: std.mem.Allocator, shape: Shape, size: usize, seed: u64) !Fixture {
        var f = Fixture{ .accounts = .init(a), .codes = .init(a), .stores = .init(a) };
        var prng = std.Random.DefaultPrng.init(seed);
        const r = prng.random();
        for (0..size) |i| {
            var address: Address = undefined;
            r.bytes(&address.bytes);
            std.mem.writeInt(u64, address.bytes[0..8], i, .big);
            const mask: u8 = switch (shape) {
                .accounts => 1,
                .overlapping => 7,
                .disjoint => @as(u8, 1) << @intCast(i % 3),
                .mixed => r.int(u3),
            };
            if (mask & 1 != 0) try f.accounts.put(address, .{ .nonce = r.int(u64), .balance = r.int(u256) });
            if (mask & 2 != 0) try f.codes.put(address, try a.dupe(u8, address.bytes[0..r.uintLessThan(u8, 21)]));
            if (mask & 4 == 0) continue;
            var entries = Slots.init(a);
            const count = r.uintLessThan(u8, 9);
            for (0..count) |_| try entries.put(r.int(u256), if (r.boolean()) r.int(u256) else 0);
            try f.stores.put(address, entries);
        }
        return f;
    }

    // Previous address-union algorithm. Keep the oracle independent of collect.
    fn reference(self: *Fixture, a: std.mem.Allocator) ![]abi.Account {
        var addresses = std.AutoHashMap(Address, void).init(a);
        inline for (.{ &self.accounts, &self.codes, &self.stores }) |cache| {
            var it = cache.keyIterator();
            while (it.next()) |address| try addresses.put(address.*, {});
        }
        const accounts = try a.alloc(abi.Account, addresses.count());
        var it = addresses.keyIterator();
        for (accounts) |*dst| {
            const address = (it.next() orelse return error.MissingAccount).*;
            const account = self.accounts.get(address) orelse State{};
            var slots: std.ArrayList(abi.Slot) = .empty;
            if (self.stores.getPtr(address)) |storage| {
                var entries = storage.iterator();
                while (entries.next()) |entry| {
                    if (entry.value_ptr.* == 0) continue;
                    try slots.append(a, .{ .key = snapshot.word(entry.key_ptr.*), .value = snapshot.word(entry.value_ptr.*) });
                }
            }
            dst.* = .{
                .address = address.bytes,
                .balance = snapshot.word(account.balance),
                .nonce = account.nonce,
                .code = .from(self.codes.get(address) orelse &.{}),
                .storage = .from(slots.items),
            };
        }
        return accounts;
    }

    fn candidate(self: *Fixture, a: std.mem.Allocator) ![]abi.Account {
        return snapshot.collect(a, &self.accounts, &self.codes, &self.stores);
    }

    fn check(self: *Fixture, a: std.mem.Allocator) !void {
        const expected = try self.reference(a);
        const actual = try self.candidate(a);
        try std.testing.expectEqual(expected.len, actual.len);
        var pending = std.AutoHashMap(abi.Address, *const abi.Account).init(a);
        for (expected) |*item| try pending.put(item.address, item);
        for (actual) |item| {
            const old = (pending.fetchRemove(item.address) orelse return error.UnexpectedAddress).value;
            try std.testing.expectEqual(old.balance, item.balance);
            try std.testing.expectEqual(old.nonce, item.nonce);
            try std.testing.expectEqualSlices(u8, old.code.itemsView(), item.code.itemsView());
            try std.testing.expectEqualDeep(old.storage.itemsView(), item.storage.itemsView());
        }
        try std.testing.expectEqual(0, pending.count());
    }
};

fn compare(allocator: std.mem.Allocator, seed: u64) !void {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var f = try Fixture.init(a, .mixed, seed % 97, seed);
    try f.check(a);
}

fn fuzz(_: void, smith: *std.testing.Smith) !void {
    try compare(std.testing.allocator, smith.value(u64));
}

test "GPU shadow snapshot agrees with the original address union" {
    if (@sizeOf(usize) == 8) try std.testing.expectEqual(96, @sizeOf(abi.Account));
    for (0..512) |seed| try compare(std.testing.allocator, seed);
    try std.testing.fuzz({}, fuzz, .{});
}

test "GPU shadow snapshot handles arena growth failures" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, compare, .{@as(u64, 94)});
}

const Sample = struct { ns: u64, capacity: usize };
fn measure(io: std.Io, f: *Fixture, comptime method: anytype, reps: usize) !Sample {
    var capacity: usize = 0;
    const start = std.Io.Timestamp.now(io, .awake);
    for (0..reps) |_| {
        var arena = std.heap.ArenaAllocator.init(std.heap.c_allocator);
        defer arena.deinit();
        const result = try method(f, arena.allocator());
        std.mem.doNotOptimizeAway(result.ptr);
        capacity = arena.queryCapacity();
    }
    return .{ .ns = @as(u64, @intCast(start.durationTo(std.Io.Timestamp.now(io, .awake)).nanoseconds)) / reps, .capacity = capacity };
}

pub fn main(init: std.process.Init) !void {
    var buffer: [8192]u8 = undefined;
    var out = std.Io.File.stdout().writerStreaming(init.io, &buffer);
    const w = &out.interface;
    var args = init.minimal.args.iterate();
    _ = args.next();
    if (args.next()) |option| {
        if (!std.mem.eql(u8, option, "--verify")) return error.InvalidOption;
        const start = try std.fmt.parseInt(u64, args.next() orelse return error.ExpectedSeed, 10);
        const count = try std.fmt.parseInt(u64, args.next() orelse return error.ExpectedCount, 10);
        if (count == 0 or args.next() != null) return error.InvalidArguments;
        const end = try std.math.add(u64, start, count);
        for (start..end) |seed| {
            compare(std.heap.c_allocator, seed) catch |err| {
                try w.print("snapshot comparison failed at seed {d}\n", .{seed});
                try w.flush();
                return err;
            };
        }
        try w.print("{d} snapshot comparisons passed, seeds {d} through {d}\n", .{ count, start, end - 1 });
        return w.flush();
    }
    try w.writeAll("shape,addresses,seed,pair,reference_ns,candidate_ns,reference_arena,candidate_arena\n");
    for ([_]Shape{ .accounts, .mixed, .overlapping, .disjoint }) |shape| {
        for ([_]usize{ 64, 1024, 16384 }) |size| {
            for (0..14) |i| {
                var arena = std.heap.ArenaAllocator.init(std.heap.c_allocator);
                defer arena.deinit();
                const a = arena.allocator();
                var f = try Fixture.init(a, shape, size, 901 + i);
                try f.check(a);
                const reps = 131072 / size;
                const reverse = i % 2 == 1;
                const first = if (reverse) try measure(init.io, &f, Fixture.candidate, reps) else try measure(init.io, &f, Fixture.reference, reps);
                const second = if (reverse) try measure(init.io, &f, Fixture.reference, reps) else try measure(init.io, &f, Fixture.candidate, reps);
                const old = if (reverse) second else first;
                const new = if (reverse) first else second;
                if (i >= 2) try w.print("{s},{d},{d},{d},{d},{d},{d},{d}\n", .{
                    @tagName(shape), size, 901 + i, i - 2, old.ns, new.ns, old.capacity, new.capacity,
                });
            }
            try w.flush();
        }
    }
}

test "GPU shadow emits only balances and nonces after clearing side caches" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_]usize{ 0, 1, 64, 1024 }) |n| {
        var f = try Fixture.init(a, .overlapping, n, 921);
        f.codes.clearRetainingCapacity();
        try f.check(a);
        f.stores.clearRetainingCapacity();
        try f.check(a);
        if (n == 0) continue;
        var keys = f.accounts.keyIterator();
        try f.codes.put((keys.next() orelse return error.MissingAccount).*, "code");
        try f.check(a);
    }
}
