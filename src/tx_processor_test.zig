const std = @import("std");
const byte_input = @import("fuzz/byte_input.zig");
const primitives = @import("primitives");
const state_manager = @import("state-manager");
const guillotine_mini = @import("guillotine_mini");
const tx_processor = @import("tx_processor.zig");
const host_adapter = @import("host_adapter.zig");
const hardfork_schedule = @import("hardfork_schedule.zig");
const tx_encoding = @import("transaction_encoding.zig");
const evm_backend = @import("evm_backend.zig");
const crypto = @import("crypto");
const console_log = @import("console_log.zig");
const blob_fee = @import("blob_fee.zig");

fn makeLegacyTx(params: struct {
    to: ?primitives.Address,
    value: u256,
    data: []const u8,
    gas_limit: u64,
    gas_price: u256,
    nonce: u64,
}) primitives.Transaction.LegacyTransaction {
    return .{
        .nonce = params.nonce,
        .gas_price = params.gas_price,
        .gas_limit = params.gas_limit,
        .to = params.to,
        .value = params.value,
        .data = params.data,
        .v = 0,
        .r = @as([32]u8, @splat(0)),
        .s = @as([32]u8, @splat(0)),
    };
}

fn defaultBlockContext() guillotine_mini.BlockContext {
    return .{
        .chain_id = 1,
        .block_number = 19_426_587,
        .block_timestamp = 1_710_338_135,
        .block_difficulty = 0,
        .block_prevrandao = 0,
        .block_coinbase = primitives.Address{ .bytes = [_]u8{0xCB} ++ @as([19]u8, @splat(0)) },
        .block_gas_limit = 30_000_000,
        .block_base_fee = 0,
        .blob_base_fee = 0,
    };
}

fn balanceProbeBytecode(address: primitives.Address) [23]u8 {
    var code: [23]u8 = undefined;
    code[0] = 0x73; // PUSH20
    @memcpy(code[1..21], &address.bytes);
    code[21] = 0x31; // BALANCE
    code[22] = 0x00; // STOP
    return code;
}

test "contract creation intrinsic gas changes at Homestead" {
    try std.testing.expectEqual(@as(u64, 21_000), tx_processor.intrinsicGasForFork(&.{}, true, .FRONTIER));
    try std.testing.expectEqual(@as(u64, 53_000), tx_processor.intrinsicGasForFork(&.{}, true, .HOMESTEAD));
}

test "intrinsic gas calculation" {
    try std.testing.expectEqual(@as(u64, 21_000), tx_processor.intrinsicGas(&[_]u8{}, false));
    try std.testing.expectEqual(@as(u64, 21_000 + 32_000), tx_processor.intrinsicGas(&[_]u8{}, true));
    try std.testing.expectEqual(@as(u64, 21_000 + 16 + 4 + 16), tx_processor.intrinsicGas(&[_]u8{ 0x01, 0x00, 0x02 }, false));
    try std.testing.expectEqual(@as(u64, 21_000 + 32_000 + 8 + 16 * 100), tx_processor.intrinsicGasForFork(&(@as([100]u8, @splat(0x01))), true, .CANCUN));
    try std.testing.expectEqual(@as(u64, 21_000 + 32_000 + 16 * 100), tx_processor.intrinsicGasForFork(&(@as([100]u8, @splat(0x01))), true, .LONDON));
}

test "contract creation intrinsic gas follows the Homestead boundary" {
    try std.testing.expectEqual(@as(u64, 21_068), tx_processor.intrinsicGasForFork(&.{0x01}, true, .FRONTIER));
    try std.testing.expectEqual(@as(u64, 53_068), tx_processor.intrinsicGasForFork(&.{0x01}, true, .HOMESTEAD));
}

test "EIP-3860 rejects oversized creation transactions from Shanghai" {
    const max_size = primitives.GasConstants.MaxInitcodeSize;
    const data = @as([(max_size + 1)]u8, @splat(0));
    const sender = primitives.Address.fromU256(0x100);
    const recipient = primitives.Address.fromU256(0x200);
    const cases = [_]struct { fork: guillotine_mini.Hardfork, len: usize, to: ?primitives.Address, valid: bool }{
        .{ .fork = .BERLIN, .len = data.len, .to = null, .valid = true },
        .{ .fork = .SHANGHAI, .len = max_size, .to = null, .valid = true },
        .{ .fork = .SHANGHAI, .len = data.len, .to = null, .valid = false },
        .{ .fork = .SHANGHAI, .len = data.len, .to = recipient, .valid = true },
    };
    for (cases) |case| {
        var sm = try state_manager.StateManager.init(std.testing.allocator, null);
        defer sm.deinit();
        var adapter = host_adapter.HostAdapter{ .state = &sm };
        try sm.setBalance(sender, 1_000_000);
        const result = tx_processor.processTransactionWithOptions(
            std.testing.allocator,
            &sm,
            adapter.hostInterface(),
            sender,
            makeLegacyTx(.{ .to = case.to, .value = 0, .data = data[0..case.len], .gas_limit = 500_000, .gas_price = 1, .nonce = 0 }),
            defaultBlockContext(),
            .{ .hardfork_override = case.fork },
        );
        if (result) |value| {
            var receipt = value;
            defer receipt.deinit(std.testing.allocator);
            try std.testing.expect(case.valid and receipt.status.?.success);
        } else |err| {
            if (case.valid) return err;
            try std.testing.expectEqual(@as(anyerror, error.InitcodeTooLarge), err);
            try std.testing.expectEqual(@as(u64, 0), try sm.getNonce(sender));
            try std.testing.expectEqual(@as(u256, 1_000_000), try sm.getBalance(sender));
        }
    }
}

test "CALL pays for a new account only when the account is absent" {
    const sender = primitives.Address.fromU256(0x100);
    const contract = primitives.Address.fromU256(0x300);
    const target = primitives.Address.fromU256(0x400);
    // CALL(50000, 0x400, 0, 0, 0, 0, 0); STOP
    const code = [_]u8{ 0x60, 0, 0x60, 0, 0x60, 0, 0x60, 0, 0x60, 0, 0x61, 0x04, 0x00, 0x61, 0xc3, 0x50, 0xf1, 0x00 };
    const cases = [_]struct { fork: guillotine_mini.Hardfork, extra: u64 }{
        .{ .fork = .FRONTIER, .extra = 25_000 },
        .{ .fork = .HOMESTEAD, .extra = 25_000 },
        .{ .fork = .TANGERINE_WHISTLE, .extra = 25_000 },
        // EIP-161 charges only when the call also transfers value.
        .{ .fork = .SPURIOUS_DRAGON, .extra = 0 },
        .{ .fork = .BYZANTIUM, .extra = 0 },
    };
    for (cases) |case| {
        var used: [2]u64 = undefined;
        for ([_]bool{ false, true }, &used) |target_exists, *gas| {
            var sm = try state_manager.StateManager.init(std.testing.allocator, null);
            defer sm.deinit();
            var adapter = host_adapter.HostAdapter{ .state = &sm };
            try sm.setBalance(sender, 1_000_000);
            try sm.setCode(contract, &code);
            if (target_exists) try sm.setBalance(target, 0);
            var receipt = try tx_processor.processTransactionWithOptions(
                std.testing.allocator,
                &sm,
                adapter.hostInterface(),
                sender,
                makeLegacyTx(.{ .to = contract, .value = 0, .data = &.{}, .gas_limit = 200_000, .gas_price = 1, .nonce = 0 }),
                defaultBlockContext(),
                .{ .hardfork_override = case.fork },
            );
            defer receipt.deinit(std.testing.allocator);
            gas.* = @intCast(receipt.gas_used);
        }
        try std.testing.expectEqual(case.extra, used[0] - used[1]);
    }
}

test "resolveHardfork follows block number and timestamp schedule" {
    var ctx = defaultBlockContext();

    ctx.block_number = 0;
    ctx.block_timestamp = 0;
    try std.testing.expectEqual(guillotine_mini.Hardfork.FRONTIER, tx_processor.resolveHardfork(ctx));

    ctx.block_number = 12_965_000;
    ctx.block_timestamp = 0;
    try std.testing.expectEqual(guillotine_mini.Hardfork.LONDON, tx_processor.resolveHardfork(ctx));

    ctx.block_number = 15_537_394;
    ctx.block_timestamp = 1_681_338_455;
    try std.testing.expectEqual(guillotine_mini.Hardfork.SHANGHAI, tx_processor.resolveHardfork(ctx));

    ctx.block_timestamp = 1_710_338_135;
    try std.testing.expectEqual(guillotine_mini.Hardfork.CANCUN, tx_processor.resolveHardfork(ctx));

    ctx.block_timestamp = 1_746_612_311;
    try std.testing.expectEqual(guillotine_mini.Hardfork.PRAGUE, tx_processor.resolveHardfork(ctx));

    ctx.block_number = 0;
    ctx.block_timestamp = 0;
    const dev_config = hardfork_schedule.ChainConfig{
        .homestead_block = 0,
        .dao_block = 0,
        .tangerine_whistle_block = 0,
        .spurious_dragon_block = 0,
        .byzantium_block = 0,
        .petersburg_block = 0,
        .istanbul_block = 0,
        .muir_glacier_block = 0,
        .berlin_block = 0,
        .london_block = 0,
        .arrow_glacier_block = 0,
        .gray_glacier_block = 0,
        .merge_block = 0,
        .shanghai_timestamp = 0,
        .cancun_timestamp = 0,
        .prague_timestamp = std.math.maxInt(u64),
        .osaka_timestamp = std.math.maxInt(u64),
    };
    try std.testing.expectEqual(guillotine_mini.Hardfork.CANCUN, tx_processor.resolveHardforkWithConfig(dev_config, ctx));
}

test "processTransaction uses block-context hardfork for intrinsic gas" {
    var sm = try state_manager.StateManager.init(std.testing.allocator, null);
    defer sm.deinit();

    var adapter = host_adapter.HostAdapter{ .state = &sm };
    const sender = primitives.Address{ .bytes = [_]u8{0x01} ++ @as([19]u8, @splat(0)) };
    const recipient = primitives.Address{ .bytes = [_]u8{0x02} ++ @as([19]u8, @splat(0)) };

    try sm.setBalance(sender, 1_000_000_000_000);
    try sm.setNonce(sender, 0);

    var frontier_ctx = defaultBlockContext();
    frontier_ctx.block_number = 0;
    frontier_ctx.block_timestamp = 0;

    const result = tx_processor.processTransaction(
        std.testing.allocator,
        &sm,
        adapter.hostInterface(),
        sender,
        makeLegacyTx(.{
            .to = recipient,
            .value = 0,
            .data = &[_]u8{0x01},
            .gas_limit = 21_016,
            .gas_price = 0,
            .nonce = 0,
        }),
        frontier_ctx,
    );

    try std.testing.expectError(tx_processor.TxError.IntrinsicGasExceedsLimit, result);
    try std.testing.expectEqual(@as(u64, 0), try sm.getNonce(sender));
}

test "process simple ETH transfer" {
    var sm = try state_manager.StateManager.init(std.testing.allocator, null);
    defer sm.deinit();

    var adapter = host_adapter.HostAdapter{ .state = &sm };
    const host = adapter.hostInterface();

    const sender = primitives.Address{ .bytes = [_]u8{0x01} ++ @as([19]u8, @splat(0)) };
    const recipient = primitives.Address{ .bytes = [_]u8{0x02} ++ @as([19]u8, @splat(0)) };

    try sm.setBalance(sender, 1_000_000_000_000);
    try sm.setNonce(sender, 0);

    var receipt = try tx_processor.processTransaction(
        std.testing.allocator,
        &sm,
        host,
        sender,
        makeLegacyTx(.{
            .to = recipient,
            .value = 1000,
            .data = &[_]u8{},
            .gas_limit = 21_000,
            .gas_price = 1,
            .nonce = 0,
        }),
        defaultBlockContext(),
    );
    defer receipt.deinit(std.testing.allocator);

    try std.testing.expect(receipt.status.?.success);
    try std.testing.expectEqual(@as(u256, 21_000), receipt.gas_used);
    try std.testing.expectEqual(@as(u64, 1), try sm.getNonce(sender));

    // Verify value transferred
    const recipient_bal = try sm.getBalance(recipient);
    try std.testing.expectEqual(@as(u256, 1000), recipient_bal);
}

test "processTransaction receipt hash uses canonical signed legacy envelope" {
    var sm = try state_manager.StateManager.init(std.testing.allocator, null);
    defer sm.deinit();

    var adapter = host_adapter.HostAdapter{ .state = &sm };
    const host = adapter.hostInterface();

    const sender = primitives.Address{ .bytes = [_]u8{0x01} ++ @as([19]u8, @splat(0)) };
    const recipient = primitives.Address{ .bytes = [_]u8{0x02} ++ @as([19]u8, @splat(0)) };
    var r = @as([32]u8, @splat(0));
    var s = @as([32]u8, @splat(0));
    r[31] = 0x01;
    s[31] = 0x80;

    try sm.setBalance(sender, 1_000_000_000_000);
    try sm.setNonce(sender, 0);

    var tx = makeLegacyTx(.{
        .to = recipient,
        .value = 0,
        .data = &[_]u8{},
        .gas_limit = 21_000,
        .gas_price = 1,
        .nonce = 0,
    });
    tx.v = 37;
    tx.r = r;
    tx.s = s;

    const canonical = try tx_encoding.encodeLegacyTransactionEnvelope(std.testing.allocator, tx);
    defer std.testing.allocator.free(canonical);
    const expected_hash = tx_encoding.transactionHash(canonical);

    var receipt = try tx_processor.processTransaction(
        std.testing.allocator,
        &sm,
        host,
        sender,
        tx,
        defaultBlockContext(),
    );
    defer receipt.deinit(std.testing.allocator);

    try std.testing.expectEqualSlices(u8, &expected_hash, &receipt.transaction_hash);
}

test "precompile call executes even with empty input" {
    var sm = try state_manager.StateManager.init(std.testing.allocator, null);
    defer sm.deinit();

    var adapter = host_adapter.HostAdapter{ .state = &sm };
    const host = adapter.hostInterface();

    const sender = primitives.Address{ .bytes = [_]u8{0x01} ++ @as([19]u8, @splat(0)) };
    const precompile = primitives.Address.fromU256(4);

    try sm.setBalance(sender, 1_000_000);
    try sm.setNonce(sender, 0);

    var receipt = try tx_processor.processTransaction(
        std.testing.allocator,
        &sm,
        host,
        sender,
        makeLegacyTx(.{
            .to = precompile,
            .value = 0,
            .data = &[_]u8{},
            .gas_limit = 25_000,
            .gas_price = 1,
            .nonce = 0,
        }),
        defaultBlockContext(),
    );
    defer receipt.deinit(std.testing.allocator);

    try std.testing.expect(receipt.status.?.success);
    try std.testing.expect(receipt.gas_used > @as(u256, 21_000));
}

test "processTransaction aborts when EVM host read records an error" {
    var fork_backend = try state_manager.ForkBackend.init(std.testing.allocator, "latest", .{});
    defer fork_backend.deinit();

    var sm = try state_manager.StateManager.init(std.testing.allocator, &fork_backend);
    defer sm.deinit();

    var adapter = host_adapter.HostAdapter{ .state = &sm };

    const sender = primitives.Address{ .bytes = [_]u8{0x01} ++ @as([19]u8, @splat(0)) };
    const contract = primitives.Address{ .bytes = [_]u8{0x02} ++ @as([19]u8, @splat(0)) };
    const remote = primitives.Address{ .bytes = [_]u8{0x99} ++ @as([19]u8, @splat(0)) };
    const code = balanceProbeBytecode(remote);

    try sm.initAccount(sender, 0);
    try sm.setCode(sender, &[_]u8{});
    try sm.setCode(contract, &code);

    const result = tx_processor.processTransaction(
        std.testing.allocator,
        &sm,
        adapter.hostInterface(),
        sender,
        makeLegacyTx(.{
            .to = contract,
            .value = 0,
            .data = &[_]u8{},
            .gas_limit = 100_000,
            .gas_price = 0,
            .nonce = 0,
        }),
        defaultBlockContext(),
    );

    try std.testing.expectError(tx_processor.TxError.StateError, result);
    try std.testing.expectEqual(@as(?host_adapter.HostAdapter.HostError, null), adapter.getHostError());
    try std.testing.expectEqual(@as(u64, 0), try sm.getNonce(sender));
}

test "reject wrong nonce" {
    var sm = try state_manager.StateManager.init(std.testing.allocator, null);
    defer sm.deinit();

    var adapter = host_adapter.HostAdapter{ .state = &sm };

    try sm.setBalance(primitives.Address{ .bytes = [_]u8{0x01} ++ @as([19]u8, @splat(0)) }, 1_000_000_000_000);
    try sm.setNonce(primitives.Address{ .bytes = [_]u8{0x01} ++ @as([19]u8, @splat(0)) }, 5);

    const result = tx_processor.processTransaction(
        std.testing.allocator,
        &sm,
        adapter.hostInterface(),
        primitives.Address{ .bytes = [_]u8{0x01} ++ @as([19]u8, @splat(0)) },
        makeLegacyTx(.{
            .to = primitives.Address{ .bytes = [_]u8{0x02} ++ @as([19]u8, @splat(0)) },
            .value = 0,
            .data = &[_]u8{},
            .gas_limit = 21_000,
            .gas_price = 1,
            .nonce = 0,
        }),
        defaultBlockContext(),
    );

    try std.testing.expectError(tx_processor.TxError.NonceMismatch, result);
}

test "reject transaction from sender with code" {
    var sm = try state_manager.StateManager.init(std.testing.allocator, null);
    defer sm.deinit();

    var adapter = host_adapter.HostAdapter{ .state = &sm };
    const sender = primitives.Address{ .bytes = [_]u8{0x01} ++ @as([19]u8, @splat(0)) };

    try sm.setBalance(sender, 1_000_000_000_000);
    try sm.setNonce(sender, 0);
    try sm.setCode(sender, &[_]u8{0x00});

    const result = tx_processor.processTransaction(
        std.testing.allocator,
        &sm,
        adapter.hostInterface(),
        sender,
        makeLegacyTx(.{
            .to = primitives.Address{ .bytes = [_]u8{0x02} ++ @as([19]u8, @splat(0)) },
            .value = 0,
            .data = &[_]u8{},
            .gas_limit = 21_000,
            .gas_price = 1,
            .nonce = 0,
        }),
        defaultBlockContext(),
    );

    try std.testing.expectError(tx_processor.TxError.SenderNotEOA, result);
    try std.testing.expectEqual(@as(u64, 0), try sm.getNonce(sender));
}

test "reject typed transactions before activation fork" {
    var sm = try state_manager.StateManager.init(std.testing.allocator, null);
    defer sm.deinit();

    var adapter = host_adapter.HostAdapter{ .state = &sm };
    const sender = primitives.Address{ .bytes = [_]u8{0x01} ++ @as([19]u8, @splat(0)) };
    const recipient = primitives.Address{ .bytes = [_]u8{0x02} ++ @as([19]u8, @splat(0)) };

    try sm.setBalance(sender, 1_000_000_000_000);
    try sm.setNonce(sender, 0);

    const access_list_result = tx_processor.processTransactionWithOptions(
        std.testing.allocator,
        &sm,
        adapter.hostInterface(),
        sender,
        makeLegacyTx(.{
            .to = recipient,
            .value = 0,
            .data = &[_]u8{},
            .gas_limit = 21_000,
            .gas_price = 1,
            .nonce = 0,
        }),
        defaultBlockContext(),
        .{ .receipt_type = .eip2930, .hardfork_override = .ISTANBUL },
    );
    try std.testing.expectError(tx_processor.TxError.UnsupportedTransactionType, access_list_result);
    try std.testing.expectEqual(@as(u64, 0), try sm.getNonce(sender));

    const dynamic_fee_result = tx_processor.processTransactionWithOptions(
        std.testing.allocator,
        &sm,
        adapter.hostInterface(),
        sender,
        makeLegacyTx(.{
            .to = recipient,
            .value = 0,
            .data = &[_]u8{},
            .gas_limit = 21_000,
            .gas_price = 1,
            .nonce = 0,
        }),
        defaultBlockContext(),
        .{ .receipt_type = .eip1559, .hardfork_override = .BERLIN },
    );
    try std.testing.expectError(tx_processor.TxError.UnsupportedTransactionType, dynamic_fee_result);
    try std.testing.expectEqual(@as(u64, 0), try sm.getNonce(sender));
}

test "reject invalid dynamic fee caps" {
    var sm = try state_manager.StateManager.init(std.testing.allocator, null);
    defer sm.deinit();

    var adapter = host_adapter.HostAdapter{ .state = &sm };
    const sender = primitives.Address{ .bytes = [_]u8{0x01} ++ @as([19]u8, @splat(0)) };
    const recipient = primitives.Address{ .bytes = [_]u8{0x02} ++ @as([19]u8, @splat(0)) };
    var block_ctx = defaultBlockContext();
    block_ctx.block_base_fee = 100;

    try sm.setBalance(sender, 1_000_000_000_000);
    try sm.setNonce(sender, 0);

    const low_fee_cap = tx_processor.processTransactionWithOptions(
        std.testing.allocator,
        &sm,
        adapter.hostInterface(),
        sender,
        makeLegacyTx(.{
            .to = recipient,
            .value = 0,
            .data = &[_]u8{},
            .gas_limit = 21_000,
            .gas_price = 99,
            .nonce = 0,
        }),
        block_ctx,
        .{ .receipt_type = .eip1559, .max_fee_per_gas = 99, .max_priority_fee_per_gas = 1, .hardfork_override = .LONDON },
    );
    try std.testing.expectError(tx_processor.TxError.GasPriceBelowBaseFee, low_fee_cap);
    try std.testing.expectEqual(@as(u64, 0), try sm.getNonce(sender));

    const excessive_tip = tx_processor.processTransactionWithOptions(
        std.testing.allocator,
        &sm,
        adapter.hostInterface(),
        sender,
        makeLegacyTx(.{
            .to = recipient,
            .value = 0,
            .data = &[_]u8{},
            .gas_limit = 21_000,
            .gas_price = 100,
            .nonce = 0,
        }),
        block_ctx,
        .{ .receipt_type = .eip1559, .max_fee_per_gas = 100, .max_priority_fee_per_gas = 101, .hardfork_override = .LONDON },
    );
    try std.testing.expectError(tx_processor.TxError.TipExceedsFeeCap, excessive_tip);
    try std.testing.expectEqual(@as(u64, 0), try sm.getNonce(sender));

    try sm.setBalance(sender, 50_000_020);
    const insufficient_fee_cap_balance = tx_processor.processTransactionWithOptions(
        std.testing.allocator,
        &sm,
        adapter.hostInterface(),
        sender,
        makeLegacyTx(.{
            .to = recipient,
            .value = 48_000_020,
            .data = &[_]u8{0},
            .gas_limit = 50_000,
            .gas_price = 40,
            .nonce = 0,
        }),
        block_ctx,
        .{ .receipt_type = .eip1559, .max_fee_per_gas = 1000, .max_priority_fee_per_gas = 20, .hardfork_override = .LONDON },
    );
    try std.testing.expectError(tx_processor.TxError.InsufficientBalance, insufficient_fee_cap_balance);
    try std.testing.expectEqual(@as(u64, 0), try sm.getNonce(sender));
}

test "dynamic fee transaction exposes effective gas precharge during execution" {
    var sm = try state_manager.StateManager.init(std.testing.allocator, null);
    defer sm.deinit();

    var adapter = host_adapter.HostAdapter{ .state = &sm };
    const sender = primitives.Address{ .bytes = [_]u8{0x01} ++ @as([19]u8, @splat(0)) };
    const contract = primitives.Address{ .bytes = [_]u8{0x02} ++ @as([19]u8, @splat(0)) };
    const sender_balance: u256 = 1_000_000_000_000_000_000;
    const gas_limit: u64 = 60_000;
    const base_fee: u256 = 11;
    const priority_fee: u256 = 100;
    const max_fee: u256 = 1000;
    const effective_gas_price = base_fee + priority_fee;

    var block_ctx = defaultBlockContext();
    block_ctx.block_base_fee = base_fee;

    try sm.setBalance(sender, sender_balance);
    try sm.setNonce(sender, 0);
    try sm.setCode(contract, &.{ 0x33, 0x31, 0x60, 0x00, 0x55, 0x00 });

    var receipt = try tx_processor.processTransactionWithOptions(
        std.testing.allocator,
        &sm,
        adapter.hostInterface(),
        sender,
        makeLegacyTx(.{
            .to = contract,
            .value = 0,
            .data = &.{},
            .gas_limit = gas_limit,
            .gas_price = max_fee,
            .nonce = 0,
        }),
        block_ctx,
        .{
            .receipt_type = .eip1559,
            .max_fee_per_gas = max_fee,
            .max_priority_fee_per_gas = priority_fee,
            .hardfork_override = .LONDON,
        },
    );
    defer receipt.deinit(std.testing.allocator);

    try std.testing.expect(receipt.status.?.success);
    try std.testing.expectEqual(effective_gas_price, receipt.effective_gas_price);
    try std.testing.expectEqual(
        sender_balance - gas_limit * effective_gas_price,
        try sm.getStorage(contract, 0),
    );
}

test "reject transaction gas limit above block gas limit" {
    var sm = try state_manager.StateManager.init(std.testing.allocator, null);
    defer sm.deinit();

    var adapter = host_adapter.HostAdapter{ .state = &sm };
    const sender = primitives.Address{ .bytes = [_]u8{0x01} ++ @as([19]u8, @splat(0)) };
    const recipient = primitives.Address{ .bytes = [_]u8{0x02} ++ @as([19]u8, @splat(0)) };
    var block_ctx = defaultBlockContext();
    block_ctx.block_gas_limit = 20_999;

    try sm.setBalance(sender, 1_000_000_000_000);
    try sm.setNonce(sender, 0);

    const result = tx_processor.processTransaction(
        std.testing.allocator,
        &sm,
        adapter.hostInterface(),
        sender,
        makeLegacyTx(.{
            .to = recipient,
            .value = 0,
            .data = &[_]u8{},
            .gas_limit = 21_000,
            .gas_price = 1,
            .nonce = 0,
        }),
        block_ctx,
    );
    try std.testing.expectError(tx_processor.TxError.BlockGasLimitExceeded, result);
    try std.testing.expectEqual(@as(u64, 0), try sm.getNonce(sender));
}

test "reject insufficient balance" {
    var sm = try state_manager.StateManager.init(std.testing.allocator, null);
    defer sm.deinit();

    var adapter = host_adapter.HostAdapter{ .state = &sm };

    try sm.setBalance(primitives.Address{ .bytes = [_]u8{0x01} ++ @as([19]u8, @splat(0)) }, 100);
    try sm.setNonce(primitives.Address{ .bytes = [_]u8{0x01} ++ @as([19]u8, @splat(0)) }, 0);

    const result = tx_processor.processTransaction(
        std.testing.allocator,
        &sm,
        adapter.hostInterface(),
        primitives.Address{ .bytes = [_]u8{0x01} ++ @as([19]u8, @splat(0)) },
        makeLegacyTx(.{
            .to = primitives.Address{ .bytes = [_]u8{0x02} ++ @as([19]u8, @splat(0)) },
            .value = 0,
            .data = &[_]u8{},
            .gas_limit = 21_000,
            .gas_price = 1,
            .nonce = 0,
        }),
        defaultBlockContext(),
    );

    try std.testing.expectError(tx_processor.TxError.InsufficientBalance, result);
}

test "reject gas limit below intrinsic" {
    var sm = try state_manager.StateManager.init(std.testing.allocator, null);
    defer sm.deinit();

    var adapter = host_adapter.HostAdapter{ .state = &sm };

    try sm.setBalance(primitives.Address{ .bytes = [_]u8{0x01} ++ @as([19]u8, @splat(0)) }, 1_000_000_000_000);
    try sm.setNonce(primitives.Address{ .bytes = [_]u8{0x01} ++ @as([19]u8, @splat(0)) }, 0);

    const result = tx_processor.processTransaction(
        std.testing.allocator,
        &sm,
        adapter.hostInterface(),
        primitives.Address{ .bytes = [_]u8{0x01} ++ @as([19]u8, @splat(0)) },
        makeLegacyTx(.{
            .to = primitives.Address{ .bytes = [_]u8{0x02} ++ @as([19]u8, @splat(0)) },
            .value = 0,
            .data = &[_]u8{},
            .gas_limit = 20_000,
            .gas_price = 1,
            .nonce = 0,
        }),
        defaultBlockContext(),
    );

    try std.testing.expectError(tx_processor.TxError.IntrinsicGasExceedsLimit, result);
}

test "gas accounting: sender pays gas, coinbase receives" {
    var sm = try state_manager.StateManager.init(std.testing.allocator, null);
    defer sm.deinit();

    var adapter = host_adapter.HostAdapter{ .state = &sm };
    const host = adapter.hostInterface();

    const sender = primitives.Address{ .bytes = [_]u8{0x01} ++ @as([19]u8, @splat(0)) };
    const recipient = primitives.Address{ .bytes = [_]u8{0x02} ++ @as([19]u8, @splat(0)) };
    const coinbase = primitives.Address{ .bytes = [_]u8{0xCB} ++ @as([19]u8, @splat(0)) };

    const initial_balance: u256 = 1_000_000;
    try sm.setBalance(sender, initial_balance);
    try sm.setNonce(sender, 0);

    const gas_price: u256 = 10;
    const gas_limit: u64 = 21_000;

    var receipt = try tx_processor.processTransaction(
        std.testing.allocator,
        &sm,
        host,
        sender,
        makeLegacyTx(.{
            .to = recipient,
            .value = 0,
            .data = &[_]u8{},
            .gas_limit = gas_limit,
            .gas_price = gas_price,
            .nonce = 0,
        }),
        defaultBlockContext(),
    );
    defer receipt.deinit(std.testing.allocator);

    const gas_cost = gas_price * @as(u256, receipt.gas_used);
    try std.testing.expectEqual(initial_balance - gas_cost, try sm.getBalance(sender));
    try std.testing.expectEqual(gas_cost, try sm.getBalance(coinbase));
}

test "sequential transactions increment nonce" {
    var sm = try state_manager.StateManager.init(std.testing.allocator, null);
    defer sm.deinit();

    var adapter = host_adapter.HostAdapter{ .state = &sm };
    const host = adapter.hostInterface();

    const sender = primitives.Address{ .bytes = [_]u8{0x01} ++ @as([19]u8, @splat(0)) };
    const recipient = primitives.Address{ .bytes = [_]u8{0x02} ++ @as([19]u8, @splat(0)) };

    try sm.setBalance(sender, 1_000_000);
    try sm.setNonce(sender, 0);

    // First tx
    var r1 = try tx_processor.processTransaction(
        std.testing.allocator,
        &sm,
        host,
        sender,
        makeLegacyTx(.{
            .to = recipient,
            .value = 100,
            .data = &[_]u8{},
            .gas_limit = 21_000,
            .gas_price = 1,
            .nonce = 0,
        }),
        defaultBlockContext(),
    );
    defer r1.deinit(std.testing.allocator);
    try std.testing.expect(r1.status.?.success);

    // Second tx with nonce 1
    var r2 = try tx_processor.processTransaction(
        std.testing.allocator,
        &sm,
        host,
        sender,
        makeLegacyTx(.{
            .to = recipient,
            .value = 200,
            .data = &[_]u8{},
            .gas_limit = 21_000,
            .gas_price = 1,
            .nonce = 1,
        }),
        defaultBlockContext(),
    );
    defer r2.deinit(std.testing.allocator);
    try std.testing.expect(r2.status.?.success);

    try std.testing.expectEqual(@as(u64, 2), try sm.getNonce(sender));
    try std.testing.expectEqual(@as(u256, 300), try sm.getBalance(recipient));
}

test "EIP-7623: refund cap and floor applied in correct order" {
    // Regression test for the EIP-7623 ordering bug: the refund cap must be
    // derived from the non-floored gas, the refund subtracted from it, and the
    // calldata floor applied as a hard lower bound LAST.
    //
    // Worked example (Prague, large zero-byte calldata so the floor dominates):
    //   gas_used_without_floor = intrinsic + gas_consumed = 100_000
    //   gas_floor              = 200_000
    //   refund_counter         = 50_000
    // Correct (London+): max_refund = 100_000/5 = 20_000;
    //   after refund = 100_000 - 20_000 = 80_000;
    //   effective = max(80_000, 200_000) = 200_000.
    // The buggy implementation floored first (200_000), capped the refund on the
    // floored value (200_000/5 = 40_000), and subtracted after flooring, yielding
    // 160_000 — below the mandated floor and undercharging the sender.
    try std.testing.expectEqual(
        @as(u64, 200_000),
        tx_processor.effectiveGasUsed(100_000, 200_000, 50_000, .PRAGUE),
    );

    // When the non-floored gas dominates, the floor is inert and the capped
    // refund reduces the bill normally.
    //   max_refund = 1_000_000/5 = 200_000; refund = min(50_000, 200_000) = 50_000;
    //   effective = max(1_000_000 - 50_000, 21_000) = 950_000.
    try std.testing.expectEqual(
        @as(u64, 950_000),
        tx_processor.effectiveGasUsed(1_000_000, 21_000, 50_000, .LONDON),
    );

    // The refund itself is capped at gas_used_without_floor/5 (London+).
    //   max_refund = 100_000/5 = 20_000; refund = min(50_000, 20_000) = 20_000;
    //   effective = max(100_000 - 20_000, 0) = 80_000.
    try std.testing.expectEqual(
        @as(u64, 80_000),
        tx_processor.effectiveGasUsed(100_000, 0, 50_000, .LONDON),
    );

    // Pre-London uses a 1/2 refund cap.
    //   max_refund = 100_000/2 = 50_000; refund = min(50_000, 50_000) = 50_000;
    //   effective = max(100_000 - 50_000, 0) = 50_000.
    try std.testing.expectEqual(
        @as(u64, 50_000),
        tx_processor.effectiveGasUsed(100_000, 0, 50_000, .ISTANBUL),
    );
}

test "EIP-7825 rejects every envelope above Osaka cap without state changes" {
    const sender = primitives.Address.fromU256(0x100);
    const recipient = primitives.Address.fromU256(0x200);
    for ([_]primitives.Receipt.TransactionType{ .legacy, .eip2930, .eip1559, .eip4844, .eip7702 }) |receipt_type| {
        var sm = try state_manager.StateManager.init(std.testing.allocator, null);
        defer sm.deinit();
        var adapter = host_adapter.HostAdapter{ .state = &sm };
        try sm.setBalance(sender, 1_000_000_000);
        const result = tx_processor.processTransactionWithOptions(
            std.testing.allocator,
            &sm,
            adapter.hostInterface(),
            sender,
            makeLegacyTx(.{ .to = recipient, .value = 1, .data = &.{}, .gas_limit = 16_777_217, .gas_price = 1, .nonce = 0 }),
            defaultBlockContext(),
            .{ .hardfork_override = .OSAKA, .receipt_type = receipt_type },
        );
        // Release an unexpected success so the regression reports the missing
        // validation independently of an allocation leak.
        if (result) |value| {
            var receipt = value;
            receipt.deinit(std.testing.allocator);
        } else |_| {}
        try std.testing.expectError(error.TransactionGasLimitExceeded, result);
        try std.testing.expectEqual(@as(u64, 0), try sm.getNonce(sender));
        try std.testing.expectEqual(@as(u256, 1_000_000_000), try sm.getBalance(sender));
        try std.testing.expectEqual(@as(u256, 0), try sm.getBalance(recipient));
    }
}

test "EIP-7825 accepts exact cap and preserves Prague gas limits" {
    for ([_]guillotine_mini.Hardfork{ .PRAGUE, .OSAKA }) |fork| {
        for ([_]u64{ 16_777_215, 16_777_216, 16_777_217 }) |gas_limit| {
            if (fork == .OSAKA and gas_limit > 16_777_216) continue;
            var sm = try state_manager.StateManager.init(std.testing.allocator, null);
            defer sm.deinit();
            var adapter = host_adapter.HostAdapter{ .state = &sm };
            const sender = primitives.Address.fromU256(0x100);
            const recipient = primitives.Address.fromU256(0x200);
            try sm.setBalance(sender, 1_000_000_000);
            var receipt = try tx_processor.processTransactionWithOptions(
                std.testing.allocator,
                &sm,
                adapter.hostInterface(),
                sender,
                makeLegacyTx(.{ .to = recipient, .value = 1, .data = &.{}, .gas_limit = gas_limit, .gas_price = 1, .nonce = 0 }),
                defaultBlockContext(),
                .{ .hardfork_override = fork },
            );
            defer receipt.deinit(std.testing.allocator);
            try std.testing.expect(receipt.status.?.success);
            try std.testing.expectEqual(@as(u256, 21_000), receipt.gas_used);
            try std.testing.expectEqual(@as(u256, 1), try sm.getBalance(recipient));
        }
    }
}

test "EIP-7825 non-validating simulation bypass retains the block gas bound" {
    var sm = try state_manager.StateManager.init(std.testing.allocator, null);
    defer sm.deinit();
    var adapter = host_adapter.HostAdapter{ .state = &sm };
    const sender = primitives.Address.fromU256(0x100);
    const recipient = primitives.Address.fromU256(0x200);
    try sm.setBalance(sender, 1_000_000_000);
    const tx = makeLegacyTx(.{ .to = recipient, .value = 1, .data = &.{}, .gas_limit = 16_777_217, .gas_price = 1, .nonce = 0 });
    const options = tx_processor.ProcessTransactionOptions{ .hardfork_override = .OSAKA, .skip_transaction_gas_limit_validation = true };
    var context = defaultBlockContext();
    context.block_gas_limit = 16_777_216;
    try std.testing.expectError(error.BlockGasLimitExceeded, tx_processor.processTransactionWithOptions(
        std.testing.allocator,
        &sm,
        adapter.hostInterface(),
        sender,
        tx,
        context,
        options,
    ));
    context.block_gas_limit = 30_000_000;
    var receipt = try tx_processor.processTransactionWithOptions(
        std.testing.allocator,
        &sm,
        adapter.hostInterface(),
        sender,
        tx,
        context,
        options,
    );
    defer receipt.deinit(std.testing.allocator);
    try std.testing.expect(receipt.status.?.success);
    try std.testing.expectEqual(@as(u256, 21_000), receipt.gas_used);
    try std.testing.expectEqual(@as(u256, 1), try sm.getBalance(recipient));
}

test "EIP-7939 CLZ opcode executes across zevm -> guillotine-mini on Osaka and rejects on Prague" {
    // Bytecode: PUSH1 0x00, CLZ (0x1e), PUSH1 0x00, MSTORE, PUSH1 0x20, PUSH1 0x00, RETURN
    const code = [_]u8{ 0x60, 0x00, 0x1e, 0x60, 0x00, 0x52, 0x60, 0x20, 0x60, 0x00, 0xf3 };
    const sender = primitives.Address.fromU256(0x101);
    const target = primitives.Address.fromU256(0x201);

    // Osaka: succeeds and returns 256 (0x100)
    {
        var sm = try state_manager.StateManager.init(std.testing.allocator, null);
        defer sm.deinit();
        var adapter = host_adapter.HostAdapter{ .state = &sm };
        try sm.setBalance(sender, 1_000_000_000);
        try sm.setCode(target, &code);
        var out: []u8 = &.{};
        defer std.testing.allocator.free(out);
        var receipt = try tx_processor.processTransactionWithOptions(
            std.testing.allocator,
            &sm,
            adapter.hostInterface(),
            sender,
            makeLegacyTx(.{ .to = target, .value = 0, .data = &.{}, .gas_limit = 100_000, .gas_price = 1, .nonce = 0 }),
            defaultBlockContext(),
            .{ .hardfork_override = .OSAKA, .capture_output = &out },
        );
        defer receipt.deinit(std.testing.allocator);
        try std.testing.expect(receipt.status.?.success);
        try std.testing.expectEqual(@as(usize, 32), out.len);
        try std.testing.expectEqual(@as(u256, 256), std.mem.readInt(u256, out[0..32], .big));
    }

    // Prague: CLZ (0x1e) is an invalid opcode
    {
        var sm = try state_manager.StateManager.init(std.testing.allocator, null);
        defer sm.deinit();
        var adapter = host_adapter.HostAdapter{ .state = &sm };
        try sm.setBalance(sender, 1_000_000_000);
        try sm.setCode(target, &code);
        var receipt = try tx_processor.processTransactionWithOptions(
            std.testing.allocator,
            &sm,
            adapter.hostInterface(),
            sender,
            makeLegacyTx(.{ .to = target, .value = 0, .data = &.{}, .gas_limit = 100_000, .gas_price = 1, .nonce = 0 }),
            defaultBlockContext(),
            .{ .hardfork_override = .PRAGUE },
        );
        defer receipt.deinit(std.testing.allocator);
        try std.testing.expect(!receipt.status.?.success);
    }
}

test "EIP-7951 P256VERIFY precompile executes across zevm -> guillotine-mini -> voltaire on Osaka" {
    const vector_hex =
        "4cee90eb86eaa050036147a12d49004b6b9c72bd725d39d4785011fe190f0b4d" ++
        "a73bd4903f0ce3b639bbbf6e8e80d16931ff4bcf5993d58468e8fb19086e8cac" ++
        "36dbcd03009df8c59286b162af3bd7fcc0450c9aa81be5d10d312af6c66b1d60" ++
        "4aebd3099c618202fcfe16ae7770b0c49ab5eadf74b754204a3bb6060e44eff3" ++
        "7618b065f9832de4ca6ca971a7a1adc826d0f7c00181a5fb2ddf79ae00b4e10e";
    var input: [160]u8 = undefined;
    _ = try std.fmt.hexToBytes(&input, vector_hex);

    const sender = primitives.Address.fromU256(0x102);
    const p256_addr = primitives.Address.fromU256(0x0100);

    // Osaka: valid signature returns 32-byte big-endian 1
    {
        var sm = try state_manager.StateManager.init(std.testing.allocator, null);
        defer sm.deinit();
        var adapter = host_adapter.HostAdapter{ .state = &sm };
        try sm.setBalance(sender, 1_000_000_000);
        var out: []u8 = &.{};
        defer std.testing.allocator.free(out);
        var receipt = try tx_processor.processTransactionWithOptions(
            std.testing.allocator,
            &sm,
            adapter.hostInterface(),
            sender,
            makeLegacyTx(.{ .to = p256_addr, .value = 0, .data = &input, .gas_limit = 100_000, .gas_price = 1, .nonce = 0 }),
            defaultBlockContext(),
            .{ .hardfork_override = .OSAKA, .capture_output = &out },
        );
        defer receipt.deinit(std.testing.allocator);
        try std.testing.expect(receipt.status.?.success);
        try std.testing.expectEqual(@as(usize, 32), out.len);
        try std.testing.expectEqual(@as(u256, 1), std.mem.readInt(u256, out[0..32], .big));
    }

    // Prague: 0x0100 is not a precompile (empty account call returns empty output)
    {
        var sm = try state_manager.StateManager.init(std.testing.allocator, null);
        defer sm.deinit();
        var adapter = host_adapter.HostAdapter{ .state = &sm };
        try sm.setBalance(sender, 1_000_000_000);
        var out: []u8 = &.{};
        defer std.testing.allocator.free(out);
        var receipt = try tx_processor.processTransactionWithOptions(
            std.testing.allocator,
            &sm,
            adapter.hostInterface(),
            sender,
            makeLegacyTx(.{ .to = p256_addr, .value = 0, .data = &input, .gas_limit = 100_000, .gas_price = 1, .nonce = 0 }),
            defaultBlockContext(),
            .{ .hardfork_override = .PRAGUE, .capture_output = &out },
        );
        defer receipt.deinit(std.testing.allocator);
        try std.testing.expect(receipt.status.?.success);
        try std.testing.expectEqual(@as(usize, 0), out.len);
    }
}

test "dynamic fee caps near u256 max return an error instead of overflowing (#55)" {
    var sm = try state_manager.StateManager.init(std.testing.allocator, null);
    defer sm.deinit();

    var adapter = host_adapter.HostAdapter{ .state = &sm };
    const sender = primitives.Address{ .bytes = [_]u8{0x01} ++ @as([19]u8, @splat(0)) };
    const recipient = primitives.Address{ .bytes = [_]u8{0x02} ++ @as([19]u8, @splat(0)) };
    var block_ctx = defaultBlockContext();
    block_ctx.block_base_fee = 100;

    const max = std.math.maxInt(u256);
    try sm.setBalance(sender, max);
    try sm.setNonce(sender, 0);

    // base_fee + max_priority_fee_per_gas exceeds u256; so does fee cap * gas.
    const result = tx_processor.processTransactionWithOptions(
        std.testing.allocator,
        &sm,
        adapter.hostInterface(),
        sender,
        makeLegacyTx(.{
            .to = recipient,
            .value = 0,
            .data = &[_]u8{},
            .gas_limit = 21_000,
            .gas_price = max,
            .nonce = 0,
        }),
        block_ctx,
        .{ .receipt_type = .eip1559, .max_fee_per_gas = max, .max_priority_fee_per_gas = max, .hardfork_override = .LONDON },
    );
    try std.testing.expectError(tx_processor.TxError.InsufficientBalance, result);
    try std.testing.expectEqual(@as(u64, 0), try sm.getNonce(sender));
    try std.testing.expectEqual(@as(u256, max), try sm.getBalance(sender));
}

const r1_sender = primitives.Address{ .bytes = [_]u8{0x01} ++ @as([19]u8, @splat(0)) };
const r1_recipient = primitives.Address{ .bytes = [_]u8{0x02} ++ @as([19]u8, @splat(0)) };
const r1_sender_balance: u256 = 1_000_000_000_000_000_000;

/// Runs one transaction from a funded sender against fresh state and asserts
/// that a rejected transaction leaves the sender untouched.
fn expectRejectedWithoutStateChange(
    expected: tx_processor.TxError,
    tx: primitives.Transaction.LegacyTransaction,
    block_ctx: guillotine_mini.BlockContext,
    options: tx_processor.ProcessTransactionOptions,
) !void {
    var sm = try state_manager.StateManager.init(std.testing.allocator, null);
    defer sm.deinit();
    var adapter = host_adapter.HostAdapter{ .state = &sm };
    try sm.setBalance(r1_sender, r1_sender_balance);

    try std.testing.expectError(expected, tx_processor.processTransactionWithOptions(
        std.testing.allocator,
        &sm,
        adapter.hostInterface(),
        r1_sender,
        tx,
        block_ctx,
        options,
    ));
    try std.testing.expectEqual(@as(u64, 0), try sm.getNonce(r1_sender));
    try std.testing.expectEqual(r1_sender_balance, try sm.getBalance(r1_sender));
    try std.testing.expectEqual(@as(usize, 0), sm.journaled_state.account_cache.checkpoints.items.len);
}

test "effective gas price does not overflow for a maximal priority fee" {
    var block_ctx = defaultBlockContext();
    block_ctx.block_base_fee = 10;
    const max = std.math.maxInt(u256);
    const tx = makeLegacyTx(.{ .to = r1_recipient, .value = 0, .data = &.{}, .gas_limit = 21_000, .gas_price = 100, .nonce = 0 });

    // Validating path: base_fee + tip used to overflow u256 (a panic in safe
    // builds). The transaction is now rejected for its unaffordable fee cap.
    try expectRejectedWithoutStateChange(
        tx_processor.TxError.InsufficientBalance,
        tx,
        block_ctx,
        .{ .receipt_type = .eip1559, .max_fee_per_gas = max, .max_priority_fee_per_gas = max },
    );

    // Non-validating path: the tip may exceed the fee cap; the price saturates at the cap.
    var sm = try state_manager.StateManager.init(std.testing.allocator, null);
    defer sm.deinit();
    var adapter = host_adapter.HostAdapter{ .state = &sm };
    try sm.setBalance(r1_sender, r1_sender_balance);
    var receipt = try tx_processor.processTransactionWithOptions(
        std.testing.allocator,
        &sm,
        adapter.hostInterface(),
        r1_sender,
        tx,
        block_ctx,
        .{ .receipt_type = .eip1559, .max_fee_per_gas = 100, .max_priority_fee_per_gas = max, .skip_fee_validation = true },
    );
    defer receipt.deinit(std.testing.allocator);
    try std.testing.expect(receipt.status.?.success);
    try std.testing.expectEqual(@as(u256, 100), receipt.effective_gas_price);
    try std.testing.expectEqual(r1_sender_balance - 100 * 21_000, try sm.getBalance(r1_sender));
    // 90 wei per gas of tip reaches the coinbase; 10 wei per gas of base fee burns.
    try std.testing.expectEqual(@as(u256, 90 * 21_000), try sm.getBalance(block_ctx.block_coinbase));
}

test "transactionGasFloorForFork is exported and fork-aware" {
    const data = [_]u8{ 0x01, 0x00, 0x02 };
    try std.testing.expectEqual(@as(u64, 0), try tx_processor.transactionGasFloorForFork(&data, .CANCUN));
    // 2 nonzero bytes * 4 tokens + 1 zero byte * 1 token = 9 tokens * 10 gas.
    try std.testing.expectEqual(@as(u64, 21_000 + 90), try tx_processor.transactionGasFloorForFork(&data, .PRAGUE));
    try std.testing.expectEqual(@as(u64, 21_000), try tx_processor.transactionGasFloorForFork(&.{}, .OSAKA));
    try std.testing.expectEqual(@as(usize, 49_152), tx_processor.MAX_INITCODE_SIZE);
}

test "creation surcharge applies from Homestead, not Frontier" {
    try std.testing.expectEqual(@as(u64, 21_000), tx_processor.intrinsicGasForFork(&.{}, true, .FRONTIER));
    try std.testing.expectEqual(@as(u64, 53_000), tx_processor.intrinsicGasForFork(&.{}, true, .HOMESTEAD));
    try std.testing.expectEqual(@as(u64, 21_000), tx_processor.intrinsicGasForFork(&.{}, false, .FRONTIER));

    // A Frontier creation with exactly 21,000 gas is valid; on Homestead it is not.
    const create = makeLegacyTx(.{ .to = null, .value = 0, .data = &.{}, .gas_limit = 21_000, .gas_price = 1, .nonce = 0 });
    try expectRejectedWithoutStateChange(tx_processor.TxError.IntrinsicGasExceedsLimit, create, defaultBlockContext(), .{ .hardfork_override = .HOMESTEAD });

    var sm = try state_manager.StateManager.init(std.testing.allocator, null);
    defer sm.deinit();
    var adapter = host_adapter.HostAdapter{ .state = &sm };
    try sm.setBalance(r1_sender, r1_sender_balance);
    var receipt = try tx_processor.processTransactionWithOptions(
        std.testing.allocator,
        &sm,
        adapter.hostInterface(),
        r1_sender,
        create,
        defaultBlockContext(),
        .{ .hardfork_override = .FRONTIER },
    );
    defer receipt.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(u256, 21_000), receipt.gas_used);
}

test "remaining_block_gas bounds the transaction gas limit" {
    const tx = makeLegacyTx(.{ .to = r1_recipient, .value = 1, .data = &.{}, .gas_limit = 21_000, .gas_price = 1, .nonce = 0 });
    try expectRejectedWithoutStateChange(tx_processor.TxError.BlockGasLimitExceeded, tx, defaultBlockContext(), .{ .remaining_block_gas = 20_999 });

    var sm = try state_manager.StateManager.init(std.testing.allocator, null);
    defer sm.deinit();
    var adapter = host_adapter.HostAdapter{ .state = &sm };
    try sm.setBalance(r1_sender, r1_sender_balance);
    var receipt = try tx_processor.processTransactionWithOptions(
        std.testing.allocator,
        &sm,
        adapter.hostInterface(),
        r1_sender,
        tx,
        defaultBlockContext(),
        .{ .remaining_block_gas = 21_000 },
    );
    defer receipt.deinit(std.testing.allocator);
    try std.testing.expect(receipt.status.?.success);
}

test "EIP-3860 rejects oversized creation init code before any state change" {
    const oversized = try std.testing.allocator.alloc(u8, tx_processor.MAX_INITCODE_SIZE + 1);
    defer std.testing.allocator.free(oversized);
    @memset(oversized, 0);

    const too_large = makeLegacyTx(.{ .to = null, .value = 0, .data = oversized, .gas_limit = 1_000_000, .gas_price = 1, .nonce = 0 });
    for ([_]guillotine_mini.Hardfork{ .SHANGHAI, .CANCUN, .PRAGUE }) |fork| {
        try expectRejectedWithoutStateChange(tx_processor.TxError.InitcodeTooLarge, too_large, defaultBlockContext(), .{ .hardfork_override = fork });
    }

    // The limit is inclusive, applies to creations only, and starts at Shanghai.
    const cases = [_]struct { tx: primitives.Transaction.LegacyTransaction, fork: guillotine_mini.Hardfork }{
        .{ .tx = makeLegacyTx(.{ .to = null, .value = 0, .data = oversized[0..tx_processor.MAX_INITCODE_SIZE], .gas_limit = 1_000_000, .gas_price = 1, .nonce = 0 }), .fork = .SHANGHAI },
        .{ .tx = makeLegacyTx(.{ .to = r1_recipient, .value = 0, .data = oversized, .gas_limit = 1_000_000, .gas_price = 1, .nonce = 0 }), .fork = .SHANGHAI },
        .{ .tx = too_large, .fork = .LONDON },
    };
    for (cases) |case| {
        var sm = try state_manager.StateManager.init(std.testing.allocator, null);
        defer sm.deinit();
        var adapter = host_adapter.HostAdapter{ .state = &sm };
        try sm.setBalance(r1_sender, r1_sender_balance);
        var receipt = try tx_processor.processTransactionWithOptions(
            std.testing.allocator,
            &sm,
            adapter.hostInterface(),
            r1_sender,
            case.tx,
            defaultBlockContext(),
            .{ .hardfork_override = case.fork },
        );
        defer receipt.deinit(std.testing.allocator);
        try std.testing.expectEqual(@as(u64, 1), try sm.getNonce(r1_sender));
    }
}

test "EIP-4844 requires a recipient and well-formed blob versioned hashes" {
    const call = makeLegacyTx(.{ .to = r1_recipient, .value = 0, .data = &.{}, .gas_limit = 21_000, .gas_price = 1, .nonce = 0 });
    const create = makeLegacyTx(.{ .to = null, .value = 0, .data = &.{}, .gas_limit = 100_000, .gas_price = 1, .nonce = 0 });
    const good_hash = [_]u8{0x01} ++ @as([31]u8, @splat(0xab));
    const bad_hash = [_]u8{0x02} ++ @as([31]u8, @splat(0xab));
    const blob_gas: u256 = primitives.Blob.BLOB_GAS_PER_BLOB;

    var options = tx_processor.ProcessTransactionOptions{
        .receipt_type = .eip4844,
        .max_fee_per_gas = 1,
        .max_priority_fee_per_gas = 1,
        .blob_gas_used = blob_gas,
        .blob_gas_price = 1,
        .max_fee_per_blob_gas = 1,
    };

    try expectRejectedWithoutStateChange(tx_processor.TxError.EmptyBlobHashes, call, defaultBlockContext(), options);
    options.blob_versioned_hashes = &.{};
    try expectRejectedWithoutStateChange(tx_processor.TxError.EmptyBlobHashes, call, defaultBlockContext(), options);
    options.blob_versioned_hashes = &[_][32]u8{ good_hash, bad_hash };
    try expectRejectedWithoutStateChange(tx_processor.TxError.InvalidBlobVersionedHash, call, defaultBlockContext(), options);
    options.blob_versioned_hashes = &[_][32]u8{good_hash};
    try expectRejectedWithoutStateChange(tx_processor.TxError.ContractCreationNotAllowed, create, defaultBlockContext(), options);

    var sm = try state_manager.StateManager.init(std.testing.allocator, null);
    defer sm.deinit();
    var adapter = host_adapter.HostAdapter{ .state = &sm };
    try sm.setBalance(r1_sender, r1_sender_balance);
    var receipt = try tx_processor.processTransactionWithOptions(std.testing.allocator, &sm, adapter.hostInterface(), r1_sender, call, defaultBlockContext(), options);
    defer receipt.deinit(std.testing.allocator);
    try std.testing.expect(receipt.status.?.success);
    try std.testing.expectEqual(@as(?u256, blob_gas), receipt.blob_gas_used);
}

test "EIP-7702 requires a recipient and a non-empty authorization list" {
    const call = makeLegacyTx(.{ .to = r1_recipient, .value = 0, .data = &.{}, .gas_limit = 100_000, .gas_price = 1, .nonce = 0 });
    const create = makeLegacyTx(.{ .to = null, .value = 0, .data = &.{}, .gas_limit = 100_000, .gas_price = 1, .nonce = 0 });
    var options = tx_processor.ProcessTransactionOptions{
        .receipt_type = .eip7702,
        .max_fee_per_gas = 1,
        .max_priority_fee_per_gas = 1,
        .hardfork_override = .PRAGUE,
    };

    try expectRejectedWithoutStateChange(tx_processor.TxError.EmptyAuthorizationList, call, defaultBlockContext(), options);
    options.authorization_list = &.{};
    try expectRejectedWithoutStateChange(tx_processor.TxError.EmptyAuthorizationList, call, defaultBlockContext(), options);
    try expectRejectedWithoutStateChange(tx_processor.TxError.ContractCreationNotAllowed, create, defaultBlockContext(), options);
}

test "receipt uses canonical_tx_hash when provided" {
    const canonical = @as([32]u8, @splat(0x7e));
    const tx = makeLegacyTx(.{ .to = r1_recipient, .value = 0, .data = &.{}, .gas_limit = 21_000, .gas_price = 1, .nonce = 0 });

    var sm = try state_manager.StateManager.init(std.testing.allocator, null);
    defer sm.deinit();
    var adapter = host_adapter.HostAdapter{ .state = &sm };
    try sm.setBalance(r1_sender, r1_sender_balance);

    var typed = try tx_processor.processTransactionWithOptions(
        std.testing.allocator,
        &sm,
        adapter.hostInterface(),
        r1_sender,
        tx,
        defaultBlockContext(),
        .{ .receipt_type = .eip1559, .max_fee_per_gas = 1, .max_priority_fee_per_gas = 1, .canonical_tx_hash = canonical },
    );
    defer typed.deinit(std.testing.allocator);
    try std.testing.expectEqualSlices(u8, &canonical, &typed.transaction_hash);

    // Without it the legacy envelope hash is the fallback.
    var next = tx;
    next.nonce = 1;
    var legacy = try tx_processor.processTransaction(std.testing.allocator, &sm, adapter.hostInterface(), r1_sender, next, defaultBlockContext());
    defer legacy.deinit(std.testing.allocator);
    const encoded = try tx_encoding.encodeLegacyTransactionEnvelope(std.testing.allocator, next);
    defer std.testing.allocator.free(encoded);
    try std.testing.expectEqualSlices(u8, &tx_encoding.transactionHash(encoded), &legacy.transaction_hash);
}

const R1ExternalProbe = struct {
    calls: usize = 0,
    fail_with_oom: bool = false,
    write_storage: bool = false,

    fn execute(
        context: ?*anyopaque,
        allocator: std.mem.Allocator,
        request: evm_backend.ExecutionRequest,
    ) evm_backend.ExecuteError!evm_backend.ExecutionResult {
        const self: *R1ExternalProbe = @ptrCast(@alignCast(context.?));
        self.calls += 1;
        if (self.write_storage) request.host.setStorage(request.to.?, 1, 99);
        if (self.fail_with_oom) return error.OutOfMemory;
        return evm_backend.ExecutionResult.initOwned(allocator, .{
            .success = true,
            .gas_left = request.gas - 1_000,
            .output = &[_]u8{ 0xca, 0xfe },
        });
    }
};

test "external EVM backend executes the message behind the same settlement" {
    var sm = try state_manager.StateManager.init(std.testing.allocator, null);
    defer sm.deinit();
    var adapter = host_adapter.HostAdapter{ .state = &sm };
    try sm.setBalance(r1_sender, r1_sender_balance);

    var probe = R1ExternalProbe{ .write_storage = true };
    var out: []u8 = &.{};
    defer std.testing.allocator.free(out);
    var receipt = try tx_processor.processTransactionWithOptions(
        std.testing.allocator,
        &sm,
        adapter.hostInterface(),
        r1_sender,
        makeLegacyTx(.{ .to = r1_recipient, .value = 0, .data = &.{}, .gas_limit = 50_000, .gas_price = 2, .nonce = 0 }),
        defaultBlockContext(),
        .{ .backend = .{ .external = .{ .context = &probe, .execute = R1ExternalProbe.execute } }, .capture_output = &out },
    );
    defer receipt.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(usize, 1), probe.calls);
    try std.testing.expect(receipt.status.?.success);
    try std.testing.expectEqual(@as(u256, 22_000), receipt.gas_used);
    try std.testing.expectEqualSlices(u8, &[_]u8{ 0xca, 0xfe }, out);
    try std.testing.expectEqual(@as(u256, 99), try sm.getStorage(r1_recipient, 1));
    try std.testing.expectEqual(r1_sender_balance - 2 * 22_000, try sm.getBalance(r1_sender));
    try std.testing.expectEqual(@as(u64, 1), try sm.getNonce(r1_sender));
}

test "backend OutOfMemory propagates and unwinds exactly the transaction's checkpoints" {
    var sm = try state_manager.StateManager.init(std.testing.allocator, null);
    defer sm.deinit();
    var adapter = host_adapter.HostAdapter{ .state = &sm };
    try sm.setBalance(r1_sender, r1_sender_balance);

    // The caller's own checkpoint and pending write must survive the failure.
    try sm.checkpoint();
    try sm.setBalance(r1_recipient, 5);

    var probe = R1ExternalProbe{ .fail_with_oom = true, .write_storage = true };
    try std.testing.expectError(tx_processor.TxError.OutOfMemory, tx_processor.processTransactionWithOptions(
        std.testing.allocator,
        &sm,
        adapter.hostInterface(),
        r1_sender,
        makeLegacyTx(.{ .to = r1_recipient, .value = 0, .data = &.{}, .gas_limit = 50_000, .gas_price = 2, .nonce = 0 }),
        defaultBlockContext(),
        .{ .backend = .{ .external = .{ .context = &probe, .execute = R1ExternalProbe.execute } } },
    ));

    try std.testing.expectEqual(@as(usize, 1), probe.calls);
    try std.testing.expectEqual(@as(usize, 1), sm.journaled_state.account_cache.checkpoints.items.len);
    try std.testing.expectEqual(@as(u64, 0), try sm.getNonce(r1_sender));
    try std.testing.expectEqual(r1_sender_balance, try sm.getBalance(r1_sender));
    try std.testing.expectEqual(@as(u256, 0), try sm.getStorage(r1_recipient, 1));
    try std.testing.expectEqual(@as(u256, 5), try sm.getBalance(r1_recipient));
    sm.revert();
    try std.testing.expectEqual(@as(u256, 0), try sm.getBalance(r1_recipient));
}

test "pre-Spurious creation resets the created nonce inside the EVM checkpoint" {
    var sm = try state_manager.StateManager.init(std.testing.allocator, null);
    defer sm.deinit();
    var adapter = host_adapter.HostAdapter{ .state = &sm };
    try sm.setBalance(r1_sender, r1_sender_balance);

    try sm.checkpoint();
    // Init code: PUSH1 1, PUSH1 0, RETURN deploys the single byte 0x00 (STOP).
    const init_code = [_]u8{ 0x60, 0x01, 0x60, 0x00, 0xf3 };
    var receipt = try tx_processor.processTransactionWithOptions(
        std.testing.allocator,
        &sm,
        adapter.hostInterface(),
        r1_sender,
        makeLegacyTx(.{ .to = null, .value = 0, .data = &init_code, .gas_limit = 200_000, .gas_price = 1, .nonce = 0 }),
        defaultBlockContext(),
        .{ .hardfork_override = .HOMESTEAD },
    );
    defer receipt.deinit(std.testing.allocator);

    try std.testing.expect(receipt.status.?.success);
    const created = receipt.contract_address.?;
    try std.testing.expectEqual(@as(u64, 0), try sm.getNonce(created));
    try std.testing.expectEqual(@as(usize, 1), (try sm.getCode(created)).len);
    // Both transaction checkpoints are closed; only the caller's remains.
    try std.testing.expectEqual(@as(usize, 1), sm.journaled_state.account_cache.checkpoints.items.len);
    sm.revert();
    try std.testing.expectEqual(@as(usize, 0), (try sm.getCode(created)).len);
    try std.testing.expectEqual(@as(u64, 0), try sm.getNonce(r1_sender));
}

test "ECRECOVER precompile accepts a high-s signature through processTransaction" {
    var private_key = @as([32]u8, @splat(0));
    private_key[31] = 0x2a;
    const signer = (try crypto.Crypto.unaudited_getPublicKey(private_key)).toAddress();

    const message_hash = @as([32]u8, @splat(0x3c));
    const low_s = try crypto.Crypto.unaudited_signHash(message_hash, private_key);
    try std.testing.expect(low_s.s <= crypto.Crypto.SECP256K1_N >> 1);

    // (r, n - s, v ^ 1) is the same signature in its malleable high-s form.
    const high_s: u256 = crypto.Crypto.SECP256K1_N - low_s.s;
    try std.testing.expect(high_s > crypto.Crypto.SECP256K1_N >> 1);
    const flipped_v: u8 = if (low_s.v == 27) 28 else 27;

    var input = @as([128]u8, @splat(0));
    @memcpy(input[0..32], &message_hash);
    input[63] = flipped_v;
    std.mem.writeInt(u256, input[64..96], low_s.r, .big);
    std.mem.writeInt(u256, input[96..128], high_s, .big);

    var sm = try state_manager.StateManager.init(std.testing.allocator, null);
    defer sm.deinit();
    var adapter = host_adapter.HostAdapter{ .state = &sm };
    try sm.setBalance(r1_sender, r1_sender_balance);

    var out: []u8 = &.{};
    defer std.testing.allocator.free(out);
    var receipt = try tx_processor.processTransactionWithOptions(
        std.testing.allocator,
        &sm,
        adapter.hostInterface(),
        r1_sender,
        makeLegacyTx(.{ .to = primitives.Address.fromU256(1), .value = 0, .data = &input, .gas_limit = 100_000, .gas_price = 1, .nonce = 0 }),
        defaultBlockContext(),
        .{ .capture_output = &out },
    );
    defer receipt.deinit(std.testing.allocator);

    try std.testing.expect(receipt.status.?.success);
    try std.testing.expectEqual(@as(usize, 32), out.len);
    try std.testing.expectEqualSlices(u8, &(@as([12]u8, @splat(0))), out[0..12]);
    try std.testing.expectEqualSlices(u8, &signer.bytes, out[12..32]);
}

test "EIP-7702 warms a recovered authority whose tuple is skipped for a nonce mismatch" {
    var private_key = @as([32]u8, @splat(0));
    private_key[31] = 0x2a;
    const authority = (try crypto.Crypto.unaudited_getPublicKey(private_key)).toAddress();
    const delegate = primitives.Address{ .bytes = [_]u8{0xde} ++ @as([19]u8, @splat(0)) };
    const probe = primitives.Address{ .bytes = [_]u8{0xc0} ++ @as([19]u8, @splat(0)) };
    try std.testing.expect(!authority.equals(r1_sender));
    try std.testing.expect(!authority.equals(probe));

    // The authority's account nonce is 0, so a tuple signed for nonce 5 is
    // skipped at EIP-7702 step 6. Step 4 has already warmed the authority.
    const authorizations = [_]primitives.Authorization.Authorization{
        try primitives.Authorization.createAuthorization(std.testing.allocator, 1, delegate, 5, private_key),
    };
    try std.testing.expect((try authorizations[0].authority()).equals(authority));

    const probe_code = balanceProbeBytecode(authority);
    const intrinsic: u256 = 21_000 + 25_000; // base + one authorization tuple
    const push20_gas: u256 = 3;

    for ([_]guillotine_mini.Hardfork{ .PRAGUE, .OSAKA }) |fork| {
        var sm = try state_manager.StateManager.init(std.testing.allocator, null);
        defer sm.deinit();
        var adapter = host_adapter.HostAdapter{ .state = &sm };
        try sm.setBalance(r1_sender, r1_sender_balance);
        try sm.setCode(probe, &probe_code);

        var receipt = try tx_processor.processTransactionWithOptions(
            std.testing.allocator,
            &sm,
            adapter.hostInterface(),
            r1_sender,
            makeLegacyTx(.{ .to = probe, .value = 0, .data = &.{}, .gas_limit = 100_000, .gas_price = 1, .nonce = 0 }),
            defaultBlockContext(),
            .{
                .receipt_type = .eip7702,
                .max_fee_per_gas = 1,
                .max_priority_fee_per_gas = 1,
                .authorization_list = &authorizations,
                .hardfork_override = fork,
            },
        );
        defer receipt.deinit(std.testing.allocator);

        try std.testing.expect(receipt.status.?.success);
        // BALANCE(authority) costs 100 (warm), not 2600 (cold).
        try std.testing.expectEqual(intrinsic + push20_gas + 100, receipt.gas_used);
        // The skipped tuple changed nothing on the authority.
        try std.testing.expectEqual(@as(u64, 0), try sm.getNonce(authority));
        try std.testing.expectEqual(@as(usize, 0), (try sm.getCode(authority)).len);
    }
}

test "EIP-7702 leaves an address cold when no authorization recovers to it" {
    const cold = primitives.Address{ .bytes = [_]u8{0xab} ++ @as([19]u8, @splat(0)) };
    const probe = primitives.Address{ .bytes = [_]u8{0xc0} ++ @as([19]u8, @splat(0)) };
    var private_key = @as([32]u8, @splat(0));
    private_key[31] = 0x2a;
    const authorizations = [_]primitives.Authorization.Authorization{
        try primitives.Authorization.createAuthorization(std.testing.allocator, 1, probe, 5, private_key),
    };

    var sm = try state_manager.StateManager.init(std.testing.allocator, null);
    defer sm.deinit();
    var adapter = host_adapter.HostAdapter{ .state = &sm };
    try sm.setBalance(r1_sender, r1_sender_balance);
    const probe_code = balanceProbeBytecode(cold);
    try sm.setCode(probe, &probe_code);

    var receipt = try tx_processor.processTransactionWithOptions(
        std.testing.allocator,
        &sm,
        adapter.hostInterface(),
        r1_sender,
        makeLegacyTx(.{ .to = probe, .value = 0, .data = &.{}, .gas_limit = 100_000, .gas_price = 1, .nonce = 0 }),
        defaultBlockContext(),
        .{
            .receipt_type = .eip7702,
            .max_fee_per_gas = 1,
            .max_priority_fee_per_gas = 1,
            .authorization_list = &authorizations,
            .hardfork_override = .PRAGUE,
        },
    );
    defer receipt.deinit(std.testing.allocator);

    try std.testing.expect(receipt.status.?.success);
    try std.testing.expectEqual(@as(u256, 21_000 + 25_000 + 3 + 2_600), receipt.gas_used);
}

/// A caller-supplied override that succeeds, uses no gas and returns nothing.
fn noopPrecompileOverride(
    _: ?*anyopaque,
    _: std.mem.Allocator,
    _: []const u8,
    _: u64,
) anyerror!guillotine_mini.PrecompileOutput {
    return .{ .output = &.{}, .gas_used = 0, .success = true };
}

test "precompile self-transfer with value does not mint balance" {
    var sm = try state_manager.StateManager.init(std.testing.allocator, null);
    defer sm.deinit();
    var adapter = host_adapter.HostAdapter{ .state = &sm };

    // Sender and recipient are both the ECRECOVER address 0x01.
    const ecrecover = primitives.Address.fromU256(1);
    const start_balance: u256 = 1_000_000;
    const value: u256 = 1_000;
    try sm.setBalance(ecrecover, start_balance);

    // With and without a caller-supplied override: the override path settles
    // the value in tx_processor, the native path in the EVM.
    const overrides = [_]guillotine_mini.PrecompileOverride{.{ .address = ecrecover, .execute = noopPrecompileOverride }};
    var overridden = try tx_processor.processTransactionWithOptions(
        std.testing.allocator,
        &sm,
        adapter.hostInterface(),
        ecrecover,
        makeLegacyTx(.{ .to = ecrecover, .value = value, .data = &.{}, .gas_limit = 100_000, .gas_price = 1, .nonce = 0 }),
        defaultBlockContext(),
        .{ .precompile_overrides = &overrides },
    );
    defer overridden.deinit(std.testing.allocator);
    try std.testing.expect(overridden.status.?.success);
    try std.testing.expectEqual(start_balance - overridden.gas_used, try sm.getBalance(ecrecover));
    try sm.setBalance(ecrecover, start_balance);

    var receipt = try tx_processor.processTransaction(
        std.testing.allocator,
        &sm,
        adapter.hostInterface(),
        ecrecover,
        makeLegacyTx(.{ .to = ecrecover, .value = value, .data = &.{}, .gas_limit = 100_000, .gas_price = 1, .nonce = 1 }),
        defaultBlockContext(),
    );
    defer receipt.deinit(std.testing.allocator);

    try std.testing.expect(receipt.status.?.success);
    // Only gas leaves the account; before the fix it also gained `value`.
    try std.testing.expectEqual(start_balance - receipt.gas_used, try sm.getBalance(ecrecover));
}

test "precompile self-transfer above the balance is still rejected" {
    var sm = try state_manager.StateManager.init(std.testing.allocator, null);
    defer sm.deinit();
    var adapter = host_adapter.HostAdapter{ .state = &sm };

    const ecrecover = primitives.Address.fromU256(1);
    try sm.setBalance(ecrecover, 1_000_000);

    const overrides = [_]guillotine_mini.PrecompileOverride{.{ .address = ecrecover, .execute = noopPrecompileOverride }};
    try std.testing.expectError(tx_processor.TxError.InsufficientBalance, tx_processor.processTransactionWithOptions(
        std.testing.allocator,
        &sm,
        adapter.hostInterface(),
        ecrecover,
        makeLegacyTx(.{ .to = ecrecover, .value = 2_000_000, .data = &.{}, .gas_limit = 100_000, .gas_price = 1, .nonce = 0 }),
        defaultBlockContext(),
        .{ .precompile_overrides = &overrides },
    ));
    try std.testing.expectEqual(@as(u256, 1_000_000), try sm.getBalance(ecrecover));

    try std.testing.expectError(tx_processor.TxError.InsufficientBalance, tx_processor.processTransaction(
        std.testing.allocator,
        &sm,
        adapter.hostInterface(),
        ecrecover,
        makeLegacyTx(.{ .to = ecrecover, .value = 2_000_000, .data = &.{}, .gas_limit = 100_000, .gas_price = 1, .nonce = 0 }),
        defaultBlockContext(),
    ));
    try std.testing.expectEqual(@as(u256, 1_000_000), try sm.getBalance(ecrecover));
}

/// Sign an EIP-7702 tuple for any u256 chain id, as
/// `primitives.Authorization.createAuthorization` does for a chain id it can
/// take as an argument.
fn signAuthorizationForChain(
    chain_id: u256,
    delegate: primitives.Address,
    nonce: u64,
    private_key: [32]u8,
) !primitives.Authorization.Authorization {
    var auth = primitives.Authorization.Authorization{
        .chain_id = chain_id,
        .address = delegate,
        .nonce = nonce,
        .v = 0,
        .r = @as([32]u8, @splat(0)),
        .s = @as([32]u8, @splat(0)),
    };
    const signature = try crypto.Crypto.unaudited_signHash(try auth.signingHash(), private_key);
    auth.v = if (signature.v >= 27) signature.v - 27 else signature.v;
    std.mem.writeInt(u256, &auth.r, signature.r, .big);
    std.mem.writeInt(u256, &auth.s, signature.s, .big);
    return auth;
}

test "EIP-7702 skips a tuple whose chain id is at or above 2^64 and keeps the transaction valid" {
    var private_key = @as([32]u8, @splat(0));
    private_key[31] = 0x2a;
    const authority = (try crypto.Crypto.unaudited_getPublicKey(private_key)).toAddress();
    const delegate = primitives.Address{ .bytes = [_]u8{0xde} ++ @as([19]u8, @splat(0)) };
    const recipient = primitives.Address{ .bytes = [_]u8{0xc0} ++ @as([19]u8, @splat(0)) };

    const Case = struct { chain_id: u256, applied: bool };
    const cases = [_]Case{
        .{ .chain_id = @as(u256, 1) << 64, .applied = false },
        .{ .chain_id = std.math.maxInt(u256), .applied = false },
        // Control: the same signer and nonce apply once the chain id matches.
        .{ .chain_id = 0, .applied = true },
        .{ .chain_id = 1, .applied = true },
    };

    for (cases) |case| {
        // Each tuple is validly signed for the authority's current nonce, so
        // the chain id is the only reason to skip it.
        const authorizations = [_]primitives.Authorization.Authorization{
            try signAuthorizationForChain(case.chain_id, delegate, 0, private_key),
        };
        try std.testing.expect((try authorizations[0].authority()).equals(authority));

        var sm = try state_manager.StateManager.init(std.testing.allocator, null);
        defer sm.deinit();
        var adapter = host_adapter.HostAdapter{ .state = &sm };
        try sm.setBalance(r1_sender, r1_sender_balance);
        try sm.setBalance(recipient, 1);

        var receipt = try tx_processor.processTransactionWithOptions(
            std.testing.allocator,
            &sm,
            adapter.hostInterface(),
            r1_sender,
            makeLegacyTx(.{ .to = recipient, .value = 0, .data = &.{}, .gas_limit = 100_000, .gas_price = 1, .nonce = 0 }),
            defaultBlockContext(),
            .{
                .receipt_type = .eip7702,
                .max_fee_per_gas = 1,
                .max_priority_fee_per_gas = 1,
                .authorization_list = &authorizations,
                .hardfork_override = .PRAGUE,
            },
        );
        defer receipt.deinit(std.testing.allocator);

        // The transaction is valid and executes either way, and the tuple's
        // intrinsic gas is charged whether or not it applies.
        try std.testing.expect(receipt.status.?.success);
        try std.testing.expectEqual(@as(u256, 21_000 + 25_000), receipt.gas_used);
        try std.testing.expectEqual(@as(u64, 1), try sm.getNonce(r1_sender));

        if (case.applied) {
            try std.testing.expectEqual(@as(u64, 1), try sm.getNonce(authority));
            try std.testing.expectEqual(@as(usize, 23), (try sm.getCode(authority)).len);
        } else {
            try std.testing.expectEqual(@as(u64, 0), try sm.getNonce(authority));
            try std.testing.expectEqual(@as(usize, 0), (try sm.getCode(authority)).len);
        }
    }
}

test "EIP-161 deletes an empty beneficiary that a zero-tip transaction touches" {
    const recipient = primitives.Address{ .bytes = [_]u8{0xc0} ++ @as([19]u8, @splat(0)) };
    const untouched_empty = primitives.Address{ .bytes = [_]u8{0xE1} ++ @as([19]u8, @splat(0)) };

    const Case = struct { fork: guillotine_mini.Hardfork, base_fee: u256, gas_price: u256, deleted: bool };
    const cases = [_]Case{
        // Post-London: the transaction pays exactly the base fee.
        .{ .fork = .MERGE, .base_fee = 7, .gas_price = 7, .deleted = true },
        // Spurious Dragon: a zero gas price pays the miner nothing.
        .{ .fork = .SPURIOUS_DRAGON, .base_fee = 0, .gas_price = 0, .deleted = true },
        // Before EIP-161 a touched empty account stays.
        .{ .fork = .HOMESTEAD, .base_fee = 0, .gas_price = 0, .deleted = false },
    };

    for (cases) |case| {
        var sm = try state_manager.StateManager.init(std.testing.allocator, null);
        defer sm.deinit();
        var adapter = host_adapter.HostAdapter{ .state = &sm };
        var block_ctx = defaultBlockContext();
        block_ctx.block_base_fee = case.base_fee;
        const beneficiary = block_ctx.block_coinbase;

        try sm.setBalance(r1_sender, r1_sender_balance);
        try sm.setBalance(recipient, 1);
        try sm.initAccount(beneficiary, 0);
        try sm.initAccount(untouched_empty, 0);

        var touched = std.AutoHashMap(primitives.Address, void).init(std.testing.allocator);
        defer touched.deinit();

        var receipt = try tx_processor.processTransactionWithOptions(
            std.testing.allocator,
            &sm,
            adapter.hostInterface(),
            r1_sender,
            makeLegacyTx(.{ .to = recipient, .value = 1, .data = &.{}, .gas_limit = 21_000, .gas_price = case.gas_price, .nonce = 0 }),
            block_ctx,
            .{ .hardfork_override = case.fork, .touched_accounts = &touched },
        );
        defer receipt.deinit(std.testing.allocator);

        try std.testing.expect(receipt.status.?.success);
        try std.testing.expectEqual(@as(u256, 0), try sm.getBalance(beneficiary));
        try std.testing.expectEqual(!case.deleted, sm.journaled_state.account_cache.has(beneficiary));
        // An empty account nothing touched is never deleted.
        try std.testing.expect(sm.journaled_state.account_cache.has(untouched_empty));

        try std.testing.expect(touched.contains(r1_sender));
        try std.testing.expect(touched.contains(beneficiary));
        try std.testing.expect(touched.contains(recipient));
        try std.testing.expect(!touched.contains(untouched_empty));
    }
}

test "a rejected transaction adds nothing to the EIP-161 touch set" {
    var sm = try state_manager.StateManager.init(std.testing.allocator, null);
    defer sm.deinit();
    var adapter = host_adapter.HostAdapter{ .state = &sm };
    const recipient = primitives.Address{ .bytes = [_]u8{0xc0} ++ @as([19]u8, @splat(0)) };
    try sm.setBalance(r1_sender, r1_sender_balance);

    var touched = std.AutoHashMap(primitives.Address, void).init(std.testing.allocator);
    defer touched.deinit();

    try std.testing.expectError(tx_processor.TxError.NonceMismatch, tx_processor.processTransactionWithOptions(
        std.testing.allocator,
        &sm,
        adapter.hostInterface(),
        r1_sender,
        makeLegacyTx(.{ .to = recipient, .value = 0, .data = &.{}, .gas_limit = 21_000, .gas_price = 1, .nonce = 9 }),
        defaultBlockContext(),
        .{ .touched_accounts = &touched },
    ));
    try std.testing.expectEqual(@as(u32, 0), touched.count());
}

test "bytecode at 0x01 does not shadow native ECRECOVER (R4-M1)" {
    var private_key = @as([32]u8, @splat(0));
    private_key[31] = 0x2a;
    const signer = (try crypto.Crypto.unaudited_getPublicKey(private_key)).toAddress();

    const message_hash = @as([32]u8, @splat(0x3c));
    const signature = try crypto.Crypto.unaudited_signHash(message_hash, private_key);
    var input = @as([128]u8, @splat(0));
    @memcpy(input[0..32], &message_hash);
    input[63] = signature.v;
    std.mem.writeInt(u256, input[64..96], signature.r, .big);
    std.mem.writeInt(u256, input[96..128], signature.s, .big);

    const ecrecover = primitives.Address.fromU256(1);
    const caller_contract = primitives.Address{ .bytes = [_]u8{0xc0} ++ @as([19]u8, @splat(0)) };

    // Returns the 32-byte word 0xaa: what a CALL to 0x01 would yield if the
    // account bytecode ran instead of the precompile.
    const shadow_code = [_]u8{
        0x60, 0xaa, // PUSH1 0xaa
        0x60, 0x00, // PUSH1 0
        0x52, // MSTORE
        0x60, 0x20, // PUSH1 32
        0x60, 0x00, // PUSH1 0
        0xf3, // RETURN
    };
    // Forwards calldata to 0x01 and returns the 32-byte result.
    const forwarder_code = [_]u8{
        0x36, // CALLDATASIZE
        0x60, 0x00, // PUSH1 0
        0x60, 0x00, // PUSH1 0
        0x37, // CALLDATACOPY
        0x60, 0x20, // PUSH1 32 (ret size)
        0x60, 0x80, // PUSH1 0x80 (ret offset)
        0x36, // CALLDATASIZE (args size)
        0x60, 0x00, // PUSH1 0 (args offset)
        0x60, 0x00, // PUSH1 0 (value)
        0x60, 0x01, // PUSH1 1 (address)
        0x5a, // GAS
        0xf1, // CALL
        0x50, // POP
        0x60, 0x20, // PUSH1 32
        0x60, 0x80, // PUSH1 0x80
        0xf3, // RETURN
    };

    var sm = try state_manager.StateManager.init(std.testing.allocator, null);
    defer sm.deinit();
    var adapter = host_adapter.HostAdapter{ .state = &sm };
    try sm.setBalance(r1_sender, r1_sender_balance);
    try sm.setCode(ecrecover, &shadow_code);
    try sm.setCode(caller_contract, &forwarder_code);

    var out: []u8 = &.{};
    defer std.testing.allocator.free(out);
    var receipt = try tx_processor.processTransactionWithOptions(
        std.testing.allocator,
        &sm,
        adapter.hostInterface(),
        r1_sender,
        makeLegacyTx(.{ .to = caller_contract, .value = 0, .data = &input, .gas_limit = 200_000, .gas_price = 1, .nonce = 0 }),
        defaultBlockContext(),
        .{ .capture_output = &out },
    );
    defer receipt.deinit(std.testing.allocator);

    try std.testing.expect(receipt.status.?.success);
    try std.testing.expectEqual(@as(usize, 32), out.len);
    try std.testing.expectEqualSlices(u8, &(@as([12]u8, @splat(0))), out[0..12]);
    try std.testing.expectEqualSlices(u8, &signer.bytes, out[12..32]);
}

test "EIP-7702 credits the refund for an authority that exists and is empty (R4-03)" {
    var private_key = @as([32]u8, @splat(0));
    private_key[31] = 0x2a;
    const authority = (try crypto.Crypto.unaudited_getPublicKey(private_key)).toAddress();
    const delegate = primitives.Address{ .bytes = [_]u8{0xde} ++ @as([19]u8, @splat(0)) };
    const recipient = primitives.Address{ .bytes = [_]u8{0xc0} ++ @as([19]u8, @splat(0)) };

    const authorizations = [_]primitives.Authorization.Authorization{
        try primitives.Authorization.createAuthorization(std.testing.allocator, 1, delegate, 0, private_key),
    };
    try std.testing.expect((try authorizations[0].authority()).equals(authority));

    // intrinsic = 21_000 + 25_000. The 12_500 refund is capped at a fifth of
    // the gas used (9_200).
    const Case = struct { balance: ?u256, gas_used: u256 };
    const cases = [_]Case{
        .{ .balance = null, .gas_used = 46_000 },
        .{ .balance = 0, .gas_used = 46_000 - 9_200 },
        .{ .balance = 1, .gas_used = 46_000 - 9_200 },
    };

    for ([_]bool{ false, true }) |persistent| {
        if (!state_manager.state_backend_enabled and persistent) continue;
        for (cases) |case| {
            var backend = state_manager.MemoryStateBackend.init(std.testing.allocator);
            defer backend.deinit();
            var sm = try state_manager.StateManager.init(std.testing.allocator, null);
            defer sm.deinit();
            if (state_manager.state_backend_enabled and persistent) sm.attachBackend(backend.backend());
            var adapter = host_adapter.HostAdapter{ .state = &sm };
            try sm.setBalance(r1_sender, r1_sender_balance);
            try sm.setBalance(recipient, 1);
            // Only the absent case is ineligible, even when the balance is zero.
            if (case.balance) |balance| {
                if (persistent) {
                    var account = state_manager.AccountState.init();
                    account.balance = balance;
                    try backend.putAccount(authority, account);
                } else {
                    try sm.setBalance(authority, balance);
                }
            }

            var receipt = try tx_processor.processTransactionWithOptions(
                std.testing.allocator,
                &sm,
                adapter.hostInterface(),
                r1_sender,
                makeLegacyTx(.{ .to = recipient, .value = 0, .data = &.{}, .gas_limit = 100_000, .gas_price = 1, .nonce = 0 }),
                defaultBlockContext(),
                .{
                    .receipt_type = .eip7702,
                    .max_fee_per_gas = 1,
                    .max_priority_fee_per_gas = 1,
                    .authorization_list = &authorizations,
                    .hardfork_override = .PRAGUE,
                },
            );
            defer receipt.deinit(std.testing.allocator);

            try std.testing.expect(receipt.status.?.success);
            try std.testing.expectEqual(case.gas_used, receipt.gas_used);
            try std.testing.expectEqual(@as(u64, 1), try sm.getNonce(authority));
            try std.testing.expectEqual(@as(usize, 23), (try sm.getCode(authority)).len);
        }
    }
}

test "pre-Spurious Dragon constructor executing CREATE preserves created contract nonce" {
    var sm = try state_manager.StateManager.init(std.testing.allocator, null);
    defer sm.deinit();
    var adapter = host_adapter.HostAdapter{ .state = &sm };
    try sm.setBalance(r1_sender, r1_sender_balance);

    // Init code:
    //   PUSH1 0, PUSH1 0, PUSH1 0, CREATE  (increments constructor contract's nonce 0 -> 1)
    //   POP
    //   PUSH1 1, PUSH1 0, RETURN           (deploys 1 byte 0x00)
    const init_code = [_]u8{ 0x60, 0x00, 0x60, 0x00, 0x60, 0x00, 0xf0, 0x50, 0x60, 0x01, 0x60, 0x00, 0xf3 };
    var receipt = try tx_processor.processTransactionWithOptions(
        std.testing.allocator,
        &sm,
        adapter.hostInterface(),
        r1_sender,
        makeLegacyTx(.{ .to = null, .value = 0, .data = &init_code, .gas_limit = 500_000, .gas_price = 1, .nonce = 0 }),
        defaultBlockContext(),
        .{ .hardfork_override = .HOMESTEAD },
    );
    defer receipt.deinit(std.testing.allocator);

    try std.testing.expect(receipt.status.?.success);
    const created = receipt.contract_address.?;
    try std.testing.expectEqual(@as(u64, 1), try sm.getNonce(created));
    try std.testing.expectEqual(@as(usize, 1), (try sm.getCode(created)).len);
}

test "pre-Spurious Dragon zero-fee transaction materializes coinbase in state" {
    var sm = try state_manager.StateManager.init(std.testing.allocator, null);
    defer sm.deinit();
    var adapter = host_adapter.HostAdapter{ .state = &sm };
    try sm.setBalance(r1_sender, r1_sender_balance);

    var ctx = defaultBlockContext();
    ctx.block_base_fee = 0;
    const coinbase = ctx.block_coinbase;
    try std.testing.expect(!sm.journaled_state.account_cache.has(coinbase));

    var receipt = try tx_processor.processTransactionWithOptions(
        std.testing.allocator,
        &sm,
        adapter.hostInterface(),
        r1_sender,
        makeLegacyTx(.{ .to = r1_recipient, .value = 1, .data = &.{}, .gas_limit = 21_000, .gas_price = 0, .nonce = 0 }),
        ctx,
        .{ .hardfork_override = .HOMESTEAD },
    );
    defer receipt.deinit(std.testing.allocator);

    try std.testing.expect(receipt.status.?.success);
    try std.testing.expect(sm.journaled_state.account_cache.has(coinbase));
    try std.testing.expectEqual(@as(u256, 0), try sm.getBalance(coinbase));
}

test "EIP-4844 derives blob_gas_used from hashes when omitted and enforces Osaka 6-blob cap" {
    const call = makeLegacyTx(.{ .to = r1_recipient, .value = 0, .data = &.{}, .gas_limit = 21_000, .gas_price = 1, .nonce = 0 });
    const h1 = [_]u8{0x01} ++ @as([31]u8, @splat(0x11));
    const two_hashes = [_][32]u8{ h1, h1 };
    const seven_hashes = [_][32]u8{ h1, h1, h1, h1, h1, h1, h1 };

    // When blob_gas_used is null, derive it from blob_versioned_hashes.len * GAS_PER_BLOB.
    {
        var sm = try state_manager.StateManager.init(std.testing.allocator, null);
        defer sm.deinit();
        var adapter = host_adapter.HostAdapter{ .state = &sm };
        try sm.setBalance(r1_sender, r1_sender_balance);

        var receipt = try tx_processor.processTransactionWithOptions(
            std.testing.allocator,
            &sm,
            adapter.hostInterface(),
            r1_sender,
            call,
            defaultBlockContext(),
            .{
                .receipt_type = .eip4844,
                .max_fee_per_gas = 1,
                .max_priority_fee_per_gas = 1,
                .blob_gas_used = null,
                .blob_gas_price = 2,
                .max_fee_per_blob_gas = 2,
                .blob_versioned_hashes = &two_hashes,
                .hardfork_override = .CANCUN,
            },
        );
        defer receipt.deinit(std.testing.allocator);
        try std.testing.expect(receipt.status.?.success);
        try std.testing.expectEqual(@as(?u256, 2 * @as(u256, blob_fee.GAS_PER_BLOB)), receipt.blob_gas_used);
    }

    // Osaka rejects > 6 blob versioned hashes even when blob_gas_used is omitted.
    try expectRejectedWithoutStateChange(
        tx_processor.TxError.TooManyBlobs,
        call,
        defaultBlockContext(),
        .{
            .receipt_type = .eip4844,
            .max_fee_per_gas = 1,
            .max_priority_fee_per_gas = 1,
            .blob_gas_used = null,
            .blob_gas_price = 1,
            .max_fee_per_blob_gas = 1,
            .blob_versioned_hashes = &seven_hashes,
            .hardfork_override = .OSAKA,
        },
    );
}

test "EIP-4844 rejects a blob transaction that exceeds the remaining block blob gas" {
    const call = makeLegacyTx(.{ .to = r1_recipient, .value = 0, .data = &.{}, .gas_limit = 21_000, .gas_price = 1, .nonce = 0 });
    const h1 = [_]u8{0x01} ++ @as([31]u8, @splat(0x11));
    const seven_hashes = [_][32]u8{ h1, h1, h1, h1, h1, h1, h1 };
    const cancun_max_blob_gas = 6 * blob_fee.GAS_PER_BLOB;
    const prague_max_blob_gas = 9 * blob_fee.GAS_PER_BLOB;

    var options = tx_processor.ProcessTransactionOptions{
        .receipt_type = .eip4844,
        .max_fee_per_gas = 1,
        .max_priority_fee_per_gas = 1,
        .blob_gas_price = 1,
        .max_fee_per_blob_gas = 1,
        .blob_versioned_hashes = &seven_hashes,
        .hardfork_override = .CANCUN,
        .remaining_block_blob_gas = cancun_max_blob_gas,
    };
    // Seven blobs do not fit Cancun's six-blob block: rejected before any state change.
    try expectRejectedWithoutStateChange(tx_processor.TxError.TooManyBlobs, call, defaultBlockContext(), options);

    // An explicit `blob_gas_used` is held to the same budget as the hash count.
    options.blob_versioned_hashes = seven_hashes[0..1];
    options.blob_gas_used = cancun_max_blob_gas + 1;
    try expectRejectedWithoutStateChange(tx_processor.TxError.TooManyBlobs, call, defaultBlockContext(), options);

    // The same seven blobs fit Prague's nine-blob block.
    options.blob_versioned_hashes = &seven_hashes;
    options.blob_gas_used = null;
    options.hardfork_override = .PRAGUE;
    options.remaining_block_blob_gas = prague_max_blob_gas;
    var sm = try state_manager.StateManager.init(std.testing.allocator, null);
    defer sm.deinit();
    var adapter = host_adapter.HostAdapter{ .state = &sm };
    try sm.setBalance(r1_sender, r1_sender_balance);
    var receipt = try tx_processor.processTransactionWithOptions(
        std.testing.allocator,
        &sm,
        adapter.hostInterface(),
        r1_sender,
        call,
        defaultBlockContext(),
        options,
    );
    defer receipt.deinit(std.testing.allocator);
    try std.testing.expect(receipt.status.?.success);
    try std.testing.expectEqual(@as(?u256, 7 * @as(u256, blob_fee.GAS_PER_BLOB)), receipt.blob_gas_used);

    // Blob gas already used by earlier transactions shrinks the budget.
    options.remaining_block_blob_gas = 6 * blob_fee.GAS_PER_BLOB;
    try std.testing.expectError(tx_processor.TxError.TooManyBlobs, tx_processor.processTransactionWithOptions(
        std.testing.allocator,
        &sm,
        adapter.hostInterface(),
        r1_sender,
        makeLegacyTx(.{ .to = r1_recipient, .value = 0, .data = &.{}, .gas_limit = 21_000, .gas_price = 1, .nonce = 1 }),
        defaultBlockContext(),
        options,
    ));
    try std.testing.expectEqual(@as(u64, 1), try sm.getNonce(r1_sender));
}

test "validateEnvelope enforces EIP-4844 and EIP-7702 structural checks and blob fee overflow" {
    const good_hash = primitives.Blob.VersionedHash{ .bytes = [_]u8{0x01} ++ @as([31]u8, @splat(0xaa)) };
    const bad_hash = primitives.Blob.VersionedHash{ .bytes = [_]u8{0x02} ++ @as([31]u8, @splat(0xaa)) };
    const seven_hashes = [_]primitives.Blob.VersionedHash{ good_hash, good_hash, good_hash, good_hash, good_hash, good_hash, good_hash };

    var blob_tx = primitives.Transaction.Eip4844Transaction{
        .chain_id = 1,
        .nonce = 0,
        .max_priority_fee_per_gas = 1,
        .max_fee_per_gas = 1,
        .gas_limit = 21_000,
        .to = r1_recipient,
        .value = 0,
        .data = &.{},
        .access_list = &.{},
        .max_fee_per_blob_gas = 1,
        .blob_versioned_hashes = &.{},
        .y_parity = 0,
        .r = @as([32]u8, @splat(0)),
        .s = @as([32]u8, @splat(0)),
    };

    try std.testing.expectError(error.EmptyBlobHashes, tx_processor.validateEnvelope(.{ .eip4844 = blob_tx }, .CANCUN, 1));

    blob_tx.blob_versioned_hashes = &[_]primitives.Blob.VersionedHash{bad_hash};
    try std.testing.expectError(error.InvalidBlobVersionedHash, tx_processor.validateEnvelope(.{ .eip4844 = blob_tx }, .CANCUN, 1));

    blob_tx.blob_versioned_hashes = &seven_hashes;
    try std.testing.expectError(error.TooManyBlobs, tx_processor.validateEnvelope(.{ .eip4844 = blob_tx }, .OSAKA, 1));
    _ = try tx_processor.validateEnvelope(.{ .eip4844 = blob_tx }, .CANCUN, 1);

    blob_tx.blob_versioned_hashes = &[_]primitives.Blob.VersionedHash{good_hash};
    blob_tx.max_fee_per_blob_gas = std.math.maxInt(u256);
    try std.testing.expectError(error.GasCostOverflow, tx_processor.validateEnvelope(.{ .eip4844 = blob_tx }, .CANCUN, 1));

    blob_tx.max_fee_per_blob_gas = 1;
    try std.testing.expectEqual(@as(u64, 21_000), try tx_processor.validateEnvelope(.{ .eip4844 = blob_tx }, .OSAKA, 1));

    const empty_7702 = primitives.Transaction.Eip7702Transaction{
        .chain_id = 1,
        .nonce = 0,
        .max_priority_fee_per_gas = 1,
        .max_fee_per_gas = 1,
        .gas_limit = 50_000,
        .to = r1_recipient,
        .value = 0,
        .data = &.{},
        .access_list = &.{},
        .authorization_list = &.{},
        .y_parity = 0,
        .r = @as([32]u8, @splat(0)),
        .s = @as([32]u8, @splat(0)),
    };
    try std.testing.expectError(error.EmptyAuthorizationList, tx_processor.validateEnvelope(.{ .eip7702 = empty_7702 }, .PRAGUE, 1));
}

test "plain EOA transfer keeps fast path when console_logs buffer is attached" {
    var sm = try state_manager.StateManager.init(std.testing.allocator, null);
    defer sm.deinit();

    var console_buf = console_log.ConsoleLogBuffer.init(std.testing.allocator);
    defer console_buf.deinit();

    var adapter = host_adapter.HostAdapter{
        .state = &sm,
        .console_logs = &console_buf,
    };
    try sm.setBalance(r1_sender, r1_sender_balance);

    var receipt = try tx_processor.processTransactionWithOptions(
        std.testing.allocator,
        &sm,
        adapter.hostInterface(),
        r1_sender,
        makeLegacyTx(.{ .to = r1_recipient, .value = 500, .data = &.{}, .gas_limit = 21_000, .gas_price = 1, .nonce = 0 }),
        defaultBlockContext(),
        .{ .hardfork_override = .CANCUN },
    );
    defer receipt.deinit(std.testing.allocator);

    try std.testing.expect(receipt.status.?.success);
    try std.testing.expectEqual(@as(u256, 500), try sm.getBalance(r1_recipient));
    try std.testing.expectEqual(@as(u256, 21_000), receipt.gas_used);
}

/// Runs one call transaction on `backend` and returns its receipt.
fn processOnBackend(
    sm: *state_manager.StateManager,
    backend: evm_backend.Backend,
    hardfork: primitives.Hardfork,
    tx: primitives.Transaction.LegacyTransaction,
    overrides: []const guillotine_mini.PrecompileOverride,
) !primitives.Receipt.Receipt {
    var adapter = host_adapter.HostAdapter{ .state = sm };
    try sm.setBalance(r1_sender, r1_sender_balance);
    return tx_processor.processTransactionWithOptions(
        std.testing.allocator,
        sm,
        adapter.hostInterface(),
        r1_sender,
        tx,
        defaultBlockContext(),
        .{ .hardfork_override = hardfork, .backend = backend, .precompile_overrides = overrides },
    );
}

/// Checks the EIP-7708 log for `value` wei sent from `r1_sender` to `to`.
fn expectTransferLog(log: primitives.EventLog.EventLog, to: primitives.Address, value: u256) !void {
    const topic0 = [_]u8{
        0xdd, 0xf2, 0x52, 0xad, 0x1b, 0xe2, 0xc8, 0x9b, 0x69, 0xc2, 0xb0, 0x68, 0xfc, 0x37, 0x8d, 0xaa,
        0x95, 0x2b, 0xa7, 0xf1, 0x63, 0xc4, 0xa1, 0x16, 0x28, 0xf5, 0x5a, 0x4d, 0xf5, 0x23, 0xb3, 0xef,
    };
    try std.testing.expectEqualSlices(u8, &(@as([19]u8, @splat(0xff)) ++ [_]u8{0xfe}), &log.address.bytes);
    try std.testing.expectEqual(@as(usize, 3), log.topics.len);
    try std.testing.expectEqualSlices(u8, &topic0, &log.topics[0]);
    try std.testing.expectEqualSlices(u8, &(@as([12]u8, @splat(0)) ++ r1_sender.bytes), &log.topics[1]);
    try std.testing.expectEqualSlices(u8, &(@as([12]u8, @splat(0)) ++ to.bytes), &log.topics[2]);
    try std.testing.expectEqual(@as(usize, 32), log.data.len);
    try std.testing.expectEqual(value, std.mem.readInt(u256, log.data[0..32], .big));
}

test "Amsterdam value transfers emit the EIP-7708 log on every built-in backend" {
    // EIP-2780: 12,000 base, 3,000 for another account, 6,000 to move value there.
    const Case = struct { fork: primitives.Hardfork, to: primitives.Address, value: u256, gas: u64, logs: usize };
    const cases = [_]Case{
        .{ .fork = .AMSTERDAM, .to = r1_recipient, .value = 500, .gas = 21_000, .logs = 1 },
        .{ .fork = .AMSTERDAM, .to = r1_recipient, .value = 0, .gas = 15_000, .logs = 0 },
        .{ .fork = .AMSTERDAM, .to = r1_sender, .value = 500, .gas = 12_000, .logs = 0 },
        .{ .fork = .OSAKA, .to = r1_recipient, .value = 500, .gas = 21_000, .logs = 0 },
    };
    for ([_]evm_backend.Backend{ .guillotine_mini, .guillotine }) |backend| {
        for (cases) |case| {
            var sm = try state_manager.StateManager.init(std.testing.allocator, null);
            defer sm.deinit();
            // A new recipient would also pay for its account.
            try sm.setBalance(r1_recipient, 1);
            const tx = makeLegacyTx(.{ .to = case.to, .value = case.value, .data = &.{}, .gas_limit = case.gas, .gas_price = 1, .nonce = 0 });
            var receipt = try processOnBackend(&sm, backend, case.fork, tx, &.{});
            defer receipt.deinit(std.testing.allocator);

            try std.testing.expect(receipt.status.?.success);
            try std.testing.expectEqual(@as(u256, case.gas), receipt.gas_used);
            try std.testing.expectEqual(case.logs, receipt.logs.len);
            const bloom = tx_processor.computeLogsBloom(receipt.logs);
            try std.testing.expectEqualSlices(u8, &bloom, &receipt.logs_bloom);
            const sent = if (case.to.equals(r1_sender)) 0 else case.value;
            try std.testing.expectEqual(r1_sender_balance - case.gas - sent, try sm.getBalance(r1_sender));
            try std.testing.expectEqual(1 + sent, try sm.getBalance(r1_recipient));
            if (case.logs == 1) {
                try expectTransferLog(receipt.logs[0], case.to, case.value);
                try std.testing.expect(!std.mem.allEqual(u8, &receipt.logs_bloom, 0));
            }
        }
    }
}

test "Amsterdam deploys a full-size contract with state gas above the regular gas cap" {
    // PUSH2 24576, PUSH0, RETURN deploys 24,576 zero bytes.
    const init_code = [_]u8{ 0x61, 0x60, 0x00, 0x5f, 0xf3 };
    const intrinsic = 24_000 + (4 * 16 + 4) + 2; // creation, calldata, one init code word
    const execution = 3 + 2 + (3 * 768 + 768 * 768 / 512); // PUSH2, PUSH0, memory
    const deposit = 6 * 768; // regular gas per word of code
    const state = (120 + 24_576) * 1_530; // new account and code bytes
    const total: u64 = intrinsic + execution + deposit + state;
    try std.testing.expectEqual(@as(u64, 37_817_019), total);

    const Case = struct { fork: primitives.Hardfork, limit: u64, gas: u64, deployed: bool };
    const cases = [_]Case{
        .{ .fork = .AMSTERDAM, .limit = total, .gas = total, .deployed = true },
        .{ .fork = .AMSTERDAM, .limit = 45_000_000, .gas = total, .deployed = true },
        // One gas short: the regular part is lost and the reservoir comes back.
        .{ .fork = .AMSTERDAM, .limit = total - 1, .gas = 16_777_216, .deployed = false },
        .{ .fork = .AMSTERDAM, .limit = 16_777_216, .gas = 16_777_216, .deployed = false },
        // Osaka: 53,070 intrinsic, the same execution, 200 per byte.
        .{ .fork = .OSAKA, .limit = 16_777_216, .gas = 53_070 + execution + 200 * 24_576, .deployed = true },
    };
    for ([_]evm_backend.Backend{ .guillotine_mini, .guillotine }) |backend| {
        for (cases) |case| {
            var sm = try state_manager.StateManager.init(std.testing.allocator, null);
            defer sm.deinit();
            var adapter = host_adapter.HostAdapter{ .state = &sm };
            try sm.setBalance(r1_sender, r1_sender_balance);
            var block = defaultBlockContext();
            block.block_gas_limit = 60_000_000;
            const tx = makeLegacyTx(.{ .to = null, .value = 0, .data = &init_code, .gas_limit = case.limit, .gas_price = 1, .nonce = 0 });
            var receipt = try tx_processor.processTransactionWithOptions(std.testing.allocator, &sm, adapter.hostInterface(), r1_sender, tx, block, .{ .hardfork_override = case.fork, .backend = backend });
            defer receipt.deinit(std.testing.allocator);
            try std.testing.expectEqual(case.deployed, receipt.status.?.success);
            try std.testing.expectEqual(@as(u256, case.gas), receipt.gas_used);
            try std.testing.expectEqual(r1_sender_balance - case.gas, try sm.getBalance(r1_sender));
            const code = try sm.getCode(receipt.contract_address.?);
            try std.testing.expectEqual(@as(usize, if (case.deployed) 24_576 else 0), code.len);
        }
    }
}

test "Amsterdam bounds total gas at 2^32 - 1 and allows larger init code" {
    try tx_processor.validateTransactionGasLimit(4_294_967_295, .AMSTERDAM);
    try std.testing.expectError(error.TransactionGasLimitExceeded, tx_processor.validateTransactionGasLimit(4_294_967_296, .AMSTERDAM));
    try std.testing.expectError(error.TransactionGasLimitExceeded, tx_processor.validateTransactionGasLimit(16_777_217, .OSAKA));
    try std.testing.expectEqual(std.math.maxInt(usize), tx_processor.maxInitcodeSize(.MERGE));
    try std.testing.expectEqual(@as(usize, 49_152), tx_processor.maxInitcodeSize(.OSAKA));
    try std.testing.expect(tx_processor.maxInitcodeSize(.AMSTERDAM) > 49_152);
}

test "Amsterdam charges authorizations as state and undoes a list it cannot pay for" {
    const private_key = @as([31]u8, @splat(0)) ++ [_]u8{0x42};
    const delegate = primitives.Address.fromU256(0xDE1E);
    const target = primitives.Address.fromU256(0xCA11);
    const authorizations = [_]primitives.Authorization.Authorization{
        try primitives.Authorization.createAuthorization(std.testing.allocator, 1, delegate, 0, private_key),
    };
    const authority = try authorizations[0].authority();
    const intrinsic = 15_000 + 7_816; // call without value, one authorization
    const account_write = 9_000;
    const new_account = 120 * 1_530;
    const delegation = 23 * 1_530;

    const Case = struct { exists: bool, limit: u64, gas: u64, applied: bool };
    const cases = [_]Case{
        .{ .exists = false, .limit = 400_000, .gas = intrinsic + account_write + new_account + delegation, .applied = true },
        .{ .exists = true, .limit = 400_000, .gas = intrinsic + account_write + delegation, .applied = true },
        .{ .exists = false, .limit = 100_000, .gas = 100_000, .applied = false },
    };
    for (cases) |case| {
        var sm = try state_manager.StateManager.init(std.testing.allocator, null);
        defer sm.deinit();
        var adapter = host_adapter.HostAdapter{ .state = &sm };
        try sm.setBalance(r1_sender, r1_sender_balance);
        try sm.setBalance(target, 1);
        if (case.exists) try sm.setBalance(authority, 1);
        const tx = makeLegacyTx(.{ .to = target, .value = 0, .data = &.{}, .gas_limit = case.limit, .gas_price = 1, .nonce = 0 });
        var receipt = try tx_processor.processTransactionWithOptions(std.testing.allocator, &sm, adapter.hostInterface(), r1_sender, tx, defaultBlockContext(), .{
            .hardfork_override = .AMSTERDAM,
            .receipt_type = .eip7702,
            .max_fee_per_gas = 1,
            .max_priority_fee_per_gas = 1,
            .authorization_list = &authorizations,
        });
        defer receipt.deinit(std.testing.allocator);
        try std.testing.expectEqual(case.applied, receipt.status.?.success);
        try std.testing.expectEqual(@as(u256, case.gas), receipt.gas_used);
        try std.testing.expectEqual(@as(u64, @intFromBool(case.applied)), try sm.getNonce(authority));
        try std.testing.expectEqual(@as(usize, if (case.applied) 23 else 0), (try sm.getCode(authority)).len);
        try std.testing.expectEqual(@as(u64, 1), try sm.getNonce(r1_sender));
    }
}

test "Amsterdam delegate access is warm once a skipped authorization recovers its signer" {
    const private_key = @as([31]u8, @splat(0)) ++ [_]u8{0x42};
    const target = primitives.Address.fromU256(0xCA11);
    const intrinsic = 15_000 + 7_816; // call without value, one authorization

    const Case = struct { chain_id: u64, gas: u64 };
    const cases = [_]Case{
        // A stale nonce fails after recovery, so the authority is warm.
        .{ .chain_id = 1, .gas = intrinsic + 100 },
        // A foreign chain id fails before recovery, so the authority is cold.
        .{ .chain_id = 2, .gas = intrinsic + 3_000 },
    };
    for (cases) |case| {
        const authorizations = [_]primitives.Authorization.Authorization{
            try primitives.Authorization.createAuthorization(std.testing.allocator, case.chain_id, target, 99, private_key),
        };
        const authority = try authorizations[0].authority();
        var sm = try state_manager.StateManager.init(std.testing.allocator, null);
        defer sm.deinit();
        var adapter = host_adapter.HostAdapter{ .state = &sm };
        try sm.setBalance(r1_sender, r1_sender_balance);
        try sm.setBalance(authority, 1);
        try sm.setCode(target, &([_]u8{ 0xef, 0x01, 0x00 } ++ authority.bytes));
        // One spare gas separates a halt from a success.
        const tx = makeLegacyTx(.{ .to = target, .value = 0, .data = &.{}, .gas_limit = case.gas + 1, .gas_price = 1, .nonce = 0 });
        var receipt = try tx_processor.processTransactionWithOptions(std.testing.allocator, &sm, adapter.hostInterface(), r1_sender, tx, defaultBlockContext(), .{
            .hardfork_override = .AMSTERDAM,
            .receipt_type = .eip7702,
            .max_fee_per_gas = 1,
            .max_priority_fee_per_gas = 1,
            .authorization_list = &authorizations,
        });
        defer receipt.deinit(std.testing.allocator);
        try std.testing.expect(receipt.status.?.success);
        try std.testing.expectEqual(@as(u256, case.gas), receipt.gas_used);
        try std.testing.expectEqual(@as(u64, 0), try sm.getNonce(authority));
    }
}

test "an Amsterdam transfer pays for the account it creates on every built-in backend" {
    // EIP-2780 and EIP-8037: 21,000, plus 1,530 for each of 120 bytes of new state.
    const cost: u64 = 21_000 + 120 * 1_530;
    for ([_]evm_backend.Backend{ .guillotine_mini, .guillotine }) |backend| {
        for ([_]u64{ cost, cost - 1 }) |gas_limit| {
            var sm = try state_manager.StateManager.init(std.testing.allocator, null);
            defer sm.deinit();
            const tx = makeLegacyTx(.{ .to = r1_recipient, .value = 500, .data = &.{}, .gas_limit = gas_limit, .gas_price = 1, .nonce = 0 });
            var receipt = try processOnBackend(&sm, backend, .AMSTERDAM, tx, &.{});
            defer receipt.deinit(std.testing.allocator);

            const paid = gas_limit == cost;
            try std.testing.expectEqual(paid, receipt.status.?.success);
            try std.testing.expectEqual(@as(u256, gas_limit), receipt.gas_used);
            try std.testing.expectEqual(@as(usize, @intFromBool(paid)), receipt.logs.len);
            try std.testing.expectEqual(@as(u256, if (paid) 500 else 0), try sm.getBalance(r1_recipient));
        }
    }
}

test "Amsterdam value sent to an overridden precompile logs only when the call succeeds" {
    const Stub = struct {
        fn succeed(_: ?*anyopaque, _: std.mem.Allocator, _: []const u8, _: u64) anyerror!guillotine_mini.PrecompileOutput {
            return .{ .output = &.{}, .gas_used = 7, .success = true };
        }
        fn fail(_: ?*anyopaque, _: std.mem.Allocator, _: []const u8, _: u64) anyerror!guillotine_mini.PrecompileOutput {
            return .{ .output = &.{}, .gas_used = 0, .success = false };
        }
    };
    const target = primitives.Address.fromU256(0x0203);
    const tx = makeLegacyTx(.{ .to = target, .value = 9, .data = &.{}, .gas_limit = 30_000, .gas_price = 1, .nonce = 0 });
    var probe = R1ExternalProbe{ .fail_with_oom = true };
    for ([_]evm_backend.Backend{
        .guillotine_mini,
        .guillotine,
        .{ .external = .{ .context = &probe, .execute = R1ExternalProbe.execute } },
    }) |backend| {
        {
            var sm = try state_manager.StateManager.init(std.testing.allocator, null);
            defer sm.deinit();
            try sm.setBalance(target, 1);
            const overrides = [_]guillotine_mini.PrecompileOverride{.{ .address = target, .execute = Stub.succeed, .context = null }};
            var receipt = try processOnBackend(&sm, backend, .AMSTERDAM, tx, &overrides);
            defer receipt.deinit(std.testing.allocator);
            try std.testing.expect(receipt.status.?.success);
            try std.testing.expectEqual(@as(u256, 21_007), receipt.gas_used);
            try std.testing.expectEqual(@as(u256, 10), try sm.getBalance(target));
            try std.testing.expectEqual(@as(usize, 1), receipt.logs.len);
            try expectTransferLog(receipt.logs[0], target, 9);
        }
        {
            var sm = try state_manager.StateManager.init(std.testing.allocator, null);
            defer sm.deinit();
            const overrides = [_]guillotine_mini.PrecompileOverride{.{ .address = target, .execute = Stub.fail, .context = null }};
            var receipt = try processOnBackend(&sm, backend, .AMSTERDAM, tx, &overrides);
            defer receipt.deinit(std.testing.allocator);
            try std.testing.expect(!receipt.status.?.success);
            try std.testing.expectEqual(@as(usize, 0), receipt.logs.len);
            try std.testing.expectEqual(@as(u256, 0), try sm.getBalance(target));
        }
    }
    try std.testing.expectEqual(@as(usize, 0), probe.calls);
}

const NestedEcrecoverResult = struct {
    success: u256,
    return_size: u256,
    word: u256,
};

/// Runs a contract that STATICCALLs ECRECOVER (0x01) with calldata[0..128] as
/// input and calldata[128..160] as call gas, then stores the call's success
/// flag, RETURNDATASIZE and first output word in slots 0, 1 and 2.
fn runNestedEcrecover(input: *const [128]u8, call_gas: u64) !NestedEcrecoverResult {
    const allocator = std.testing.allocator;
    var sm = try state_manager.StateManager.init(allocator, null);
    defer sm.deinit();
    var adapter = host_adapter.HostAdapter{ .state = &sm };

    const sender = primitives.Address.fromU256(0xA11CE);
    const contract = primitives.Address.fromU256(0xEC0);
    try sm.setBalance(sender, 1_000_000_000);
    try sm.setCode(contract, &.{
        0x60, 0x80, 0x60, 0x00, 0x60, 0x00, 0x37, // CALLDATACOPY(0, 0, 128)
        0x60, 0x20, 0x60, 0x80, 0x60, 0x80, 0x60, 0x00, 0x60, 0x01, // ret 0x80..0xa0, args 0..128, to 0x01
        0x60, 0x80, 0x35, 0xfa, // gas = CALLDATALOAD(128); STATICCALL
        0x60, 0x00, 0x55, // SSTORE(0, success)
        0x3d, 0x60, 0x01, 0x55, // SSTORE(1, RETURNDATASIZE)
        0x60, 0x80, 0x51, 0x60, 0x02, 0x55, // SSTORE(2, MLOAD(0x80))
        0x00,
    });

    var calldata: [160]u8 = undefined;
    @memcpy(calldata[0..128], input);
    std.mem.writeInt(u256, calldata[128..160], call_gas, .big);

    var receipt = try tx_processor.processTransaction(allocator, &sm, adapter.hostInterface(), sender, makeLegacyTx(.{
        .to = contract,
        .value = 0,
        .data = &calldata,
        .gas_limit = 200_000,
        .gas_price = 1,
        .nonce = 0,
    }), defaultBlockContext());
    defer receipt.deinit(allocator);
    try std.testing.expect(receipt.status.?.success);
    return .{
        .success = try sm.getStorage(contract, 0),
        .return_size = try sm.getStorage(contract, 1),
        .word = try sm.getStorage(contract, 2),
    };
}

test "nested STATICCALL to ecrecover (0x01) recovers low-s and high-s signers like Voltaire" {
    const private_key = @as([32]u8, @splat(0x42));
    const message_hash = @as([32]u8, @splat(0x7E));
    const signature = try crypto.Crypto.unaudited_signHash(message_hash, private_key);
    const signer = (try crypto.Crypto.unaudited_getPublicKey(private_key)).toAddress();
    const secp256k1_n: u256 = 0xFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFEBAAEDCE6AF48A03BBFD25E8CD0364141;

    for ([_]bool{ false, true }) |high_s| {
        var input = @as([128]u8, @splat(0));
        @memcpy(input[0..32], &message_hash);
        const parity = signature.recoveryId();
        // (r, n - s) with the other parity is the same signature in high-s form.
        input[63] = 27 + (if (high_s) 1 - parity else parity);
        std.mem.writeInt(u256, input[64..96], signature.r, .big);
        std.mem.writeInt(u256, input[96..128], if (high_s) secp256k1_n - signature.s else signature.s, .big);

        // The pure-Zig Voltaire recovery is the reference for the native path.
        const reference = try crypto.secp256k1.recoverPubkeyAllowHighS(
            input[0..32],
            input[64..96],
            input[96..128],
            input[63],
        );
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha3.Keccak256.hash(&reference, &digest, .{});
        try std.testing.expectEqualSlices(u8, &signer.bytes, digest[12..32]);

        const result = try runNestedEcrecover(&input, 3000);
        try std.testing.expectEqual(@as(u256, 1), result.success);
        try std.testing.expectEqual(@as(u256, 32), result.return_size);
        try std.testing.expectEqual(signer.toU256(), result.word);
    }
}

test "nested STATICCALL to ecrecover (0x01) fails below 3000 gas and returns empty output on malformed input" {
    const private_key = @as([32]u8, @splat(0x42));
    const message_hash = @as([32]u8, @splat(0x7E));
    const signature = try crypto.Crypto.unaudited_signHash(message_hash, private_key);
    var input = @as([128]u8, @splat(0));
    @memcpy(input[0..32], &message_hash);
    input[63] = 27 + signature.recoveryId();
    std.mem.writeInt(u256, input[64..96], signature.r, .big);
    std.mem.writeInt(u256, input[96..128], signature.s, .big);

    // OutOfGas consumes the forwarded gas and reports failure to the caller.
    const starved = try runNestedEcrecover(&input, 2999);
    try std.testing.expectEqual(@as(u256, 0), starved.success);
    try std.testing.expectEqual(@as(u256, 0), starved.return_size);

    var bad_v = input;
    bad_v[63] = 29;
    var zero_r = input;
    @memset(zero_r[64..96], 0);
    for ([_][128]u8{ bad_v, zero_r }) |malformed| {
        const result = try runNestedEcrecover(&malformed, 3000);
        try std.testing.expectEqual(@as(u256, 1), result.success);
        try std.testing.expectEqual(@as(u256, 0), result.return_size);
        try std.testing.expectEqual(@as(u256, 0), result.word);
    }
}

test "failed creation receipt retains the attempted address without deploying code" {
    const allocator = std.testing.allocator;
    var sm = try state_manager.StateManager.init(allocator, null);
    defer sm.deinit();
    var adapter = host_adapter.HostAdapter{ .state = &sm };
    try sm.setBalance(r1_sender, r1_sender_balance);
    const nonce = 128;
    try sm.setNonce(r1_sender, nonce);
    const expected = try primitives.Address.calculateCreateAddress(allocator, r1_sender, nonce);
    const revert_init = [_]u8{ 0x60, 0, 0x60, 0, 0xfd };
    var receipt = try tx_processor.processTransactionWithOptions(
        allocator,
        &sm,
        adapter.hostInterface(),
        r1_sender,
        makeLegacyTx(.{ .to = null, .value = 0, .data = &revert_init, .gas_limit = 100_000, .gas_price = 1, .nonce = nonce }),
        defaultBlockContext(),
        .{ .hardfork_override = .BYZANTIUM },
    );
    defer receipt.deinit(allocator);
    try std.testing.expect(!receipt.status.?.success);
    try std.testing.expectEqual(@as(?primitives.Address, expected), receipt.contract_address);
    try std.testing.expectEqual(@as(u64, nonce + 1), try sm.getNonce(r1_sender));
    try std.testing.expectEqual(@as(usize, 0), (try sm.getCode(expected)).len);
}

// 102467d: the fee cap gates admission. GASPRICE and the sender's in-flight
// balance reflect the price actually paid. The beneficiary gets only the tip.
test "gas history: dynamic fee observations agree with receipt and balances" {
    const a = std.testing.allocator;
    var prng = std.Random.DefaultPrng.init(0x102467d);
    const rand = prng.random();
    for (0..32) |i| {
        var sm = try state_manager.StateManager.init(a, null);
        defer sm.deinit();
        var adapter = host_adapter.HostAdapter{ .state = &sm };
        const base: u256 = 10 + @as(u256, rand.int(u8));
        const headroom: u256 = i % 8;
        const cap = base + headroom;
        const tip: u256 = rand.int(u4);
        const expected_tip = @min(headroom, tip);
        const price = base + expected_tip;
        const limit: u64 = 120_000;
        var ctx = defaultBlockContext();
        ctx.block_base_fee = base;
        try sm.setBalance(r1_sender, r1_sender_balance);
        // Store BALANCE(CALLER), GASPRICE and BASEFEE in slots 0, 1 and 2.
        try sm.setCode(r1_recipient, &.{ 0x33, 0x31, 0x60, 0, 0x55, 0x3a, 0x60, 1, 0x55, 0x48, 0x60, 2, 0x55, 0 });
        const tx = makeLegacyTx(.{ .to = r1_recipient, .value = 0, .data = &.{}, .gas_limit = limit, .gas_price = cap, .nonce = 0 });
        var receipt = try tx_processor.processTransactionWithOptions(a, &sm, adapter.hostInterface(), r1_sender, tx, ctx, .{
            .receipt_type = .eip1559,
            .max_fee_per_gas = cap,
            .max_priority_fee_per_gas = tip,
            .hardfork_override = .LONDON,
        });
        defer receipt.deinit(a);
        try std.testing.expect(receipt.status.?.success);
        try std.testing.expectEqual(price, receipt.effective_gas_price);
        try std.testing.expectEqual(r1_sender_balance - limit * price, try sm.getStorage(r1_recipient, 0));
        try std.testing.expectEqual(price, try sm.getStorage(r1_recipient, 1));
        try std.testing.expectEqual(base, try sm.getStorage(r1_recipient, 2));
        try std.testing.expectEqual(r1_sender_balance - receipt.gas_used * price, try sm.getBalance(r1_sender));
        try std.testing.expectEqual(receipt.gas_used * expected_tip, try sm.getBalance(ctx.block_coinbase));
    }
}

// e891cf6: the Prague calldata floor is applied after storage refunds.
test "gas history: clearing storage cannot discount the Prague calldata floor" {
    const a = std.testing.allocator;
    var data: [1024]u8 = @splat(0);
    for ([_]usize{ 0, 1, 31, 32, 33, 512, 1024 }) |nonzero| {
        @memset(data[0..nonzero], 1);
        const floor: u64 = 21_000 + 10 * (data.len + 3 * nonzero);
        var sm = try state_manager.StateManager.init(a, null);
        defer sm.deinit();
        var adapter = host_adapter.HostAdapter{ .state = &sm };
        try sm.setBalance(r1_sender, r1_sender_balance);
        try sm.setStorage(r1_recipient, 0, 19);
        try sm.setCode(r1_recipient, &.{ 0x60, 0, 0x60, 0, 0x55, 0 });
        const tx = makeLegacyTx(.{ .to = r1_recipient, .value = 0, .data = &data, .gas_limit = 100_000, .gas_price = 3, .nonce = 0 });
        var receipt = try tx_processor.processTransactionWithOptions(a, &sm, adapter.hostInterface(), r1_sender, tx, defaultBlockContext(), .{
            .hardfork_override = .PRAGUE,
        });
        defer receipt.deinit(a);
        try std.testing.expect(receipt.status.?.success);
        try std.testing.expectEqual(@as(u256, 0), try sm.getStorage(r1_recipient, 0));
        try std.testing.expectEqual(@as(u256, floor), receipt.gas_used);
        try std.testing.expectEqual(r1_sender_balance - 3 * floor, try sm.getBalance(r1_sender));
    }
}

// 403cb71: compare hash-derived and explicit gas usage at the exact boundary.
test "gas history: remaining blob budget and price settle independently of execution gas" {
    const a = std.testing.allocator;
    const entry = [_]u8{1} ++ @as([31]u8, @splat(0));
    const hashes = @as([9][32]u8, @splat(entry));
    const tx = makeLegacyTx(.{ .to = r1_recipient, .value = 0, .data = &.{}, .gas_limit = 21_000, .gas_price = 7, .nonce = 0 });
    for (1..10) |count| {
        const used = count * blob_fee.GAS_PER_BLOB;
        for ([_]bool{ false, true }) |explicit| {
            var options = tx_processor.ProcessTransactionOptions{
                .receipt_type = .eip4844,
                .max_fee_per_gas = 7,
                .max_priority_fee_per_gas = 2,
                .blob_gas_price = 3,
                .max_fee_per_blob_gas = 5,
                .blob_versioned_hashes = hashes[0..count],
                .blob_gas_used = if (explicit) used else null,
                .hardfork_override = if (count <= 6) .CANCUN else .PRAGUE,
                .remaining_block_blob_gas = used - 1,
            };
            try expectRejectedWithoutStateChange(error.TooManyBlobs, tx, defaultBlockContext(), options);
            options.remaining_block_blob_gas = used;
            var sm = try state_manager.StateManager.init(a, null);
            defer sm.deinit();
            var adapter = host_adapter.HostAdapter{ .state = &sm };
            try sm.setBalance(r1_sender, r1_sender_balance);
            var receipt = try tx_processor.processTransactionWithOptions(a, &sm, adapter.hostInterface(), r1_sender, tx, defaultBlockContext(), options);
            defer receipt.deinit(a);
            try std.testing.expect(receipt.status.?.success);
            try std.testing.expectEqual(@as(?u256, used), receipt.blob_gas_used);
            try std.testing.expectEqual(r1_sender_balance - 21_000 * 2 - used * 3, try sm.getBalance(r1_sender));
        }
    }
}

// ae34e59, b63e9b6 and d16e2f6: compare the byte counter against a scalar
// reference, including unaligned calldata and tails around each 32-byte word.
test "gas history: intrinsic, floor and refund schedules agree with scalar accounting" {
    const Case = struct { fork: guillotine_mini.Hardfork, create: u64, word: u64, nonzero: u64, divisor: u64, floor: bool };
    const cases = [_]Case{
        .{ .fork = .FRONTIER, .create = 0, .word = 0, .nonzero = 68, .divisor = 2, .floor = false },
        .{ .fork = .HOMESTEAD, .create = 32_000, .word = 0, .nonzero = 68, .divisor = 2, .floor = false },
        .{ .fork = .ISTANBUL, .create = 32_000, .word = 0, .nonzero = 16, .divisor = 2, .floor = false },
        .{ .fork = .LONDON, .create = 32_000, .word = 0, .nonzero = 16, .divisor = 5, .floor = false },
        .{ .fork = .SHANGHAI, .create = 32_000, .word = 2, .nonzero = 16, .divisor = 5, .floor = false },
        .{ .fork = .PRAGUE, .create = 32_000, .word = 2, .nonzero = 16, .divisor = 5, .floor = true },
        .{ .fork = .OSAKA, .create = 32_000, .word = 2, .nonzero = 16, .divisor = 5, .floor = true },
    };
    var prng = std.Random.DefaultPrng.init(0xe891cf6);
    const rand = prng.random();
    var buf: [288]u8 = undefined;
    for (0..512) |i| {
        const data = buf[i % 32 ..][0 .. i % 257];
        var zeros: u64 = 0;
        for (data) |*byte| {
            byte.* = if (rand.boolean()) rand.int(u8) else 0;
            zeros += @intFromBool(byte.* == 0);
        }
        const other = data.len - zeros;
        for (cases) |case| {
            const base = 21_000 + 4 * zeros + case.nonzero * other;
            const create = base + case.create + case.word * ((data.len + 31) / 32);
            const floor = if (case.floor) 21_000 + 10 * zeros + 40 * other else 0;
            try std.testing.expectEqual(base, tx_processor.intrinsicGasForFork(data, false, case.fork));
            try std.testing.expectEqual(create, tx_processor.intrinsicGasForFork(data, true, case.fork));
            try std.testing.expectEqual(floor, try tx_processor.transactionGasFloorForFork(data, case.fork));
            const refund = rand.int(u16);
            const charged = @max(floor, base - @min(base / case.divisor, refund));
            try std.testing.expectEqual(charged, tx_processor.effectiveGasUsed(base, floor, refund, case.fork));
        }
    }
}

// 35dd8c2: exercise one-unit differences independently and in combination.
// The full block and its remaining budget are checked before the fee fields.
fn checkLondonAdmission(_: void, input: []const u8) !void {
    if (input.len < 3) return;
    const flags = input[0];
    const cap = 1 + @as(u256, input[1]);
    const gas = 21_000 + @as(u64, input[2]);
    var ctx = defaultBlockContext();
    ctx.block_gas_limit = gas - (flags & 1);
    ctx.block_base_fee = cap + ((flags >> 2) & 1);
    const tx = makeLegacyTx(.{ .to = r1_recipient, .value = 1, .data = &.{}, .gas_limit = gas, .gas_price = cap, .nonce = 0 });
    const options = tx_processor.ProcessTransactionOptions{
        .hardfork_override = .LONDON,
        .receipt_type = .eip1559,
        .max_fee_per_gas = cap,
        .max_priority_fee_per_gas = cap + ((flags >> 3) & 1),
        .remaining_block_gas = ctx.block_gas_limit - ((flags >> 1) & 1),
    };
    if (flags & 3 != 0) return expectRejectedWithoutStateChange(error.BlockGasLimitExceeded, tx, ctx, options);
    if (flags & 8 != 0) return expectRejectedWithoutStateChange(error.TipExceedsFeeCap, tx, ctx, options);
    if (flags & 4 != 0) return expectRejectedWithoutStateChange(error.GasPriceBelowBaseFee, tx, ctx, options);

    // All four bounds are inclusive. The cap covers the declared gas,
    // while a plain transfer spends only 21,000 and the rest is returned.
    const allocator = std.testing.allocator;
    var sm = try state_manager.StateManager.init(allocator, null);
    defer sm.deinit();
    var adapter = host_adapter.HostAdapter{ .state = &sm };
    try sm.setBalance(r1_sender, gas * cap + 1);
    var receipt = try tx_processor.processTransactionWithOptions(allocator, &sm, adapter.hostInterface(), r1_sender, tx, ctx, options);
    defer receipt.deinit(allocator);
    try std.testing.expect(receipt.status.?.success);
    try std.testing.expectEqual(@as(u256, 21_000), receipt.gas_used);
    try std.testing.expectEqual((gas - 21_000) * cap, try sm.getBalance(r1_sender));
    try std.testing.expectEqual(@as(u256, 1), try sm.getBalance(r1_recipient));
}

test "admission history: London block budget and fee equality boundaries" {
    for (0..16) |flags| {
        for ([_]u8{ 0, 1, 127, 255 }) |offset| {
            try checkLondonAdmission({}, &.{ @intCast(flags), offset, offset });
        }
    }
    try byte_input.fuzz({}, checkLondonAdmission, .{ .corpus = &.{
        "\x00\x00\xff",
        "\x02\xff\x01",
        "\x04\x10\x10",
        "\x08\x20\x01",
        "\x0f\xff\xff",
    } });
}

fn checkDeclaredGasLimit(_: void, input: []const u8) !void {
    if (input.len < 8) return;
    const gas = std.mem.readInt(u64, input[0..8], .little);
    try tx_processor.validateTransactionGasLimit(gas, .PRAGUE);
    const result = tx_processor.validateTransactionGasLimit(gas, .OSAKA);
    if (gas <= 1 << 24) {
        try result;
    } else {
        try std.testing.expectError(error.TransactionGasLimitExceeded, result);
    }
}

test "admission history: Osaka declared gas cap over the u64 domain" {
    try byte_input.fuzz({}, checkDeclaredGasLimit, .{ .corpus = &.{
        (&@as([8]u8, @splat("\x00"[0]))),
        "\xff\xff\xff\x00\x00\x00\x00\x00",
        "\x00\x00\x00\x01\x00\x00\x00\x00",
        "\x01\x00\x00\x01\x00\x00\x00\x00",
        (&@as([8]u8, @splat("\xff"[0]))),
    } });
}
