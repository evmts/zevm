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
const kv_mod = @import("../platform/kv.zig");
const fullnode = @import("../fullnode/root.zig");
const chain_store = @import("../chainstore/disk_chain_store.zig");
const parallel_exec = @import("parallel_exec.zig");

const SenderKey = struct {
    priv_key: [32]u8,
    address: primitives.Address,
};

fn makeSender(idx: u8) !SenderKey {
    var key = @as([32]u8, @splat(0));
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
        .r = @as([32]u8, @splat(0)),
        .s = @as([32]u8, @splat(0)),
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
        const tx_hash = tx_encoding.transactionHash(inp.raw);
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
                .canonical_tx_hash = tx_hash,
                .reusable_evm = &reusable,
            },
        );
        errdefer r.deinit(allocator);
        cum_gas += @intCast(r.gas_used);
        r.transaction_hash = tx_hash;
        r.transaction_index = @intCast(i);
        r.block_hash = cfg.block_hash;
        r.block_number = cfg.block_number;
        r.cumulative_gas_used = cum_gas;
        for (@constCast(r.logs)) |*ev| {
            ev.block_number = cfg.block_number;
            ev.transaction_hash = tx_hash;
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
    // PUSH1 0x20 CALLDATALOAD PUSH1 1 EQ PUSH1 0x1d JUMPI
    // PUSH1 0x00 CALLDATALOAD DUP1 SLOAD PUSH1 1 ADD DUP1 DUP3 SSTORE
    // PUSH1 0x00 MSTORE PUSH1 0x20 PUSH1 0x00 LOG1 STOP
    // JUMPDEST(0x1d) PUSH1 0x00 PUSH1 0x00 REVERT
    const code = [_]u8{
        0x60, 0x20, 0x35, 0x60, 0x01, 0x14, 0x60, 0x1d, 0x57,
        0x60, 0x00, 0x35, 0x80, 0x54, 0x60, 0x01, 0x01, 0x80,
        0x82, 0x55, 0x60, 0x00, 0x52, 0x60, 0x20, 0x60, 0x00,
        0xa1, 0x00, 0x5b, 0x60, 0x00, 0x60, 0x00, 0xfd,
    };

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

    var owned_raws = std.ArrayList([]u8).empty;
    defer {
        for (owned_raws.items) |r| allocator.free(r);
        owned_raws.deinit(allocator);
    }
    var inputs = std.ArrayList(parallel_exec.TxInput).empty;
    defer {
        for (inputs.items) |*inp| inp.decoded.deinit(allocator);
        inputs.deinit(allocator);
    }

    var nonces = @as([8]u64, @splat(0));
    var signed_hashes = std.ArrayList([32]u8).empty;
    defer signed_hashes.deinit(allocator);
    // 1. 8 disjoint contract calls (slots 0..7)
    for (0..8) |i| {
        var data = @as([64]u8, @splat(0));
        data[31] = @intCast(i);
        const s = try signLegacy(allocator, senders[i], nonces[i], contract, 0, &data, 100_000, 2_000_000_000);
        nonces[i] += 1;
        try owned_raws.append(allocator, s.raw);
        try signed_hashes.append(allocator, s.hash);
        try inputs.append(allocator, .{
            .decoded = s.decoded,
            .tx = tx_encoding.envelopeToLegacyLikeTx(s.decoded),
            .sender = senders[i].address,
            .raw = s.raw,
            .impersonated_legacy = false,
        });
    }
    // 2. 4 conflicting contract calls all hitting slot 0 (including 1 revert!)
    for (0..4) |i| {
        var data = @as([64]u8, @splat(0));
        data[31] = 0;
        if (i == 2) data[63] = 1; // revert!
        const s = try signLegacy(allocator, senders[i], nonces[i], contract, 0, &data, 100_000, 2_000_000_000);
        nonces[i] += 1;
        try owned_raws.append(allocator, s.raw);
        try signed_hashes.append(allocator, s.hash);
        try inputs.append(allocator, .{
            .decoded = s.decoded,
            .tx = tx_encoding.envelopeToLegacyLikeTx(s.decoded),
            .sender = senders[i].address,
            .raw = s.raw,
            .impersonated_legacy = false,
        });
    }
    // 3. Chained EOA transfers (0->1, 1->2, 2->coinbase, 3->4)
    const pairs = [_][2]usize{ .{ 0, 1 }, .{ 1, 2 }, .{ 3, 4 }, .{ 5, 6 } };
    for (pairs) |pair| {
        const s = try signLegacy(allocator, senders[pair[0]], nonces[pair[0]], senders[pair[1]].address, 12345, &.{}, 21_000, 2_000_000_000);
        nonces[pair[0]] += 1;
        try owned_raws.append(allocator, s.raw);
        try signed_hashes.append(allocator, s.hash);
        try inputs.append(allocator, .{
            .decoded = s.decoded,
            .tx = tx_encoding.envelopeToLegacyLikeTx(s.decoded),
            .sender = senders[pair[0]].address,
            .raw = s.raw,
            .impersonated_legacy = false,
        });
    }
    // 4. Transfer directly to coinbase (triggers accessed_coinbase flush + exact balance check!)
    {
        const s = try signLegacy(allocator, senders[7], nonces[7], coinbase, 9999, &.{}, 21_000, 2_000_000_000);
        nonces[7] += 1;
        try owned_raws.append(allocator, s.raw);
        try signed_hashes.append(allocator, s.hash);
        try inputs.append(allocator, .{
            .decoded = s.decoded,
            .tx = tx_encoding.envelopeToLegacyLikeTx(s.decoded),
            .sender = senders[7].address,
            .raw = s.raw,
            .impersonated_legacy = false,
        });
    }

    // 5. Exercise the early force_serial return with a separate signed call.
    // It emits a log so the ordered path must set both contextual hashes.
    {
        var data = @as([64]u8, @splat(0));
        data[31] = 8;
        const s = try signLegacy(allocator, senders[0], nonces[0], contract, 0, &data, 100_000, 2_000_000_000);
        try owned_raws.append(allocator, s.raw);
        try signed_hashes.append(allocator, s.hash);
        try inputs.append(allocator, .{
            .decoded = s.decoded,
            .tx = tx_encoding.envelopeToLegacyLikeTx(s.decoded),
            .sender = senders[0].address,
            .raw = s.raw,
            .impersonated_legacy = true,
        });
    }

    // Sender 0's previous call must run serially. An intervening transfer
    // and a second call to the same slot must still observe canonical order.
    nonces[0] += 1;
    try appendSignedTx(allocator, &owned_raws, &inputs, senders[4], &nonces[4], senders[0].address, 900, &.{}, 21_000);
    var same_slot = @as([64]u8, @splat(0));
    same_slot[31] = 8;
    try appendSignedTx(allocator, &owned_raws, &inputs, senders[0], &nonces[0], contract, 0, &same_slot, 100_000);
    for (inputs.items[signed_hashes.items.len..]) |input| {
        try signed_hashes.append(allocator, tx_encoding.transactionHash(input.raw));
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
        .block_hash = @as([32]u8, @splat(0xab)),
        .parent_hash = @as([32]u8, @splat(0xaa)),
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

    var seq_receipts = std.ArrayList(primitives.Receipt.Receipt).empty;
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
    var par_receipts = std.ArrayList(primitives.Receipt.Receipt).empty;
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
    // The receipt trie omits contextual RPC fields, including the signed
    // transaction hash on each receipt and log. Check those independently.
    try std.testing.expect(par_res.reexecuted_serial >= 2);
    try std.testing.expectEqual(inputs.items.len, par_res.committed_parallel + par_res.reexecuted_serial);
    try std.testing.expectEqual(2, try sm_par.getStorage(contract, 8));
    try std.testing.expectEqual(1, par_receipts.items[0].logs.len);
    try std.testing.expectEqual(1, par_receipts.items[par_receipts.items.len - 1].logs.len);
    try std.testing.expectEqual(signed_hashes.items.len, par_receipts.items.len);
    for (signed_hashes.items, seq_receipts.items, par_receipts.items) |expected, seq, par| {
        try std.testing.expectEqual(expected, seq.transaction_hash);
        try std.testing.expectEqual(expected, par.transaction_hash);
        try std.testing.expectEqual(seq.logs.len, par.logs.len);
        for (seq.logs, par.logs) |sl, pl| {
            try std.testing.expectEqual(expected, sl.transaction_hash);
            try std.testing.expectEqual(expected, pl.transaction_hash);
            try std.testing.expectEqual(sl.log_index, pl.log_index);
        }
    }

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

fn makeBlockHash(tag: u8, block_num: u64) [32]u8 {
    var h = @as([32]u8, @splat(tag));
    std.mem.writeInt(u64, h[24..32], block_num, .big);
    return h;
}

fn commitFlatBlock(
    node: *fullnode.FullNode,
    sm: *state_manager.StateManager,
    block_num: u64,
    parent_hash: [32]u8,
    block_hash: [32]u8,
) ![32]u8 {
    const bundle = chain_store.BlockBundle{
        .number = block_num,
        .hash = block_hash,
        .header_rlp = &.{},
        .body_rlp = null,
        .receipts_bytes = null,
        .canonical = true,
    };
    return try node.commitBlock(sm, .{
        .block_number = block_num,
        .block_hash = block_hash,
        .parent_hash = parent_hash,
        .prune_empty = true,
    }, bundle, false);
}

fn seedFlatState(
    node: *fullnode.FullNode,
    sm: *state_manager.StateManager,
    senders: []const SenderKey,
    coinbase: primitives.Address,
    contract_a: primitives.Address,
    code_a: []const u8,
    contract_b: primitives.Address,
    code_b: []const u8,
    genesis_hash: [32]u8,
) ![32]u8 {
    const init_bal: u256 = 10_000_000_000_000_000_000;
    for (senders) |s| try sm.setBalance(s.address, init_bal);
    try sm.setBalance(coinbase, 1);
    try sm.setCode(contract_a, code_a);
    try sm.setCode(contract_b, code_b);
    for (0..8) |slot| {
        try sm.setStorage(contract_a, slot, slot + 10);
        try sm.setStorage(contract_b, slot, slot + 100);
    }
    const root = try commitFlatBlock(node, sm, 0, node.head_hash, genesis_hash);
    try node.flat.flushTo(genesis_hash, false);
    return root;
}

fn appendSignedTx(
    allocator: std.mem.Allocator,
    owned_raws: *std.ArrayList([]u8),
    inputs: *std.ArrayList(parallel_exec.TxInput),
    sender: SenderKey,
    nonce: *u64,
    to: primitives.Address,
    value: u256,
    data: []const u8,
    gas_limit: u64,
) !void {
    const s = try signLegacy(allocator, sender, nonce.*, to, value, data, gas_limit, 2_000_000_000);
    nonce.* += 1;
    try owned_raws.append(allocator, s.raw);
    try inputs.append(allocator, .{
        .decoded = s.decoded,
        .tx = tx_encoding.envelopeToLegacyLikeTx(s.decoded),
        .sender = sender.address,
        .raw = s.raw,
        .impersonated_legacy = false,
    });
}

fn buildFlatBlockInputs(
    allocator: std.mem.Allocator,
    senders: []const SenderKey,
    nonces: []u64,
    contract_a: primitives.Address,
    contract_b: primitives.Address,
    round: u64,
    owned_raws: *std.ArrayList([]u8),
    inputs: *std.ArrayList(parallel_exec.TxInput),
) !void {
    for (0..8) |i| {
        var data = @as([64]u8, @splat(0));
        data[31] = @intCast((i + round) % 8);
        const target = if ((i + round) % 2 == 0) contract_a else contract_b;
        try appendSignedTx(allocator, owned_raws, inputs, senders[i], &nonces[i], target, 0, &data, 250_000);
    }
    for (0..4) |i| {
        var data = @as([64]u8, @splat(0));
        data[31] = @intCast(round % 4);
        if (i == 2) data[63] = 1;
        const target = if (round % 2 == 0) contract_b else contract_a;
        try appendSignedTx(allocator, owned_raws, inputs, senders[i], &nonces[i], target, 0, &data, 250_000);
    }
    for (0..4) |i| {
        const dst = senders[(i + 1) % senders.len].address;
        const idx = i + 4;
        try appendSignedTx(allocator, owned_raws, inputs, senders[idx], &nonces[idx], dst, 500 + round, &.{}, 21_000);
    }
}

fn verifyFlatBlockParity(
    allocator: std.mem.Allocator,
    node_seq: *fullnode.FullNode,
    sm_seq: *state_manager.StateManager,
    node_par: *fullnode.FullNode,
    sm_par: *state_manager.StateManager,
    exec: *native_exec.NativeExecutor,
    pool: *parallel_exec.WorkerPool,
    par_reusable: *evm_backend.ReusableEvm,
    inputs: []const parallel_exec.TxInput,
    coinbase: primitives.Address,
    block_num: u64,
    parent_hash: [32]u8,
    block_hash: [32]u8,
) !void {
    const cfg = parallel_exec.ParallelConfig{
        .block_hash = block_hash,
        .parent_hash = parent_hash,
        .block_number = block_num,
        .block_gas_limit = 30_000_000,
        .max_block_blob_gas = null,
        .chain_id = 1,
        .validate_tx_chain_id = true,
        .hardfork = .CANCUN,
        .block_ctx = .{
            .chain_id = 1,
            .block_number = block_num,
            .block_timestamp = 1_700_000_000 + block_num * 12,
            .block_difficulty = 0,
            .block_prevrandao = 0,
            .block_coinbase = coinbase,
            .block_gas_limit = 30_000_000,
            .block_base_fee = 1_000_000_000,
            .blob_base_fee = 1,
        },
        .backend = .guillotine,
        .reusable_evm = par_reusable,
        .pq_precompiles = false,
        .record_touched = true,
        .force_parallel = true,
    };

    var seq_receipts = std.ArrayList(primitives.Receipt.Receipt).empty;
    defer {
        for (seq_receipts.items) |r| r.deinit(allocator);
        seq_receipts.deinit(allocator);
    }
    const seq_gas = try runSequential(allocator, sm_seq, inputs, cfg, &seq_receipts);
    const seq_root = try commitFlatBlock(node_seq, sm_seq, block_num, parent_hash, block_hash);

    var adapter = host_adapter.HostAdapter{ .state = sm_par };
    var par_receipts = std.ArrayList(primitives.Receipt.Receipt).empty;
    defer {
        for (par_receipts.items) |r| r.deinit(allocator);
        par_receipts.deinit(allocator);
    }
    const par_res = (try parallel_exec.executeBlockParallel(
        allocator,
        sm_par,
        &adapter,
        &node_par.flat,
        exec.executor(),
        pool,
        inputs,
        cfg,
        null,
        &par_receipts,
    )).?;
    const par_root = try commitFlatBlock(node_par, sm_par, block_num, parent_hash, block_hash);

    try std.testing.expectEqual(seq_gas, par_res.cumulative_gas_used);
    try std.testing.expect(par_res.committed_parallel >= 8);
    try std.testing.expectEqualSlices(u8, &seq_root, &par_root);
    const seq_rr = try block_builder.computeReceiptsRoot(allocator, seq_receipts.items);
    const par_rr = try block_builder.computeReceiptsRoot(allocator, par_receipts.items);
    try std.testing.expectEqualSlices(u8, &seq_rr, &par_rr);
}

test "parallel_exec across multiple cold FlatDb blocks matches sequential roots without scratch corruption" {
    const allocator = std.testing.allocator;
    const coinbase = primitives.Address.fromU256(0xFEE1);
    const contract_a = primitives.Address.fromU256(0xC0DE1);
    const contract_b = primitives.Address.fromU256(0xC0DE2);

    // Same-length bytecodes differing only in their increment constant (1 vs 2)
    // to exercise KV code loads and HostDatabase code-hash caching across blocks.
    const code_a = [_]u8{
        0x60, 0x20, 0x35, 0x60, 0x01, 0x14, 0x60, 0x1e, 0x57,
        0x60, 0x00, 0x35, 0x80, 0x54, 0x60, 0x01, 0x01, 0x80,
        0x82, 0x55, 0x60, 0x00, 0x52, 0x90, 0x60, 0x20, 0x60,
        0x00, 0xa1, 0x00, 0x5b, 0x60, 0x00, 0x60, 0x00, 0xfd,
    };
    var code_b = code_a;
    code_b[15] = 0x02;

    var senders: [8]SenderKey = undefined;
    for (0..8) |i| senders[i] = try makeSender(@intCast(i));

    var exec: native_exec.NativeExecutor = undefined;
    try exec.init(allocator, 4);
    defer exec.deinit();

    var mem_seq = kv_mod.MemKv.init(allocator);
    defer mem_seq.deinit();
    var mem_par = kv_mod.MemKv.init(allocator);
    defer mem_par.deinit();

    const opts = fullnode.Options{ .cache_bytes = 0, .max_unpersisted_layers = 1, .reorg_window = 0 };
    var node_seq = try fullnode.FullNode.open(allocator, mem_seq.backend(), exec.executor(), opts);
    defer node_seq.deinit();
    var node_par = try fullnode.FullNode.open(allocator, mem_par.backend(), exec.executor(), opts);
    defer node_par.deinit();

    var sm_seq = try state_manager.StateManager.init(allocator, null);
    defer sm_seq.deinit();
    var sm_par = try state_manager.StateManager.init(allocator, null);
    defer sm_par.deinit();

    const genesis_hash = makeBlockHash(0x11, 0);
    node_seq.attachStateManager(&sm_seq, node_seq.head_hash);
    node_par.attachStateManager(&sm_par, node_par.head_hash);
    const seq_g = try seedFlatState(
        &node_seq,
        &sm_seq,
        &senders,
        coinbase,
        contract_a,
        &code_a,
        contract_b,
        &code_b,
        genesis_hash,
    );
    const par_g = try seedFlatState(
        &node_par,
        &sm_par,
        &senders,
        coinbase,
        contract_a,
        &code_a,
        contract_b,
        &code_b,
        genesis_hash,
    );
    try std.testing.expectEqualSlices(u8, &seq_g, &par_g);

    var pool = parallel_exec.WorkerPool.init(allocator);
    defer pool.deinit();
    var par_reusable = evm_backend.ReusableEvm.init(allocator);
    defer par_reusable.deinit();

    var nonces = @as([8]u64, @splat(0));
    var parent_hash = genesis_hash;
    for (1..5) |block_num| {
        const block_hash = makeBlockHash(0x22, block_num);
        var owned_raws = std.ArrayList([]u8).empty;
        defer {
            for (owned_raws.items) |r| allocator.free(r);
            owned_raws.deinit(allocator);
        }
        var inputs = std.ArrayList(parallel_exec.TxInput).empty;
        defer {
            for (inputs.items) |*inp| inp.decoded.deinit(allocator);
            inputs.deinit(allocator);
        }
        try buildFlatBlockInputs(allocator, &senders, &nonces, contract_a, contract_b, block_num, &owned_raws, &inputs);
        try verifyFlatBlockParity(
            allocator,
            &node_seq,
            &sm_seq,
            &node_par,
            &sm_par,
            &exec,
            &pool,
            &par_reusable,
            inputs.items,
            coinbase,
            block_num,
            parent_hash,
            block_hash,
        );
        parent_hash = block_hash;
    }
}

test "canRunParallel keeps forks Guillotine does not implement on the serial path" {
    var exec: native_exec.NativeExecutor = undefined;
    try exec.init(std.testing.allocator, 4);
    defer exec.deinit();
    const Case = struct { fork: primitives.Hardfork, parallel: bool };
    const cases = [_]Case{
        .{ .fork = .BERLIN, .parallel = false },
        .{ .fork = .LONDON, .parallel = true },
        .{ .fork = .OSAKA, .parallel = true },
        .{ .fork = .AMSTERDAM, .parallel = false },
    };
    for (cases) |case| {
        try std.testing.expectEqual(
            case.parallel,
            parallel_exec.canRunParallel(64, case.fork, .guillotine, false, false, exec.executor()),
        );
    }
}

test "parallel_exec forced onto Amsterdam matches sequential receipts and transfer logs" {
    const allocator = std.testing.allocator;
    const coinbase = primitives.Address.fromU256(0xFEE2);
    const contract = primitives.Address.fromU256(0xC0DE3);
    // CALLER, SSTORE of 1 at that slot, STOP: every sender writes its own slot.
    const code = [_]u8{ 0x60, 0x01, 0x33, 0x55, 0x00 };

    var senders: [8]SenderKey = undefined;
    for (&senders, 0..) |*sender, i| sender.* = try makeSender(@intCast(i));
    var sm_seq = try state_manager.StateManager.init(allocator, null);
    defer sm_seq.deinit();
    var sm_par = try state_manager.StateManager.init(allocator, null);
    defer sm_par.deinit();
    for ([_]*state_manager.StateManager{ &sm_seq, &sm_par }) |sm| {
        for (senders, 0..) |sender, i| {
            try sm.setBalance(sender.address, 1_000_000_000_000_000_000);
            // An existing recipient: a new one would also pay for its account.
            try sm.setBalance(primitives.Address.fromU256(0xE0A00 + i), 1);
        }
        try sm.setCode(contract, &code);
    }

    var owned_raws = std.ArrayList([]u8).empty;
    defer {
        for (owned_raws.items) |raw| allocator.free(raw);
        owned_raws.deinit(allocator);
    }
    var inputs = std.ArrayList(parallel_exec.TxInput).empty;
    defer {
        for (inputs.items) |*input| input.decoded.deinit(allocator);
        inputs.deinit(allocator);
    }
    var nonces = @as([8]u64, @splat(0));
    for (senders, 0..) |sender, i| {
        try appendSignedTx(allocator, &owned_raws, &inputs, sender, &nonces[i], contract, 0, &.{}, 200_000);
        const to = primitives.Address.fromU256(0xE0A00 + i);
        try appendSignedTx(allocator, &owned_raws, &inputs, sender, &nonces[i], to, 700 + i, &.{}, 21_000);
    }

    const cfg = parallel_exec.ParallelConfig{
        .block_hash = @as([32]u8, @splat(0xcd)),
        .parent_hash = @as([32]u8, @splat(0xcc)),
        .block_number = 11,
        .block_gas_limit = 30_000_000,
        .max_block_blob_gas = null,
        .chain_id = 1,
        .validate_tx_chain_id = true,
        .hardfork = .AMSTERDAM,
        .block_ctx = .{
            .chain_id = 1,
            .block_number = 11,
            .block_timestamp = 1_800_000_000,
            .block_difficulty = 0,
            .block_prevrandao = 0,
            .block_coinbase = coinbase,
            .block_gas_limit = 30_000_000,
            .block_base_fee = 1_000_000_000,
            .blob_base_fee = 1,
        },
        .backend = .guillotine,
        .reusable_evm = null,
        .pq_precompiles = false,
        .record_touched = true,
        .force_parallel = true,
    };

    var seq_receipts = std.ArrayList(primitives.Receipt.Receipt).empty;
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
    var par_receipts = std.ArrayList(primitives.Receipt.Receipt).empty;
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
        null,
        &par_receipts,
    )).?;

    // 15000 + 5 (PUSH1, CALLER) + a cold new slot, then a 21000 transfer, per sender.
    try std.testing.expectEqual(@as(u64, 8 * (15_005 + 12_100 + 64 * 1_530 + 21_000)), seq_gas);
    try std.testing.expectEqual(seq_gas, par_res.cumulative_gas_used);
    try std.testing.expectEqual(@as(u32, 8), par_res.next_log_index);
    for (seq_receipts.items, par_receipts.items, 0..) |seq, par, i| {
        try std.testing.expectEqual(@as(usize, i % 2), seq.logs.len);
        try std.testing.expectEqual(seq.logs.len, par.logs.len);
    }
    const seq_rr = try block_builder.computeReceiptsRoot(allocator, seq_receipts.items);
    const par_rr = try block_builder.computeReceiptsRoot(allocator, par_receipts.items);
    try std.testing.expectEqualSlices(u8, &seq_rr, &par_rr);
}
