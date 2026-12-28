const std = @import("std");
const native_io = @import("platform/native/io.zig");
const genesis = @import("genesis.zig");
const primitives = @import("primitives");
const blockchain_mod = @import("blockchain");
const database = @import("database/root.zig");

// ============================================================================
// Dev Account Constants Tests
// ============================================================================

test "DEV_ACCOUNTS has exactly 10 entries" {
    try std.testing.expectEqual(@as(usize, 10), genesis.DEV_ACCOUNTS.len);
}

test "DEV_ACCOUNTS matches PRD managed dev-wallet table" {
    const prd_spec = try std.Io.Dir.cwd().readFileAlloc(native_io.handle(), "docs/specs/prd.md", std.testing.allocator, .limited(1024 * 1024));
    defer std.testing.allocator.free(prd_spec);

    for (&genesis.DEV_ACCOUNTS, 0..) |*account, index| {
        const expected = try prdManagedAccount(prd_spec, index);
        try std.testing.expect(primitives.Address.Address.equals(account.address, expected.address));
        try std.testing.expectEqualSlices(u8, &expected.private_key, &account.private_key);
    }
}

test "DEV_ACCOUNTS[0] address matches well-known Hardhat account 0" {
    const expected = primitives.Address.Address{ .bytes = .{
        0xf3, 0x9f, 0xd6, 0xe5, 0x1a, 0xad, 0x88, 0xf6,
        0xf4, 0xce, 0x6a, 0xb8, 0x82, 0x72, 0x79, 0xcf,
        0xff, 0xb9, 0x22, 0x66,
    } };
    try std.testing.expect(primitives.Address.Address.equals(genesis.DEV_ACCOUNTS[0].address, expected));
}

test "DEV_ACCOUNTS[0] private key matches well-known Hardhat key 0" {
    const expected = [32]u8{
        0xac, 0x09, 0x74, 0xbe, 0xc3, 0x9a, 0x17, 0xe3,
        0x6b, 0xa4, 0xa6, 0xb4, 0xd2, 0x38, 0xff, 0x94,
        0x4b, 0xac, 0xb4, 0x78, 0xcb, 0xed, 0x5e, 0xfc,
        0xae, 0x78, 0x4d, 0x7b, 0xf4, 0xf2, 0xff, 0x80,
    };
    try std.testing.expectEqualSlices(u8, &expected, &genesis.DEV_ACCOUNTS[0].private_key);
}

test "all DEV_ACCOUNTS have unique addresses" {
    for (0..genesis.DEV_ACCOUNTS.len) |i| {
        for (i + 1..genesis.DEV_ACCOUNTS.len) |j| {
            try std.testing.expect(!primitives.Address.Address.equals(
                genesis.DEV_ACCOUNTS[i].address,
                genesis.DEV_ACCOUNTS[j].address,
            ));
        }
    }
}

const PrdDevAccount = struct {
    address: primitives.Address.Address,
    private_key: [32]u8,
};

fn prdManagedAccount(prd_spec: []const u8, index: usize) !PrdDevAccount {
    var prefix_buf: [32]u8 = undefined;
    const prefix = try std.fmt.bufPrint(&prefix_buf, "| `{d}` | `0x", .{index});
    var lines = std.mem.splitScalar(u8, prd_spec, '\n');
    while (lines.next()) |line| {
        if (!std.mem.startsWith(u8, line, prefix)) continue;

        var cells = std.mem.splitScalar(u8, line, '|');
        _ = cells.next();
        const index_text = try markdownCodeCell(cells.next() orelse return error.InvalidPrdWalletRow);
        const parsed_index = try std.fmt.parseInt(usize, index_text, 10);
        if (parsed_index != index) continue;

        const address_hex = try markdownCodeCell(cells.next() orelse return error.InvalidPrdWalletRow);
        const private_key_hex = try markdownCodeCell(cells.next() orelse return error.InvalidPrdWalletRow);
        return .{
            .address = try parseDocAddress(address_hex),
            .private_key = try parseDocPrivateKey(private_key_hex),
        };
    }
    return error.MissingPrdWalletAccount;
}

fn markdownCodeCell(cell: []const u8) ![]const u8 {
    const trimmed = std.mem.trim(u8, cell, " \t");
    if (trimmed.len < 2 or trimmed[0] != '`' or trimmed[trimmed.len - 1] != '`') {
        return error.InvalidPrdWalletRow;
    }
    return trimmed[1 .. trimmed.len - 1];
}

fn parseDocAddress(hex: []const u8) !primitives.Address.Address {
    if (hex.len != 42 or !std.mem.startsWith(u8, hex, "0x")) return error.InvalidPrdWalletAddress;
    var bytes: [20]u8 = undefined;
    _ = std.fmt.hexToBytes(&bytes, hex[2..]) catch return error.InvalidPrdWalletAddress;
    return .{ .bytes = bytes };
}

fn parseDocPrivateKey(hex: []const u8) ![32]u8 {
    if (hex.len != 66 or !std.mem.startsWith(u8, hex, "0x")) return error.InvalidPrdWalletPrivateKey;
    var bytes: [32]u8 = undefined;
    _ = std.fmt.hexToBytes(&bytes, hex[2..]) catch return error.InvalidPrdWalletPrivateKey;
    return bytes;
}

// ============================================================================
// Genesis Config Constants Tests
// ============================================================================

test "CHAIN_ID is 31337" {
    try std.testing.expectEqual(@as(u64, 31337), genesis.CHAIN_ID);
}

test "DEV_BALANCE is 10000 ETH in wei" {
    const expected: u256 = 10_000 * 1_000_000_000_000_000_000;
    try std.testing.expectEqual(expected, genesis.DEV_BALANCE);
}

test "DEFAULT_GAS_LIMIT is 30 million" {
    try std.testing.expectEqual(@as(u64, 30_000_000), genesis.DEFAULT_GAS_LIMIT);
}

test "DEFAULT_BASE_FEE is 1 gwei" {
    try std.testing.expectEqual(@as(u256, 1_000_000_000), genesis.DEFAULT_BASE_FEE);
}

// ============================================================================
// Genesis Block Construction Tests
// ============================================================================

test "createGenesisBlock returns block with number 0" {
    const allocator = std.testing.allocator;
    const block = try genesis.createGenesisBlock(allocator, genesis.DEVNET_CHAIN_ID);
    try std.testing.expectEqual(@as(u64, 0), block.header.number);
}

test "createGenesisBlock has correct gas limit" {
    const allocator = std.testing.allocator;
    const block = try genesis.createGenesisBlock(allocator, genesis.DEVNET_CHAIN_ID);
    try std.testing.expectEqual(@as(u64, 30_000_000), block.header.gas_limit);
}

test "createGenesisBlock has correct base fee" {
    const allocator = std.testing.allocator;
    const block = try genesis.createGenesisBlock(allocator, genesis.DEVNET_CHAIN_ID);
    try std.testing.expectEqual(@as(u256, 1_000_000_000), block.header.base_fee_per_gas.?);
}

test "createGenesisBlock has zero parent hash" {
    const allocator = std.testing.allocator;
    const block = try genesis.createGenesisBlock(allocator, genesis.DEVNET_CHAIN_ID);
    try std.testing.expect(primitives.Hash.isZero(&block.header.parent_hash));
}

test "createGenesisBlock has zero difficulty" {
    const allocator = std.testing.allocator;
    const block = try genesis.createGenesisBlock(allocator, genesis.DEVNET_CHAIN_ID);
    try std.testing.expectEqual(@as(u256, 0), block.header.difficulty);
}

test "createGenesisBlock has beneficiary set to account 0" {
    const allocator = std.testing.allocator;
    const block = try genesis.createGenesisBlock(allocator, genesis.DEVNET_CHAIN_ID);
    try std.testing.expect(primitives.Address.Address.equals(
        block.header.beneficiary,
        genesis.DEV_ACCOUNTS[0].address,
    ));
}

test "createGenesisBlock has empty transactions root" {
    const allocator = std.testing.allocator;
    const block = try genesis.createGenesisBlock(allocator, genesis.DEVNET_CHAIN_ID);
    try std.testing.expect(primitives.Hash.equals(
        &block.header.transactions_root,
        &primitives.BlockHeader.EMPTY_TRANSACTIONS_ROOT,
    ));
}

test "createGenesisBlock has empty ommers hash" {
    const allocator = std.testing.allocator;
    const block = try genesis.createGenesisBlock(allocator, genesis.DEVNET_CHAIN_ID);
    try std.testing.expect(primitives.Hash.equals(
        &block.header.ommers_hash,
        &primitives.BlockHeader.EMPTY_OMMERS_HASH,
    ));
}

test "createGenesisBlock has non-zero hash" {
    const allocator = std.testing.allocator;
    const block = try genesis.createGenesisBlock(allocator, genesis.DEVNET_CHAIN_ID);
    try std.testing.expect(!primitives.Hash.isZero(&block.hash));
}

test "createGenesisBlock has a deterministic fixed timestamp" {
    // The devnet genesis timestamp is intentionally a fixed constant (not
    // wall-clock) so the genesis block hash is reproducible across restarts.
    const allocator = std.testing.allocator;
    const block = try genesis.createGenesisBlock(allocator, genesis.DEVNET_CHAIN_ID);
    try std.testing.expectEqual(genesis.DEFAULT_DEVNET_GENESIS_TIMESTAMP, block.header.timestamp);
}

test "createGenesisBlock has empty body" {
    const allocator = std.testing.allocator;
    const block = try genesis.createGenesisBlock(allocator, genesis.DEVNET_CHAIN_ID);
    try std.testing.expectEqual(@as(usize, 0), block.body.transactions.len);
    try std.testing.expectEqual(@as(usize, 0), block.body.ommers.len);
}

// ============================================================================
// State Initialization Tests
// ============================================================================

test "initGenesisState funds all 10 dev accounts" {
    const allocator = std.testing.allocator;
    var db = try database.Database.init(allocator, null);
    defer db.deinit(allocator);

    _ = try genesis.initGenesisState(allocator, &db, .devnet, null);

    for (&genesis.DEV_ACCOUNTS) |*account| {
        const balance = try db.state.getBalance(account.address);
        try std.testing.expectEqual(genesis.DEV_BALANCE, balance);
    }
}

test "initGenesisState sets nonce 0 for all dev accounts" {
    const allocator = std.testing.allocator;
    var db = try database.Database.init(allocator, null);
    defer db.deinit(allocator);

    _ = try genesis.initGenesisState(allocator, &db, .devnet, null);

    for (&genesis.DEV_ACCOUNTS) |*account| {
        const nonce = try db.state.getNonce(account.address);
        try std.testing.expectEqual(@as(u64, 0), nonce);
    }
}

test "initGenesisState does not affect non-dev addresses" {
    const allocator = std.testing.allocator;
    var db = try database.Database.init(allocator, null);
    defer db.deinit(allocator);

    _ = try genesis.initGenesisState(allocator, &db, .devnet, null);

    const random_addr = primitives.Address.Address{ .bytes = .{ 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x01 } };
    const balance = try db.state.getBalance(random_addr);
    try std.testing.expectEqual(@as(u256, 0), balance);
}

// ============================================================================
// Full Node Init Integration Tests
// ============================================================================

test "initGenesis stores genesis block in blockchain" {
    const allocator = std.testing.allocator;
    var db = try database.Database.init(allocator, null);
    defer db.deinit(allocator);
    var chain = try blockchain_mod.Blockchain.init(allocator, null);
    defer chain.deinit();

    _ = try genesis.initGenesis(allocator, &db, &chain, genesis.DEVNET_CHAIN_ID, null);

    const head = chain.getHeadBlockNumber();
    try std.testing.expect(head != null);
    try std.testing.expectEqual(@as(u64, 0), head.?);
}

test "devnet genesis hash is deterministic across runs (fixed timestamp)" {
    // Regression test: the devnet genesis header used to set
    // .timestamp = native_io.timestamp() (wall-clock), making the genesis block
    // hash depend on when the node started. It now uses the fixed constant
    // DEFAULT_DEVNET_GENESIS_TIMESTAMP, so the genesis hash is reproducible.
    const allocator = std.testing.allocator;

    var db1 = try database.Database.init(allocator, null);
    defer db1.deinit(allocator);
    var chain1 = try blockchain_mod.Blockchain.init(allocator, null);
    defer chain1.deinit();
    const result1 = try genesis.initGenesis(allocator, &db1, &chain1, genesis.DEVNET_CHAIN_ID, null);

    var db2 = try database.Database.init(allocator, null);
    defer db2.deinit(allocator);
    var chain2 = try blockchain_mod.Blockchain.init(allocator, null);
    defer chain2.deinit();
    const result2 = try genesis.initGenesis(allocator, &db2, &chain2, genesis.DEVNET_CHAIN_ID, null);

    try std.testing.expect(primitives.Hash.equals(&result1.genesis_hash, &result2.genesis_hash));

    const block1 = (try chain1.getBlockByNumber(0)).?;
    const block2 = (try chain2.getBlockByNumber(0)).?;
    try std.testing.expectEqual(genesis.DEFAULT_DEVNET_GENESIS_TIMESTAMP, block1.header.timestamp);
    try std.testing.expectEqual(genesis.DEFAULT_DEVNET_GENESIS_TIMESTAMP, block2.header.timestamp);
}

test "devnetHeaderForTests uses the fixed deterministic genesis timestamp" {
    const header = genesis.devnetHeaderForTests(primitives.Hash.ZERO);
    try std.testing.expectEqual(genesis.DEFAULT_DEVNET_GENESIS_TIMESTAMP, header.timestamp);
}

test "initGenesis records genesis hash in canonical chain" {
    const allocator = std.testing.allocator;
    var db = try database.Database.init(allocator, null);
    defer db.deinit(allocator);
    var chain = try blockchain_mod.Blockchain.init(allocator, null);
    defer chain.deinit();

    const result = try genesis.initGenesis(allocator, &db, &chain, genesis.DEVNET_CHAIN_ID, null);

    const hash = chain.getCanonicalHash(0);
    try std.testing.expect(hash != null);
    try std.testing.expect(primitives.Hash.equals(&hash.?, &result.genesis_hash));
}

test "initGenesis returns correct chain_id" {
    const allocator = std.testing.allocator;
    var db = try database.Database.init(allocator, null);
    defer db.deinit(allocator);
    var chain = try blockchain_mod.Blockchain.init(allocator, null);
    defer chain.deinit();

    const result = try genesis.initGenesis(allocator, &db, &chain, genesis.DEVNET_CHAIN_ID, null);
    try std.testing.expectEqual(@as(u64, 31337), result.chain_id);
}

test "initGenesis returns genesis hash" {
    const allocator = std.testing.allocator;
    var db = try database.Database.init(allocator, null);
    defer db.deinit(allocator);
    var chain = try blockchain_mod.Blockchain.init(allocator, null);
    defer chain.deinit();

    const result = try genesis.initGenesis(allocator, &db, &chain, genesis.DEVNET_CHAIN_ID, null);
    try std.testing.expect(!primitives.Hash.isZero(&result.genesis_hash));
}

test "initGenesis returns all 10 managed accounts" {
    const allocator = std.testing.allocator;
    var db = try database.Database.init(allocator, null);
    defer db.deinit(allocator);
    var chain = try blockchain_mod.Blockchain.init(allocator, null);
    defer chain.deinit();

    const result = try genesis.initGenesis(allocator, &db, &chain, genesis.DEVNET_CHAIN_ID, null);
    try std.testing.expectEqual(@as(usize, 10), result.managed_accounts.len);
    try std.testing.expect(primitives.Address.Address.equals(
        result.managed_accounts[0].address,
        genesis.DEV_ACCOUNTS[0].address,
    ));
}

test "initGenesis returns coinbase as first dev account" {
    const allocator = std.testing.allocator;
    var db = try database.Database.init(allocator, null);
    defer db.deinit(allocator);
    var chain = try blockchain_mod.Blockchain.init(allocator, null);
    defer chain.deinit();

    const result = try genesis.initGenesis(allocator, &db, &chain, genesis.DEVNET_CHAIN_ID, null);
    try std.testing.expect(primitives.Address.Address.equals(
        result.coinbase,
        genesis.DEV_ACCOUNTS[0].address,
    ));
}

test "initGenesis balances are queryable after init" {
    const allocator = std.testing.allocator;
    var db = try database.Database.init(allocator, null);
    defer db.deinit(allocator);
    var chain = try blockchain_mod.Blockchain.init(allocator, null);
    defer chain.deinit();

    _ = try genesis.initGenesis(allocator, &db, &chain, genesis.DEVNET_CHAIN_ID, null);

    for (&genesis.DEV_ACCOUNTS) |*account| {
        const balance = try db.state.getBalance(account.address);
        try std.testing.expectEqual(genesis.DEV_BALANCE, balance);
    }
}

test "initGenesis genesis block retrievable by hash from blockchain" {
    const allocator = std.testing.allocator;
    var db = try database.Database.init(allocator, null);
    defer db.deinit(allocator);
    var chain = try blockchain_mod.Blockchain.init(allocator, null);
    defer chain.deinit();

    const result = try genesis.initGenesis(allocator, &db, &chain, genesis.DEVNET_CHAIN_ID, null);

    const block = try chain.getBlockByHash(result.genesis_hash);
    try std.testing.expect(block != null);
    try std.testing.expectEqual(@as(u64, 0), block.?.header.number);
}

test "initGenesis genesis block retrievable by number from blockchain" {
    const allocator = std.testing.allocator;
    var db = try database.Database.init(allocator, null);
    defer db.deinit(allocator);
    var chain = try blockchain_mod.Blockchain.init(allocator, null);
    defer chain.deinit();

    _ = try genesis.initGenesis(allocator, &db, &chain, genesis.DEVNET_CHAIN_ID, null);

    const block = try chain.getBlockByNumber(0);
    try std.testing.expect(block != null);
    try std.testing.expectEqual(@as(u64, 0), block.?.header.number);
}

// ============================================================================
// Banner Output Tests
// ============================================================================

test "printBanner writes account addresses and private keys" {
    const allocator = std.testing.allocator;
    var buf = std.Io.Writer.Allocating.init(allocator);
    defer buf.deinit();

    try genesis.printBanner(&buf.writer);
    const output = buf.written();

    try std.testing.expect(std.mem.find(u8, output, "f39fd6e51aad88f6f4ce6ab8827279cfffb92266") != null);
    try std.testing.expect(std.mem.find(u8, output, "10000 ETH") != null);
    try std.testing.expect(std.mem.find(u8, output, "31337") != null);
    try std.testing.expect(std.mem.find(u8, output, "ac0974bec39a17e36ba4a6b4d238ff944bacb478cbed5efcae784d7bf4f2ff80") != null);
    try std.testing.expect(std.mem.find(u8, output, "Available Accounts") != null);
    try std.testing.expect(std.mem.find(u8, output, "Private Keys") != null);
}
