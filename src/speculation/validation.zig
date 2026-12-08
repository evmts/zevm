//! Ordered validation of a speculative run's dependencies.
//!
//! Phase 1 validates by version, not by value. The run read parent state. The
//! ordered prefix (pre-block system calls and every earlier transaction) has
//! written exactly the entries of the main `StateManager` overlay, which
//! starts empty for a block imported on a persistent backend. A dependency
//! holds when the prefix wrote nothing the lookup could observe: the ordered
//! execution would then take the same backend path and get the same answer.
//!
//! The rule is conservative. A slot rewritten to its old value counts as a
//! conflict. A conflict discards the result; it never changes one.
//!
//! This file takes a read set and the ordered state and nothing else. It has
//! no access to scheduler policy or predictor hints.
const std = @import("std");
const primitives = @import("primitives");
const state_manager = @import("state-manager");
const read_set = @import("read_set.zig");

pub const Conflict = enum { account, storage, probe };

/// The first dependency the ordered prefix invalidated, or null when the
/// run's result equals what ordered execution on `ordered` produces.
pub fn firstConflict(reads: []const read_set.Dependency, ordered: *state_manager.StateManager) ?Conflict {
    std.debug.assert(ordered.hasBackend());
    const journal = &ordered.journaled_state;
    for (reads) |dependency| {
        const address = dependency.address;
        switch (dependency.kind) {
            .account => if (accountWritten(journal, address)) return .account,
            .storage => {
                if (journal.storage_cache.has(address, dependency.slot)) return .storage;
                if (storageReplaced(journal, address)) return .storage;
            },
            .has_storage, .probe => {
                if (accountWritten(journal, address)) return .probe;
                if (journal.storage_cache.cache.contains(address)) return .probe;
            },
        }
    }
    return null;
}

/// Whether the prefix deleted `address` or cleared its storage, which
/// changes the answer for every slot at once.
fn storageReplaced(journal: *state_manager.JournaledState, address: primitives.Address) bool {
    return journal.cleared_storage_accounts.contains(address) or journal.deleted_accounts.contains(address);
}

fn accountWritten(journal: *state_manager.JournaledState, address: primitives.Address) bool {
    return journal.account_cache.has(address) or
        journal.contract_cache.has(address) or
        storageReplaced(journal, address);
}

const fixture = struct {
    const a = primitives.Address{ .bytes = [_]u8{0xa1} ** 20 };
    const b = primitives.Address{ .bytes = [_]u8{0xb2} ** 20 };

    fn ordered(allocator: std.mem.Allocator, memory: *state_manager.MemoryStateBackend) !state_manager.StateManager {
        var sm = try state_manager.StateManager.init(allocator, null);
        sm.attachBackend(memory.backend());
        return sm;
    }
};

test "firstConflict accepts dependencies the ordered prefix did not write" {
    const allocator = std.testing.allocator;
    var memory = state_manager.MemoryStateBackend.init(allocator);
    defer memory.deinit();
    var sm = try fixture.ordered(allocator, &memory);
    defer sm.deinit();

    // The prefix wrote slot 1 of `a` and the balance of `b`.
    try sm.setStorage(fixture.a, 1, 5);
    try sm.setBalance(fixture.b, 9);
    // Reading through the ordered state caches a backend answer; that is not a write.
    _ = try sm.getStorage(fixture.a, 3);

    const reads = [_]read_set.Dependency{
        .{ .kind = .account, .address = fixture.a },
        .{ .kind = .storage, .address = fixture.a, .slot = 2 },
        .{ .kind = .storage, .address = fixture.a, .slot = 3 },
        .{ .kind = .storage, .address = fixture.b, .slot = 1 },
    };
    try std.testing.expectEqual(@as(?Conflict, null), firstConflict(&reads, &sm));
}

test "firstConflict reports each dependency kind the prefix invalidated" {
    const allocator = std.testing.allocator;
    var memory = state_manager.MemoryStateBackend.init(allocator);
    defer memory.deinit();
    var sm = try fixture.ordered(allocator, &memory);
    defer sm.deinit();
    try sm.setStorage(fixture.a, 1, 5);
    try sm.setBalance(fixture.b, 9);

    const slot = [_]read_set.Dependency{.{ .kind = .storage, .address = fixture.a, .slot = 1 }};
    try std.testing.expectEqual(@as(?Conflict, .storage), firstConflict(&slot, &sm));
    const account = [_]read_set.Dependency{.{ .kind = .account, .address = fixture.b }};
    try std.testing.expectEqual(@as(?Conflict, .account), firstConflict(&account, &sm));
    // A presence probe sees any entry, including a slot of an account never written as an account.
    const probe = [_]read_set.Dependency{.{ .kind = .probe, .address = fixture.a }};
    try std.testing.expectEqual(@as(?Conflict, .probe), firstConflict(&probe, &sm));
    const has_storage = [_]read_set.Dependency{.{ .kind = .has_storage, .address = fixture.a }};
    try std.testing.expectEqual(@as(?Conflict, .probe), firstConflict(&has_storage, &sm));
}

test "firstConflict treats code, delete and storage-clear writes as account and slot conflicts" {
    const allocator = std.testing.allocator;
    var memory = state_manager.MemoryStateBackend.init(allocator);
    defer memory.deinit();
    var sm = try fixture.ordered(allocator, &memory);
    defer sm.deinit();

    try sm.setCode(fixture.a, "\x00");
    const account = [_]read_set.Dependency{.{ .kind = .account, .address = fixture.a }};
    try std.testing.expectEqual(@as(?Conflict, .account), firstConflict(&account, &sm));

    try sm.deleteAccount(fixture.b);
    const deleted_account = [_]read_set.Dependency{.{ .kind = .account, .address = fixture.b }};
    try std.testing.expectEqual(@as(?Conflict, .account), firstConflict(&deleted_account, &sm));
    const deleted_slot = [_]read_set.Dependency{.{ .kind = .storage, .address = fixture.b, .slot = 4 }};
    try std.testing.expectEqual(@as(?Conflict, .storage), firstConflict(&deleted_slot, &sm));

    const c = primitives.Address{ .bytes = [_]u8{0xc3} ** 20 };
    try sm.markStorageCleared(c);
    const cleared_slot = [_]read_set.Dependency{.{ .kind = .storage, .address = c, .slot = 4 }};
    try std.testing.expectEqual(@as(?Conflict, .storage), firstConflict(&cleared_slot, &sm));
}

test "firstConflict ignores a prefix write that an enclosing revert undid" {
    const allocator = std.testing.allocator;
    var memory = state_manager.MemoryStateBackend.init(allocator);
    defer memory.deinit();
    var sm = try fixture.ordered(allocator, &memory);
    defer sm.deinit();

    try sm.checkpoint();
    try sm.setStorage(fixture.a, 1, 5);
    try sm.setBalance(fixture.a, 1);
    sm.revert();

    const reads = [_]read_set.Dependency{
        .{ .kind = .account, .address = fixture.a },
        .{ .kind = .storage, .address = fixture.a, .slot = 1 },
        .{ .kind = .probe, .address = fixture.a },
    };
    try std.testing.expectEqual(@as(?Conflict, null), firstConflict(&reads, &sm));
}
