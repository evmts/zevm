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
    const raw = reusable.instances[@backingInt(guillotine_backend.CanonicalFork.OSAKA)] orelse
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

/// `prefix` leaves one word on the stack; return it.
fn returnTop(comptime prefix: []const u8) []const u8 {
    // PUSH1 0, MSTORE, PUSH1 32, PUSH1 0, RETURN
    return prefix ++ [_]u8{ 0x60, 0x00, 0x52, 0x60, 0x20, 0x60, 0x00, 0xf3 };
}

test "ReusableEvm runs Amsterdam opcodes on guillotine-mini and rejects them on Osaka" {
    const allocator = std.testing.allocator;
    const target = primitives.Address.fromU256(target_seed);
    const Case = struct { code: []const u8, word: u256 };
    const cases = [_]Case{
        // EIP-7843 SLOTNUM. ZEVM has no slot source yet, so it reads 0.
        .{ .code = returnTop(&.{0x4b}), .word = 0 },
        // The next three programs come from the EIP-8024 test vectors.
        // DUPN 17 copies the bottom item, 1.
        .{ .code = returnTop(&([_]u8{ 0x60, 0x01, 0x60, 0x00 } ++ @as([15]u8, @splat(0x80)) ++ [_]u8{ 0xe6, 0x80 })), .word = 1 },
        // SWAPN 17 swaps the bottom item, 1, with the top item, 2.
        .{ .code = returnTop(&([_]u8{ 0x60, 0x01, 0x60, 0x00 } ++ @as([15]u8, @splat(0x80)) ++ [_]u8{ 0x60, 0x02, 0xe7, 0x80 })), .word = 1 },
        // EXCHANGE 1 2 turns [2, 1, 0] into [2, 0, 1]; two POPs expose the 1.
        .{ .code = returnTop(&.{ 0x60, 0x00, 0x60, 0x01, 0x60, 0x02, 0xe8, 0x8e, 0x50, 0x50 }), .word = 1 },
    };

    var reusable = guillotine_backend.ReusableEvm.init(allocator);
    defer reusable.deinit();
    for (cases) |case| {
        var sm = try state_manager.StateManager.init(allocator, null);
        defer sm.deinit();
        var adapter = host_adapter.HostAdapter{ .state = &sm };
        try sm.setCode(target, case.code);

        const amsterdam_req = testRequest(&adapter, .AMSTERDAM, target, case.code);
        try std.testing.expect(!guillotine_backend.handles(amsterdam_req));
        try std.testing.expectEqual(case.word, try outputWord(&reusable, amsterdam_req));

        // The same bytes stay undefined on Osaka, which Guillotine still runs.
        const osaka_req = testRequest(&adapter, .OSAKA, target, case.code);
        try std.testing.expect(guillotine_backend.handles(osaka_req));
        var osaka = try reusable.execute(allocator, osaka_req);
        defer osaka.deinit(allocator);
        try std.testing.expect(!osaka.success);
        try std.testing.expectEqual(@as(u64, 0), osaka.gas_left);
    }
}

test "every built-in backend charges Amsterdam gas for a new storage slot" {
    const allocator = std.testing.allocator;
    const target = primitives.Address.fromU256(target_seed);
    // PUSH1 1, PUSH1 0, SSTORE, STOP
    const code = [_]u8{ 0x60, 0x01, 0x60, 0x00, 0x55, 0x00 };
    const pushes = 6;
    const Case = struct { fork: primitives.Hardfork, gas: u64 };
    const cases = [_]Case{
        // EIP-2929 cold slot + EIP-2200 set.
        .{ .fork = .OSAKA, .gas = pushes + 2_100 + 20_000 },
        // EIP-8038 cold slot + STORAGE_WRITE, then EIP-8037 state gas (64 bytes at 1530).
        .{ .fork = .AMSTERDAM, .gas = pushes + 2_100 + 10_000 + 64 * 1_530 },
    };
    for (cases) |case| {
        for ([_]evm_backend.BackendKind{ .guillotine_mini, .guillotine }) |kind| {
            var sm = try state_manager.StateManager.init(allocator, null);
            defer sm.deinit();
            var adapter = host_adapter.HostAdapter{ .state = &sm };
            try sm.setCode(target, &code);
            var request = testRequest(&adapter, case.fork, target, &code);
            request.gas = 200_000;
            var result = try evm_backend.fromKind(kind).execute(allocator, request);
            defer result.deinit(allocator);
            try std.testing.expect(result.success);
            try std.testing.expectEqual(case.gas, request.gas - result.gas_left);
            try std.testing.expectEqual(@as(u256, 1), try sm.getStorage(target, 0));
        }
    }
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
    var changes: std.ArrayList(host_adapter.HostAdapter.BalanceChange) = .empty;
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
    var model = @as([16]u256, @splat(0));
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

test "HostDatabase fast-path hooks maintain epochs, dirty tracking, reverts, and cachedCode" {
    const a = std.testing.allocator;
    var sm = try state_manager.StateManager.init(a, null);
    defer sm.deinit();
    var adapter = host_adapter.HostAdapter{ .state = &sm };
    var db = guillotine_backend.HostDatabase.init(a);
    defer db.deinit();

    const target = primitives.Address.fromU256(target_seed);
    const delegated = primitives.Address.fromU256(target_seed + 1);
    const code = [_]u8{ 0x60, 0x01, 0x00 };
    const designator = [_]u8{ 0xef, 0x01, 0x00 } ++ target.bytes;
    try sm.setCode(target, &code);
    try sm.setCode(delegated, &designator);
    try sm.setStorage(target, 5, 42);

    db.resetForTx(adapter.hostInterface(), .OSAKA, target, &.{});
    try std.testing.expect(db.cachedCode(target.bytes) == null);
    _ = try db.get_account(target.bytes);
    const hit = db.cachedCode(target.bytes) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualSlices(u8, &code, hit.bytes);
    // EIP-7702 delegation designators must never enter `cachedCode`.
    _ = try db.get_account(delegated.bytes);
    try std.testing.expect(db.cachedCode(delegated.bytes) == null);

    // Deleting or reverting account invalidates `cachedCode`.
    const acc_snap = try db.create_snapshot();
    try db.delete_account(target.bytes);
    try std.testing.expect(db.cachedCode(target.bytes) == null);
    try db.revert_to_snapshot(acc_snap);
    try std.testing.expect(db.cachedCode(target.bytes) == null);

    // Warm-slot fast-path reads and in-place updates preserve undo logs & flush.
    const e0 = db.read_storage_entry_hashed(target.bytes, 5, 0);
    try std.testing.expectEqual(@as(u256, 42), e0.value);
    try std.testing.expect(e0.writable and e0.slot_ptr != null);
    // Zero<->non-zero transition returns false so caller updates nonzero counts.
    try std.testing.expect(!db.try_update_slot_fast(target.bytes, 5, e0.slot_ptr.?, 42, 0));

    const s1 = try db.create_snapshot();
    try std.testing.expect(db.try_update_slot_fast(target.bytes, 5, e0.slot_ptr.?, 42, 99));
    try std.testing.expectEqual(@as(u256, 99), db.read_storage_hashed(target.bytes, 5, 0));
    // Re-hashing via many inserts must bump `storage_epoch` to invalidate old pointers.
    const epoch_before = db.storage_epoch;
    for (10..200) |slot| _ = try db.set_absent_storage_hashed_ptr(target.bytes, slot, 0, slot);
    try std.testing.expect(db.storage_epoch != epoch_before);
    try db.revert_to_snapshot(s1);
    try std.testing.expectEqual(@as(u256, 42), db.read_storage_hashed(target.bytes, 5, 0));
    try std.testing.expectEqual(@as(u256, 0), db.read_storage_hashed(target.bytes, 150, 0));

    // Direct fast update without open snapshot flushes net change to host.
    const e1 = db.read_storage_entry_hashed(target.bytes, 5, 0);
    try std.testing.expect(db.try_update_slot_fast(target.bytes, 5, e1.slot_ptr.?, 42, 77));
    db.flushToHost();
    try std.testing.expectEqual(@as(u256, 77), try sm.getStorage(target, 5));
}

test "ReusableEvm with keccak_cache matches guillotine-mini on >=256B hot contract" {
    const a = std.testing.allocator;
    const caller = primitives.Address.fromU256(caller_seed);
    const target = primitives.Address.fromU256(target_seed);

    // Build a >= 256-byte contract with repeated SLOAD/SSTORE/KECCAK256 so it
    // qualifies for Tier 2 JIT admission (`min_code_bytes = 256`).
    var code_list = std.ArrayList(u8).empty;
    defer code_list.deinit(a);
    // Repeated KECCAK256(0, 64) + SLOAD/SSTORE across 8 iterations, padded with JUMPDESTs >= 260B.
    try code_list.appendSlice(a, &.{
        0x60, 0x08, // PUSH1 8
        0x5b, // JUMPDEST (pc=2)
        0x80, 0x15, 0x60, 0x20, 0x57, // DUP1 ISZERO PUSH1 32 JUMPI
        0x80, 0x5f, 0x52, // DUP1 PUSH0 MSTORE
        0x60, 0x40, 0x5f, 0x20, // PUSH1 64 PUSH0 KECCAK256 -> [i, key]
        0x80, 0x54, 0x60, 0x01, 0x01, // DUP1 SLOAD PUSH1 1 ADD
        0x90, 0x55, // SWAP1 SSTORE
        0x60, 0x01, 0x90, 0x03, // PUSH1 1 SWAP1 SUB
        0x60, 0x02, 0x56, // PUSH1 2 JUMP
        0x00, 0x00, 0x00,
        0x5b, // JUMPDEST (pc=32)
        0x50, 0x60, 0x20, 0x5f, 0xf3, // POP PUSH1 32 PUSH0 RETURN
    });
    while (code_list.items.len < 270) try code_list.append(a, 0x5b);

    var sm_mini = try state_manager.StateManager.init(a, null);
    defer sm_mini.deinit();
    try sm_mini.setBalance(caller, 1_000_000_000);
    try sm_mini.setCode(target, code_list.items);
    var ad_mini = host_adapter.HostAdapter{ .state = &sm_mini };

    var sm_g = try state_manager.StateManager.init(a, null);
    defer sm_g.deinit();
    try sm_g.setBalance(caller, 1_000_000_000);
    try sm_g.setCode(target, code_list.items);
    var ad_g = host_adapter.HostAdapter{ .state = &sm_g };

    var reusable = guillotine_backend.ReusableEvm.init(a);
    defer reusable.deinit();

    var req_mini = testRequest(&ad_mini, .OSAKA, target, code_list.items);
    req_mini.gas = 1_000_000;
    var req_g = testRequest(&ad_g, .OSAKA, target, code_list.items);
    req_g.gas = 1_000_000;

    // Warm dispatch and Keccak caches across transactions, including JIT where available.
    for (0..6) |_| {
        var rm = try evm_backend.Backend.execute(.guillotine_mini, a, req_mini);
        defer rm.deinit(a);
        var rg = try reusable.execute(a, req_g);
        defer rg.deinit(a);
        try std.testing.expectEqual(rm.success, rg.success);
        try std.testing.expectEqual(rm.gas_left, rg.gas_left);
        try std.testing.expectEqual(rm.refund_counter, rg.refund_counter);
        try std.testing.expectEqualSlices(u8, rm.output, rg.output);
    }
}

test "ReusableEvm KECCAK256 matches std Keccak256 across empty, 32B, 64B, single-block, and multi-block inputs" {
    const a = std.testing.allocator;
    const target = primitives.Address.fromU256(target_seed);
    // CALLDATASIZE PUSH0 PUSH0 CALLDATACOPY CALLDATASIZE PUSH0 KECCAK256 PUSH0 MSTORE PUSH1 32 PUSH0 RETURN
    const code = [_]u8{ 0x36, 0x5f, 0x5f, 0x37, 0x36, 0x5f, 0x20, 0x5f, 0x52, 0x60, 0x20, 0x5f, 0xf3 };

    var sm = try state_manager.StateManager.init(a, null);
    defer sm.deinit();
    try sm.setCode(target, &code);
    var adapter = host_adapter.HostAdapter{ .state = &sm };
    var reusable = guillotine_backend.ReusableEvm.init(a);
    defer reusable.deinit();

    var data: [420]u8 = undefined;
    for (&data, 0..) |*b, i| b.* = @truncate(i *% 37 +% 11);
    const lengths = [_]usize{ 0, 1, 31, 32, 33, 63, 64, 65, 87, 88, 135, 136, 137, 256, 420 };
    for (lengths) |len| {
        var req = testRequest(&adapter, .OSAKA, target, &code);
        req.input = data[0..len];
        req.gas = 500_000;
        var expected: [32]u8 = undefined;
        std.crypto.hash.sha3.Keccak256.hash(req.input, &expected, .{});
        const expected_word = std.mem.readInt(u256, &expected, .big);
        // Run twice to exercise both miss and keccak_cache hit paths.
        try std.testing.expectEqual(expected_word, try outputWord(&reusable, req));
        try std.testing.expectEqual(expected_word, try outputWord(&reusable, req));
    }
}

test "HostDatabase pointer rollback preserves unrelated parent writes after clear" {
    const a = std.testing.allocator;
    for ([_]bool{ false, true }) |mutate| {
        var sm = try state_manager.StateManager.init(a, null);
        defer sm.deinit();
        var adapter = host_adapter.HostAdapter{ .state = &sm };
        var db = guillotine_backend.HostDatabase.init(a);
        defer db.deinit();
        const parent = primitives.Address.fromU256(300);
        const child = primitives.Address.fromU256(301);
        db.resetForTx(adapter.hostInterface(), .OSAKA, parent, &.{});
        try db.set_storage(parent.bytes, 1, 42);
        const snapshot = try db.create_snapshot();
        try db.clear_account_storage(child.bytes);
        _ = try db.set_absent_storage_hashed_ptr(child.bytes, 1, 0, 0);
        if (mutate) try db.set_storage(child.bytes, 1, 9);
        try db.revert_to_snapshot(snapshot);
        db.flushToHost();
        try std.testing.expectEqual(@as(u256, 42), try sm.getStorage(parent, 1));
        try std.testing.expectEqual(@as(u256, 0), try sm.getStorage(child, 1));
    }
}

test "HostDatabase dirty and undo walks handle gaps, shared keys and changes of address" {
    const a = std.testing.allocator;
    var sm = try state_manager.StateManager.init(a, null);
    defer sm.deinit();
    var adapter = host_adapter.HostAdapter{ .state = &sm };
    var db = guillotine_backend.HostDatabase.init(a);
    defer db.deinit();
    const alice = primitives.Address.fromU256(target_seed);
    const bob = primitives.Address.fromU256(target_seed + 1);
    const high = @as(u256, 1) << 250;
    db.resetForTx(adapter.hostInterface(), .OSAKA, alice, &.{});
    const outer = try db.create_snapshot();
    // Interleaved read-only slots break the correspondence between dirty
    // list positions and dense map indices. Both accounts use the same keys.
    for (0..512) |i| {
        if (i % 7 == 0) _ = try db.get_storage(alice.bytes, high + i);
        try db.set_storage(alice.bytes, i, i + 1);
        if (i % 8 == 0) try db.set_storage(bob.bytes, i, i + 2);
    }
    const nested = try db.create_snapshot();
    for (0..512) |i| {
        const k = (i * 73) % 512;
        try db.set_storage(alice.bytes, k, 9000);
        if (k % 8 == 0) try db.set_storage(bob.bytes, k, 9999);
    }
    try db.clear_account_storage(bob.bytes);
    for (0..128) |i| try db.set_storage(bob.bytes, high + i, 1);
    try db.revert_to_snapshot(nested);
    try db.commit_snapshot(outer);
    db.flushToHost();
    for (0..512) |i| {
        try std.testing.expectEqual(@as(u256, i + 1), try sm.getStorage(alice, i));
        const expected: u256 = if (i % 8 == 0) i + 2 else 0;
        try std.testing.expectEqual(expected, try sm.getStorage(bob, i));
        try std.testing.expectEqual(@as(u256, 0), try sm.getStorage(bob, high + i));
    }
}

test "HostDatabase keeps colliding slot hashes distinct through growth, undo and recycling" {
    const a = std.testing.allocator;
    var sm = try state_manager.StateManager.init(a, null);
    defer sm.deinit();
    var adapter = host_adapter.HostAdapter{ .state = &sm };
    var db = guillotine_backend.HostDatabase.init(a);
    defer db.deinit();
    const target = primitives.Address.fromU256(target_seed);
    // A shared 32-bit AutoContext hash on little-endian Zig 0.17.1. Only
    // equality of the full keys is authoritative, on every architecture.
    const x = (@as(u256, 4031) << 191) | 4031;
    const y = (@as(u256, 31956) << 191) | 31956;
    if (@import("builtin").target.cpu.arch.endian() == .little) {
        const ctx = std.array_hash_map.AutoContext(u256).empty;
        try std.testing.expectEqual(ctx.hash(x), ctx.hash(y));
    }
    db.resetForTx(adapter.hostInterface(), .PRAGUE, target, &.{});
    try db.set_storage(target.bytes, x, 21);
    try db.set_storage(target.bytes, y, 42);
    for (0..1024) |i| try db.set_storage(target.bytes, i, i + 1);
    const snap = try db.create_snapshot();
    try db.set_storage(target.bytes, y, 0);
    try db.set_storage(target.bytes, x, 87);
    try db.revert_to_snapshot(snap);
    db.flushToHost();
    try std.testing.expectEqual(@as(u256, 21), try sm.getStorage(target, x));
    try std.testing.expectEqual(@as(u256, 42), try sm.getStorage(target, y));
    try sm.setStorage(target, x, 101);
    try sm.setStorage(target, y, 202);
    db.resetForTx(adapter.hostInterface(), .PRAGUE, target, &.{});
    // Both keys are absent from the recycled map. Undoing their first
    // writes after a clear must remove them so we reload the host values.
    const clear = try db.create_snapshot();
    try db.clear_account_storage(target.bytes);
    try db.set_storage(target.bytes, x, 7);
    try db.set_storage(target.bytes, y, 9);
    try std.testing.expectEqual(@as(u256, 7), try db.get_storage(target.bytes, x));
    try std.testing.expectEqual(@as(u256, 9), try db.get_storage(target.bytes, y));
    try db.revert_to_snapshot(clear);
    try std.testing.expectEqual(@as(u256, 202), try db.get_storage(target.bytes, y));
    try std.testing.expectEqual(@as(u256, 101), try db.get_storage(target.bytes, x));
}

test "KZG point evaluation initializes only the verifier and preserves gas, output and rejection" {
    const allocator = std.testing.allocator;
    const setup = @import("guillotine").kzg_setup;
    const full = @import("crypto").kzg_setup;
    setup.deinit(allocator);
    defer setup.deinit(allocator);
    const generation = setup.deinitGeneration();
    var sm = try state_manager.StateManager.init(allocator, null);
    defer sm.deinit();
    var adapter = host_adapter.HostAdapter{ .state = &sm };
    var evm = guillotine_backend.ReusableEvm.init(allocator);
    defer evm.deinit();

    // EIP-4844 verify_kzg_proof_case_correct_proof_1_0, constant polynomial 2.
    var input = @as([192]u8, @splat(0));
    input[95] = 2;
    _ = try std.fmt.hexToBytes(input[96..144], "a572cbea904d67468808c8eb50a9450c9721db309128012543902d0ac358a62ae28f75bb8f1c7c42c39a8c5529bf0f4e");
    input[144] = 0xc0;
    std.crypto.hash.sha2.Sha256.hash(input[96..144], input[0..32], .{});
    input[0] = 1;
    var req = testRequest(&adapter, .CANCUN, primitives.Address.fromU256(10), &.{});
    req.input = &input;
    req.gas = 50_000;
    {
        var result = try evm.execute(allocator, req);
        defer result.deinit(allocator);
        try std.testing.expect(result.success);
        try std.testing.expectEqual(@as(u64, 0), result.gas_left);
        try std.testing.expectEqual(@as(usize, 64), result.output.len);
        try std.testing.expectEqual(@as(u256, 4096), std.mem.readInt(u256, result.output[0..32], .big));
        const modulus = 0x73eda753299d7d483339d80809a1d80553bda402fffe5bfeffffffff00000001;
        try std.testing.expectEqual(@as(u256, modulus), std.mem.readInt(u256, result.output[32..64], .big));
    }
    try std.testing.expect(setup.isInitialized());
    try std.testing.expect(!full.isInitialized());
    input[95] ^= 1;
    {
        var result = try evm.execute(allocator, req);
        defer result.deinit(allocator);
        try std.testing.expect(!result.success);
        try std.testing.expectEqual(@as(u64, 0), result.gas_left);
        try std.testing.expectEqual(@as(usize, 0), result.output.len);
    }
    try std.testing.expect(!full.isInitialized());
    setup.deinit(allocator);
    try std.testing.expect(!setup.isInitialized());
    try std.testing.expectEqual(generation +% 1, setup.deinitGeneration());
    input[95] ^= 1;
    try std.testing.expectError(error.EvmInitError, evm.execute(allocator, req));
    try setup.initPointEval();
    try std.testing.expectEqual(@as(u64, 50_000), try gasUsed(&evm, req));
    try std.testing.expect(!full.isInitialized());
}
