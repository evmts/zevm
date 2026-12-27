//! Snapshot the three local state caches before CPU execution starts.
//! The submission arena owns the output. Code stays borrowed until submit returns.
const std = @import("std");
pub const abi = @import("gpu_abi.zig");

pub fn word(n: u256) abi.Word {
    var bytes: abi.Word = undefined;
    std.mem.writeInt(u256, &bytes, n, .big);
    return bytes;
}

fn slots(arena: std.mem.Allocator, storage: ?*const std.AutoHashMap(u256, u256)) !abi.Span(abi.Slot) {
    const map = storage orelse return .from(&.{});
    var count: usize = 0;
    var values = map.valueIterator();
    while (values.next()) |value| count += @intFromBool(value.* != 0);
    if (count == 0) return .from(&.{});
    const output = try arena.alloc(abi.Slot, count);
    var n: usize = 0;
    var entries = map.iterator();
    while (entries.next()) |entry| {
        if (entry.value_ptr.* == 0) continue;
        output[n] = .{ .key = word(entry.key_ptr.*), .value = word(entry.value_ptr.*) };
        n += 1;
    }
    return .from(output);
}

// Retain only iterator entries for addresses absent from earlier caches.
// Map entries borrow both pointers. Nothing mutates the maps during collection.
fn extras(arena: std.mem.Allocator, map: anytype, earlier: anytype) ![]@TypeOf(map.*).Entry {
    const entries = try arena.alloc(@TypeOf(map.*).Entry, map.count());
    var n: usize = 0;
    var it = map.iterator();
    outer: while (it.next()) |entry| {
        inline for (earlier) |prior| {
            if (prior.contains(entry.key_ptr.*)) continue :outer;
        }
        entries[n] = entry;
        n += 1;
    }
    return entries[0..n];
}

/// Maps are keyed by address and remain immutable during this traversal.
/// Each address is emitted by its first owning cache in account, code, storage order.
pub fn collect(arena: std.mem.Allocator, accounts: anytype, codes: anytype, storage: anytype) ![]abi.Account {
    // A transfer-only snapshot needs neither secondary iterator nor per-row lookup.
    if (codes.count() == 0 and storage.count() == 0) {
        const rows = try arena.alloc(abi.Account, accounts.count());
        var it = accounts.iterator();
        for (rows) |*row| {
            const entry = it.next() orelse return error.MissingAccount;
            row.* = .{
                .address = entry.key_ptr.bytes,
                .balance = word(entry.value_ptr.balance),
                .nonce = entry.value_ptr.nonce,
                .code = .from(&.{}),
                .storage = .from(&.{}),
            };
        }
        return rows;
    }
    const contracts = try extras(arena, codes, .{accounts});
    const stores = try extras(arena, storage, .{ accounts, codes });
    const capacity = accounts.count() + contracts.len + stores.len;
    const result = try arena.alloc(abi.Account, capacity);
    var n: usize = 0;
    var states = accounts.iterator();
    while (states.next()) |entry| {
        const address = entry.key_ptr.*;
        result[n] = .{
            .address = address.bytes,
            .balance = word(entry.value_ptr.balance),
            .nonce = entry.value_ptr.nonce,
            .code = .from(codes.get(address) orelse &.{}),
            .storage = try slots(arena, storage.getPtr(address)),
        };
        n += 1;
    }
    for (contracts) |entry| {
        const address = entry.key_ptr.*;
        result[n] = .{
            .address = address.bytes,
            .balance = @splat(0),
            .nonce = 0,
            .code = .from(entry.value_ptr.*),
            .storage = try slots(arena, storage.getPtr(address)),
        };
        n += 1;
    }
    for (stores) |entry| {
        const address = entry.key_ptr.*;
        result[n] = .{
            .address = address.bytes,
            .balance = @splat(0),
            .nonce = 0,
            .code = .from(&.{}),
            .storage = try slots(arena, entry.value_ptr),
        };
        n += 1;
    }
    return result[0..n];
}
