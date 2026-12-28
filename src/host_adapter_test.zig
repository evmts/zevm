const std = @import("std");
const primitives = @import("primitives");
const state_manager = @import("state-manager");
const host_adapter = @import("host_adapter.zig");
const telemetry = @import("telemetry.zig");

test "host adapter get/set balance" {
    var sm = try state_manager.StateManager.init(std.testing.allocator, null);
    defer sm.deinit();

    var adapter = host_adapter.HostAdapter{ .state = &sm };
    const host = adapter.hostInterface();

    const addr = primitives.Address{ .bytes = [_]u8{0x11} ++ [_]u8{0} ** 19 };

    // Default balance should be 0
    try std.testing.expectEqual(@as(u256, 0), host.getBalance(addr));

    // Set and get balance
    host.setBalance(addr, 1000);
    try std.testing.expectEqual(@as(u256, 1000), host.getBalance(addr));
}

test "host adapter get/set nonce" {
    var sm = try state_manager.StateManager.init(std.testing.allocator, null);
    defer sm.deinit();

    var adapter = host_adapter.HostAdapter{ .state = &sm };
    const host = adapter.hostInterface();

    const addr = primitives.Address{ .bytes = [_]u8{0x22} ++ [_]u8{0} ** 19 };

    try std.testing.expectEqual(@as(u64, 0), host.getNonce(addr));

    host.setNonce(addr, 42);
    try std.testing.expectEqual(@as(u64, 42), host.getNonce(addr));
}

test "host adapter get/set storage" {
    var sm = try state_manager.StateManager.init(std.testing.allocator, null);
    defer sm.deinit();

    var adapter = host_adapter.HostAdapter{ .state = &sm };
    const host = adapter.hostInterface();

    const addr = primitives.Address{ .bytes = [_]u8{0x33} ++ [_]u8{0} ** 19 };
    const slot: u256 = 7;

    try std.testing.expectEqual(@as(u256, 0), host.getStorage(addr, slot));

    host.setStorage(addr, slot, 999);
    try std.testing.expectEqual(@as(u256, 999), host.getStorage(addr, slot));
}

test "host adapter get/set code" {
    var sm = try state_manager.StateManager.init(std.testing.allocator, null);
    defer sm.deinit();

    var adapter = host_adapter.HostAdapter{ .state = &sm };
    const host = adapter.hostInterface();

    const addr = primitives.Address{ .bytes = [_]u8{0x44} ++ [_]u8{0} ** 19 };
    const bytecode = [_]u8{ 0x60, 0x00, 0x60, 0x00, 0xfd };

    try std.testing.expectEqual(@as(usize, 0), host.getCode(addr).len);

    host.setCode(addr, &bytecode);
    try std.testing.expectEqualSlices(u8, &bytecode, host.getCode(addr));
}

test "host adapter checkpoint and revert" {
    var sm = try state_manager.StateManager.init(std.testing.allocator, null);
    defer sm.deinit();

    var adapter = host_adapter.HostAdapter{ .state = &sm };
    const host = adapter.hostInterface();

    const addr = primitives.Address{ .bytes = [_]u8{0x55} ++ [_]u8{0} ** 19 };

    host.setBalance(addr, 100);
    try sm.checkpoint();

    host.setBalance(addr, 200);
    try std.testing.expectEqual(@as(u256, 200), host.getBalance(addr));

    sm.revert();
    try std.testing.expectEqual(@as(u256, 100), host.getBalance(addr));
}

test "host adapter multiple addresses independent" {
    var sm = try state_manager.StateManager.init(std.testing.allocator, null);
    defer sm.deinit();

    var adapter = host_adapter.HostAdapter{ .state = &sm };
    const host = adapter.hostInterface();

    const addr1 = primitives.Address{ .bytes = [_]u8{0x01} ++ [_]u8{0} ** 19 };
    const addr2 = primitives.Address{ .bytes = [_]u8{0x02} ++ [_]u8{0} ** 19 };

    host.setBalance(addr1, 100);
    host.setBalance(addr2, 200);

    try std.testing.expectEqual(@as(u256, 100), host.getBalance(addr1));
    try std.testing.expectEqual(@as(u256, 200), host.getBalance(addr2));
}

test "host adapter read failures set host error" {
    var fork_backend = try state_manager.ForkBackend.init(std.testing.allocator, "latest", .{});
    defer fork_backend.deinit();

    var sm = try state_manager.StateManager.init(std.testing.allocator, &fork_backend);
    defer sm.deinit();

    var adapter = host_adapter.HostAdapter{ .state = &sm };
    const host = adapter.hostInterface();

    const addr = primitives.Address{ .bytes = [_]u8{0x66} ++ [_]u8{0} ** 19 };

    try std.testing.expectEqual(@as(u256, 0), host.getBalance(addr));
    try expectHostError(&adapter, .rpc_pending);
    adapter.clearHostError();

    try std.testing.expectEqual(@as(u64, 0), host.getNonce(addr));
    try expectHostError(&adapter, .rpc_pending);
    adapter.clearHostError();

    try std.testing.expectEqual(@as(usize, 0), host.getCode(addr).len);
    try expectHostError(&adapter, .rpc_pending);
    adapter.clearHostError();

    try std.testing.expectEqual(@as(u256, 0), host.getStorage(addr, 7));
    try expectHostError(&adapter, .rpc_pending);
}

test "host adapter write failures set host error" {
    var failing_allocator = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var sm = try state_manager.StateManager.init(failing_allocator.allocator(), null);
    defer sm.deinit();

    var adapter = host_adapter.HostAdapter{ .state = &sm };
    const host = adapter.hostInterface();

    const addr = primitives.Address{ .bytes = [_]u8{0x77} ++ [_]u8{0} ** 19 };
    const code = [_]u8{ 0x60, 0x00 };

    failing_allocator.fail_index = failing_allocator.alloc_index;

    host.setBalance(addr, 1);
    try expectHostError(&adapter, .out_of_memory);
    adapter.clearHostError();

    host.setNonce(addr, 1);
    try expectHostError(&adapter, .out_of_memory);
    adapter.clearHostError();

    host.setCode(addr, &code);
    try expectHostError(&adapter, .out_of_memory);
    adapter.clearHostError();

    host.setStorage(addr, 1, 1);
    try expectHostError(&adapter, .out_of_memory);
}

test "host adapter direct methods propagate errors" {
    var fork_backend = try state_manager.ForkBackend.init(std.testing.allocator, "latest", .{});
    defer fork_backend.deinit();

    var sm = try state_manager.StateManager.init(std.testing.allocator, &fork_backend);
    defer sm.deinit();

    var adapter = host_adapter.HostAdapter{ .state = &sm };
    const addr = primitives.Address{ .bytes = [_]u8{0x88} ++ [_]u8{0} ** 19 };

    try std.testing.expectError(error.RpcPending, adapter.getBalance(addr));
    try std.testing.expectEqual(@as(?host_adapter.HostAdapter.HostError, null), adapter.getHostError());
}

test "host adapter accountExists follows EIP-161 non-emptiness, not cache presence" {
    var sm = try state_manager.StateManager.init(std.testing.allocator, null);
    defer sm.deinit();

    var adapter = host_adapter.HostAdapter{ .state = &sm };
    const host = adapter.hostInterface();
    const absent = primitives.Address{ .bytes = [_]u8{0x99} ++ [_]u8{0} ** 19 };
    const touched_empty = primitives.Address{ .bytes = [_]u8{0xaa} ++ [_]u8{0} ** 19 };
    const with_nonce = primitives.Address{ .bytes = [_]u8{0xbb} ++ [_]u8{0} ** 19 };
    const with_code = primitives.Address{ .bytes = [_]u8{0xcc} ++ [_]u8{0} ** 19 };
    const with_balance = primitives.Address{ .bytes = [_]u8{0xdd} ++ [_]u8{0} ** 19 };
    const storage_only = primitives.Address{ .bytes = [_]u8{0xee} ++ [_]u8{0} ** 19 };
    const code = [_]u8{0x00};

    try std.testing.expect(!try adapter.accountExists(absent));
    try std.testing.expect(try adapter.accountIsEmpty(absent));

    // A zero-value write creates a cache entry but not an account.
    try sm.setBalance(touched_empty, 0);
    try std.testing.expect(sm.journaled_state.account_cache.has(touched_empty));
    try std.testing.expect(!try adapter.accountExists(touched_empty));
    try std.testing.expect(!host.accountExists(touched_empty));
    try std.testing.expect(try adapter.accountIsEmpty(touched_empty));

    try sm.setNonce(with_nonce, 1);
    try std.testing.expect(try adapter.accountExists(with_nonce));
    try std.testing.expect(!try adapter.accountIsEmpty(with_nonce));

    try sm.setBalance(with_balance, 1);
    try std.testing.expect(try adapter.accountExists(with_balance));

    try sm.setCode(with_code, &code);
    try std.testing.expect(try adapter.accountExists(with_code));
    try std.testing.expect(!try adapter.accountIsEmpty(with_code));

    // Storage or cleared code alone does not make an account exist.
    try sm.setStorage(storage_only, 1, 2);
    try sm.setCode(storage_only, &.{});
    try std.testing.expect(!try adapter.accountExists(storage_only));
    try std.testing.expectEqual(@as(?host_adapter.HostAdapter.HostError, null), adapter.getHostError());
}

test "host adapter accountExists includes empty accounts before EIP-161" {
    var sm = try state_manager.StateManager.init(std.testing.allocator, null);
    defer sm.deinit();

    var adapter = host_adapter.HostAdapter{ .state = &sm, .empty_accounts_exist = true };
    const host = adapter.hostInterface();
    const absent = primitives.Address{ .bytes = [_]u8{0x99} ++ [_]u8{0} ** 19 };
    const empty = primitives.Address{ .bytes = [_]u8{0xaa} ++ [_]u8{0} ** 19 };

    // Reading an absent account does not create it.
    try std.testing.expectEqual(@as(u256, 0), host.getBalance(absent));
    try std.testing.expectEqual(@as(u64, 0), host.getNonce(absent));
    try std.testing.expectEqual(@as(usize, 0), host.getCode(absent).len);
    try std.testing.expectEqual(@as(u256, 0), host.getStorage(absent, 7));
    try std.testing.expect(!host.accountExists(absent));

    try sm.checkpoint();
    host.setBalance(empty, 0);
    try std.testing.expect(host.accountExists(empty));
    try std.testing.expect(try adapter.accountIsEmpty(empty));
    sm.revert();
    try std.testing.expect(!host.accountExists(empty));

    host.setBalance(empty, 0);
    host.deleteAccount(empty);
    try std.testing.expect(!host.accountExists(empty));
    try std.testing.expectEqual(@as(?host_adapter.HostAdapter.HostError, null), adapter.getHostError());
}

test "host adapter deleteAccount clears the account and is undone by revert" {
    var sm = try state_manager.StateManager.init(std.testing.allocator, null);
    defer sm.deinit();

    var adapter = host_adapter.HostAdapter{ .state = &sm };
    const host = adapter.hostInterface();
    const doomed = primitives.Address{ .bytes = [_]u8{0x5d} ++ [_]u8{0} ** 19 };
    const bystander = primitives.Address{ .bytes = [_]u8{0x5e} ++ [_]u8{0} ** 19 };
    const code = [_]u8{ 0x60, 0x00, 0xff };

    try sm.setBalance(doomed, 1234);
    try sm.setNonce(doomed, 7);
    try sm.setCode(doomed, &code);
    try sm.setStorage(doomed, 1, 0xaaaa);
    try sm.setStorage(doomed, 2, 0xbbbb);
    try sm.setBalance(bystander, 55);
    try sm.setStorage(bystander, 1, 0xcccc);

    try sm.checkpoint();
    host.deleteAccount(doomed);
    try std.testing.expectEqual(@as(?host_adapter.HostAdapter.HostError, null), adapter.getHostError());

    try std.testing.expect(!try adapter.accountExists(doomed));
    try std.testing.expect(try adapter.accountIsEmpty(doomed));
    try std.testing.expectEqual(@as(u256, 0), try sm.getBalance(doomed));
    try std.testing.expectEqual(@as(u64, 0), try sm.getNonce(doomed));
    try std.testing.expectEqual(@as(usize, 0), (try sm.getCode(doomed)).len);
    try std.testing.expectEqual(@as(u256, 0), try sm.getStorage(doomed, 1));
    try std.testing.expectEqual(@as(u256, 0), try sm.getStorage(doomed, 2));
    try std.testing.expectEqual(@as(u256, 55), try sm.getBalance(bystander));
    try std.testing.expectEqual(@as(u256, 0xcccc), try sm.getStorage(bystander, 1));

    // The enclosing frame reverts: the deletion must be undone in full.
    sm.revert();
    try std.testing.expect(try adapter.accountExists(doomed));
    try std.testing.expectEqual(@as(u256, 1234), try sm.getBalance(doomed));
    try std.testing.expectEqual(@as(u64, 7), try sm.getNonce(doomed));
    try std.testing.expectEqualSlices(u8, &code, try sm.getCode(doomed));
    try std.testing.expectEqual(@as(u256, 0xaaaa), try sm.getStorage(doomed, 1));
    try std.testing.expectEqual(@as(u256, 0xbbbb), try sm.getStorage(doomed, 2));

    // A committed deletion sticks.
    try sm.checkpoint();
    try adapter.deleteAccount(doomed);
    sm.commit();
    try std.testing.expect(!try adapter.accountExists(doomed));
    try std.testing.expectEqual(@as(u256, 0), try sm.getStorage(doomed, 1));
    try std.testing.expect(!sm.journaled_state.account_cache.has(doomed));
}

fn expectHostError(adapter: *const host_adapter.HostAdapter, expected: host_adapter.HostAdapter.HostError) !void {
    try std.testing.expect(adapter.getHostError() != null);
    try std.testing.expectEqual(expected, adapter.getHostError().?);
}

test "host adapter EIP-7610 accountHasStorage detects local and remote storage" {
    var sm = try state_manager.StateManager.init(std.testing.allocator, null);
    defer sm.deinit();

    var adapter = host_adapter.HostAdapter{ .state = &sm };
    const host = adapter.hostInterface();
    const addr = primitives.Address{ .bytes = [_]u8{0x76} ++ [_]u8{0} ** 19 };

    try std.testing.expect(!adapter.accountHasStorage(addr));
    try std.testing.expect(!host.accountHasStorage(addr));

    // Writing a non-zero slot makes accountHasStorage true.
    try sm.setStorage(addr, 42, 0xbeef);
    try std.testing.expect(adapter.accountHasStorage(addr));
    try std.testing.expect(host.accountHasStorage(addr));

    // Clearing the slot back to zero makes accountHasStorage false.
    try sm.setStorage(addr, 42, 0);
    try std.testing.expect(!adapter.accountHasStorage(addr));
    try std.testing.expect(!host.accountHasStorage(addr));

    // Re-populating and deleting clears storage again.
    try sm.setStorage(addr, 99, 1);
    try std.testing.expect(host.accountHasStorage(addr));
    host.deleteAccount(addr);
    try std.testing.expect(!host.accountHasStorage(addr));
}

test "host adapter fork deleteAccount suppresses unseen remote slots and reverts cleanly" {
    var fork_backend = try state_manager.ForkBackend.init(std.testing.allocator, "latest", .{});
    defer fork_backend.deinit();

    const MockCtx = struct {
        fork: *state_manager.ForkBackend,

        fn resolve(context: ?*anyopaque) !void {
            const ctx: *@This() = @ptrCast(@alignCast(context.?));
            while (ctx.fork.nextRequest()) |req| {
                switch (req.kind) {
                    .account_proof => {
                        try ctx.fork.continueRequest(
                            req.id,
                            "{\"nonce\":\"0x0\",\"balance\":\"0x0\",\"storageHash\":\"0x1111111111111111111111111111111111111111111111111111111111111111\"}",
                        );
                    },
                    .storage_proof => {
                        try ctx.fork.continueRequest(
                            req.id,
                            "{\"nonce\":\"0x0\",\"balance\":\"0x0\",\"storageHash\":\"0x1111111111111111111111111111111111111111111111111111111111111111\",\"storageProof\":[{\"key\":\"0x1\",\"value\":\"0xdead\"},{\"key\":\"0x2\",\"value\":\"0xcafe\"}]}",
                        );
                    },
                    .code => {
                        try ctx.fork.continueRequest(req.id, "\"0x\"");
                    },
                }
            }
        }
    };

    var mock = MockCtx{ .fork = &fork_backend };
    fork_backend.sync_resolver = .{ .context = &mock, .resolve = MockCtx.resolve };

    var sm = try state_manager.StateManager.init(std.testing.allocator, &fork_backend);
    defer sm.deinit();

    var adapter = host_adapter.HostAdapter{ .state = &sm };
    const host = adapter.hostInterface();
    const addr = primitives.Address{ .bytes = [_]u8{0x91} ++ [_]u8{0} ** 19 };

    // Before deletion: remote storage_root is non-empty (EIP-7610 collision).
    try std.testing.expect(host.accountHasStorage(addr));
    try std.testing.expectEqual(@as(u256, 0xdead), host.getStorage(addr, 1));
    // Slot 2 has NOT been read into local storage_cache yet.

    try sm.checkpoint();
    host.deleteAccount(addr);
    try std.testing.expectEqual(@as(?host_adapter.HostAdapter.HostError, null), adapter.getHostError());

    // Both cached slot 1 and previously unseen remote slot 2 must read as 0.
    try std.testing.expect(!host.accountHasStorage(addr));
    try std.testing.expectEqual(@as(u256, 0), host.getStorage(addr, 1));
    try std.testing.expectEqual(@as(u256, 0), host.getStorage(addr, 2));

    // Writing a fresh slot after deletion makes accountHasStorage true again
    // while keeping unseen remote slots suppressed.
    host.setStorage(addr, 3, 0x1234);
    try std.testing.expect(host.accountHasStorage(addr));
    try std.testing.expectEqual(@as(u256, 0x1234), host.getStorage(addr, 3));
    try std.testing.expectEqual(@as(u256, 0), host.getStorage(addr, 2));

    // Reverting restores the remote storage visibility.
    sm.revert();
    try std.testing.expect(host.accountHasStorage(addr));
    try std.testing.expectEqual(@as(u256, 0xdead), host.getStorage(addr, 1));
    try std.testing.expectEqual(@as(u256, 0xcafe), host.getStorage(addr, 2));
}

test "host adapter vtable methods record block telemetry counters" {
    telemetry.reset();
    telemetry.setEnabled(true);
    defer {
        telemetry.setEnabled(false);
        telemetry.reset();
    }

    var sm = try state_manager.StateManager.init(std.testing.allocator, null);
    defer sm.deinit();

    var adapter = host_adapter.HostAdapter{ .state = &sm };
    const host = adapter.hostInterface();
    const addr = primitives.Address{ .bytes = [_]u8{0x42} ++ [_]u8{0} ** 19 };

    var scope = telemetry.BlockScope.begin(.build_block, 1);
    scope.attach();
    defer scope.cancel();

    _ = host.getBalance(addr);
    _ = host.getNonce(addr);
    _ = host.getCode(addr);
    _ = host.getStorage(addr, 1);
    host.setStorage(addr, 1, 77);
    host.setBalance(addr, 500);

    try std.testing.expectEqual(@as(u64, 2), scope.profile.host_account_reads);
    try std.testing.expectEqual(@as(u64, 1), scope.profile.host_code_reads);
    try std.testing.expectEqual(@as(u64, 1), scope.profile.host_sload_count);
    try std.testing.expectEqual(@as(u64, 1), scope.profile.host_sstore_count);
}

test "host adapter setBalance does not swallow getBalance error when tracking balance changes" {
    var fork_backend = try state_manager.ForkBackend.init(std.testing.allocator, "latest", .{});
    defer fork_backend.deinit();

    var sm = try state_manager.StateManager.init(std.testing.allocator, &fork_backend);
    defer sm.deinit();

    var changes = std.ArrayList(host_adapter.HostAdapter.BalanceChange){};
    defer changes.deinit(std.testing.allocator);

    var adapter = host_adapter.HostAdapter{
        .state = &sm,
        .balance_change_allocator = std.testing.allocator,
        .balance_changes = &changes,
    };
    const host = adapter.hostInterface();
    const addr = primitives.Address{ .bytes = [_]u8{0x89} ++ [_]u8{0} ** 19 };

    try std.testing.expectError(error.RpcPending, adapter.setBalance(addr, 100));
    try std.testing.expectEqual(@as(usize, 0), changes.items.len);

    host.setBalance(addr, 100);
    try expectHostError(&adapter, .rpc_pending);
    try std.testing.expectEqual(@as(usize, 0), changes.items.len);
}
