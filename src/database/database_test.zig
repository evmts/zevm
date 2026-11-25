const std = @import("std");
const primitives = @import("primitives");
const state_manager = @import("state-manager");
const database = @import("database.zig");

test "init produces null state root (empty trie)" {
    var db = try database.Database.init(std.testing.allocator, null);
    defer db.deinit(std.testing.allocator);

    try std.testing.expect(db.accounts.stateRoot() == null);
}

test "put and get account" {
    var db = try database.Database.init(std.testing.allocator, null);
    defer db.deinit(std.testing.allocator);

    const addr = try primitives.Address.fromHex("0xf39fd6e51aad88f6f4ce6ab8827279cfffb92266");
    const account = primitives.AccountState.AccountState.from(.{
        .nonce = 1,
        .balance = 1000000000000000000, // 1 ETH
    });

    try db.accounts.put(std.testing.allocator, addr, &account);

    const retrieved = try db.accounts.get(std.testing.allocator, addr);
    try std.testing.expect(retrieved != null);
    try std.testing.expectEqual(@as(u64, 1), retrieved.?.nonce);
    try std.testing.expectEqual(@as(u256, 1000000000000000000), retrieved.?.balance);
}

test "get nonexistent account returns null" {
    var db = try database.Database.init(std.testing.allocator, null);
    defer db.deinit(std.testing.allocator);

    const addr = try primitives.Address.fromHex("0x0000000000000000000000000000000000000001");
    const result = try db.accounts.get(std.testing.allocator, addr);
    try std.testing.expect(result == null);
}

test "put account produces non-null state root" {
    var db = try database.Database.init(std.testing.allocator, null);
    defer db.deinit(std.testing.allocator);

    const addr = try primitives.Address.fromHex("0xf39fd6e51aad88f6f4ce6ab8827279cfffb92266");
    const account = primitives.AccountState.AccountState.createEmpty();

    try db.accounts.put(std.testing.allocator, addr, &account);

    try std.testing.expect(db.accounts.stateRoot() != null);
}

test "update existing account" {
    var db = try database.Database.init(std.testing.allocator, null);
    defer db.deinit(std.testing.allocator);

    const addr = try primitives.Address.fromHex("0xf39fd6e51aad88f6f4ce6ab8827279cfffb92266");

    const a1 = primitives.AccountState.AccountState.from(.{ .nonce = 0, .balance = 100 });
    try db.accounts.put(std.testing.allocator, addr, &a1);

    const a2 = primitives.AccountState.AccountState.from(.{ .nonce = 1, .balance = 200 });
    try db.accounts.put(std.testing.allocator, addr, &a2);

    const retrieved = (try db.accounts.get(std.testing.allocator, addr)).?;
    try std.testing.expectEqual(@as(u64, 1), retrieved.nonce);
    try std.testing.expectEqual(@as(u256, 200), retrieved.balance);
}

test "remove account" {
    var db = try database.Database.init(std.testing.allocator, null);
    defer db.deinit(std.testing.allocator);

    const addr = try primitives.Address.fromHex("0xf39fd6e51aad88f6f4ce6ab8827279cfffb92266");
    const account = primitives.AccountState.AccountState.from(.{ .nonce = 5, .balance = 500 });

    try db.accounts.put(std.testing.allocator, addr, &account);
    try std.testing.expect((try db.accounts.get(std.testing.allocator, addr)) != null);

    try db.accounts.remove(addr);
    try std.testing.expect((try db.accounts.get(std.testing.allocator, addr)) == null);
}

test "multiple accounts have independent state" {
    var db = try database.Database.init(std.testing.allocator, null);
    defer db.deinit(std.testing.allocator);

    const addr1 = try primitives.Address.fromHex("0xf39fd6e51aad88f6f4ce6ab8827279cfffb92266");
    const addr2 = try primitives.Address.fromHex("0x70997970c51812dc3a010c7d01b50e0d17dc79c8");

    const a1 = primitives.AccountState.AccountState.from(.{ .nonce = 1, .balance = 100 });
    const a2 = primitives.AccountState.AccountState.from(.{ .nonce = 2, .balance = 200 });

    try db.accounts.put(std.testing.allocator, addr1, &a1);
    try db.accounts.put(std.testing.allocator, addr2, &a2);

    const r1 = (try db.accounts.get(std.testing.allocator, addr1)).?;
    const r2 = (try db.accounts.get(std.testing.allocator, addr2)).?;

    try std.testing.expectEqual(@as(u64, 1), r1.nonce);
    try std.testing.expectEqual(@as(u256, 100), r1.balance);
    try std.testing.expectEqual(@as(u64, 2), r2.nonce);
    try std.testing.expectEqual(@as(u256, 200), r2.balance);
}

test "state root changes on mutation" {
    var db = try database.Database.init(std.testing.allocator, null);
    defer db.deinit(std.testing.allocator);

    const addr = try primitives.Address.fromHex("0xf39fd6e51aad88f6f4ce6ab8827279cfffb92266");
    const a1 = primitives.AccountState.AccountState.from(.{ .nonce = 0, .balance = 100 });
    try db.accounts.put(std.testing.allocator, addr, &a1);

    const root1 = db.accounts.stateRoot().?;

    const a2 = primitives.AccountState.AccountState.from(.{ .nonce = 1, .balance = 200 });
    try db.accounts.put(std.testing.allocator, addr, &a2);

    const root2 = db.accounts.stateRoot().?;

    try std.testing.expect(!std.mem.eql(u8, &root1, &root2));
}

test "same state produces same root (deterministic)" {
    var db1 = try database.Database.init(std.testing.allocator, null);
    defer db1.deinit(std.testing.allocator);
    var db2 = try database.Database.init(std.testing.allocator, null);
    defer db2.deinit(std.testing.allocator);

    const addr = try primitives.Address.fromHex("0xf39fd6e51aad88f6f4ce6ab8827279cfffb92266");
    const account = primitives.AccountState.AccountState.from(.{ .nonce = 42, .balance = 1000 });

    try db1.accounts.put(std.testing.allocator, addr, &account);
    try db2.accounts.put(std.testing.allocator, addr, &account);

    const root1 = db1.accounts.stateRoot().?;
    const root2 = db2.accounts.stateRoot().?;

    try std.testing.expectEqualSlices(u8, &root1, &root2);
}

test "contract account with custom code hash" {
    var db = try database.Database.init(std.testing.allocator, null);
    defer db.deinit(std.testing.allocator);

    var code_hash: primitives.Hash.Hash = undefined;
    @memset(&code_hash, 0xAB);

    const addr = try primitives.Address.fromHex("0x5fbdb2315678afecb367f032d93f642f64180aa3");
    const account = primitives.AccountState.AccountState.from(.{
        .nonce = 1,
        .balance = 0,
        .code_hash = code_hash,
    });

    try db.accounts.put(std.testing.allocator, addr, &account);

    const retrieved = (try db.accounts.get(std.testing.allocator, addr)).?;
    try std.testing.expect(retrieved.isContract());
    try std.testing.expectEqualSlices(u8, &code_hash, &retrieved.code_hash);
}

test "remove nonexistent account is safe" {
    var db = try database.Database.init(std.testing.allocator, null);
    defer db.deinit(std.testing.allocator);

    const addr = try primitives.Address.fromHex("0x0000000000000000000000000000000000000001");
    try db.accounts.remove(addr);
}

test "deterministic root with multiple accounts inserted in different order" {
    var db1 = try database.Database.init(std.testing.allocator, null);
    defer db1.deinit(std.testing.allocator);
    var db2 = try database.Database.init(std.testing.allocator, null);
    defer db2.deinit(std.testing.allocator);

    const addr_a = try primitives.Address.fromHex("0xf39fd6e51aad88f6f4ce6ab8827279cfffb92266");
    const addr_b = try primitives.Address.fromHex("0x70997970c51812dc3a010c7d01b50e0d17dc79c8");
    const acct_a = primitives.AccountState.AccountState.from(.{ .nonce = 1, .balance = 100 });
    const acct_b = primitives.AccountState.AccountState.from(.{ .nonce = 2, .balance = 200 });

    try db1.accounts.put(std.testing.allocator, addr_a, &acct_a);
    try db1.accounts.put(std.testing.allocator, addr_b, &acct_b);

    try db2.accounts.put(std.testing.allocator, addr_b, &acct_b);
    try db2.accounts.put(std.testing.allocator, addr_a, &acct_a);

    const root1 = db1.accounts.stateRoot().?;
    const root2 = db2.accounts.stateRoot().?;

    try std.testing.expectEqualSlices(u8, &root1, &root2);
}

test "syncAccountToTrie includes storage root for contract with storage" {
    var db = try database.Database.init(std.testing.allocator, null);
    defer db.deinit(std.testing.allocator);

    const addr = try primitives.Address.fromHex("0x5fbdb2315678afecb367f032d93f642f64180aa3");
    try db.state.initAccount(addr, 0);
    try db.state.setNonce(addr, 1);
    // Write a non-empty storage slot: SSTORE slot 0 = 1.
    try db.state.setStorage(addr, 0, 1);

    try db.syncAccountToTrie(std.testing.allocator, addr);

    const retrieved = (try db.accounts.get(std.testing.allocator, addr)).?;
    // The flushed account must carry the real storage root, not EMPTY_TRIE_ROOT,
    // otherwise the trie leaf and accounts.stateRoot() are consensus-invalid.
    try std.testing.expect(!std.mem.eql(u8, &retrieved.storage_root, &primitives.State.EMPTY_TRIE_ROOT));

    // An otherwise-identical account with no storage must encode EMPTY_TRIE_ROOT,
    // proving the storage root actually depends on the storage contents.
    var db_empty = try database.Database.init(std.testing.allocator, null);
    defer db_empty.deinit(std.testing.allocator);
    try db_empty.state.initAccount(addr, 0);
    try db_empty.state.setNonce(addr, 1);
    try db_empty.syncAccountToTrie(std.testing.allocator, addr);

    const empty_account = (try db_empty.accounts.get(std.testing.allocator, addr)).?;
    try std.testing.expectEqualSlices(u8, &primitives.State.EMPTY_TRIE_ROOT, &empty_account.storage_root);
    try std.testing.expect(!std.mem.eql(u8, &retrieved.storage_root, &empty_account.storage_root));

    // The resulting state roots must differ, since storage_root is part of the
    // account RLP encoded into the accounts trie leaf.
    const root_with_storage = db.accounts.stateRoot().?;
    const root_without_storage = db_empty.accounts.stateRoot().?;
    try std.testing.expect(!std.mem.eql(u8, &root_with_storage, &root_without_storage));
}

test "init accepts fork backend and preserves local writes" {
    var fork_backend = try state_manager.ForkBackend.init(std.testing.allocator, "latest", .{});
    defer fork_backend.deinit();

    var db = try database.Database.init(std.testing.allocator, &fork_backend);
    defer db.deinit(std.testing.allocator);

    const addr = try primitives.Address.fromHex("0x0000000000000000000000000000000000000001");
    try db.state.initAccount(addr, 1234);
    const balance = try db.state.getBalance(addr);
    try std.testing.expectEqual(@as(u256, 1234), balance);
}

test "Contracts put, content-addressed dedup, overwrite, and remove" {
    const allocator = std.testing.allocator;
    var contracts = @import("contracts.zig").Contracts.init();
    defer contracts.deinit(allocator);

    const code_a = [_]u8{ 0x60, 0x01, 0x60, 0x00, 0xf3 };
    const code_b = [_]u8{ 0x60, 0x02, 0x60, 0x00, 0xf3 };
    const hash_a = primitives.Hash.keccak256(&code_a);

    try std.testing.expect(contracts.get(hash_a) == null);

    try contracts.put(allocator, hash_a, &code_a);
    try std.testing.expectEqualSlices(u8, &code_a, contracts.get(hash_a).?);

    // Repeating put with identical content must skip allocation cleanly.
    var failing = std.testing.FailingAllocator.init(allocator, .{ .fail_index = 0 });
    try contracts.put(failing.allocator(), hash_a, &code_a);
    try std.testing.expectEqualSlices(u8, &code_a, contracts.get(hash_a).?);

    // Overwriting with different bytes replaces the stored slice cleanly.
    try contracts.put(allocator, hash_a, &code_b);
    try std.testing.expectEqualSlices(u8, &code_b, contracts.get(hash_a).?);

    // Removing deletes and frees the entry; removing a missing key is a no-op.
    contracts.remove(allocator, hash_a);
    try std.testing.expect(contracts.get(hash_a) == null);
    contracts.remove(allocator, hash_a);
}

test "syncAccountToTrieForFork prunes EIP-161 empty and deleted accounts post-Spurious Dragon" {
    const allocator = std.testing.allocator;
    var db = try database.Database.init(allocator, null);
    defer db.deinit(allocator);

    const funded = try primitives.Address.fromHex("0x0000000000000000000000000000000000000010");
    const ephemeral = try primitives.Address.fromHex("0x0000000000000000000000000000000000000020");
    const storage_only = try primitives.Address.fromHex("0x0000000000000000000000000000000000000030");

    try db.state.setBalance(funded, 500);
    try db.state.setBalance(ephemeral, 100);
    try db.syncAccountToTrieForFork(allocator, funded, .SPURIOUS_DRAGON);
    try db.syncAccountToTrieForFork(allocator, ephemeral, .SPURIOUS_DRAGON);
    try std.testing.expect((try db.accounts.get(allocator, ephemeral)) != null);

    // Zeroing balance makes `ephemeral` EIP-161 empty -> removed from trie.
    try db.state.setBalance(ephemeral, 0);
    try std.testing.expect(try db.accountIsEmpty(ephemeral));
    try db.syncAccountToTrieForFork(allocator, ephemeral, .SPURIOUS_DRAGON);
    try std.testing.expect((try db.accounts.get(allocator, ephemeral)) == null);

    // Pre-Spurious Dragon preserves empty accounts in the trie.
    try db.syncAccountToTrieForFork(allocator, ephemeral, .HOMESTEAD);
    try std.testing.expect((try db.accounts.get(allocator, ephemeral)) != null);
    try db.syncAccountToTrieForFork(allocator, ephemeral, .SPURIOUS_DRAGON);
    try std.testing.expect((try db.accounts.get(allocator, ephemeral)) == null);

    // EIP-161 emptiness excludes storage: zero nonce/balance/code with storage is still empty.
    try db.state.setStorage(storage_only, 1, 42);
    try std.testing.expect(try db.accountIsEmpty(storage_only));
    try db.syncAccountToTrieForFork(allocator, storage_only, .SPURIOUS_DRAGON);
    try std.testing.expect((try db.accounts.get(allocator, storage_only)) == null);

    // Bulk fork-aware sync matches single-account fork-aware sync.
    try db.syncCachedAccountsToTrieForFork(allocator, .SPURIOUS_DRAGON);
    try std.testing.expect((try db.accounts.get(allocator, funded)) != null);
    try std.testing.expect((try db.accounts.get(allocator, ephemeral)) == null);
    try std.testing.expect((try db.accounts.get(allocator, storage_only)) == null);
}
