//! Differential correctness and leak-freedom tests for Block-STM parallel
//! execution (`parallel_exec.zig` + `parallel_state.zig`).

const std = @import("std");
const primitives = @import("primitives");
const state_manager = @import("state-manager");
const guillotine_mini = @import("guillotine_mini");
const evm_backend = @import("../evm_backend.zig");
const host_adapter = @import("../host_adapter.zig");
const tx_encoding = @import("../transaction_encoding.zig");
const tx_processor = @import("../tx_processor.zig");
const block_builder = @import("../block_builder.zig");
const native_exec = @import("../platform/native/executor.zig");
const parallel_exec = @import("parallel_exec.zig");

const SenderKey = struct {
    priv_key: [32]u8,
    address: primitives.Address,
};

fn makeSender(idx: u8) !SenderKey {
    var key = [_]u8{0} ** 32;
    key[0] = 0x55;
    key[31] = idx + 1;
    const crypto = @import("crypto");
    const pubkey = try crypto.Crypto.unaudited_getPublicKey(key);
    return .{ .priv_key = key, .address = pubkey.toAddress() };
}

fn signLegacy(
    allocator: std.mem.Allocator,
    sender: SenderKey,
    nonce: u64,
    to: ?primitives.Address,
    value: u256,
    data: []const u8,
    gas_limit: u64,
    gas_price: u256,
) !struct { decoded: tx_encoding.DecodedEnvelope, raw: []u8, hash: [32]u8 } {
    const unsigned = primitives.Transaction.LegacyTransaction{
        .nonce = nonce,
        .gas_price = gas_price,
        .gas_limit = gas_limit,
        .to = to,
        .value = value,
        .data = data,
        .v = 0,
        .r = [_]u8{0} ** 32,
        .s = [_]u8{0} ** 32,
    };
    const signed = try tx_encoding.signLegacyTransaction(allocator, unsigned, sender.priv_key, 1);
    const raw = try tx_encoding.encodeLegacyTransactionEnvelope(allocator, signed);
    errdefer allocator.free(raw);
    const decoded = try tx_encoding.decodeEnvelope(allocator, raw);
    return .{ .decoded = decoded, .raw = raw, .hash = tx_encoding.transactionHash(raw) };
}

fn runSequential(
    allocator: std.mem.Allocator,
    sm: *state_manager.StateManager,
    inputs: []const parallel_exec.TxInput,
    cfg: parallel_exec.ParallelConfig,
    receipts: *std.ArrayList(primitives.Receipt.Receipt),
) !u64 {
    var adapter = host_adapter.HostAdapter{ .state = sm };
    var reusable = evm_backend.ReusableEvm.init(allocator);
    defer reusable.deinit();
    var cum_gas: u64 = 0;
    var next_log: u32 = 0;
    for (inputs, 0..) |inp, i| {
        var r = try tx_processor.processTransactionWithOptions(
            allocator,
            sm,
            adapter.hostInterface(),
            inp.sender,
            inp.tx,
            cfg.block_ctx,
            .{
                .backend = cfg.backend,
                .hardfork_override = cfg.hardfork,
                .remaining_block_gas = cfg.block_gas_limit - cum_gas,
                .canonical_tx_hash = inp.tx_hash,
                .reusable_evm = &reusable,
            },
        );
        errdefer r.deinit(allocator);
        cum_gas += @intCast(r.gas_used);
        r.transaction_hash = inp.tx_hash;
        r.transaction_index = @intCast(i);
        r.block_hash = cfg.block_hash;
        r.block_number = cfg.block_number;
        r.cumulative_gas_used = cum_gas;
        for (@constCast(r.logs)) |*ev| {
            ev.block_number = cfg.block_number;
            ev.transaction_hash = inp.tx_hash;
            ev.transaction_index = r.transaction_index;
            ev.log_index = next_log;
            next_log += 1;
        }
        try receipts.append(allocator, r);
    }
    return cum_gas;
}

test "parallel_exec matches sequential execution bit-for-bit on disjoint, conflicting, contract, revert, and coinbase txs" {
    const allocator = std.testing.allocator;
    const coinbase = primitives.Address.fromU256(0xFEE1);
    const contract = primitives.Address.fromU256(0xC0DE);

    // Contract: reads slot = calldataload(0), increments by 1, stores back, emits LOG1(slot, new_val),
    // and reverts if calldataload(32) == 1.
    // PUSH1 0x20 CALLDATALOAD PUSH1 1 EQ PUSH1 0x2b JUMPI
    // PUSH1 0x00 CALLDATALOAD DUP1 SLOAD PUSH1 1 ADD DUP1 DUP3 SSTORE
    // PUSH1 0x00 MSTORE SWAP1 PUSH1 0x20 PUSH1 0x00 LOG1 STOP
    // JUMPDEST(0x2b) PUSH1 0x00 PUSH1 0x00 REVERT
    const bytecode = [_]u8{
        0x60, 0x20, 0x35, 0x60, 0x01, 0x14, 0x60, 0x1c, 0x57,
        0x60, 0x00, 0x35, 0x80, 0x54, 0x60, 0x01, 0x01, 0x80,
        0x82, 0x55, 0x60, 0x00, 0x52, 0x90, 0x60, 0x20, 0x60,
        0x00, 0xa1, 0x00, 0x5b, 0x60, 0x00, 0x60, 0x00, 0xfd,
    };
    // Patch JUMPI target to offset 30 (0x1e, where JUMPDEST 0x5b sits).
    var code = bytecode;
    code[7] = 0x1e;

    var senders: [8]SenderKey = undefined;
    for (0..8) |i| senders[i] = try makeSender(@intCast(i));

    var sm_seq = try state_manager.StateManager.init(allocator, null);
    defer sm_seq.deinit();
    var sm_par = try state_manager.StateManager.init(allocator, null);
    defer sm_par.deinit();

    const init_bal: u256 = 10_000_000_000_000_000_000;
    for (senders) |s| {
        try sm_seq.setBalance(s.address, init_bal);
        try sm_par.setBalance(s.address, init_bal);
    }
    try sm_seq.setBalance(coinbase, 1);
    try sm_par.setBalance(coinbase, 1);
    try sm_seq.setCode(contract, &code);
    try sm_par.setCode(contract, &code);

    var owned_raws = std.ArrayList([]u8){};
    defer {
        for (owned_raws.items) |r| allocator.free(r);
        owned_raws.deinit(allocator);
    }
    var inputs = std.ArrayList(parallel_exec.TxInput){};
    defer {
        for (inputs.items) |*inp| inp.decoded.deinit(allocator);
        inputs.deinit(allocator);
    }

    var nonces = [_]u64{0} ** 8;
    // 1. 8 disjoint contract calls (slots 0..7)
    for (0..8) |i| {
        var data = [_]u8{0} ** 64;
        data[31] = @intCast(i);
        const s = try signLegacy(allocator, senders[i], nonces[i], contract, 0, &data, 100_000, 2_000_000_000);
        nonces[i] += 1;
        try owned_raws.append(allocator, s.raw);
        try inputs.append(allocator, .{
            .decoded = s.decoded,
            .tx = tx_encoding.envelopeToLegacyLikeTx(s.decoded),
            .sender = senders[i].address,
            .tx_hash = s.hash,
            .impersonated_legacy = false,
        });
    }
    // 2. 4 conflicting contract calls all hitting slot 0 (including 1 revert!)
    for (0..4) |i| {
        var data = [_]u8{0} ** 64;
        data[31] = 0;
        if (i == 2) data[63] = 1; // revert!
        const s = try signLegacy(allocator, senders[i], nonces[i], contract, 0, &data, 100_000, 2_000_000_000);
        nonces[i] += 1;
        try owned_raws.append(allocator, s.raw);
        try inputs.append(allocator, .{
            .decoded = s.decoded,
            .tx = tx_encoding.envelopeToLegacyLikeTx(s.decoded),
            .sender = senders[i].address,
            .tx_hash = s.hash,
            .impersonated_legacy = false,
        });
    }
    // 3. Chained EOA transfers (0->1, 1->2, 2->coinbase, 3->4)
    const pairs = [_][2]usize{ .{ 0, 1 }, .{ 1, 2 }, .{ 3, 4 }, .{ 5, 6 } };
    for (pairs) |pair| {
        const s = try signLegacy(allocator, senders[pair[0]], nonces[pair[0]], senders[pair[1]].address, 12345, &.{}, 21_000, 2_000_000_000);
        nonces[pair[0]] += 1;
        try owned_raws.append(allocator, s.raw);
        try inputs.append(allocator, .{
            .decoded = s.decoded,
            .tx = tx_encoding.envelopeToLegacyLikeTx(s.decoded),
            .sender = senders[pair[0]].address,
            .tx_hash = s.hash,
            .impersonated_legacy = false,
        });
    }
    // 4. Transfer directly to coinbase (triggers accessed_coinbase flush + exact balance check!)
    {
        const s = try signLegacy(allocator, senders[7], nonces[7], coinbase, 9999, &.{}, 21_000, 2_000_000_000);
        nonces[7] += 1;
        try owned_raws.append(allocator, s.raw);
        try inputs.append(allocator, .{
            .decoded = s.decoded,
            .tx = tx_encoding.envelopeToLegacyLikeTx(s.decoded),
            .sender = senders[7].address,
            .tx_hash = s.hash,
            .impersonated_legacy = false,
        });
    }

    const block_ctx = guillotine_mini.BlockContext{
        .chain_id = 1,
        .block_number = 10,
        .block_timestamp = 1_700_000_000,
        .block_difficulty = 0,
        .block_prevrandao = 0,
        .block_coinbase = coinbase,
        .block_gas_limit = 30_000_000,
        .block_base_fee = 1_000_000_000,
        .blob_base_fee = 1,
    };
    const cfg = parallel_exec.ParallelConfig{
        .block_hash = [_]u8{0xab} ** 32,
        .parent_hash = [_]u8{0xaa} ** 32,
        .block_number = 10,
        .block_gas_limit = 30_000_000,
        .max_block_blob_gas = null,
        .chain_id = 1,
        .validate_tx_chain_id = true,
        .hardfork = .CANCUN,
        .block_ctx = block_ctx,
        .backend = .guillotine,
        .reusable_evm = null,
        .pq_precompiles = false,
        .record_touched = true,
        .force_parallel = true,
    };

    var seq_receipts = std.ArrayList(primitives.Receipt.Receipt){};
    defer {
        for (seq_receipts.items) |r| r.deinit(allocator);
        seq_receipts.deinit(allocator);
    }
    const seq_gas = try runSequential(allocator, &sm_seq, inputs.items, cfg, &seq_receipts);

    var exec: native_exec.NativeExecutor = undefined;
    try exec.init(allocator, 4);
    defer exec.deinit();
    var pool = parallel_exec.WorkerPool.init(allocator);
    defer pool.deinit();
    var par_reusable = evm_backend.ReusableEvm.init(allocator);
    defer par_reusable.deinit();
    var par_cfg = cfg;
    par_cfg.reusable_evm = &par_reusable;

    var adapter = host_adapter.HostAdapter{ .state = &sm_par };
    var touched = std.AutoHashMap(primitives.Address, void).init(allocator);
    defer touched.deinit();
    var par_receipts = std.ArrayList(primitives.Receipt.Receipt){};
    defer {
        for (par_receipts.items) |r| r.deinit(allocator);
        par_receipts.deinit(allocator);
    }

    const par_res = (try parallel_exec.executeBlockParallel(
        allocator,
        &sm_par,
        &adapter,
        null,
        exec.executor(),
        &pool,
        inputs.items,
        par_cfg,
        &touched,
        &par_receipts,
    )).?;

    try std.testing.expectEqual(seq_gas, par_res.cumulative_gas_used);
    try std.testing.expect(par_res.committed_parallel >= 8);
    try std.testing.expectEqual(seq_receipts.items.len, par_receipts.items.len);

    const seq_rcpt_root = try block_builder.computeReceiptsRoot(allocator, seq_receipts.items);
    const par_rcpt_root = try block_builder.computeReceiptsRoot(allocator, par_receipts.items);
    try std.testing.expectEqualSlices(u8, &seq_rcpt_root, &par_rcpt_root);

    const seq_bloom = block_builder.aggregateLogsBloom(seq_receipts.items);
    const par_bloom = block_builder.aggregateLogsBloom(par_receipts.items);
    try std.testing.expectEqualSlices(u8, &seq_bloom, &par_bloom);

    const seq_state_root = try block_builder.computeStateRootWithCaches(allocator, &sm_seq, .{});
    const par_state_root = try block_builder.computeStateRootWithCaches(allocator, &sm_par, .{});
    try std.testing.expectEqualSlices(u8, &seq_state_root, &par_state_root);
}
