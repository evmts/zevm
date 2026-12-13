//! Per-transaction reset tests for the reused Guillotine backend
//! (`guillotine_backend.ReusableEvm`). Each test runs several transactions on
//! one `ReusableEvm`, the way the block builder and the thread-local backend
//! do, and checks that nothing from an earlier transaction leaks into a later
//! one.

const std = @import("std");
const primitives = @import("primitives");
const state_manager = @import("state-manager");
const evm_backend = @import("evm_backend.zig");
const guillotine_backend = @import("guillotine_backend.zig");
const host_adapter = @import("host_adapter.zig");

const caller_seed: u256 = 0x1000;
const target_seed: u256 = 0x200;
const call_gas: u64 = 100_000;

fn testRequest(
    host: *host_adapter.HostAdapter,
    hardfork: primitives.Hardfork,
    to: primitives.Address,
    code: []const u8,
) evm_backend.ExecutionRequest {
    return .{
        .host = host.hostInterface(),
        .hardfork = hardfork,
        .block_context = .{
            .chain_id = 1,
            .block_number = 10,
            .block_timestamp = 1_760_000_000,
            .block_difficulty = 0,
            .block_prevrandao = 0x11,
            .block_coinbase = primitives.Address.fromU256(0x300),
            .block_gas_limit = 30_000_000,
            .block_base_fee = 1,
            .blob_base_fee = 1,
            .block_hashes = &.{},
        },
        .caller = primitives.Address.fromU256(caller_seed),
        .to = to,
        .value = 0,
        .input = &.{},
        .gas = call_gas,
        .gas_price = 1,
        .code = code,
    };
}

fn osakaInstance(reusable: *guillotine_backend.ReusableEvm) !*guillotine_backend.EvmTypeFor(.OSAKA) {
    const raw = reusable.instances[@intFromEnum(guillotine_backend.CanonicalFork.OSAKA)] orelse
        return error.TestUnexpectedResult;
    return @ptrCast(@alignCast(raw));
}

/// Execute `request`, require success, and return the gas it used.
fn gasUsed(reusable: *guillotine_backend.ReusableEvm, request: evm_backend.ExecutionRequest) !u64 {
    var result = try reusable.execute(std.testing.allocator, request);
    defer result.deinit(std.testing.allocator);
    try std.testing.expect(result.success);
    return request.gas - result.gas_left;
}

/// Execute `request`, require success, and return its 32-byte output word.
fn outputWord(reusable: *guillotine_backend.ReusableEvm, request: evm_backend.ExecutionRequest) !u256 {
    var result = try reusable.execute(std.testing.allocator, request);
    defer result.deinit(std.testing.allocator);
    try std.testing.expect(result.success);
    try std.testing.expectEqual(@as(usize, 32), result.output.len);
    return std.mem.readInt(u256, result.output[0..32], .big);
}

test "ReusableEvm keeps one call-arena buffer within max_capacity across transactions" {
    const allocator = std.testing.allocator;
    var sm = try state_manager.StateManager.init(allocator, null);
    defer sm.deinit();
    var adapter = host_adapter.HostAdapter{ .state = &sm };

    const target = primitives.Address.fromU256(target_seed);
    // PUSH1 0x2a, PUSH1 0x00, MSTORE, PUSH1 0x20, PUSH1 0x00, RETURN
    const code = [_]u8{ 0x60, 0x2a, 0x60, 0x00, 0x52, 0x60, 0x20, 0x60, 0x00, 0xf3 };
    try sm.setCode(target, &code);

    var reusable = guillotine_backend.ReusableEvm.init(allocator);
    defer reusable.deinit();
    const request = testRequest(&adapter, .OSAKA, target, &code);

    try std.testing.expectEqual(@as(u256, 0x2a), try outputWord(&reusable, request));
    const evm = try osakaInstance(&reusable);
    const limit = evm.call_arena.max_capacity;
    try std.testing.expect(evm.call_arena.arena.queryCapacity() <= limit);
    const first_buffer = evm.call_arena.arena.state.buffer_list.first;
    try std.testing.expect(first_buffer != null);

    // Pinned Guillotine's own reset unmapped and remapped the whole arena on
    // every transaction because std's arena node exceeded `max_capacity`.
    for (0..3) |_| {
        try std.testing.expectEqual(@as(u256, 0x2a), try outputWord(&reusable, request));
        try std.testing.expect(evm.call_arena.arena.queryCapacity() <= limit);
        try std.testing.expectEqual(first_buffer, evm.call_arena.arena.state.buffer_list.first);
    }
}

test "ReusableEvm rewinds EIP-2929 warmth per transaction and keeps each fork's precompiles warm" {
    const allocator = std.testing.allocator;
    var sm = try state_manager.StateManager.init(allocator, null);
    defer sm.deinit();
    var adapter = host_adapter.HostAdapter{ .state = &sm };

    const target = primitives.Address.fromU256(target_seed);
    // PUSH2 0x0100, BALANCE, POP, PUSH2 0xbeef, BALANCE, POP, PUSH1 0x07, SLOAD, POP, STOP
    const code = [_]u8{
        0x61, 0x01, 0x00, 0x31, 0x50,
        0x61, 0xbe, 0xef, 0x31, 0x50,
        0x60, 0x07, 0x54, 0x50, 0x00,
    };
    try sm.setCode(target, &code);

    var reusable = guillotine_backend.ReusableEvm.init(allocator);
    defer reusable.deinit();
    const osaka = testRequest(&adapter, .OSAKA, target, &code);
    const cancun = testRequest(&adapter, .CANCUN, target, &code);

    // 3 PUSHes (9) + 3 POPs (6) + cold 0xbeef (2600) + cold slot 7 (2100),
    // plus 0x0100: warm P256VERIFY on Osaka (100), a cold account on Cancun (2600).
    const osaka_gas: u64 = 9 + 6 + 100 + 2600 + 2100;
    const cancun_gas: u64 = 9 + 6 + 2600 + 2600 + 2100;
    for (0..3) |_| {
        try std.testing.expectEqual(osaka_gas, try gasUsed(&reusable, osaka));
        try std.testing.expectEqual(cancun_gas, try gasUsed(&reusable, cancun));
    }
}

test "ReusableEvm sees code replaced between transactions, including EXTCODEHASH" {
    const allocator = std.testing.allocator;
    var sm = try state_manager.StateManager.init(allocator, null);
    defer sm.deinit();
    var adapter = host_adapter.HostAdapter{ .state = &sm };

    const target = primitives.Address.fromU256(target_seed);
    const prober = primitives.Address.fromU256(0x400);
    // PUSH1 v, PUSH1 0x00, MSTORE, PUSH1 0x20, PUSH1 0x00, RETURN
    const code_a = [_]u8{ 0x60, 0x2a, 0x60, 0x00, 0x52, 0x60, 0x20, 0x60, 0x00, 0xf3 };
    const code_b = [_]u8{ 0x60, 0x2b, 0x60, 0x00, 0x52, 0x60, 0x20, 0x60, 0x00, 0xf3 };
    // PUSH2 0x0200, EXTCODEHASH, PUSH1 0x00, MSTORE, PUSH1 0x20, PUSH1 0x00, RETURN
    const probe = [_]u8{ 0x61, 0x02, 0x00, 0x3f, 0x60, 0x00, 0x52, 0x60, 0x20, 0x60, 0x00, 0xf3 };
    try sm.setCode(prober, &probe);

    var reusable = guillotine_backend.ReusableEvm.init(allocator);
    defer reusable.deinit();

    for ([_][]const u8{ &code_a, &code_b, &code_a }) |code| {
        try sm.setCode(target, code);
        const expected_word: u256 = code[1];
        try std.testing.expectEqual(expected_word, try outputWord(&reusable, testRequest(&adapter, .OSAKA, target, code)));

        var expected_hash: [32]u8 = undefined;
        std.crypto.hash.sha3.Keccak256.hash(code, &expected_hash, .{});
        const hash_word = try outputWord(&reusable, testRequest(&adapter, .OSAKA, prober, &probe));
        try std.testing.expectEqual(std.mem.readInt(u256, &expected_hash, .big), hash_word);
    }
}

test "ReusableEvm runs request code for a target the host has no code for" {
    const allocator = std.testing.allocator;
    var sm = try state_manager.StateManager.init(allocator, null);
    defer sm.deinit();
    var adapter = host_adapter.HostAdapter{ .state = &sm };

    const target = primitives.Address.fromU256(target_seed);
    const code = [_]u8{ 0x60, 0x2c, 0x60, 0x00, 0x52, 0x60, 0x20, 0x60, 0x00, 0xf3 };

    var reusable = guillotine_backend.ReusableEvm.init(allocator);
    defer reusable.deinit();
    const request = testRequest(&adapter, .OSAKA, target, &code);
    try std.testing.expectEqual(@as(u256, 0x2c), try outputWord(&reusable, request));
    try std.testing.expectEqual(@as(u256, 0x2c), try outputWord(&reusable, request));
}

test "ReusableEvm clears Guillotine's state-dump trackers after each transaction" {
    const allocator = std.testing.allocator;
    var sm = try state_manager.StateManager.init(allocator, null);
    defer sm.deinit();
    var adapter = host_adapter.HostAdapter{ .state = &sm };

    const target = primitives.Address.fromU256(target_seed);
    // CALLVALUE, SLOAD, CALLVALUE, SSTORE (slot 0 <- slot 0's value), STOP
    const code = [_]u8{ 0x34, 0x54, 0x34, 0x55, 0x00 };
    try sm.setCode(target, &code);

    var reusable = guillotine_backend.ReusableEvm.init(allocator);
    defer reusable.deinit();
    _ = try gasUsed(&reusable, testRequest(&adapter, .OSAKA, target, &code));

    const evm = try osakaInstance(&reusable);
    try std.testing.expectEqual(@as(u32, 0), evm.touched_addresses.count());
    var slots_it = evm.touched_storage.valueIterator();
    while (slots_it.next()) |slots| try std.testing.expectEqual(@as(usize, 0), slots.count());
}

test "ReusableEvm routes pre-London Istanbul/Berlin to guillotine-mini and London+ to guillotine" {
    const allocator = std.testing.allocator;
    var sm = try state_manager.StateManager.init(allocator, null);
    defer sm.deinit();
    var adapter = host_adapter.HostAdapter{ .state = &sm };

    const target = primitives.Address.fromU256(target_seed);
    // PUSH2 0xbeef, BALANCE, POP, PUSH2 0xbeef, BALANCE, POP, STOP
    const code = [_]u8{
        0x61, 0xbe, 0xef, 0x31, 0x50,
        0x61, 0xbe, 0xef, 0x31, 0x50,
        0x00,
    };
    try sm.setCode(target, &code);

    var reusable = guillotine_backend.ReusableEvm.init(allocator);
    defer reusable.deinit();
    const istanbul_req = testRequest(&adapter, .ISTANBUL, target, &code);
    const berlin_req = testRequest(&adapter, .BERLIN, target, &code);
    const london_req = testRequest(&adapter, .LONDON, target, &code);
    try std.testing.expect(!guillotine_backend.handles(istanbul_req));
    try std.testing.expect(!guillotine_backend.handles(berlin_req));
    try std.testing.expect(guillotine_backend.handles(london_req));

    // Istanbul:       2*(PUSH2=3 + BALANCE=700 + POP=2) = 1410.
    // Berlin/London:  (3 + 2600 + 2) + (3 + 100 + 2)    = 2710.
    try std.testing.expectEqual(@as(u64, 1410), try gasUsed(&reusable, istanbul_req));
    try std.testing.expectEqual(@as(u64, 2710), try gasUsed(&reusable, berlin_req));
    try std.testing.expectEqual(@as(u64, 2710), try gasUsed(&reusable, london_req));
}

test "ReusableEvm prunes EIP-161 touched empty accounts and stale storage on London+" {
    const allocator = std.testing.allocator;
    var sm = try state_manager.StateManager.init(allocator, null);
    defer sm.deinit();
    var adapter = host_adapter.HostAdapter{ .state = &sm };

    const target = primitives.Address.fromU256(0xc0de);
    const empty_plain = primitives.Address.fromU256(0x0e4971);
    const empty_with_storage = primitives.Address.fromU256(0x0e4972);
    const untouched_empty = primitives.Address.fromU256(0x0e4973);

    // CALL(0, 0x0e4971, 0, 0, 0, 0, 0), POP, CALL(0, 0x0e4972, 0, 0, 0, 0, 0), STOP
    const code = [_]u8{
        0x60, 0x00, 0x80, 0x80, 0x80, 0x80, 0x62, 0x0e, 0x49, 0x71, 0x81, 0xf1, 0x50,
        0x60, 0x00, 0x80, 0x80, 0x80, 0x80, 0x62, 0x0e, 0x49, 0x72, 0x81, 0xf1, 0x00,
    };
    try sm.setCode(target, &code);
    try sm.setNonce(target, 1);
    try sm.setBalance(empty_plain, 0);
    try sm.setBalance(empty_with_storage, 0);
    try sm.setStorage(empty_with_storage, 1, 2);
    try sm.setBalance(untouched_empty, 0);

    var reusable = guillotine_backend.ReusableEvm.init(allocator);
    defer reusable.deinit();
    _ = try gasUsed(&reusable, testRequest(&adapter, .LONDON, target, &code));

    try std.testing.expect(sm.journaled_state.account_cache.get(empty_plain) == null);
    try std.testing.expect(sm.journaled_state.account_cache.get(empty_with_storage) == null);
    try std.testing.expectEqual(@as(u256, 0), try sm.getStorage(empty_with_storage, 1));
    try std.testing.expect(sm.journaled_state.account_cache.get(untouched_empty) != null);
}

test "ReusableEvm routes balance_changes tracing (eth_simulateV1 traceTransfers) to guillotine-mini" {
    const allocator = std.testing.allocator;
    var sm = try state_manager.StateManager.init(allocator, null);
    defer sm.deinit();
    var changes: std.ArrayList(host_adapter.HostAdapter.BalanceChange) = .{};
    defer changes.deinit(allocator);
    var adapter = host_adapter.HostAdapter{ .state = &sm, .balance_changes = &changes };

    const target = primitives.Address.fromU256(target_seed);
    const req = testRequest(&adapter, .CANCUN, target, &.{0x00});
    try std.testing.expect(!guillotine_backend.handles(req));
}

test "ReusableEvm executes bytecode over precompile override (eth_simulateV1 movePrecompileToAddress)" {
    const allocator = std.testing.allocator;
    var sm = try state_manager.StateManager.init(allocator, null);
    defer sm.deinit();
    var adapter = host_adapter.HostAdapter{ .state = &sm };

    const ecrecover_addr = primitives.Address.fromU256(1);
    // Bytecode returning 0x77 at 0x01 when 0x01 is overridden/moved.
    const code = [_]u8{ 0x60, 0x77, 0x60, 0x00, 0x52, 0x60, 0x20, 0x60, 0x00, 0xf3 };
    try sm.setCode(ecrecover_addr, &code);

    const disabled = [_]@import("guillotine_mini").PrecompileOverride{.{
        .address = ecrecover_addr,
        .execute = struct {
            fn exec(
                _: ?*anyopaque,
                _: std.mem.Allocator,
                _: []const u8,
                _: u64,
            ) anyerror!@import("guillotine_mini").PrecompileOutput {
                return .{ .output = &.{}, .gas_used = 0, .success = true };
            }
        }.exec,
        .context = null,
    }};

    var reusable = guillotine_backend.ReusableEvm.init(allocator);
    defer reusable.deinit();
    var req = testRequest(&adapter, .CANCUN, ecrecover_addr, &code);
    req.precompile_overrides = &disabled;
    try std.testing.expectEqual(@as(u256, 0x77), try outputWord(&reusable, req));
}

test "ReusableEvm reads cold account BALANCE from host without prior overlay load" {
    const allocator = std.testing.allocator;
    var sm = try state_manager.StateManager.init(allocator, null);
    defer sm.deinit();
    var adapter = host_adapter.HostAdapter{ .state = &sm };

    const target = primitives.Address.fromU256(target_seed);
    const coinbase = primitives.Address.fromU256(0x300);
    const expected_balance: u256 = 7_121_583_499_829_165_123;
    try sm.setBalance(coinbase, expected_balance);

    // COINBASE, BALANCE, PUSH0, MSTORE, PUSH1 32, PUSH0, RETURN
    const code = [_]u8{ 0x41, 0x31, 0x5f, 0x52, 0x60, 0x20, 0x5f, 0xf3 };
    try sm.setCode(target, &code);

    var reusable = guillotine_backend.ReusableEvm.init(allocator);
    defer reusable.deinit();
    const req = testRequest(&adapter, .OSAKA, target, &code);
    try std.testing.expectEqual(expected_balance, try outputWord(&reusable, req));
}

test "ReusableEvm matches guillotine-mini on EIP-7702 nested CALL gas and EXTCODESIZE" {
    const allocator = std.testing.allocator;

    const impl = primitives.Address.fromU256(0x7702a);
    const delegated = primitives.Address.fromU256(0x7702b);
    const entry = primitives.Address.fromU256(0x7702c);

    // Delegate implementation returns 0x42.
    const impl_code = [_]u8{ 0x60, 0x42, 0x5f, 0x52, 0x60, 0x20, 0x5f, 0xf3 };
    // EIP-7702 delegation designator: 0xef0100 || impl(20)
    var designator: [23]u8 = undefined;
    designator[0] = 0xef;
    designator[1] = 0x01;
    designator[2] = 0x00;
    @memcpy(designator[3..23], &impl.bytes);

    // Entry calls `delegated` (cold delegated + cold impl), checks EXTCODESIZE(delegated) == 23,
    // returns (returndata_word << 8) | extcodesize.
    const entry_code = [_]u8{
        // CALL(gas=50000, to=0x7702b, value=0, in=0, inLen=0, out=0, outLen=32)
        0x60, 0x20, 0x5f, 0x5f, 0x5f, 0x5f, 0x62, 0x07, 0x70, 0x2b, 0x61, 0xc3, 0x50, 0xf1, 0x50,
        // MLOAD(0) << 8 | EXTCODESIZE(0x7702b)
        0x62, 0x07, 0x70, 0x2b, 0x3b, 0x5f, 0x51, 0x60, 0x08, 0x1b, 0x17, 0x5f, 0x52, 0x60, 0x20,
        0x5f, 0xf3,
    };

    var sm_guil = try state_manager.StateManager.init(allocator, null);
    defer sm_guil.deinit();
    try sm_guil.setCode(impl, &impl_code);
    try sm_guil.setCode(delegated, &designator);
    try sm_guil.setCode(entry, &entry_code);
    var adapter_guil = host_adapter.HostAdapter{ .state = &sm_guil };

    var sm_mini = try state_manager.StateManager.init(allocator, null);
    defer sm_mini.deinit();
    try sm_mini.setCode(impl, &impl_code);
    try sm_mini.setCode(delegated, &designator);
    try sm_mini.setCode(entry, &entry_code);
    var adapter_mini = host_adapter.HostAdapter{ .state = &sm_mini };

    var reusable = guillotine_backend.ReusableEvm.init(allocator);
    defer reusable.deinit();
    const res_guil = try reusable.execute(allocator, testRequest(&adapter_guil, .OSAKA, entry, &entry_code));
    defer allocator.free(res_guil.output);

    const res_mini = try evm_backend.Backend.execute(.guillotine_mini, allocator, testRequest(&adapter_mini, .OSAKA, entry, &entry_code));
    defer allocator.free(res_mini.output);

    try std.testing.expectEqual(res_mini.success, res_guil.success);
    try std.testing.expectEqual(res_mini.gas_left, res_guil.gas_left);
    try std.testing.expectEqualSlices(u8, res_mini.output, res_guil.output);
    try std.testing.expectEqual(@as(u256, (0x42 << 8) | 23), std.mem.readInt(u256, res_guil.output[0..32], .big));
}

test "HostDatabase writeback tracks siblings, committed descendants, growth and transaction resets" {
    const a = std.testing.allocator;
    var sm = try state_manager.StateManager.init(a, null);
    defer sm.deinit();
    var adapter = host_adapter.HostAdapter{ .state = &sm };
    var db = guillotine_backend.HostDatabase.init(a);
    defer db.deinit();
    const target = primitives.Address.fromU256(target_seed);
    try sm.setStorage(target, 7, 13);
    db.resetForTx(adapter.hostInterface(), .OSAKA, target, &.{});
    const outer = try db.create_snapshot();
    try std.testing.expectEqual(@as(u256, 13), try db.get_storage(target.bytes, 7));
    try db.set_storage(target.bytes, 7, 16);
    try db.set_storage(target.bytes, 7, 17);
    try db.set_storage(target.bytes, 7, 17);
    try std.testing.expectEqual(@as(u256, 13), try sm.getStorage(target, 7));
    const child = try db.create_snapshot();
    try std.testing.expectEqual(@as(u256, 17), try db.get_storage(target.bytes, 7));
    try db.set_storage(target.bytes, 7, 18);
    const grandchild = try db.create_snapshot();
    try db.set_storage(target.bytes, 7, 19);
    for (100..1100) |i| try db.set_storage(target.bytes, i, i);
    try db.commit_snapshot(grandchild);
    try std.testing.expectEqual(@as(u256, 19), try db.get_storage(target.bytes, 7));
    try db.revert_to_snapshot(child);
    try std.testing.expectEqual(@as(u256, 17), try db.get_storage(target.bytes, 7));
    try std.testing.expectEqual(@as(u256, 0), try db.get_storage(target.bytes, 666));
    const sibling = try db.create_snapshot();
    try db.set_storage(target.bytes, 7, 21);
    try db.set_storage(target.bytes, 8, 9);
    try db.commit_snapshot(sibling);
    try std.testing.expectEqual(@as(u256, 21), try db.get_storage(target.bytes, 7));
    try db.set_storage(target.bytes, 7, 22);
    try db.revert_to_snapshot(outer);
    db.flushToHost();
    try std.testing.expectEqual(@as(u256, 13), try sm.getStorage(target, 7));
    try std.testing.expectEqual(@as(u256, 0), try sm.getStorage(target, 8));
    try db.set_storage(target.bytes, 7, 0);
    try db.set_storage(target.bytes, 8, 10);
    db.flushToHost();
    try std.testing.expectEqual(@as(u256, 0), try sm.getStorage(target, 7));
    try std.testing.expectEqual(@as(u256, 10), try sm.getStorage(target, 8));
    try sm.setStorage(target, 7, 99);
    db.resetForTx(adapter.hostInterface(), .PRAGUE, target, &.{});
    try std.testing.expectEqual(@as(u256, 99), try db.get_storage(target.bytes, 7));
}

test "HostDatabase restores previously unseen host slots across a reverted clear and rewrite" {
    const a = std.testing.allocator;
    var sm = try state_manager.StateManager.init(a, null);
    defer sm.deinit();
    var adapter = host_adapter.HostAdapter{ .state = &sm };
    var db = guillotine_backend.HostDatabase.init(a);
    defer db.deinit();
    const target = primitives.Address.fromU256(target_seed);
    try sm.setStorage(target, 2, 27);
    try sm.setStorage(target, 3, 38);
    db.resetForTx(adapter.hostInterface(), .OSAKA, target, &.{});
    const parent = try db.create_snapshot();
    try db.set_storage(target.bytes, 1, 11);
    const nested = try db.create_snapshot();
    try db.clear_account_storage(target.bytes);
    try std.testing.expectEqual(@as(u256, 0), try db.get_storage(target.bytes, 1));
    try db.set_storage(target.bytes, 2, 0);
    try db.set_storage(target.bytes, 3, 5);
    try db.revert_to_snapshot(nested);
    try std.testing.expectEqual(@as(u256, 11), try db.get_storage(target.bytes, 1));
    try std.testing.expectEqual(@as(u256, 27), try db.get_storage(target.bytes, 2));
    // A new write after rollback must compare to 38, not to the cleared zero.
    try db.set_storage(target.bytes, 3, 0);
    try db.commit_snapshot(parent);
    db.flushToHost();
    try std.testing.expectEqual(@as(u256, 0), try sm.getStorage(target, 3));
    try std.testing.expectEqual(@as(u256, 11), try sm.getStorage(target, 1));
}

test "ReusableEvm writeback preserves EIP-2200 restore refunds and EIP-2929 cold gas" {
    const a = std.testing.allocator;
    var sm = try state_manager.StateManager.init(a, null);
    defer sm.deinit();
    var adapter = host_adapter.HostAdapter{ .state = &sm };
    var evm = guillotine_backend.ReusableEvm.init(a);
    defer evm.deinit();
    const to = primitives.Address.fromU256(target_seed);
    // Store one into empty slot 0, read the dirty slot, restore zero and stop.
    const code = [_]u8{ 0x60, 1, 0x5f, 0x55, 0x5f, 0x54, 0x50, 0x5f, 0x5f, 0x55, 0x00 };
    try sm.setCode(to, &code);
    for ([_]primitives.Hardfork{ .PRAGUE, .OSAKA, .PRAGUE }) |fork| {
        var result = try evm.execute(a, testRequest(&adapter, fork, to, &code));
        defer result.deinit(a);
        try std.testing.expect(result.success);
        try std.testing.expectEqual(@as(u64, 22100 + 100 + 100 + 13), call_gas - result.gas_left);
        try std.testing.expectEqual(@as(u64, 19900), result.refund_counter);
        try std.testing.expectEqual(@as(u256, 0), try sm.getStorage(to, 0));
    }
}

test "HostDatabase presence index and dirty list survive nested snapshot permutations" {
    const a = std.testing.allocator;
    var sm = try state_manager.StateManager.init(a, null);
    defer sm.deinit();
    var adapter = host_adapter.HostAdapter{ .state = &sm };
    var db = guillotine_backend.HostDatabase.init(a);
    defer db.deinit();
    const target = primitives.Address.fromU256(target_seed);
    db.resetForTx(adapter.hostInterface(), .OSAKA, target, &.{});
    for (0..256) |i| _ = try db.get_storage(target.bytes, i);
    try std.testing.expectEqual(@as(usize, 0), db.dirty_slots.items.len);
    var prng = std.Random.DefaultPrng.init(0xd1_2026);
    const rng = prng.random();
    var model = [_]u256{0} ** 16;
    for (0..100) |_| {
        const before = model;
        const outer = try db.create_snapshot();
        for (0..4) |_| {
            const saved = model;
            const inner = try db.create_snapshot();
            if (rng.boolean()) {
                try db.clear_account_storage(target.bytes);
                @memset(&model, 0);
            }
            for (0..8) |_| {
                const i = rng.uintLessThan(usize, model.len);
                model[i] = rng.int(u4);
                try db.set_storage(target.bytes, i, model[i]);
            }
            if (rng.boolean()) {
                try db.revert_to_snapshot(inner);
                model = saved;
            } else try db.commit_snapshot(inner);
        }
        if (rng.boolean()) {
            try db.revert_to_snapshot(outer);
            model = before;
        } else try db.commit_snapshot(outer);
        try std.testing.expectEqual(!std.mem.allEqual(u256, &model, 0), try db.has_storage(target.bytes));
        try std.testing.expect(!try db.has_storage(primitives.Address.fromU256(target_seed + 1).bytes));
        try std.testing.expect(db.dirty_slots.items.len <= model.len);
        for (model, 0..) |value, i| try std.testing.expectEqual(value, try db.get_storage(target.bytes, i));
    }
    db.flushToHost();
    for (model, 0..) |value, i| try std.testing.expectEqual(value, try sm.getStorage(target, i));
}
