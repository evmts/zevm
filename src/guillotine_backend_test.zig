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
    while (slots_it.next()) |slots| try std.testing.expectEqual(@as(usize, 0), slots.items.len);
}
