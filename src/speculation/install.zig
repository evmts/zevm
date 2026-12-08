//! Installs a validated speculative run's writes into the ordered state.
//!
//! The write set is the run's final overlay. A write made inside a frame that
//! reverted is not in the overlay, so it is never installed.
//!
//! The caller checkpoints `ordered` first and reverts on error, which makes
//! acceptance atomic. Every write goes through the journaled cache APIs so
//! the checkpoint, storage observers and cached roots stay coherent.
const std = @import("std");
const primitives = @import("primitives");
const state_manager = @import("state-manager");

/// Replays the overlay of `view` onto `ordered`.
///
/// Order matters for an account the run deleted or cleared and then wrote
/// again: the overlay keeps only the entries written after the delete, so the
/// delete goes first and the surviving entries follow.
pub fn installWrites(view: *state_manager.StateManager, ordered: *state_manager.StateManager) !void {
    std.debug.assert(view != ordered);
    const source = &view.journaled_state;
    const target = &ordered.journaled_state;

    var deleted = source.deleted_accounts.map.keyIterator();
    while (deleted.next()) |address| try target.deleteAccount(address.*);

    var cleared = source.cleared_storage_accounts.map.keyIterator();
    while (cleared.next()) |address| try target.markStorageCleared(address.*);

    try installStorage(&source.storage_cache, &target.storage_cache);

    var accounts = source.account_cache.iterator();
    while (accounts.next()) |entry| try target.putAccount(entry.key_ptr.*, entry.value_ptr.*);

    var code = source.contract_cache.cache.iterator();
    while (code.next()) |entry| try target.putCode(entry.key_ptr.*, entry.value_ptr.*);
}

fn installStorage(source: *state_manager.StorageCache, target: *state_manager.StorageCache) !void {
    var maps = source.cache.iterator();
    while (maps.next()) |entry| {
        const address = entry.key_ptr.*;
        // The transaction processor tests whether an address has a storage
        // map at all, so an empty map the run left behind is state too.
        if (entry.value_ptr.count() == 0 and !target.cache.contains(address)) {
            try target.put(address, 0, 0);
            // `delete` journals without a fallible path; reserve its entry.
            try target.undo_log.ensureUnusedCapacity(target.allocator, 1);
            _ = target.delete(address, 0);
            continue;
        }
        var slots = entry.value_ptr.iterator();
        while (slots.next()) |slot| try target.put(address, slot.key_ptr.*, slot.value_ptr.*);
    }
}

const fixture = struct {
    const a = primitives.Address{ .bytes = [_]u8{0xa1} ** 20 };
    const b = primitives.Address{ .bytes = [_]u8{0xb2} ** 20 };

    fn manager(allocator: std.mem.Allocator, memory: *state_manager.MemoryStateBackend) !state_manager.StateManager {
        var sm = try state_manager.StateManager.init(allocator, null);
        sm.attachBackend(memory.backend());
        return sm;
    }
};

test "installWrites replays accounts, slots and code, and a revert removes all of it" {
    const allocator = std.testing.allocator;
    var memory = state_manager.MemoryStateBackend.init(allocator);
    defer memory.deinit();
    try memory.putStorage(fixture.a, 1, 10);
    var view = try fixture.manager(allocator, &memory);
    defer view.deinit();
    var ordered = try fixture.manager(allocator, &memory);
    defer ordered.deinit();

    try view.setBalance(fixture.a, 70);
    try view.setNonce(fixture.a, 2);
    try view.setStorage(fixture.a, 1, 11);
    try view.setCode(fixture.b, "\x60\x00");
    // A write inside a reverted frame never reaches the overlay.
    try view.checkpoint();
    try view.setStorage(fixture.a, 2, 99);
    view.revert();

    try ordered.setStorage(fixture.a, 5, 55);
    try ordered.checkpoint();
    try installWrites(&view, &ordered);
    try std.testing.expectEqual(@as(u256, 70), try ordered.getBalance(fixture.a));
    try std.testing.expectEqual(@as(u64, 2), try ordered.getNonce(fixture.a));
    try std.testing.expectEqual(@as(u256, 11), try ordered.getStorage(fixture.a, 1));
    try std.testing.expectEqual(@as(u256, 0), try ordered.getStorage(fixture.a, 2));
    try std.testing.expect(!ordered.journaled_state.storage_cache.has(fixture.a, 2));
    try std.testing.expectEqual(@as(u256, 55), try ordered.getStorage(fixture.a, 5));
    try std.testing.expectEqualStrings("\x60\x00", try ordered.getCode(fixture.b));

    ordered.revert();
    try std.testing.expectEqual(@as(u256, 0), try ordered.getBalance(fixture.a));
    try std.testing.expectEqual(@as(u256, 10), try ordered.getStorage(fixture.a, 1));
    try std.testing.expectEqual(@as(u256, 55), try ordered.getStorage(fixture.a, 5));
    try std.testing.expectEqual(@as(usize, 0), (try ordered.getCode(fixture.b)).len);
}

test "installWrites applies a delete before the entries written after it" {
    const allocator = std.testing.allocator;
    var memory = state_manager.MemoryStateBackend.init(allocator);
    defer memory.deinit();
    try memory.putAccount(fixture.a, .{
        .nonce = 1,
        .balance = 5,
        .code_hash = primitives.State.EMPTY_CODE_HASH,
        .storage_root = primitives.State.EMPTY_TRIE_ROOT,
    });
    try memory.putStorage(fixture.a, 1, 10);
    var view = try fixture.manager(allocator, &memory);
    defer view.deinit();
    var ordered = try fixture.manager(allocator, &memory);
    defer ordered.deinit();

    try view.setStorage(fixture.a, 3, 30);
    try view.deleteAccount(fixture.a);
    try view.setBalance(fixture.a, 8);
    try view.markStorageCleared(fixture.b);
    try view.setStorage(fixture.b, 4, 40);

    try ordered.setStorage(fixture.b, 9, 90);
    try installWrites(&view, &ordered);

    try std.testing.expect(ordered.isAccountDeleted(fixture.a));
    try std.testing.expectEqual(@as(u256, 8), try ordered.getBalance(fixture.a));
    try std.testing.expectEqual(@as(u64, 0), try ordered.getNonce(fixture.a));
    try std.testing.expectEqual(@as(u256, 0), try ordered.getStorage(fixture.a, 1));
    try std.testing.expectEqual(@as(u256, 0), try ordered.getStorage(fixture.a, 3));
    try std.testing.expect(ordered.isStorageCleared(fixture.b));
    try std.testing.expectEqual(@as(u256, 40), try ordered.getStorage(fixture.b, 4));
    try std.testing.expectEqual(@as(u256, 0), try ordered.getStorage(fixture.b, 9));
}

test "installWrites keeps an empty storage map the run left behind" {
    const allocator = std.testing.allocator;
    var memory = state_manager.MemoryStateBackend.init(allocator);
    defer memory.deinit();
    var view = try fixture.manager(allocator, &memory);
    defer view.deinit();
    var ordered = try fixture.manager(allocator, &memory);
    defer ordered.deinit();

    try view.setStorage(fixture.a, 1, 1);
    _ = view.journaled_state.storage_cache.delete(fixture.a, 1);
    try std.testing.expect(view.journaled_state.storage_cache.cache.contains(fixture.a));

    try installWrites(&view, &ordered);
    try std.testing.expect(ordered.journaled_state.storage_cache.cache.contains(fixture.a));
    try std.testing.expect(!ordered.journaled_state.storage_cache.has(fixture.a, 1));
}
