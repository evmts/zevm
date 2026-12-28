//! Behavior tests for the `evm_backend` seam that must hold for every
//! built-in backend, including the optional Guillotine backend.
const std = @import("std");
const primitives = @import("primitives");
const guillotine_mini = @import("guillotine_mini");
const state_manager = @import("state-manager");
const evm_backend = @import("evm_backend.zig");
const host_adapter = @import("host_adapter.zig");

const OpcodeCounter = struct {
    opcodes: usize = 0,
    frames: usize = 0,

    const vtable = guillotine_mini.Inspector.VTable{ .onOpcode = onOpcode, .onEnter = onEnter };

    fn onOpcode(ptr: *anyopaque, _: guillotine_mini.inspector.OpcodeEvent) void {
        const self: *OpcodeCounter = @ptrCast(@alignCast(ptr));
        self.opcodes += 1;
    }

    fn onEnter(ptr: *anyopaque, _: guillotine_mini.inspector.FrameEnterEvent) void {
        const self: *OpcodeCounter = @ptrCast(@alignCast(ptr));
        self.frames += 1;
    }

    fn inspector(self: *OpcodeCounter) guillotine_mini.Inspector {
        return .{ .ptr = self, .vtable = &vtable };
    }
};

const block_context = guillotine_mini.BlockContext{
    .chain_id = 1,
    .block_number = 1,
    .block_timestamp = 1000,
    .block_difficulty = 0,
    .block_prevrandao = 0,
    .block_coinbase = primitives.Address.fromU256(3),
    .block_gas_limit = 30_000_000,
    .block_base_fee = 0,
    .blob_base_fee = 0,
};

// PUSH1 0x42 PUSH1 0x00 MSTORE8 PUSH1 0x01 PUSH1 0x00 RETURN
const return_0x42 = [_]u8{ 0x60, 0x42, 0x60, 0x00, 0x53, 0x60, 0x01, 0x60, 0x00, 0xf3 };

test "every built-in backend delivers inspector events and the same result" {
    const kinds = [_]evm_backend.BackendKind{ .guillotine_mini, .guillotine };
    var gas_left: [kinds.len]u64 = undefined;
    for (kinds, 0..) |kind, index| {
        var sm = try state_manager.StateManager.init(std.testing.allocator, null);
        defer sm.deinit();
        var adapter = host_adapter.HostAdapter{ .state = &sm };
        const target = primitives.Address.fromU256(0x1002);
        try sm.setCode(target, &return_0x42);

        var counter = OpcodeCounter{};
        var result = try evm_backend.fromKind(kind).execute(std.testing.allocator, .{
            .host = adapter.hostInterface(),
            .hardfork = .CANCUN,
            .block_context = block_context,
            .caller = primitives.Address.fromU256(0x1001),
            .to = target,
            .value = 0,
            .input = &.{},
            .gas = 100_000,
            .gas_price = 0,
            .code = &return_0x42,
            .inspector = counter.inspector(),
        });
        defer result.deinit(std.testing.allocator);

        try std.testing.expect(result.success);
        try std.testing.expectEqual(evm_backend.Evaluator.guillotine_mini, result.evaluator);
        try std.testing.expectEqualSlices(u8, &[_]u8{0x42}, result.output);
        // Six opcodes execute: PUSH1 PUSH1 MSTORE8 PUSH1 PUSH1 RETURN.
        try std.testing.expectEqual(@as(usize, 6), counter.opcodes);
        try std.testing.expectEqual(@as(usize, 1), counter.frames);
        gas_left[index] = result.gas_left;
    }
    try std.testing.expectEqual(gas_left[0], gas_left[1]);
}

test "built-in backends agree on gas and output without an inspector" {
    const kinds = [_]evm_backend.BackendKind{ .guillotine_mini, .guillotine };
    var gas_left: [kinds.len]u64 = undefined;
    for (kinds, 0..) |kind, index| {
        var sm = try state_manager.StateManager.init(std.testing.allocator, null);
        defer sm.deinit();
        var adapter = host_adapter.HostAdapter{ .state = &sm };
        const target = primitives.Address.fromU256(0x1002);
        try sm.setCode(target, &return_0x42);

        var result = try evm_backend.fromKind(kind).execute(std.testing.allocator, .{
            .host = adapter.hostInterface(),
            .hardfork = .CANCUN,
            .block_context = block_context,
            .caller = primitives.Address.fromU256(0x1001),
            .to = target,
            .value = 0,
            .input = &.{},
            .gas = 100_000,
            .gas_price = 0,
            .code = &return_0x42,
        });
        defer result.deinit(std.testing.allocator);
        try std.testing.expect(result.success);
        const expected: evm_backend.Evaluator = if (kind == .guillotine and evm_backend.guillotine_supported)
            .guillotine
        else
            .guillotine_mini;
        try std.testing.expectEqual(expected, result.evaluator);
        try std.testing.expectEqualSlices(u8, &[_]u8{0x42}, result.output);
        gas_left[index] = result.gas_left;
    }
    try std.testing.expectEqual(gas_left[0], gas_left[1]);
}

test "simulation records the actual evaluator and exact-budget revert across transfer tracing" {
    const a = std.testing.allocator;
    var sm = try state_manager.StateManager.init(a, null);
    defer sm.deinit();
    const target = primitives.Address.fromU256(0x1002);
    const code = [_]u8{ 0x60, 0, 0x60, 0, 0xfd };
    try sm.setCode(target, &code);
    var changes: std.ArrayList(host_adapter.HostAdapter.BalanceChange) = .empty;
    defer changes.deinit(a);
    var reusable = evm_backend.ReusableEvm.init(a);
    defer reusable.deinit();
    for ([_]primitives.Hardfork{ .BERLIN, .OSAKA, .AMSTERDAM }) |fork| {
        for ([_]bool{ false, true }) |trace| {
            var adapter = host_adapter.HostAdapter{
                .state = &sm,
                .balance_changes = if (trace) &changes else null,
                .balance_change_allocator = if (trace) a else null,
            };
            var result = try evm_backend.Backend.execute(.guillotine, a, .{
                .host = adapter.hostInterface(),
                .hardfork = fork,
                .block_context = block_context,
                .caller = primitives.Address.fromU256(0x1001),
                .to = target,
                .value = 0,
                .input = &.{},
                .gas = 6,
                .gas_price = 0,
                .code = &code,
                .reusable_evm = &reusable,
                .borrow_reusable_result = true,
                .capture_output = false,
            });
            defer result.deinit(a);
            const full = evm_backend.guillotine_supported and !trace and fork == .OSAKA;
            const expected: evm_backend.Evaluator = if (full) .guillotine else .guillotine_mini;
            try std.testing.expectEqual(expected, result.evaluator);
            try std.testing.expect(!result.success);
            try std.testing.expect(result.failure == .revert);
            try std.testing.expectEqual(@as(u64, 0), result.gas_left);
            try std.testing.expectEqual(@as(usize, 0), result.output.len);
        }
    }
}

test "ReusableEvm.init pins its bound allocator across transient per-call arenas" {
    var sm = try state_manager.StateManager.init(std.testing.allocator, null);
    defer sm.deinit();
    var adapter = host_adapter.HostAdapter{ .state = &sm };

    const caller = primitives.Address.fromU256(0x1001);
    const target = primitives.Address.fromU256(0x1002);
    // PUSH1 0x42 PUSH1 0x00 MSTORE8 PUSH1 0x01 PUSH1 0x00 RETURN
    const bytecode = [_]u8{ 0x60, 0x42, 0x60, 0x00, 0x53, 0x60, 0x01, 0x60, 0x00, 0xf3 };
    try sm.setCode(target, &bytecode);

    // `ReusableEvm` is the guillotine-mini instance cache, and borrowing its
    // arena is a guillotine-mini contract, so this test pins that backend.
    const mini: evm_backend.Backend = .guillotine_mini;
    var reusable = evm_backend.ReusableEvm.init(std.testing.allocator);
    defer reusable.deinit();

    const block_ctx = guillotine_mini.BlockContext{
        .chain_id = 1,
        .block_number = 1,
        .block_timestamp = 1000,
        .block_difficulty = 0,
        .block_prevrandao = 0,
        .block_coinbase = primitives.Address.fromU256(3),
        .block_gas_limit = 30_000_000,
        .block_base_fee = 0,
        .blob_base_fee = 0,
    };

    // First call uses a transient arena that is destroyed before the second call.
    {
        var transient = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer transient.deinit();

        var res1 = try mini.execute(transient.allocator(), .{
            .host = adapter.hostInterface(),
            .hardfork = .CANCUN,
            .block_context = block_ctx,
            .caller = caller,
            .to = target,
            .value = 0,
            .input = &.{},
            .gas = 100_000,
            .gas_price = 0,
            .code = &bytecode,
            .reusable_evm = &reusable,
            .borrow_reusable_result = true,
        });
        defer res1.deinit(transient.allocator());
        try std.testing.expect(res1.success);
        try std.testing.expect(!res1.owned);
        try std.testing.expectEqualSlices(u8, &[_]u8{0x42}, res1.output);
    }

    // Second call runs cleanly after the first call's arena is gone.
    var res2 = try mini.execute(std.testing.allocator, .{
        .host = adapter.hostInterface(),
        .hardfork = .CANCUN,
        .block_context = block_ctx,
        .caller = caller,
        .to = target,
        .value = 0,
        .input = &.{},
        .gas = 100_000,
        .gas_price = 0,
        .code = &bytecode,
        .reusable_evm = &reusable,
        .capture_output = false,
        .borrow_reusable_result = true,
    });
    defer res2.deinit(std.testing.allocator);
    try std.testing.expect(res2.success);
    try std.testing.expectEqual(@as(usize, 0), res2.output.len);
}
