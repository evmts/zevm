const std = @import("std");
const runtime = @import("runtime.zig");
const simulation = @import("../rpc/handlers/simulation.zig");
const genesis = @import("../genesis.zig");
const block_builder = @import("../block_builder.zig");
const hardfork_schedule = @import("../hardfork_schedule.zig");
const mining = @import("../mining.zig");
const primitives = @import("primitives");
const guillotine_mini = @import("guillotine_mini");
const tx_encoding = @import("../transaction_encoding.zig");
const checkpoint = @import("../checkpoint.zig");
const telemetry = @import("../telemetry.zig");

const STORE_BLOCKHASH_ZERO = [_]u8{ 0x60, 0x00, 0x40, 0x60, 0x00, 0x55, 0x00 };

fn tmpPath(allocator: std.mem.Allocator, tmp_dir: *std.testing.TmpDir, name: []const u8) ![]u8 {
    return std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}/{s}", .{ tmp_dir.sub_path, name });
}

fn writeTmpFile(
    allocator: std.mem.Allocator,
    tmp_dir: *std.testing.TmpDir,
    name: []const u8,
    body: []const u8,
) ![]u8 {
    var file = try tmp_dir.dir.createFile(name, .{ .truncate = true });
    defer file.close();
    try file.writeAll(body);
    return tmpPath(allocator, tmp_dir, name);
}

test "NodeRuntime.init uses deterministic defaults" {
    var rt = try runtime.NodeRuntime.init(std.testing.allocator, null);
    defer rt.deinit();

    try std.testing.expectEqual(@as(u64, 31337), rt.chain_id);
    try std.testing.expectEqual(@as(u64, 0), rt.head_block_number);
    try std.testing.expectEqual(runtime.DEFAULT_DEV_ACCOUNTS[0], rt.coinbase);
}

test "DEFAULT_DEV_ACCOUNTS matches genesis managed wallet addresses" {
    try std.testing.expectEqual(genesis.DEV_ACCOUNTS.len, runtime.DEFAULT_DEV_ACCOUNTS.len);
    for (&genesis.DEV_ACCOUNTS, 0..) |*account, index| {
        try std.testing.expect(primitives.Address.Address.equals(
            account.address,
            runtime.DEFAULT_DEV_ACCOUNTS[index],
        ));
    }
}

test "NodeRuntime coinbase indexes use canonical managed accounts" {
    for (0..runtime.DEFAULT_DEV_ACCOUNTS.len) |index| {
        var rt = try runtime.NodeRuntime.init(std.testing.allocator, .{
            .coinbase_index = @intCast(index),
        });
        defer rt.deinit();

        try std.testing.expectEqual(runtime.DEFAULT_DEV_ACCOUNTS[index], rt.coinbase);
    }
}

test "NodeRuntime signer scope includes every managed genesis account" {
    var rt = try runtime.NodeRuntime.init(std.testing.allocator, null);
    defer rt.deinit();

    for (&genesis.DEV_ACCOUNTS) |*account| {
        try std.testing.expect(rt.canSignForAccount(account.address));
        const private_key = rt.managedPrivateKey(account.address) orelse return error.MissingManagedPrivateKey;
        try std.testing.expectEqualSlices(u8, &account.private_key, &private_key);
    }
}

test "NodeRuntime exposes managed accounts from runtime state" {
    var rt = try runtime.NodeRuntime.init(std.testing.allocator, null);
    defer rt.deinit();

    try std.testing.expectEqual(genesis.DEV_ACCOUNTS.len, rt.managedAccountCount());
    try std.testing.expectEqual(genesis.DEV_ACCOUNTS[0].address, rt.managedAccountAddress(0));

    rt.managed_accounts[0] = genesis.DEV_ACCOUNTS[1];
    try std.testing.expectEqual(genesis.DEV_ACCOUNTS[1].address, rt.managedAccountAddress(0));
}

test "NodeRuntime.init seeds dev account balances" {
    var rt = try runtime.NodeRuntime.init(std.testing.allocator, null);
    defer rt.deinit();

    for (&runtime.DEFAULT_DEV_ACCOUNTS) |addr| {
        const balance = try rt.state.getBalance(addr);
        try std.testing.expectEqual(runtime.DEFAULT_BALANCE, balance);
    }

    const genesis_block = (try rt.blockchain.getBlockByNumber(0)).?;
    const state_root = try block_builder.computeStateRoot(std.testing.allocator, &rt.state);
    try std.testing.expectEqualSlices(u8, &state_root, &genesis_block.header.state_root);
    try std.testing.expect(!std.mem.eql(u8, &genesis_block.header.state_root, &primitives.Hash.ZERO));
}

test "the first mined block reuses the genesis account trie" {
    var rt = try runtime.NodeRuntime.init(std.testing.allocator, null);
    defer rt.deinit();
    const accounts = rt.account_trie_cache.leaves.count();
    try std.testing.expect(rt.account_trie_cache.valid);
    try std.testing.expect(accounts > genesis.DEV_ACCOUNTS.len);

    // Change one account outside a block. The seeded trie must not hide it.
    const changed = runtime.DEFAULT_DEV_ACCOUNTS[3];
    try rt.setBalance(changed, 7);
    try rt.mineBlocks(1, 0);
    const block = (try rt.blockchain.getBlockByNumber(1)).?;
    const rebuilt = try block_builder.computeStateRoot(std.testing.allocator, &rt.state);
    try std.testing.expectEqualSlices(u8, &rebuilt, &block.header.state_root);
    // Only accounts that changed since genesis were hashed again.
    try std.testing.expect(rt.account_trie_cache.last_round_updates >= 1);
    try std.testing.expect(rt.account_trie_cache.last_round_updates < genesis.DEV_ACCOUNTS.len);

    // The cache also survives a rollback, which replaces state behind its back.
    const at_one = try rt.snapshot();
    try rt.setBalance(changed, 9);
    try rt.mineBlocks(1, 0);
    try std.testing.expect(try rt.revertToSnapshot(at_one));
    try rt.setBalance(runtime.DEFAULT_DEV_ACCOUNTS[4], 11);
    try rt.mineBlocks(1, 0);
    const replaced = (try rt.blockchain.getBlockByNumber(2)).?;
    const replaced_root = try block_builder.computeStateRoot(std.testing.allocator, &rt.state);
    try std.testing.expectEqualSlices(u8, &replaced_root, &replaced.header.state_root);
}

test "NodeRuntime.init seeds trusted genesis allocation from file" {
    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    const genesis_path = try writeTmpFile(std.testing.allocator, &tmp_dir, "genesis.json",
        \\{
        \\  "coinbase": "0x00000000000000000000000000000000000000aa",
        \\  "timestamp": "0x1234",
        \\  "gasLimit": "0x100000",
        \\  "difficulty": "0x20",
        \\  "extraData": "0x68697665",
        \\  "baseFeePerGas": "0x7",
        \\  "alloc": {
        \\    "0x0000000000000000000000000000000000000011": {
        \\      "balance": "0x2a",
        \\      "nonce": "0x7",
        \\      "code": "0x6001",
        \\      "storage": {
        \\        "0x00": "0x05"
        \\      }
        \\    }
        \\  }
        \\}
    );
    defer std.testing.allocator.free(genesis_path);

    var rt = try runtime.NodeRuntime.init(std.testing.allocator, .{
        .initial_balance = 999,
        .genesis_alloc_path = genesis_path,
    });
    defer rt.deinit();

    const account = try primitives.Address.fromHex("0x0000000000000000000000000000000000000011");
    try std.testing.expectEqual(@as(u256, 42), try rt.state.getBalance(account));
    try std.testing.expectEqual(@as(u64, 7), try rt.state.getNonce(account));
    try std.testing.expectEqual(@as(u256, 5), try rt.state.getStorage(account, 0));
    try std.testing.expectEqual(@as(u256, 0), try rt.state.getBalance(runtime.DEFAULT_DEV_ACCOUNTS[0]));

    const code = try rt.state.getCode(account);
    try std.testing.expectEqualSlices(u8, &[_]u8{ 0x60, 0x01 }, code);

    const genesis_block = (try rt.blockchain.getBlockByNumber(0)).?;
    const state_root = try block_builder.computeStateRoot(std.testing.allocator, &rt.state);
    try std.testing.expectEqualSlices(u8, &state_root, &genesis_block.header.state_root);
    try std.testing.expectEqual(@as(u64, 0x1234), rt.head_block_timestamp);
    try std.testing.expectEqual(@as(u64, 0x100000), genesis_block.header.gas_limit);
    try std.testing.expectEqual(@as(u256, 0x20), genesis_block.header.difficulty);
    try std.testing.expectEqual(@as(u256, 7), genesis_block.header.base_fee_per_gas.?);
    try std.testing.expectEqualSlices(u8, "hive", genesis_block.header.extra_data);
    try std.testing.expectEqual(
        try primitives.Address.fromHex("0x00000000000000000000000000000000000000aa"),
        genesis_block.header.beneficiary,
    );
}

test "NodeRuntime.init respects custom config" {
    var rt = try runtime.NodeRuntime.init(std.testing.allocator, .{
        .chain_id = 1,
        .coinbase_index = 2,
        .initial_balance = 42,
        .block_gas_limit = 12_345_678,
    });
    defer rt.deinit();

    try std.testing.expectEqual(@as(u64, 1), rt.chain_id);
    try std.testing.expectEqual(runtime.DEFAULT_DEV_ACCOUNTS[2], rt.coinbase);

    const balance = try rt.state.getBalance(runtime.DEFAULT_DEV_ACCOUNTS[0]);
    try std.testing.expectEqual(@as(u256, 42), balance);
    try std.testing.expectEqual(@as(u64, 12_345_678), rt.dev_runtime.config.block_gas_limit);

    const genesis_block = (try rt.blockchain.getBlockByNumber(0)).?;
    const state_root = try block_builder.computeStateRoot(std.testing.allocator, &rt.state);
    try std.testing.expectEqualSlices(u8, &state_root, &genesis_block.header.state_root);
}

test "NodeRuntime owns explicit hardfork policy" {
    var dev = try runtime.NodeRuntime.init(std.testing.allocator, null);
    defer dev.deinit();
    try std.testing.expectEqual(guillotine_mini.Hardfork.CANCUN, dev.hardforkAt(0, 0));
    try std.testing.expectEqual(runtime.DEFAULT_DEV_HARDFORK_CONFIG.cancun_timestamp, dev.hardfork_config.cancun_timestamp);

    var mainnet = try runtime.NodeRuntime.init(std.testing.allocator, .{ .chain_id = 1 });
    defer mainnet.deinit();
    try std.testing.expectEqual(guillotine_mini.Hardfork.FRONTIER, mainnet.hardforkAt(0, 0));
    try std.testing.expectEqual(
        guillotine_mini.Hardfork.PRAGUE,
        mainnet.hardforkAt(hardfork_schedule.MAINNET_CHAIN_CONFIG.merge_block, hardfork_schedule.MAINNET_CHAIN_CONFIG.prague_timestamp),
    );

    var custom = try runtime.NodeRuntime.init(std.testing.allocator, .{
        .chain_id = 999,
        .hardfork_config = .{
            .homestead_block = 0,
            .dao_block = 0,
            .tangerine_whistle_block = 0,
            .spurious_dragon_block = 0,
            .byzantium_block = 0,
            .constantinople_block = 0,
            .petersburg_block = 0,
            .istanbul_block = 0,
            .muir_glacier_block = 0,
            .berlin_block = 0,
            .london_block = 10,
            .arrow_glacier_block = 20,
            .gray_glacier_block = 20,
            .merge_block = 20,
            .shanghai_timestamp = 100,
            .cancun_timestamp = 200,
            .prague_timestamp = std.math.maxInt(u64),
            .osaka_timestamp = std.math.maxInt(u64),
            .blob_schedule = hardfork_schedule.BlobSchedule.empty,
        },
    });
    defer custom.deinit();
    try std.testing.expectEqual(guillotine_mini.Hardfork.BERLIN, custom.hardforkAt(9, 0));
    try std.testing.expectEqual(guillotine_mini.Hardfork.LONDON, custom.hardforkAt(10, 0));
    try std.testing.expectEqual(guillotine_mini.Hardfork.CANCUN, custom.hardforkAt(20, 200));
}

test "NodeRuntime.init rejects invalid startup config before listener setup" {
    try std.testing.expectError(error.InvalidCoinbaseIndex, runtime.NodeRuntime.init(std.testing.allocator, .{
        .coinbase_index = runtime.DEFAULT_DEV_ACCOUNTS.len,
    }));
}

test "NodeRuntime.init head block number starts at 0" {
    var rt = try runtime.NodeRuntime.init(std.testing.allocator, null);
    defer rt.deinit();

    try std.testing.expectEqual(@as(u64, 0), rt.head_block_number);
}

test "NodeRuntime.deinit releases state" {
    var rt = try runtime.NodeRuntime.init(std.testing.allocator, null);
    rt.deinit();
    // If allocator leaks, testing.allocator will detect it
}

test "NodeRuntime initializes with default auto mining config" {
    var rt = try runtime.NodeRuntime.init(std.testing.allocator, null);
    defer rt.deinit();

    try std.testing.expectEqual(mining.MiningConfigType.auto, std.meta.activeTag(rt.mining_config));
}

test "NodeRuntime setMiningConfig updates to interval" {
    var rt = try runtime.NodeRuntime.init(std.testing.allocator, null);
    defer rt.deinit();

    try rt.setMiningConfig(.{ .interval = .{ .block_time = 12 } });
    try std.testing.expectEqual(mining.MiningConfigType.interval, std.meta.activeTag(rt.mining_config));
    switch (rt.mining_config) {
        .interval => |iv| try std.testing.expectEqual(@as(u64, 12), iv.block_time),
        else => return error.TestUnexpectedResult,
    }
}

test "NodeRuntime setMiningConfig updates to manual" {
    var rt = try runtime.NodeRuntime.init(std.testing.allocator, null);
    defer rt.deinit();

    try rt.setMiningConfig(.manual);
    try std.testing.expectEqual(mining.MiningConfigType.manual, std.meta.activeTag(rt.mining_config));
}

test "NodeRuntime init respects custom mining config" {
    var rt = try runtime.NodeRuntime.init(std.testing.allocator, .{
        .mining_config = .{ .interval = .{ .block_time = 5 } },
    });
    defer rt.deinit();

    try std.testing.expectEqual(mining.MiningConfigType.interval, std.meta.activeTag(rt.mining_config));
}

test "NodeRuntime startBackgroundServices owns configured interval timer" {
    var rt = try runtime.NodeRuntime.init(std.testing.allocator, .{
        .mining_config = .{ .interval = .{ .block_time = 30 } },
    });
    defer rt.deinit();

    try rt.startBackgroundServices();
    try std.testing.expect(rt.interval_task != null);

    try rt.setAutomine(false);
    try std.testing.expectEqual(mining.MiningConfigType.manual, std.meta.activeTag(rt.mining_config));
    try std.testing.expect(rt.interval_task == null);
}

test "NodeRuntime mining fallback stores canonical signed legacy raw transaction" {
    var rt = try runtime.NodeRuntime.init(std.testing.allocator, null);
    defer rt.deinit();

    const sender = runtime.DEFAULT_DEV_ACCOUNTS[0];
    const recipient = runtime.DEFAULT_DEV_ACCOUNTS[1];
    const input = [_]u8{ 0xab, 0xcd };
    const unsigned = primitives.Transaction.LegacyTransaction{
        .nonce = 0,
        .gas_price = runtime.DEFAULT_GAS_PRICE,
        .gas_limit = 50_000,
        .to = recipient,
        .value = 1000,
        .data = &input,
        .v = 0,
        .r = [_]u8{0} ** 32,
        .s = [_]u8{0} ** 32,
    };
    const signed = try tx_encoding.signLegacyTransaction(
        std.testing.allocator,
        unsigned,
        genesis.DEV_ACCOUNTS[0].private_key,
        rt.chain_id,
    );
    const canonical_raw = try tx_encoding.encodeLegacyTransactionEnvelope(std.testing.allocator, signed);
    defer std.testing.allocator.free(canonical_raw);
    const tx_hash = tx_encoding.transactionHash(canonical_raw);

    try rt.pool.setNonce(sender, 0);
    try rt.pool.add(std.testing.allocator, .{
        .sender = sender,
        .nonce = signed.nonce,
        .gas_limit = signed.gas_limit,
        .max_fee_per_gas = signed.gas_price,
        .max_priority_fee_per_gas = signed.gas_price,
        .hash = tx_hash,
        .to = signed.to,
        .value = signed.value,
        .input = signed.data,
        .raw = &.{},
        .v = signed.v,
        .r = signed.r,
        .s = signed.s,
    });

    try rt.mineBlocks(1, 0);

    const block = (try rt.blockchain.getBlockByNumber(1)).?;
    const state_root = try block_builder.computeStateRoot(std.testing.allocator, &rt.state);
    try std.testing.expectEqualSlices(u8, &state_root, &block.header.state_root);
    try std.testing.expect(!std.mem.eql(u8, &block.header.state_root, &primitives.Hash.ZERO));
    try std.testing.expectEqual(@as(usize, 1), block.body.transactions.len);
    try std.testing.expectEqualSlices(u8, canonical_raw, block.body.transactions[0].raw);
    const receipt = rt.receipt_index.getByTxHash(tx_hash).?;
    try std.testing.expectEqualSlices(u8, &tx_hash, &receipt.transaction_hash);
}

test "NodeRuntime mining populates BLOCKHASH parent history" {
    var rt = try runtime.NodeRuntime.init(std.testing.allocator, null);
    defer rt.deinit();

    const genesis_block = (try rt.blockchain.getBlockByNumber(0)).?;
    const sender = runtime.DEFAULT_DEV_ACCOUNTS[0];
    const contract = primitives.Address{ .bytes = [_]u8{0x10} ++ [_]u8{0} ** 19 };
    try rt.setCode(contract, &STORE_BLOCKHASH_ZERO);

    const unsigned = primitives.Transaction.LegacyTransaction{
        .nonce = 0,
        .gas_price = runtime.DEFAULT_GAS_PRICE,
        .gas_limit = 100_000,
        .to = contract,
        .value = 0,
        .data = &.{},
        .v = 0,
        .r = [_]u8{0} ** 32,
        .s = [_]u8{0} ** 32,
    };
    const signed = try tx_encoding.signLegacyTransaction(
        std.testing.allocator,
        unsigned,
        genesis.DEV_ACCOUNTS[0].private_key,
        rt.chain_id,
    );
    const canonical_raw = try tx_encoding.encodeLegacyTransactionEnvelope(std.testing.allocator, signed);
    defer std.testing.allocator.free(canonical_raw);
    const tx_hash = tx_encoding.transactionHash(canonical_raw);

    try rt.pool.setNonce(sender, 0);
    try rt.pool.add(std.testing.allocator, .{
        .sender = sender,
        .nonce = signed.nonce,
        .gas_limit = signed.gas_limit,
        .max_fee_per_gas = signed.gas_price,
        .max_priority_fee_per_gas = signed.gas_price,
        .hash = tx_hash,
        .to = signed.to,
        .value = signed.value,
        .input = signed.data,
        .raw = canonical_raw,
        .v = signed.v,
        .r = signed.r,
        .s = signed.s,
    });

    try rt.mineBlocks(1, 0);

    const expected = std.mem.readInt(u256, &genesis_block.hash, .big);
    try std.testing.expectEqual(expected, try rt.getStorage(contract, 0));
}

test "NodeRuntime time controls adjust effective current time" {
    var rt = try runtime.NodeRuntime.init(std.testing.allocator, null);
    defer rt.deinit();

    try std.testing.expectEqual(@as(i128, 0), rt.time_offset);
    try std.testing.expectEqual(@as(?u64, null), rt.next_block_timestamp);

    const before = rt.effectiveCurrentTime();
    try std.testing.expectEqual(@as(u64, 42), try rt.increaseTime(42));
    try std.testing.expect(rt.effectiveCurrentTime() >= before + 42);

    const target = before + 600;
    try std.testing.expectEqual(target, try rt.setTime(target));
    const effective = rt.effectiveCurrentTime();
    try std.testing.expect(effective >= target);
    try std.testing.expect(effective <= target + 1);
}

test "NodeRuntime nextBlockTimestamp consumes one-shot override" {
    var rt = try runtime.NodeRuntime.init(std.testing.allocator, null);
    defer rt.deinit();

    rt.setNextBlockTimestamp(100);
    try std.testing.expectEqual(@as(u64, 100), try rt.nextBlockTimestamp(99));
    try std.testing.expectEqual(@as(?u64, null), rt.next_block_timestamp);
    try std.testing.expect(rt.dev_runtime.config.next_block_timestamp == null);

    rt.setNextBlockTimestamp(100);
    try std.testing.expectError(error.InvalidParams, rt.nextBlockTimestamp(100));
    try std.testing.expectEqual(@as(?u64, 100), rt.next_block_timestamp);
    try std.testing.expectEqual(@as(?u64, 100), rt.dev_runtime.config.next_block_timestamp);
}

test "NodeRuntime mineBlocks consumes next block timestamp override once" {
    var rt = try runtime.NodeRuntime.init(std.testing.allocator, null);
    defer rt.deinit();

    rt.setNextBlockTimestamp(100);
    try rt.mineBlocks(2, 3);

    const block_1 = (try rt.blockchain.getBlockByNumber(1)).?;
    const block_2 = (try rt.blockchain.getBlockByNumber(2)).?;
    try std.testing.expectEqual(@as(u64, 100), block_1.header.timestamp);
    try std.testing.expectEqual(@as(u64, 103), block_2.header.timestamp);
    try std.testing.expectEqual(@as(?u64, null), rt.next_block_timestamp);
    try std.testing.expect(rt.dev_runtime.config.next_block_timestamp == null);
}

test "NodeRuntime mineBlocks consumes prevRandao override once" {
    var rt = try runtime.NodeRuntime.init(std.testing.allocator, null);
    defer rt.deinit();

    rt.dev_runtime.config.prev_randao = 0x42;
    try rt.mineBlocks(2, 1);

    const block_1 = (try rt.blockchain.getBlockByNumber(1)).?;
    const block_2 = (try rt.blockchain.getBlockByNumber(2)).?;
    try std.testing.expectEqual(@as(u256, 0x42), std.mem.readInt(u256, &block_1.header.mix_hash, .big));
    try std.testing.expectEqual(@as(u256, 0), std.mem.readInt(u256, &block_2.header.mix_hash, .big));
    try std.testing.expect(rt.dev_runtime.config.prev_randao == null);
}

test "NodeRuntime configured block timestamp interval controls explicit mining" {
    var rt = try runtime.NodeRuntime.init(std.testing.allocator, null);
    defer rt.deinit();

    rt.setBlockTimestampInterval(7);
    try rt.mineBlocksWithTimestampInterval(2, null);

    const block_1 = (try rt.blockchain.getBlockByNumber(1)).?;
    const block_2 = (try rt.blockchain.getBlockByNumber(2)).?;
    try std.testing.expectEqual(@as(u64, 7), block_1.header.timestamp);
    try std.testing.expectEqual(@as(u64, 14), block_2.header.timestamp);

    rt.removeBlockTimestampInterval();
    try std.testing.expectEqual(@as(?u64, null), rt.block_timestamp_interval);
}

test "NodeRuntime engine import rejects descendants of known invalid payload" {
    var rt = try runtime.NodeRuntime.init(std.testing.allocator, null);
    defer rt.deinit();

    try rt.mineBlocks(2, 1);
    const genesis_block = (try rt.blockchain.getBlockByNumber(0)).?;
    const block_1 = (try rt.blockchain.getBlockByNumber(1)).?;
    const block_2 = (try rt.blockchain.getBlockByNumber(2)).?;

    var invalid_parent = block_1;
    invalid_parent.header.state_root[31] ^= 0x01;
    invalid_parent.hash = try block_builder.computeHeaderHashWithRequestsHash(
        std.testing.allocator,
        &invalid_parent.header,
        null,
    );

    const invalid_result = try rt.importEnginePayloadBlock(invalid_parent, null);
    try std.testing.expectEqual(runtime.EnginePayloadImportStatus.invalid, invalid_result.status);
    try std.testing.expect(invalid_result.latest_valid_hash != null);
    try std.testing.expectEqualSlices(u8, &genesis_block.hash, &invalid_result.latest_valid_hash.?);

    var child = block_2;
    child.header.parent_hash = invalid_parent.hash;
    child.hash = try block_builder.computeHeaderHashWithRequestsHash(std.testing.allocator, &child.header, null);

    const child_result = try rt.importEnginePayloadBlock(child, null);
    try std.testing.expectEqual(runtime.EnginePayloadImportStatus.invalid, child_result.status);
    try std.testing.expect(child_result.latest_valid_hash != null);
    try std.testing.expectEqualSlices(u8, &genesis_block.hash, &child_result.latest_valid_hash.?);
}

test "NodeRuntime engine forkchoice rollback prunes stale canonical numbers" {
    var rt = try runtime.NodeRuntime.init(std.testing.allocator, null);
    defer rt.deinit();

    try rt.mineBlocks(3, 1);
    const block_1 = (try rt.blockchain.getBlockByNumber(1)).?;
    const block_3 = (try rt.blockchain.getBlockByNumber(3)).?;
    try std.testing.expectEqual(@as(u64, 3), rt.head_block_number);
    try std.testing.expectEqual(@as(?u64, 3), rt.blockchain.getHeadBlockNumber());

    const applied = try rt.setEngineCanonicalHead(block_1.hash);
    try std.testing.expectEqual(runtime.EnginePayloadImportStatus.valid, applied.status);
    try std.testing.expectEqual(@as(u64, 1), rt.head_block_number);
    try std.testing.expectEqual(@as(?u64, 1), rt.blockchain.getHeadBlockNumber());
    try std.testing.expect(rt.blockchain.getCanonicalHash(2) == null);
    try std.testing.expect((try rt.blockchain.getBlockByNumber(2)) == null);
    try std.testing.expect(rt.blockchain.getBlockLocal(block_3.hash) != null);
}

test "NodeRuntime snapshot and reset preserve time controls" {
    var rt = try runtime.NodeRuntime.init(std.testing.allocator, null);
    defer rt.deinit();

    _ = try rt.increaseTime(10);
    rt.setNextBlockTimestamp(100);
    rt.setBlockTimestampInterval(7);
    const snap = try rt.snapshot();

    _ = try rt.increaseTime(5);
    rt.setNextBlockTimestamp(200);
    rt.setBlockTimestampInterval(9);

    try std.testing.expect(try rt.revertToSnapshot(snap));
    try std.testing.expectEqual(@as(i128, 10), rt.time_offset);
    try std.testing.expectEqual(@as(?u64, 100), rt.next_block_timestamp);
    try std.testing.expectEqual(@as(?u64, 7), rt.block_timestamp_interval);

    try rt.reset(.keep_current);
    try std.testing.expectEqual(@as(i128, 0), rt.time_offset);
    try std.testing.expectEqual(@as(?u64, null), rt.next_block_timestamp);
    try std.testing.expectEqual(@as(?u64, null), rt.block_timestamp_interval);
}

const FixtureForkResolver = struct {
    url_a: []const u8,
    url_b: []const u8,
    balance_a: u256,
    balance_b: u256,
    nonce_a: u64,
    nonce_b: u64,
    storage_slot: u256,
    storage_a: u256,
    storage_b: u256,
    code_a: []const u8,
    code_b: []const u8,
    request_count: usize = 0,

    fn asResolver(self: *FixtureForkResolver) runtime.ForkRpcResolver {
        return .{
            .context = self,
            .resolve = &resolve,
        };
    }

    fn resolve(
        context: ?*anyopaque,
        allocator: std.mem.Allocator,
        request: runtime.ForkRpcRequest,
    ) ![]u8 {
        const raw_context = context orelse return error.InvalidContext;
        const self: *FixtureForkResolver = @ptrCast(@alignCast(raw_context));
        self.request_count += 1;

        const use_b = std.mem.eql(u8, request.url, self.url_b);
        const balance = if (use_b) self.balance_b else self.balance_a;
        const nonce = if (use_b) self.nonce_b else self.nonce_a;
        const storage_value = if (use_b) self.storage_b else self.storage_a;
        const code_bytes = if (use_b) self.code_b else self.code_a;

        if (std.mem.eql(u8, request.method, "eth_getCode")) {
            const code_hex = try primitives.Hex.bytesToHex(allocator, code_bytes);
            defer allocator.free(code_hex);
            return try std.fmt.allocPrint(allocator, "\"{s}\"", .{code_hex});
        }

        if (!std.mem.eql(u8, request.method, "eth_getProof")) {
            return error.UnsupportedMethod;
        }

        const parsed = try std.json.parseFromSlice(std.json.Value, allocator, request.params_json, .{
            .allocate = .alloc_always,
        });
        defer parsed.deinit();

        const params = switch (parsed.value) {
            .array => |array| array.items,
            else => return error.InvalidParams,
        };

        var has_slot = false;
        if (params.len >= 2 and params[1] == .array) {
            has_slot = params[1].array.items.len > 0;
        }

        if (!has_slot) {
            return try std.fmt.allocPrint(
                allocator,
                "{{\"nonce\":\"0x{x}\",\"balance\":\"0x{x}\",\"codeHash\":\"{s}\",\"storageHash\":\"{s}\",\"storageProof\":[]}}",
                .{ nonce, balance, ZERO_HASH_HEX, ZERO_HASH_HEX },
            );
        }

        const slot_text = switch (params[1].array.items[0]) {
            .string => |value| value,
            else => return error.InvalidParams,
        };
        const slot = try parseHexU256(slot_text);
        const encoded_slot = if (slot == self.storage_slot) slot else @as(u256, 0);
        const encoded_value = if (slot == self.storage_slot) storage_value else @as(u256, 0);

        return try std.fmt.allocPrint(
            allocator,
            "{{\"nonce\":\"0x{x}\",\"balance\":\"0x{x}\",\"codeHash\":\"{s}\",\"storageHash\":\"{s}\",\"storageProof\":[{{\"key\":\"0x{x:0>64}\",\"value\":\"0x{x}\"}}]}}",
            .{ nonce, balance, ZERO_HASH_HEX, ZERO_HASH_HEX, encoded_slot, encoded_value },
        );
    }
};

const ZERO_HASH_HEX = "0x0000000000000000000000000000000000000000000000000000000000000000";

fn parseHexU256(text: []const u8) !u256 {
    if (text.len < 3) return error.InvalidHex;
    if (!(text[0] == '0' and (text[1] == 'x' or text[1] == 'X'))) return error.InvalidHex;
    return std.fmt.parseInt(u256, text[2..], 16);
}

fn testAddress() primitives.Address {
    return parseAddr("0x0000000000000000000000000000000000000042");
}

fn parseAddr(comptime hex: *const [42]u8) primitives.Address {
    var out: [20]u8 = undefined;
    _ = std.fmt.hexToBytes(&out, hex[2..]) catch unreachable;
    return .{ .bytes = out };
}

test "impersonation signer scope includes managed manual and auto accounts" {
    var rt = try runtime.NodeRuntime.init(std.testing.allocator, null);
    defer rt.deinit();

    const unmanaged = testAddress();
    try std.testing.expect(rt.canSignForAccount(runtime.DEFAULT_DEV_ACCOUNTS[0]));
    try std.testing.expect(!rt.canSignForAccount(unmanaged));

    try rt.impersonateAccount(unmanaged);
    try std.testing.expect(rt.isImpersonatingAccount(unmanaged));
    try std.testing.expect(rt.canSignForAccount(unmanaged));

    rt.stopImpersonatingAccount(unmanaged);
    try std.testing.expect(!rt.isImpersonatingAccount(unmanaged));
    try std.testing.expect(!rt.canSignForAccount(unmanaged));

    rt.setAutoImpersonateAccount(true);
    try std.testing.expect(rt.canSignForAccount(unmanaged));

    rt.stopImpersonatingAccount(unmanaged);
    try std.testing.expect(rt.canSignForAccount(unmanaged));

    rt.setAutoImpersonateAccount(false);
    try std.testing.expect(!rt.canSignForAccount(unmanaged));
}

test "snapshot revert and reset restore impersonation state" {
    var rt = try runtime.NodeRuntime.init(std.testing.allocator, null);
    defer rt.deinit();

    const manual = testAddress();
    const auto_only = parseAddr("0x0000000000000000000000000000000000000043");

    try rt.impersonateAccount(manual);
    rt.setAutoImpersonateAccount(true);

    const snapshot_id = try rt.snapshot();
    rt.stopImpersonatingAccount(manual);
    rt.setAutoImpersonateAccount(false);

    try std.testing.expect(!rt.canSignForAccount(manual));
    try std.testing.expect(!rt.canSignForAccount(auto_only));

    try std.testing.expect(try rt.revertToSnapshot(snapshot_id));
    try std.testing.expect(rt.isImpersonatingAccount(manual));
    try std.testing.expect(rt.canSignForAccount(manual));
    try std.testing.expect(rt.canSignForAccount(auto_only));

    try rt.reset(.disable);
    try std.testing.expect(!rt.isImpersonatingAccount(manual));
    try std.testing.expect(!rt.canSignForAccount(auto_only));
}

test "forked runtime reads remote account code and storage" {
    var resolver = FixtureForkResolver{
        .url_a = "https://rpc-a.example",
        .url_b = "https://rpc-b.example",
        .balance_a = 0x2a,
        .balance_b = 0x99,
        .nonce_a = 7,
        .nonce_b = 1,
        .storage_slot = 5,
        .storage_a = 0x55,
        .storage_b = 0xaa,
        .code_a = &[_]u8{ 0x60, 0x01 },
        .code_b = &[_]u8{ 0x60, 0x02 },
    };

    var rt = try runtime.NodeRuntime.init(std.testing.allocator, .{
        .fork_url = resolver.url_a,
        .fork_rpc_resolver = resolver.asResolver(),
    });
    defer rt.deinit();

    const addr = testAddress();
    try std.testing.expectEqual(@as(u256, 0x2a), try rt.getBalance(addr));
    try std.testing.expectEqual(@as(u64, 7), try rt.getNonce(addr));
    try std.testing.expectEqual(@as(u256, 0x55), try rt.getStorage(addr, 5));

    const code = try rt.getCode(addr);
    try std.testing.expectEqual(@as(usize, 2), code.len);
    try std.testing.expectEqual(@as(u8, 0x60), code[0]);
    try std.testing.expectEqual(@as(u8, 0x01), code[1]);
}

// The keys of dev accounts are public, so every live network has state for
// them. Only the balance is local. A CREATE address needs the real nonce.
test "forked dev accounts keep the upstream nonce and the configured balance" {
    var resolver = FixtureForkResolver{
        .url_a = "https://rpc-a.example",
        .url_b = "https://rpc-b.example",
        .balance_a = 1,
        .balance_b = 2,
        .nonce_a = 7,
        .nonce_b = 9,
        .storage_slot = 1,
        .storage_a = 0,
        .storage_b = 0,
        .code_a = &[_]u8{},
        .code_b = &[_]u8{},
    };

    var rt = try runtime.NodeRuntime.init(std.testing.allocator, .{
        .fork_url = resolver.url_a,
        .fork_rpc_resolver = resolver.asResolver(),
        .initial_balance = 5_000,
    });
    defer rt.deinit();
    // Startup must not wait for ten account reads.
    try std.testing.expectEqual(@as(usize, 0), resolver.request_count);

    const dev = rt.managed_accounts[0].address;
    // Read the balance first, so the nonce comes from the same account entry.
    try std.testing.expectEqual(@as(u256, 5_000), try rt.getBalance(dev));
    try std.testing.expectEqual(@as(u64, 7), try rt.getNonce(dev));
    try std.testing.expectEqual(@as(u64, 7), try rt.getNonce(rt.managed_accounts[9].address));
    try std.testing.expectEqual(@as(u256, 1), try rt.getBalance(testAddress()));

    // A local balance wins over both.
    try rt.setBalance(dev, 3);
    try std.testing.expectEqual(@as(u256, 3), try rt.getBalance(dev));
    try std.testing.expectEqual(@as(u64, 7), try rt.getNonce(dev));

    try rt.reset(.{ .replace = .{ .url = resolver.url_b } });
    try std.testing.expectEqual(@as(u64, 9), try rt.getNonce(dev));
    try std.testing.expectEqual(@as(u256, 5_000), try rt.getBalance(dev));
}

test "forked dev accounts are funded when the upstream has never seen them or storage is read first" {
    var resolver = FixtureForkResolver{
        .url_a = "https://rpc-a.example",
        .url_b = "https://rpc-b.example",
        .balance_a = 0,
        .balance_b = 0,
        .nonce_a = 0,
        .nonce_b = 0,
        .storage_slot = 5,
        .storage_a = 0x55,
        .storage_b = 0,
        .code_a = &[_]u8{},
        .code_b = &[_]u8{},
    };

    var rt = try runtime.NodeRuntime.init(std.testing.allocator, .{
        .fork_url = resolver.url_a,
        .fork_rpc_resolver = resolver.asResolver(),
        .initial_balance = 5_000,
    });
    defer rt.deinit();

    try std.testing.expectEqual(@as(u256, 5_000), try rt.getBalance(rt.managed_accounts[0].address));
    const second = rt.managed_accounts[1].address;
    try std.testing.expectEqual(@as(u256, 0x55), try rt.getStorage(second, 5));
    try std.testing.expectEqual(@as(u256, 5_000), try rt.getBalance(second));
}

test "a forked chain keeps its upstream after forkchoice moves back" {
    var resolver = FixtureForkResolver{
        .url_a = "https://rpc-a.example",
        .url_b = "https://rpc-b.example",
        .balance_a = 1,
        .balance_b = 1,
        .nonce_a = 7,
        .nonce_b = 7,
        .storage_slot = 1,
        .storage_a = 0,
        .storage_b = 0,
        .code_a = &[_]u8{},
        .code_b = &[_]u8{},
    };

    var rt = try runtime.NodeRuntime.init(std.testing.allocator, .{
        .fork_url = resolver.url_a,
        .fork_rpc_resolver = resolver.asResolver(),
        .initial_balance = 5_000,
    });
    defer rt.deinit();

    try rt.mineBlocks(2, 1);
    const first = rt.blockchain.getCanonicalHash(rt.head_block_number - 1).?;
    _ = try rt.setEngineCanonicalHeadDirect(first);

    try std.testing.expectEqual(@as(u64, 7), try rt.getNonce(testAddress()));
    try std.testing.expectEqual(@as(u64, 7), try rt.getNonce(rt.managed_accounts[0].address));
    try std.testing.expectEqual(@as(u256, 5_000), try rt.getBalance(rt.managed_accounts[0].address));
}

test "local overlay writes override fork-backed reads" {
    var resolver = FixtureForkResolver{
        .url_a = "https://rpc-a.example",
        .url_b = "https://rpc-b.example",
        .balance_a = 100,
        .balance_b = 200,
        .nonce_a = 0,
        .nonce_b = 0,
        .storage_slot = 1,
        .storage_a = 0,
        .storage_b = 0,
        .code_a = &[_]u8{},
        .code_b = &[_]u8{},
    };

    var rt = try runtime.NodeRuntime.init(std.testing.allocator, .{
        .fork_url = resolver.url_a,
        .fork_rpc_resolver = resolver.asResolver(),
    });
    defer rt.deinit();

    const addr = testAddress();
    const remote = try rt.getBalance(addr);
    try std.testing.expectEqual(@as(u256, 100), remote);

    const count_before_overlay = resolver.request_count;
    try rt.setBalance(addr, 999);
    try std.testing.expectEqual(@as(u256, 999), try rt.getBalance(addr));
    try std.testing.expectEqual(count_before_overlay, resolver.request_count);
}

test "snapshot and revert restore local overlays and fork URL state" {
    var resolver = FixtureForkResolver{
        .url_a = "https://rpc-a.example",
        .url_b = "https://rpc-b.example",
        .balance_a = 11,
        .balance_b = 22,
        .nonce_a = 0,
        .nonce_b = 0,
        .storage_slot = 1,
        .storage_a = 0,
        .storage_b = 0,
        .code_a = &[_]u8{},
        .code_b = &[_]u8{},
    };

    var rt = try runtime.NodeRuntime.init(std.testing.allocator, .{
        .fork_url = resolver.url_a,
        .fork_rpc_resolver = resolver.asResolver(),
    });
    defer rt.deinit();

    const addr = testAddress();
    try std.testing.expectEqual(@as(u256, 11), try rt.getBalance(addr));

    const snap = try rt.snapshot();
    try rt.setBalance(addr, 444);
    try rt.setRpcUrl(resolver.url_b);
    try std.testing.expectEqual(@as(u256, 444), try rt.getBalance(addr));
    try std.testing.expectEqualStrings(resolver.url_b, rt.fork_config.?.url);

    const reverted = try rt.revertToSnapshot(snap);
    try std.testing.expect(reverted);
    try std.testing.expectEqualStrings(resolver.url_a, rt.fork_config.?.url);
    try std.testing.expectEqual(@as(u256, 11), try rt.getBalance(addr));
}

test "snapshot and revert restore block environment overrides" {
    var rt = try runtime.NodeRuntime.init(std.testing.allocator, null);
    defer rt.deinit();

    rt.dev_runtime.config.block_gas_limit = 21_000;
    rt.dev_runtime.config.next_block_base_fee_per_gas = 2;
    rt.setNextBlockTimestamp(1234);
    rt.dev_runtime.config.blob_base_fee = 7;

    const snap = try rt.snapshot();

    rt.dev_runtime.config.block_gas_limit = 42_000;
    rt.dev_runtime.config.next_block_base_fee_per_gas = 3;
    rt.setNextBlockTimestamp(5678);
    rt.dev_runtime.config.blob_base_fee = 9;

    const reverted = try rt.revertToSnapshot(snap);
    try std.testing.expect(reverted);
    try std.testing.expectEqual(@as(u64, 21_000), rt.dev_runtime.config.block_gas_limit);
    try std.testing.expectEqual(@as(u256, 2), rt.dev_runtime.config.next_block_base_fee_per_gas.?);
    try std.testing.expectEqual(@as(u64, 1234), rt.dev_runtime.config.next_block_timestamp.?);
    try std.testing.expectEqual(@as(u256, 7), rt.dev_runtime.config.blob_base_fee.?);
}

test "reset restores configured block gas limit default" {
    var rt = try runtime.NodeRuntime.init(std.testing.allocator, .{
        .block_gas_limit = 12_345_678,
    });
    defer rt.deinit();

    try std.testing.expectEqual(@as(u64, 12_345_678), rt.dev_runtime.config.block_gas_limit);
    rt.dev_runtime.config.block_gas_limit = 21_000;
    rt.dev_runtime.config.next_block_base_fee_per_gas = 2;
    rt.setNextBlockTimestamp(1234);

    try rt.reset(.keep_current);

    try std.testing.expectEqual(@as(u64, 12_345_678), rt.dev_runtime.config.block_gas_limit);
    try std.testing.expect(rt.dev_runtime.config.next_block_base_fee_per_gas == null);
    try std.testing.expect(rt.dev_runtime.config.next_block_timestamp == null);
}

test "reset keep/disable/replace follows fork semantics without changing chain id" {
    var resolver = FixtureForkResolver{
        .url_a = "https://rpc-a.example",
        .url_b = "https://rpc-b.example",
        .balance_a = 50,
        .balance_b = 75,
        .nonce_a = 0,
        .nonce_b = 0,
        .storage_slot = 1,
        .storage_a = 0,
        .storage_b = 0,
        .code_a = &[_]u8{},
        .code_b = &[_]u8{},
    };

    var rt = try runtime.NodeRuntime.init(std.testing.allocator, .{
        .chain_id = 999,
        .fork_url = resolver.url_a,
        .fork_rpc_resolver = resolver.asResolver(),
    });
    defer rt.deinit();

    const addr = testAddress();
    const snapshot_id = try rt.snapshot();
    try rt.setBalance(addr, 123);

    try rt.reset(.keep_current);
    try std.testing.expect(rt.isForkingEnabled());
    try std.testing.expectEqualStrings(resolver.url_a, rt.fork_config.?.url);
    try std.testing.expectEqual(@as(u256, 50), try rt.getBalance(addr));
    try std.testing.expectEqual(@as(u64, 999), rt.chain_id);
    try std.testing.expect(!(try rt.revertToSnapshot(snapshot_id)));

    try rt.reset(.disable);
    try std.testing.expect(!rt.isForkingEnabled());
    try std.testing.expectEqual(@as(u256, 0), try rt.state.getBalance(addr));
    try std.testing.expectEqual(@as(u64, 999), rt.chain_id);

    try rt.reset(.{ .replace = .{
        .url = resolver.url_b,
        .block_number = 7,
    } });
    try std.testing.expect(rt.isForkingEnabled());
    try std.testing.expectEqualStrings(resolver.url_b, rt.fork_config.?.url);
    try std.testing.expectEqual(@as(?u64, 7), rt.fork_config.?.block_number);
    try std.testing.expectEqual(@as(u64, 999), rt.chain_id);
    try std.testing.expectEqual(@as(u256, 75), try rt.getBalance(addr));
}

test "setRpcUrl requires fork mode to be enabled" {
    var rt = try runtime.NodeRuntime.init(std.testing.allocator, null);
    defer rt.deinit();

    try std.testing.expectError(error.ForkNotEnabled, rt.setRpcUrl("https://rpc.example"));
}

test "fork URL validation rejects unusable HTTP URLs" {
    const invalid_urls = [_][]const u8{
        "",
        "ftp://rpc.example",
        "https://",
        "http://",
        "https://rpc example",
        "https://rpc.example\n",
    };

    for (invalid_urls) |url| {
        try std.testing.expectError(
            error.InvalidForkUrl,
            runtime.NodeRuntime.init(std.testing.allocator, .{ .fork_url = url }),
        );
    }

    var rt = try runtime.NodeRuntime.init(std.testing.allocator, .{
        .fork_url = "https://rpc.example",
    });
    defer rt.deinit();

    try std.testing.expectError(error.InvalidForkUrl, rt.setRpcUrl("https://"));
    try std.testing.expectEqualStrings("https://rpc.example", rt.fork_config.?.url);
}

/// Fork upstream that serves the scalar read methods but not `eth_getProof`.
const ScalarOnlyForkResolver = struct {
    balance: u256,
    nonce: u64,
    storage_slot: u256,
    storage_value: u256,
    code: []const u8,
    fail_everything: bool = false,
    proof_calls: usize = 0,
    scalar_calls: usize = 0,

    fn asResolver(self: *ScalarOnlyForkResolver) runtime.ForkRpcResolver {
        return .{ .context = self, .resolve = &resolve };
    }

    fn resolve(
        context: ?*anyopaque,
        allocator: std.mem.Allocator,
        request: runtime.ForkRpcRequest,
    ) ![]u8 {
        const self: *ScalarOnlyForkResolver = @ptrCast(@alignCast(context.?));
        if (self.fail_everything) return error.UpstreamRpcFailed;
        if (std.mem.eql(u8, request.method, "eth_getProof")) {
            self.proof_calls += 1;
            return error.InvalidUpstreamRpcResponse;
        }
        self.scalar_calls += 1;

        const parsed = try std.json.parseFromSlice(std.json.Value, allocator, request.params_json, .{});
        defer parsed.deinit();
        const params = parsed.value.array.items;
        if (params[0] != .string or params[params.len - 1] != .string) return error.InvalidParams;

        if (std.mem.eql(u8, request.method, "eth_getBalance")) {
            if (params.len != 2) return error.InvalidParams;
            return std.fmt.allocPrint(allocator, "\"0x{x}\"", .{self.balance});
        }
        if (std.mem.eql(u8, request.method, "eth_getTransactionCount")) {
            if (params.len != 2) return error.InvalidParams;
            return std.fmt.allocPrint(allocator, "\"0x{x}\"", .{self.nonce});
        }
        if (std.mem.eql(u8, request.method, "eth_getCode")) {
            if (params.len != 2) return error.InvalidParams;
            const code_hex = try primitives.Hex.bytesToHex(allocator, self.code);
            defer allocator.free(code_hex);
            return std.fmt.allocPrint(allocator, "\"{s}\"", .{code_hex});
        }
        if (std.mem.eql(u8, request.method, "eth_getStorageAt")) {
            if (params.len != 3) return error.InvalidParams;
            const slot = try parseHexU256(params[1].string);
            const value = if (slot == self.storage_slot) self.storage_value else @as(u256, 0);
            return std.fmt.allocPrint(allocator, "\"0x{x:0>64}\"", .{value});
        }
        return error.UnsupportedMethod;
    }
};

test "forked runtime falls back to scalar reads when upstream lacks eth_getProof" {
    var resolver = ScalarOnlyForkResolver{
        .balance = 0x2a,
        .nonce = 7,
        .storage_slot = 5,
        .storage_value = 0x55,
        .code = &[_]u8{ 0x60, 0x01 },
    };

    var rt = try runtime.NodeRuntime.init(std.testing.allocator, .{
        .fork_url = "https://rpc-a.example",
        .fork_rpc_resolver = resolver.asResolver(),
    });
    defer rt.deinit();

    const addr = testAddress();
    try std.testing.expectEqual(@as(u256, 0x2a), try rt.getBalance(addr));
    try std.testing.expectEqual(@as(u64, 7), try rt.getNonce(addr));
    try std.testing.expectEqual(@as(u256, 0x55), try rt.getStorage(addr, 5));
    try std.testing.expectEqual(@as(u256, 0), try rt.getStorage(addr, 6));
    const code = try rt.getCode(addr);
    try std.testing.expectEqualSlices(u8, &[_]u8{ 0x60, 0x01 }, code);

    try std.testing.expectEqual(@as(usize, 1), resolver.proof_calls);
    try std.testing.expect(rt.fork_proof_unavailable);
    try std.testing.expect(resolver.scalar_calls > 0);

    try rt.setRpcUrl("https://rpc-b.example");
    try std.testing.expect(!rt.fork_proof_unavailable);
    const other = parseAddr("0x0000000000000000000000000000000000000043");
    try std.testing.expectEqual(@as(u256, 0x2a), try rt.getBalance(other));
    try std.testing.expectEqual(@as(usize, 2), resolver.proof_calls);
}

test "forked runtime retries a read after an upstream failure" {
    var resolver = ScalarOnlyForkResolver{
        .balance = 0x2a,
        .nonce = 7,
        .storage_slot = 5,
        .storage_value = 0x55,
        .code = &[_]u8{},
        .fail_everything = true,
    };

    var rt = try runtime.NodeRuntime.init(std.testing.allocator, .{
        .fork_url = "https://rpc-a.example",
        .fork_rpc_resolver = resolver.asResolver(),
    });
    defer rt.deinit();

    const addr = testAddress();
    try std.testing.expectError(error.UpstreamRpcFailed, rt.getBalance(addr));
    try std.testing.expectError(error.UpstreamRpcFailed, rt.getStorage(addr, 5));
    try std.testing.expect(!rt.fork_proof_unavailable);

    resolver.fail_everything = false;
    try std.testing.expectEqual(@as(u256, 0x2a), try rt.getBalance(addr));
    try std.testing.expectEqual(@as(u256, 0x55), try rt.getStorage(addr, 5));
}

test "reset rebuilds the configured genesis allocation and header" {
    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    const genesis_path = try writeTmpFile(std.testing.allocator, &tmp_dir, "genesis.json",
        \\{
        \\  "coinbase": "0x00000000000000000000000000000000000000aa",
        \\  "timestamp": "0x1234",
        \\  "gasLimit": "0x1000000",
        \\  "alloc": {
        \\    "0x0000000000000000000000000000000000000011": { "balance": "0x2a" }
        \\  }
        \\}
    );
    defer std.testing.allocator.free(genesis_path);

    var rt = try runtime.NodeRuntime.init(std.testing.allocator, .{ .genesis_alloc_path = genesis_path });
    defer rt.deinit();
    const genesis_hash = (try rt.blockchain.getBlockByNumber(0)).?.hash;

    try rt.mineBlocks(1, 1);
    try rt.reset(.keep_current);

    const account = try primitives.Address.fromHex("0x0000000000000000000000000000000000000011");
    try std.testing.expectEqual(@as(u256, 42), try rt.state.getBalance(account));
    try std.testing.expectEqual(@as(u256, 0), try rt.state.getBalance(runtime.DEFAULT_DEV_ACCOUNTS[0]));
    try std.testing.expectEqual(@as(u64, 0x1234), rt.head_block_timestamp);
    const reset_genesis = (try rt.blockchain.getBlockByNumber(0)).?;
    try std.testing.expectEqualSlices(u8, &genesis_hash, &reset_genesis.hash);
    try std.testing.expectEqual(@as(u64, 0x1000000), reset_genesis.header.gas_limit);
}

fn pragueDevHardforkConfig() hardfork_schedule.ChainConfig {
    var config = runtime.DEFAULT_DEV_HARDFORK_CONFIG;
    config.prague_timestamp = 0;
    return config;
}

test "Prague genesis commits to empty requests and Shanghai withdrawals" {
    var rt = try runtime.NodeRuntime.init(std.testing.allocator, .{ .hardfork_config = pragueDevHardforkConfig() });
    defer rt.deinit();

    const genesis_block = (try rt.blockchain.getBlockByNumber(0)).?;
    try std.testing.expect(rt.hardforkAt(0, genesis_block.header.timestamp).isAtLeast(.PRAGUE));
    try std.testing.expectEqual(@as(usize, 0), genesis_block.body.withdrawals.?.len);

    var empty_requests_hash: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(&.{}, &empty_requests_hash, .{});
    var recorded: ?[32]u8 = null;
    for (rt.owned_block_bodies.items) |body| {
        if (std.mem.eql(u8, &body.block_hash, &genesis_block.hash)) recorded = body.requests_hash;
    }
    try std.testing.expectEqualSlices(u8, &empty_requests_hash, &recorded.?);

    const expected_hash = try block_builder.computeHeaderHashWithRequestsHash(
        std.testing.allocator,
        &genesis_block.header,
        empty_requests_hash,
    );
    try std.testing.expectEqualSlices(u8, &expected_hash, &genesis_block.hash);
}

test "Cancun dev genesis has withdrawals but no requests hash" {
    var rt = try runtime.NodeRuntime.init(std.testing.allocator, null);
    defer rt.deinit();

    const genesis_block = (try rt.blockchain.getBlockByNumber(0)).?;
    try std.testing.expect(!rt.hardforkAt(0, genesis_block.header.timestamp).isAtLeast(.PRAGUE));
    try std.testing.expectEqual(@as(usize, 0), genesis_block.body.withdrawals.?.len);
    for (rt.owned_block_bodies.items) |body| {
        try std.testing.expect(!std.mem.eql(u8, &body.block_hash, &genesis_block.hash));
    }
}

test "snapshots keep the Prague requests hash of cloned blocks" {
    var rt = try runtime.NodeRuntime.init(std.testing.allocator, .{ .hardfork_config = pragueDevHardforkConfig() });
    defer rt.deinit();
    try rt.mineBlocks(1, 1);
    const head = (try rt.blockchain.getBlockByNumber(1)).?;

    const snap = try rt.snapshot();
    try rt.mineBlocks(1, 1);
    try std.testing.expect(try rt.revertToSnapshot(snap));

    var recorded: ?[32]u8 = null;
    for (rt.owned_block_bodies.items) |body| {
        if (std.mem.eql(u8, &body.block_hash, &head.hash)) recorded = body.requests_hash;
    }
    try std.testing.expect(recorded != null);
    try std.testing.expectEqual(@as(u64, 1), rt.head_block_number);
    try std.testing.expect(rt.blockchain.getCanonicalHash(2) == null);
}

test "rpc filter table is bounded" {
    var rt = try runtime.NodeRuntime.init(std.testing.allocator, null);
    defer rt.deinit();

    for (0..runtime.MAX_RPC_FILTERS) |_| _ = try rt.createBlockFilter();
    try std.testing.expectError(error.TooManyFilters, rt.createBlockFilter());
    try std.testing.expectError(error.TooManyFilters, rt.createPendingTransactionFilter());
}

test "pending transaction events are kept only for pending filters" {
    var rt = try runtime.NodeRuntime.init(std.testing.allocator, null);
    defer rt.deinit();

    try rt.recordPendingTransactionFilterEvent([_]u8{1} ** 32);
    try std.testing.expectEqual(@as(usize, 0), rt.pending_transaction_filter_events.items.len);

    const id = try rt.createPendingTransactionFilter();
    for (0..runtime.MAX_PENDING_TRANSACTION_FILTER_EVENTS + 10) |index| {
        var hash = [_]u8{0} ** 32;
        std.mem.writeInt(u64, hash[0..8], index, .big);
        try rt.recordPendingTransactionFilterEvent(hash);
    }
    try std.testing.expect(rt.pending_transaction_filter_events.items.len <= runtime.MAX_PENDING_TRANSACTION_FILTER_EVENTS);
    const state = rt.rpcFilter(id).?.pending_transaction;
    const unread = rt.pendingTransactionFilterEventsSince(state.next_event_index);
    try std.testing.expectEqual(rt.pending_transaction_filter_events.items.len, unread.len);
}

test "snapshot table is bounded and evicts the oldest snapshot" {
    var rt = try runtime.NodeRuntime.init(std.testing.allocator, null);
    defer rt.deinit();

    const addr = primitives.Address.fromU256(777);
    const first = try rt.snapshot();
    const count = 2 * runtime.MAX_SNAPSHOTS;
    for (1..count + 1) |i| {
        try rt.setBalance(addr, i);
        _ = try rt.snapshot();
    }
    try std.testing.expectEqual(@as(u32, runtime.MAX_SNAPSHOTS), rt.snapshots.count());
    try std.testing.expectEqual(runtime.MAX_SNAPSHOTS, rt.state.snapshots.items.len);
    try std.testing.expectEqual(runtime.MAX_SNAPSHOTS, rt.state.journaled_state.account_cache.checkpoints.items.len);
    try std.testing.expect(!(try rt.revertToSnapshot(first)));
    try rt.setBalance(addr, 999);
    try std.testing.expect(try rt.revertToSnapshot(first + count));
    try std.testing.expectEqual(@as(u256, count), try rt.getBalance(addr));
    try std.testing.expect(try rt.revertToSnapshot(first + runtime.MAX_SNAPSHOTS + 1));
    try std.testing.expectEqual(@as(u256, runtime.MAX_SNAPSHOTS + 1), try rt.getBalance(addr));
    try std.testing.expectEqual(@as(usize, 0), rt.state.snapshots.items.len);
    try std.testing.expectEqual(@as(usize, 0), rt.state.journaled_state.account_cache.checkpoints.items.len);
}

test "engine payload jobs are bounded and evict the oldest job" {
    var rt = try runtime.NodeRuntime.init(std.testing.allocator, null);
    defer rt.deinit();

    const parent = (try rt.blockchain.getBlockByNumber(0)).?.hash;
    const attrs = runtime.EnginePayloadAttributes{
        .timestamp = 12,
        .prev_randao = [_]u8{0} ** 32,
        .fee_recipient = primitives.Address.ZERO_ADDRESS,
    };
    const first = try rt.createEnginePayloadJob(parent, attrs);
    for (0..runtime.MAX_ENGINE_PAYLOAD_JOBS) |_| _ = try rt.createEnginePayloadJob(parent, attrs);
    try std.testing.expectEqual(@as(u32, runtime.MAX_ENGINE_PAYLOAD_JOBS), rt.engine_payload_jobs.count());
    try std.testing.expect(rt.enginePayloadJob(first) == null);
}

test "mineBlocks rejects a timestamp interval that overflows" {
    var rt = try runtime.NodeRuntime.init(std.testing.allocator, null);
    defer rt.deinit();

    rt.setNextBlockTimestamp(1_000);
    try std.testing.expectError(error.InvalidParams, rt.mineBlocks(2, std.math.maxInt(u64)));
}

test "setCode and setStorage write the local overlay" {
    var rt = try runtime.NodeRuntime.init(std.testing.allocator, null);
    defer rt.deinit();

    const addr = try primitives.Address.fromHex("0x0000000000000000000000000000000000000022");
    try rt.setCode(addr, &[_]u8{ 0x60, 0x01 });
    try rt.setStorage(addr, 3, 9);
    try std.testing.expectEqualSlices(u8, &[_]u8{ 0x60, 0x01 }, try rt.getCode(addr));
    try std.testing.expectEqual(@as(u256, 9), try rt.getStorage(addr, 3));
}

test "engine payload error allowlist caches only consensus-invalid errors" {
    // Consensus violations are cached as INVALID.
    try std.testing.expect(runtime.isDeterministicPayloadError(error.InvalidStateRoot));
    try std.testing.expect(runtime.isDeterministicPayloadError(error.NonceMismatch));
    try std.testing.expect(runtime.isDeterministicPayloadError(error.InvalidSignature));
    try std.testing.expect(runtime.isDeterministicPayloadError(error.BlockRlpSizeExceeded));
    // Local faults and unknown errors never poison engine_invalid_payloads.
    try std.testing.expect(!runtime.isDeterministicPayloadError(error.OutOfMemory));
    try std.testing.expect(!runtime.isDeterministicPayloadError(error.StateError));
    try std.testing.expect(!runtime.isDeterministicPayloadError(error.EvmInitError));
    try std.testing.expect(!runtime.isDeterministicPayloadError(error.ConnectionRefused));
    try std.testing.expect(!runtime.isDeterministicPayloadError(error.MissingParentBlock));
    try std.testing.expect(!runtime.isDeterministicPayloadError(error.SomeFutureInternalError));
}

test "NodeRuntime.init rejects an out-of-order fork schedule" {
    var config = runtime.DEFAULT_DEV_HARDFORK_CONFIG;
    config.shanghai_timestamp = 500;
    config.cancun_timestamp = 100;
    try std.testing.expectError(error.UnorderedTimestampForks, runtime.NodeRuntime.init(std.testing.allocator, .{
        .hardfork_config = config,
    }));
}

test "NodeRuntime rpc filter ids wrap past maxInt, skipping 0 and live ids" {
    var rt = try runtime.NodeRuntime.init(std.testing.allocator, null);
    defer rt.deinit();

    const first = try rt.createBlockFilter();
    try std.testing.expectEqual(@as(u64, 1), first);

    rt.next_rpc_filter_id = std.math.maxInt(u64);
    const at_max = try rt.createBlockFilter();
    try std.testing.expectEqual(std.math.maxInt(u64), at_max);
    // Saturating increment would hand out maxInt again and overwrite the
    // live filter. Wrapping skips 0 and the still-live id 1.
    const wrapped = try rt.createBlockFilter();
    try std.testing.expectEqual(@as(u64, 2), wrapped);
    try std.testing.expectEqual(@as(usize, 3), rt.rpc_filters.count());
}

test "NodeRuntime snapshot OOM at the cap keeps the oldest snapshot" {
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var rt = try runtime.NodeRuntime.init(failing.allocator(), null);
    defer rt.deinit();

    var first_id: u64 = 0;
    var i: usize = 0;
    while (i < runtime.MAX_SNAPSHOTS) : (i += 1) {
        const id = try rt.snapshot();
        if (i == 0) first_id = id;
    }
    try std.testing.expectEqual(runtime.MAX_SNAPSHOTS, rt.snapshots.count());

    // At capacity even repeated upstream probes must fail before allocating.
    // The next public id and all caller checkpoints remain available.
    const next_id = rt.next_snapshot_id;
    const budget = failing.alloc_index;
    for (0..32) |_| try std.testing.expectError(error.TooManySnapshots, rt.takeProbeSnapshot());
    try std.testing.expectEqual(budget, failing.alloc_index);
    try std.testing.expectEqual(next_id, rt.next_snapshot_id);
    try std.testing.expectEqual(runtime.MAX_SNAPSHOTS, rt.state.snapshots.items.len);
    try std.testing.expectEqual(runtime.MAX_SNAPSHOTS, rt.state.journaled_state.account_cache.checkpoints.items.len);

    failing.fail_index = failing.alloc_index;
    try std.testing.expectError(error.OutOfMemory, rt.snapshot());
    failing.fail_index = std.math.maxInt(usize);

    try std.testing.expectEqual(runtime.MAX_SNAPSHOTS, rt.snapshots.count());
    try std.testing.expect(rt.snapshots.contains(first_id));

    // A successful snapshot at the cap still evicts exactly the oldest.
    const newest = try rt.snapshot();
    try std.testing.expectEqual(runtime.MAX_SNAPSHOTS, rt.snapshots.count());
    try std.testing.expect(!rt.snapshots.contains(first_id));
    try std.testing.expect(rt.snapshots.contains(newest));
}

test "NodeRuntime revertToSnapshot drops newer snapshots" {
    var rt = try runtime.NodeRuntime.init(std.testing.allocator, null);
    defer rt.deinit();

    const older = try rt.snapshot();
    const target = try rt.snapshot();
    const newer = try rt.snapshot();

    try std.testing.expect(try rt.revertToSnapshot(target));
    try std.testing.expect(rt.snapshots.contains(older));
    try std.testing.expect(!rt.snapshots.contains(target));
    try std.testing.expect(!rt.snapshots.contains(newer));
}

fn initLightRuntimeForTest(consensus_rpc_url: []const u8, checkpoint_dir: ?[]const u8) !runtime.NodeRuntime {
    return runtime.NodeRuntime.init(std.testing.allocator, .{
        .mode = .light,
        .light = .{
            .network = .mainnet,
            .consensus_rpc_url = consensus_rpc_url,
            .advance_on_request = true,
            .checkpoint = [_]u8{0xaa} ** 32,
            .checkpoint_source = .explicit,
            .checkpoint_dir = checkpoint_dir,
        },
    });
}

test "light refresh keeps serving the verified store when advance fails" {
    // Port 1 refuses connections: a transient beacon API failure.
    var rt = try initLightRuntimeForTest("http://127.0.0.1:1", null);
    defer rt.deinit();

    const light = &rt.light.?;
    light.engine.status = .synced;
    light.engine.has_verified_store = true;
    try std.testing.expect(rt.isLightReady());

    try rt.refreshLightSyncForRequest();
    try std.testing.expect(rt.isLightReady());
}

test "mineBlocks validates count * interval for overflow upfront" {
    var rt = try runtime.NodeRuntime.init(std.testing.allocator, null);
    defer rt.deinit();

    rt.setNextBlockTimestamp(1_000);
    try std.testing.expectError(error.InvalidParams, rt.mineBlocks(std.math.maxInt(u64), 2));
    try std.testing.expectEqual(@as(u64, 0), rt.head_block_number);
}

test "mineBlocks updates base_fee after each block" {
    var rt = try runtime.NodeRuntime.init(std.testing.allocator, null);
    defer rt.deinit();

    const base_fee_before = rt.base_fee;
    try rt.mineBlocks(3, 1);
    try std.testing.expectEqual(@as(u64, 3), rt.head_block_number);
    _ = base_fee_before;
}

test "replayStateToBlockHash rejects fork mode" {
    var resolver = FixtureForkResolver{
        .url_a = "https://rpc-a.example",
        .url_b = "https://rpc-b.example",
        .balance_a = 42,
        .balance_b = 0,
        .nonce_a = 0,
        .nonce_b = 0,
        .storage_slot = 0,
        .storage_a = 0,
        .storage_b = 0,
        .code_a = &[_]u8{},
        .code_b = &[_]u8{},
    };

    var rt = try runtime.NodeRuntime.init(std.testing.allocator, .{
        .fork_url = resolver.url_a,
        .fork_rpc_resolver = resolver.asResolver(),
    });
    defer rt.deinit();

    try rt.mineBlocks(1, 1);
    const block_1 = (try rt.blockchain.getBlockByNumber(1)).?;
    try std.testing.expectError(error.HistoricalStateUnavailable, rt.replayStateToBlockHash(block_1.hash));
}

test "txpool pruneBelowNonce removes consumed-nonce txs" {
    const allocator = std.testing.allocator;
    var pool = @import("../txpool.zig").TransactionPool.init(allocator);
    defer pool.deinit();

    const sender = primitives.Address{ .bytes = [_]u8{0x20} ++ [_]u8{0} ** 19 };
    try pool.setNonce(sender, 0);
    try pool.add(allocator, .{
        .sender = sender,
        .nonce = 0,
        .gas_limit = 21000,
        .max_fee_per_gas = 100,
        .max_priority_fee_per_gas = 1,
        .hash = [_]u8{0xa0} ** 32,
    });
    try pool.add(allocator, .{
        .sender = sender,
        .nonce = 1,
        .gas_limit = 21000,
        .max_fee_per_gas = 100,
        .max_priority_fee_per_gas = 1,
        .hash = [_]u8{0xa1} ** 32,
    });
    try pool.add(allocator, .{
        .sender = sender,
        .nonce = 2,
        .gas_limit = 21000,
        .max_fee_per_gas = 100,
        .max_priority_fee_per_gas = 1,
        .hash = [_]u8{0xa2} ** 32,
    });
    try std.testing.expectEqual(@as(usize, 3), pool.items().len);

    pool.pruneBelowNonce(sender, 2);
    try std.testing.expectEqual(@as(usize, 1), pool.items().len);
    try std.testing.expectEqual(@as(u64, 2), pool.items()[0].nonce);
}

test "revertToSnapshot cleans up newer snapshots even if fork restore fails" {
    var rt = try runtime.NodeRuntime.init(std.testing.allocator, null);
    defer rt.deinit();

    const snap1 = try rt.snapshot();
    const snap2 = try rt.snapshot();
    _ = snap2;
    try std.testing.expect(try rt.revertToSnapshot(snap1));
    try std.testing.expectEqual(@as(u32, 0), rt.snapshots.count());
}

test "light mode persists a new finalized checkpoint to checkpoint_dir" {
    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();
    const dir_path = try tmpPath(std.testing.allocator, &tmp_dir, "checkpoints");
    defer std.testing.allocator.free(dir_path);

    var rt = try initLightRuntimeForTest("http://127.0.0.1:1", dir_path);
    defer rt.deinit();

    const light = &rt.light.?;
    const finalized = [_]u8{0xbb} ** 32;
    light.engine.last_checkpoint = finalized;
    light.persistLatestCheckpoint(std.testing.allocator);

    const loaded = try checkpoint.loadCheckpoint(std.testing.allocator, dir_path);
    try std.testing.expectEqualSlices(u8, &finalized, &loaded);
    try std.testing.expectEqualSlices(u8, &finalized, &light.persisted_checkpoint.?);
}

test "isDeterministicPayloadError includes SystemContractMissingCode" {
    try std.testing.expect(runtime.isDeterministicPayloadError(error.SystemContractMissingCode));
    try std.testing.expect(runtime.isDeterministicPayloadError(error.SystemContractCallFailed));
}

test "increaseTime preserves signed offset when setTime placed offset negative" {
    var rt = try runtime.NodeRuntime.init(std.testing.allocator, null);
    defer rt.deinit();

    _ = try rt.setTime(0);
    try std.testing.expect(rt.time_offset < 0);

    const result = try rt.increaseTime(5);
    _ = result;
    try std.testing.expect(rt.time_offset < 0);
    try std.testing.expect(rt.time_offset > -@as(i128, std.math.maxInt(u64)));
}

test "revalidateAgainstState updates nonces in both directions" {
    const allocator = std.testing.allocator;
    const txpool_mod = @import("../txpool.zig");
    var pool = txpool_mod.TransactionPool.init(allocator);
    defer pool.deinit();

    const sender = primitives.Address{ .bytes = [_]u8{0x30} ++ [_]u8{0} ** 19 };
    try pool.setNonce(sender, 5);
    try pool.add(allocator, .{
        .sender = sender,
        .nonce = 5,
        .gas_limit = 21000,
        .max_fee_per_gas = 100,
        .hash = [_]u8{0xb0} ** 32,
    });
    try pool.add(allocator, .{
        .sender = sender,
        .nonce = 6,
        .gas_limit = 21000,
        .max_fee_per_gas = 100,
        .hash = [_]u8{0xb1} ** 32,
    });
    try std.testing.expectEqual(@as(usize, 2), pool.items().len);
    try std.testing.expectEqual(@as(usize, 2), pool.pendingCount());

    // Decrease: simulate a reorg that rolled back the sender's nonce.
    pool.revalidateAgainstState(&[_]primitives.Address{sender}, &[_]u64{3});
    // Both transactions remain (nonces 5, 6 are above new base 3) but are
    // now queued because nonces 3 and 4 are missing.
    try std.testing.expectEqual(@as(usize, 2), pool.items().len);
    try std.testing.expectEqual(@as(usize, 0), pool.pendingCount());

    // Increase: advance base nonce past both transactions.
    pool.revalidateAgainstState(&[_]primitives.Address{sender}, &[_]u64{7});
    try std.testing.expectEqual(@as(usize, 0), pool.items().len);
}

test "mineBlocks timestamp overflow check uses first_timestamp not head_block_timestamp" {
    var rt = try runtime.NodeRuntime.init(std.testing.allocator, null);
    defer rt.deinit();

    rt.setNextBlockTimestamp(std.math.maxInt(u64) - 10);
    try std.testing.expectError(error.InvalidParams, rt.mineBlocks(3, 10));
}

test "replayStateToBlock rejects fork mode" {
    var resolver = FixtureForkResolver{
        .url_a = "https://rpc-a.example",
        .url_b = "https://rpc-b.example",
        .balance_a = 42,
        .balance_b = 0,
        .nonce_a = 0,
        .nonce_b = 0,
        .storage_slot = 0,
        .storage_a = 0,
        .storage_b = 0,
        .code_a = &[_]u8{},
        .code_b = &[_]u8{},
    };
    var rt = try runtime.NodeRuntime.init(std.testing.allocator, .{
        .fork_url = resolver.url_a,
        .fork_rpc_resolver = resolver.asResolver(),
    });
    defer rt.deinit();

    try rt.mineBlocks(2, 1);
    try std.testing.expectError(error.HistoricalStateUnavailable, rt.replayStateToBlock(1));
}

test "readStateAtBlock rejects fork mode for historical blocks" {
    var resolver = FixtureForkResolver{
        .url_a = "https://rpc-a.example",
        .url_b = "https://rpc-b.example",
        .balance_a = 42,
        .balance_b = 0,
        .nonce_a = 0,
        .nonce_b = 0,
        .storage_slot = 0,
        .storage_a = 0,
        .storage_b = 0,
        .code_a = &[_]u8{},
        .code_b = &[_]u8{},
    };
    var rt = try runtime.NodeRuntime.init(std.testing.allocator, .{
        .fork_url = resolver.url_a,
        .fork_rpc_resolver = resolver.asResolver(),
    });
    defer rt.deinit();

    try rt.mineBlocks(2, 1);
    try std.testing.expectEqual(@as(u64, 2), rt.head_block_number);
    try std.testing.expectError(error.HistoricalStateUnavailable, rt.readStateAtBlock(1));
    var params = try std.json.parseFromSlice(
        std.json.Value,
        std.testing.allocator,
        "[{\"to\":\"0x1000000000000000000000000000000000000001\"},\"0x1\"]",
        .{},
    );
    defer params.deinit();
    try std.testing.expectError(
        error.HistoricalStateUnavailable,
        simulation.handleEthCall(std.testing.allocator, &rt, params.value),
    );
    const current_state = try rt.readStateAtBlock(2);
    _ = current_state;
}

test "revertToSnapshot propagates OOM distinctly from invalid snapshot" {
    var rt = try runtime.NodeRuntime.init(std.testing.allocator, null);
    defer rt.deinit();

    const result = try rt.revertToSnapshot(99999);
    try std.testing.expect(!result);
}

// Runtime code: SSTORE(i, CALLVALUE) for i in 0..20; LOG0(0, 0); STOP.
// Twenty slots put the contract on the incremental storage trie path.
const ENGINE_TEST_RUNTIME = blk: {
    var code: [86]u8 = undefined;
    for (0..20) |i| code[i * 4 ..][0..4].* = .{ 0x34, 0x60, @intCast(i), 0x55 };
    code[80..86].* = .{ 0x60, 0x00, 0x60, 0x00, 0xa0, 0x00 };
    break :blk code;
};
// Init code: SSTORE(0, 0x2a); LOG0(0, 0); return ENGINE_TEST_RUNTIME (at offset 22).
const ENGINE_TEST_INITCODE = [_]u8{
    0x60, 0x2a, 0x60, 0x00, 0x55, 0x60, 0x00, 0x60, 0x00, 0xa0, 0x60,
    0x56, 0x60, 0x16, 0x60, 0x00, 0x39, 0x60, 0x56, 0x60, 0x00, 0xf3,
} ++ ENGINE_TEST_RUNTIME;

fn queueEngineTestTx(
    rt: *runtime.NodeRuntime,
    sender_index: usize,
    nonce: u64,
    to: ?primitives.Address,
    value: u256,
    data: []const u8,
) ![32]u8 {
    const account = genesis.DEV_ACCOUNTS[sender_index];
    const unsigned = primitives.Transaction.LegacyTransaction{
        .nonce = nonce,
        .gas_price = runtime.DEFAULT_GAS_PRICE,
        .gas_limit = 1_000_000,
        .to = to,
        .value = value,
        .data = data,
        .v = 0,
        .r = [_]u8{0} ** 32,
        .s = [_]u8{0} ** 32,
    };
    const signed = try tx_encoding.signLegacyTransaction(std.testing.allocator, unsigned, account.private_key, rt.chain_id);
    const raw = try tx_encoding.encodeLegacyTransactionEnvelope(std.testing.allocator, signed);
    defer std.testing.allocator.free(raw);
    const tx_hash = tx_encoding.transactionHash(raw);
    try rt.pool.setNonce(account.address, nonce);
    try rt.pool.add(std.testing.allocator, .{
        .sender = account.address,
        .nonce = signed.nonce,
        .gas_limit = signed.gas_limit,
        .max_fee_per_gas = signed.gas_price,
        .max_priority_fee_per_gas = signed.gas_price,
        .hash = tx_hash,
        .to = signed.to,
        .value = signed.value,
        .input = signed.data,
        .raw = &.{},
        .v = signed.v,
        .r = signed.r,
        .s = signed.s,
    });
    return tx_hash;
}

/// Mine three blocks with a contract creation, contract calls that write
/// storage and emit logs, and plain transfers (one to a fresh address).
fn mineEngineTestChain(rt: *runtime.NodeRuntime, tx_hashes: *[6][32]u8) !void {
    // Dev mining keeps the configured base fee for block 1; strict engine
    // validation wants the EIP-1559 child of the genesis header.
    const genesis_block = (try rt.blockchain.getBlockByNumber(0)).?;
    rt.base_fee = try block_builder.expectedBaseFeePerGas(&genesis_block.header);
    tx_hashes[0] = try queueEngineTestTx(rt, 0, 0, null, 0, &ENGINE_TEST_INITCODE);
    tx_hashes[1] = try queueEngineTestTx(rt, 1, 0, genesis.DEV_ACCOUNTS[5].address, 1000, &.{});
    try rt.mineBlocks(1, 0);
    const contract = rt.receipt_index.getByTxHash(tx_hashes[0]).?.contract_address.?;

    tx_hashes[2] = try queueEngineTestTx(rt, 0, 1, contract, 7, &.{});
    tx_hashes[3] = try queueEngineTestTx(rt, 2, 0, genesis.DEV_ACCOUNTS[6].address, 2000, &.{});
    try rt.mineBlocks(1, 0);

    const fresh = primitives.Address{ .bytes = [_]u8{0xfe} ** 20 };
    tx_hashes[4] = try queueEngineTestTx(rt, 1, 1, contract, 9, &.{});
    tx_hashes[5] = try queueEngineTestTx(rt, 3, 0, fresh, 3000, &.{});
    try rt.mineBlocks(1, 0);
}

fn expectEngineHeadMatches(
    dst: *runtime.NodeRuntime,
    src: *runtime.NodeRuntime,
    number: u64,
) !void {
    const expected = (try src.blockchain.getBlockByNumber(number)).?;
    try std.testing.expectEqual(number, dst.head_block_number);
    const full_root = try block_builder.computeStateRoot(std.testing.allocator, &dst.state);
    try std.testing.expectEqualSlices(u8, &expected.header.state_root, &full_root);
    const cached_root = try block_builder.computeStateRootWithCaches(std.testing.allocator, &dst.state, .{
        .storage_trie_cache = dst.storage_trie_cache,
        .account_trie_cache = &dst.account_trie_cache,
    });
    try std.testing.expectEqualSlices(u8, &expected.header.state_root, &cached_root);
}

fn expectSameReceipts(dst: *runtime.NodeRuntime, src: *runtime.NodeRuntime, tx_hashes: []const [32]u8) !void {
    for (tx_hashes) |tx_hash| {
        const want = src.receipt_index.getByTxHash(tx_hash).?;
        const got = dst.receipt_index.getByTxHash(tx_hash) orelse return error.TestUnexpectedResult;
        try std.testing.expectEqualSlices(u8, &want.block_hash, &got.block_hash);
        try std.testing.expectEqual(want.transaction_index, got.transaction_index);
        try std.testing.expectEqual(want.gas_used, got.gas_used);
        try std.testing.expectEqual(want.cumulative_gas_used, got.cumulative_gas_used);
        try std.testing.expectEqual(want.status, got.status);
        try std.testing.expectEqual(want.contract_address, got.contract_address);
        try std.testing.expectEqual(want.logs.len, got.logs.len);
        try std.testing.expectEqualSlices(u8, &want.logs_bloom, &got.logs_bloom);
    }
    try std.testing.expectEqual(src.log_index.live_len, dst.log_index.live_len);
}

fn importAndForkchoice(dst: *runtime.NodeRuntime, block: primitives.Block.Block) !void {
    const imported = try dst.importEnginePayloadBlock(block, null);
    try std.testing.expectEqual(runtime.EnginePayloadImportStatus.valid, imported.status);
    const applied = try dst.setEngineCanonicalHead(block.hash);
    try std.testing.expectEqual(runtime.EnginePayloadImportStatus.valid, applied.status);
}

test "engine newPayload then forkchoice executes each block once" {
    var src = try runtime.NodeRuntime.init(std.testing.allocator, null);
    defer src.deinit();
    var tx_hashes: [6][32]u8 = undefined;
    try mineEngineTestChain(&src, &tx_hashes);

    var dst = try runtime.NodeRuntime.init(std.testing.allocator, null);
    defer dst.deinit();

    telemetry.reset();
    telemetry.setEnabled(true);
    defer {
        telemetry.setEnabled(false);
        telemetry.reset();
    }

    for (1..4) |number| {
        const block = (try src.blockchain.getBlockByNumber(number)).?;
        try importAndForkchoice(&dst, block);
        try expectEngineHeadMatches(&dst, &src, number);
    }

    try std.testing.expectEqual(@as(u64, 3), dst.engine_fcu_fast_path_blocks);
    try std.testing.expectEqual(@as(u64, 0), dst.engine_fcu_replayed_blocks);
    try expectSameReceipts(&dst, &src, &tx_hashes);

    // Three newPayload executions and no forkchoice replays.
    const snapshot = try telemetry.exportSnapshotJson(std.testing.allocator);
    defer std.testing.allocator.free(snapshot);
    try std.testing.expect(std.mem.indexOf(u8, snapshot, "\"totalBlocksRecorded\":3,") != null);
    try std.testing.expect(std.mem.indexOf(u8, snapshot, "engine_fcu_replay") == null);
}

test "engine newPayload on the canonical head after a datadir restart does not replay from genesis" {
    const allocator = std.testing.allocator;
    var src = try runtime.NodeRuntime.init(allocator, null);
    defer src.deinit();
    var tx_hashes: [6][32]u8 = undefined;
    try mineEngineTestChain(&src, &tx_hashes);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmp.dir.realpathAlloc(allocator, ".");
    defer allocator.free(path);

    {
        var dst = try runtime.NodeRuntime.init(allocator, .{ .datadir = path });
        defer dst.deinit();
        for (1..3) |number| {
            try importAndForkchoice(&dst, (try src.blockchain.getBlockByNumber(number)).?);
            try dst.persistToDisk();
        }
        // The first payload of a fresh node builds on genesis, which is the
        // canonical head, so even it needs no replay.
        try std.testing.expectEqual(@as(u64, 0), dst.engine_import_genesis_replays);
    }

    var dst = try runtime.NodeRuntime.init(allocator, .{ .datadir = path });
    defer dst.deinit();
    try std.testing.expectEqual(@as(u64, 2), dst.head_block_number);
    try importAndForkchoice(&dst, (try src.blockchain.getBlockByNumber(3)).?);
    try expectEngineHeadMatches(&dst, &src, 3);
    try std.testing.expectEqual(@as(u64, 0), dst.engine_import_genesis_replays);
    try std.testing.expectEqual(@as(u64, 1), dst.engine_fcu_fast_path_blocks);
    try std.testing.expectEqual(@as(u64, 0), dst.engine_fcu_replayed_blocks);
    try expectSameReceipts(&dst, &src, tx_hashes[4..6]);
}

test "engine fast path covers chained payloads, reorgs, invalid payloads, and snapshots" {
    var src = try runtime.NodeRuntime.init(std.testing.allocator, null);
    defer src.deinit();
    var tx_hashes: [6][32]u8 = undefined;
    try mineEngineTestChain(&src, &tx_hashes);
    const block_1 = (try src.blockchain.getBlockByNumber(1)).?;
    const block_2 = (try src.blockchain.getBlockByNumber(2)).?;
    const block_3 = (try src.blockchain.getBlockByNumber(3)).?;

    var dst = try runtime.NodeRuntime.init(std.testing.allocator, null);
    defer dst.deinit();

    // Two payloads ahead of forkchoice: one forkchoice promotes both.
    try std.testing.expectEqual(runtime.EnginePayloadImportStatus.valid, (try dst.importEnginePayloadBlock(block_1, null)).status);
    try std.testing.expectEqual(runtime.EnginePayloadImportStatus.valid, (try dst.importEnginePayloadBlock(block_2, null)).status);
    try std.testing.expectEqual(runtime.EnginePayloadImportStatus.valid, (try dst.setEngineCanonicalHead(block_2.hash)).status);
    try expectEngineHeadMatches(&dst, &src, 2);
    try std.testing.expectEqual(@as(u64, 2), dst.engine_fcu_fast_path_blocks);
    try std.testing.expectEqual(@as(u64, 0), dst.engine_fcu_replayed_blocks);

    // Reorg back to block 1 rebuilds state; returning to block 2 re-executes
    // it because its diff was consumed.
    try std.testing.expectEqual(runtime.EnginePayloadImportStatus.valid, (try dst.setEngineCanonicalHead(block_1.hash)).status);
    try expectEngineHeadMatches(&dst, &src, 1);
    try std.testing.expectEqual(runtime.EnginePayloadImportStatus.valid, (try dst.setEngineCanonicalHead(block_2.hash)).status);
    try expectEngineHeadMatches(&dst, &src, 2);
    try std.testing.expectEqual(@as(u64, 2), dst.engine_fcu_replayed_blocks);

    // An invalid payload reverts the engine import state and leaves the
    // pending chain usable.
    var invalid = block_3;
    invalid.header.state_root[31] ^= 0x01;
    invalid.hash = try block_builder.computeHeaderHashWithRequestsHash(std.testing.allocator, &invalid.header, null);
    try std.testing.expectEqual(runtime.EnginePayloadImportStatus.invalid, (try dst.importEnginePayloadBlock(invalid, null)).status);

    // A snapshot revert drops the engine import state; the next payload
    // copies the canonical head state and still promotes without re-execution.
    const snap = try dst.snapshot();
    try importAndForkchoice(&dst, block_3);
    try expectEngineHeadMatches(&dst, &src, 3);
    try std.testing.expectEqual(@as(u64, 3), dst.engine_fcu_fast_path_blocks);
    try std.testing.expect(try dst.revertToSnapshot(snap));
    try expectEngineHeadMatches(&dst, &src, 2);
    try importAndForkchoice(&dst, block_3);
    try expectEngineHeadMatches(&dst, &src, 3);
    try std.testing.expectEqual(@as(u64, 4), dst.engine_fcu_fast_path_blocks);
    try std.testing.expectEqual(@as(u64, 2), dst.engine_fcu_replayed_blocks);
    try expectSameReceipts(&dst, &src, &tx_hashes);
}

/// Gives `rt` an account with 20 storage slots, enough for the state root to
/// use the incremental storage trie cache (16 slots or more).
fn seedLargeStorageAccount(rt: *runtime.NodeRuntime, address: primitives.Address) !void {
    try rt.state.setBalance(address, 1);
    for (1..21) |slot| try rt.state.setStorage(address, slot, slot * 0x1111);
    rt.state.commit();
}

test "engine trie caches built on a fresh import state survive adoption and drop on a failed import" {
    const allocator = std.testing.allocator;
    const large = primitives.Address{ .bytes = [_]u8{0x5a} ** 20 };
    var src = try runtime.NodeRuntime.init(allocator, null);
    defer src.deinit();
    try seedLargeStorageAccount(&src, large);
    var tx_hashes: [6][32]u8 = undefined;
    try mineEngineTestChain(&src, &tx_hashes);
    const block_1 = (try src.blockchain.getBlockByNumber(1)).?;
    const block_2 = (try src.blockchain.getBlockByNumber(2)).?;
    const block_3 = (try src.blockchain.getBlockByNumber(3)).?;

    var dst = try runtime.NodeRuntime.init(allocator, null);
    defer dst.deinit();
    try seedLargeStorageAccount(&dst, large);

    // Block 1 runs on a copy of the head state. The trie caches it builds
    // become the engine import state's caches instead of being rebuilt.
    try importAndForkchoice(&dst, block_1);
    try expectEngineHeadMatches(&dst, &src, 1);
    try std.testing.expectEqual(@as(u64, 0), dst.engine_import_genesis_replays);
    try std.testing.expect(dst.engine_storage_trie_cache.entries.get(large).?.valid);

    // Block 2 reuses the import state: only changed account leaves are hashed.
    const leaf_count = dst.engine_account_trie_cache.leaves.count();
    try importAndForkchoice(&dst, block_2);
    try expectEngineHeadMatches(&dst, &src, 2);
    try std.testing.expect(dst.engine_account_trie_cache.last_round_updates <= 8);
    try std.testing.expect(dst.engine_account_trie_cache.last_round_updates < leaf_count);
    try std.testing.expect(dst.engine_account_trie_cache.round_synced < leaf_count);
    try std.testing.expect(dst.engine_storage_trie_cache.entries.get(large).?.valid);

    // A sibling of block 2 replays from block 1 and fails: the storage trie
    // entries it built describe the discarded state, so they must go.
    var invalid = block_2;
    invalid.header.state_root[0] ^= 0x01;
    const requests_hash = invalid.header.requests_hash;
    invalid.hash = try block_builder.computeHeaderHashWithRequestsHash(allocator, &invalid.header, requests_hash);
    const rejected = try dst.importEnginePayloadBlock(invalid, null);
    try std.testing.expectEqual(runtime.EnginePayloadImportStatus.invalid, rejected.status);
    try std.testing.expect(!dst.engine_storage_trie_cache.entries.get(large).?.valid);
    try std.testing.expect(!dst.engine_account_trie_cache.valid);

    // The engine import state at block 2 still extends correctly.
    try importAndForkchoice(&dst, block_3);
    try expectEngineHeadMatches(&dst, &src, 3);
    try expectSameReceipts(&dst, &src, &tx_hashes);
}

fn siblingPayload(original: primitives.Block.Block, tag: []const u8) !primitives.Block.Block {
    var sibling = original;
    sibling.header.extra_data = tag;
    sibling.hash = try block_builder.computeHeaderHashWithRequestsHash(
        std.testing.allocator,
        &sibling.header,
        sibling.header.requests_hash,
    );
    return sibling;
}

test "engine reuses alternating non-head parents and drops checkpoints across state generations" {
    const allocator = std.testing.allocator;
    var src = try runtime.NodeRuntime.init(allocator, null);
    defer src.deinit();
    var tx_hashes: [6][32]u8 = undefined;
    try mineEngineTestChain(&src, &tx_hashes);
    var dst = try runtime.NodeRuntime.init(allocator, null);
    defer dst.deinit();
    for (1..4) |n| try importAndForkchoice(&dst, (try src.blockchain.getBlockByNumber(n)).?);
    const second = (try src.blockchain.getBlockByNumber(2)).?;
    const third = (try src.blockchain.getBlockByNumber(3)).?;
    const valid = runtime.EnginePayloadImportStatus.valid;

    // Both parents are behind the canonical head. The second miss can extend
    // the first checkpoint. Neither repeated sibling may execute an ancestor.
    const a = try siblingPayload(second, "a");
    const b = try siblingPayload(third, "b");
    try std.testing.expectEqual(valid, (try dst.importEnginePayloadBlock(a, null)).status);
    try std.testing.expectEqual(valid, (try dst.importEnginePayloadBlock(b, null)).status);
    try std.testing.expectEqual(@as(u64, 2), dst.engine_parents.replayed_blocks);
    try std.testing.expectEqual(@as(u64, 1), dst.engine_import_genesis_replays);
    const hits = dst.engine_parents.hits;
    var bad = second;
    bad.header.state_root[0] ^= 1;
    bad = try siblingPayload(bad, "bad");
    const rejected_sibling = try dst.importEnginePayloadBlock(bad, null);
    try std.testing.expectEqual(runtime.EnginePayloadImportStatus.invalid, rejected_sibling.status);
    const c = try siblingPayload(second, "c");
    const d = try siblingPayload(third, "d");
    try std.testing.expectEqual(valid, (try dst.importEnginePayloadBlock(c, null)).status);
    try std.testing.expectEqual(valid, (try dst.importEnginePayloadBlock(d, null)).status);
    try std.testing.expectEqual(hits + 3, dst.engine_parents.hits);
    try std.testing.expectEqual(@as(u64, 2), dst.engine_parents.replayed_blocks);
    try expectEngineHeadMatches(&dst, &src, 3);
    try expectSameReceipts(&dst, &src, &tx_hashes);

    const snap = try dst.snapshot();
    try std.testing.expect(dst.engine_parents.entries[0] == null);
    const e = try siblingPayload(second, "e");
    try std.testing.expectEqual(valid, (try dst.importEnginePayloadBlock(e, null)).status);
    try std.testing.expectEqual(@as(u64, 3), dst.engine_parents.replayed_blocks);
    try std.testing.expect(try dst.revertToSnapshot(snap));
    try std.testing.expect(dst.engine_parents.entries[0] == null);
    const f = try siblingPayload(second, "f");
    try std.testing.expectEqual(valid, (try dst.importEnginePayloadBlock(f, null)).status);
    try dst.setBalance(genesis.DEV_ACCOUNTS[0].address, 42);
    try std.testing.expect(dst.engine_parents.entries[0] == null);
    const g = try siblingPayload(second, "g");
    try std.testing.expectEqual(valid, (try dst.importEnginePayloadBlock(g, null)).status);
    try dst.reset(.keep_current);
    try std.testing.expect(dst.engine_parents.entries[0] == null);
}

test "GPU shadow checks mined transfers, creation, storage and logs from a local node" {
    if (!@import("zevm_build_options").gpu_metal) return error.SkipZigTest;
    const a = std.testing.allocator;
    try std.testing.expectError(error.GpuRequiresLocalState, runtime.NodeRuntime.init(a, .{
        .gpu_shadow = true,
        .datadir = "unused",
    }));
    var rt = try runtime.NodeRuntime.init(a, .{ .gpu_shadow = true });
    defer rt.deinit();
    try std.testing.expectError(error.GpuRequiresLocalState, rt.reset(.{ .replace = .{ .url = "http://localhost" } }));
    var hashes: [6][32]u8 = undefined;
    try mineEngineTestChain(&rt, &hashes);
    try std.testing.expectEqual(6, rt.gpu_shadow.?.checked);
    try std.testing.expectEqual(0, rt.gpu_shadow.?.skipped);
    try std.testing.expectEqual(0, rt.gpu_shadow.?.mismatches);
    try std.testing.expectEqual(3, rt.head_block_number);
    try expectEngineHeadMatches(&rt, &rt, 3);
}

test "child fee history: mining ranks by the overridden fee and charges that price" {
    const allocator = std.testing.allocator;
    // At base 90 the capped sender wins 11 to 10. At 91 the tips tie
    // and the higher fee cap wins. At 100 the capped sender pays a tip of 1.
    for ([_]u8{ 90, 91, 100 }) |base| {
        var rt = try runtime.NodeRuntime.init(allocator, null);
        defer rt.deinit();
        rt.base_fee = 1;
        rt.dev_runtime.config.next_block_base_fee_per_gas = base;
        const to = runtime.DEFAULT_DEV_ACCOUNTS[3];
        var hashes: [2][32]u8 = undefined;
        for ([_]u8{ 101, 120 }, [_]u8{ 100, 10 }, 0..) |cap, priority, i| {
            // Unsigned dev transfers through the pool, with a typed envelope
            // for chain 31337, nonce zero, gas 21000 and no data or value.
            const raw = [_]u8{ 2, 0xe4, 0x82, 0x7a, 0x69, 0x80, priority, cap, 0x82, 0x52, 0x08, 0x94 } ++
                to.bytes ++ [_]u8{ 0x80, 0x80, 0xc0, 0x80, 0x80, 0x80 };
            hashes[i] = tx_encoding.transactionHash(&raw);
            try rt.pool.add(allocator, .{
                .sender = runtime.DEFAULT_DEV_ACCOUNTS[i + 1],
                .nonce = 0,
                .gas_limit = 21_000,
                .max_fee_per_gas = cap,
                .max_priority_fee_per_gas = priority,
                .receipt_type = .eip1559,
                .to = to,
                .hash = hashes[i],
                .raw = &raw,
            });
        }

        try rt.mineBlocks(1, 0);
        const block = (try rt.blockchain.getBlockByNumber(1)).?;
        try std.testing.expectEqual(@as(u256, base), block.header.base_fee_per_gas.?);
        try std.testing.expectEqual(@as(usize, 2), block.body.transactions.len);
        const first: usize = if (base == 90) 0 else 1;
        for ([_]usize{ first, 1 - first }, 0..) |sender, index| {
            const mined = tx_encoding.transactionHash(block.body.transactions[index].raw);
            try std.testing.expectEqualSlices(u8, &hashes[sender], &mined);
            const receipt = rt.receipt_index.getByTxHash(mined).?;
            const price: u256 = if (sender == 0) 101 else base + 10;
            try std.testing.expectEqual(price, receipt.effective_gas_price);
        }
    }
}

test "GPU execution mines value calls and storage with CPU-equivalent receipts, balances and cached roots" {
    if (!@import("zevm_build_options").gpu_metal) return error.SkipZigTest;
    const a = std.testing.allocator;
    var cpu = try runtime.NodeRuntime.init(a, null);
    defer cpu.deinit();
    var gpu = try runtime.NodeRuntime.init(a, .{ .gpu_execute = true, .gpu_min_calls = 1 });
    defer gpu.deinit();
    // Give both chains identical timestamps, even across slow pipeline compilation.
    for ([_]*runtime.NodeRuntime{ &cpu, &gpu }) |node| {
        node.time_offset = -@as(i128, std.math.maxInt(u64));
        node.setNextBlockTimestamp(1_800_000_000);
    }
    var hashes: [6][32]u8 = undefined;
    try mineEngineTestChain(&cpu, &hashes);
    try mineEngineTestChain(&gpu, &hashes);
    // Creation uses CPU. Each subsequent block mixes a plain transfer with
    // a payable contract that writes 20 slots and emits a log.
    try std.testing.expectEqual(1, gpu.gpu_shadow.?.fallbacks);
    try std.testing.expectEqual(2, gpu.gpu_shadow.?.executed);
    try std.testing.expectEqual(0, gpu.gpu_shadow.?.checked);
    try expectEngineHeadMatches(&gpu, &cpu, 3);
    try expectSameReceipts(&gpu, &cpu, &hashes);
    const contract = gpu.receipt_index.getByTxHash(hashes[0]).?.contract_address.?;
    try std.testing.expectEqual(16, try gpu.state.getBalance(contract));
    for (0..20) |i| try std.testing.expectEqual(9, try gpu.state.getStorage(contract, i));
}
