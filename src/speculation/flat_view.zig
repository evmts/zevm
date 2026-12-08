//! Parent state for one speculative worker, read from `FlatDb` without its
//! unsynchronized read cache.
//!
//! Each worker owns one `FlatViewBackend`. Its answers are the answers the
//! ordered thread's `FlatStateBackend` gives for the same tip.
const std = @import("std");
const primitives = @import("primitives");
const state_manager = @import("state-manager");
const flat_concurrent_reader = @import("../flat/concurrent_reader.zig");

pub const FlatViewBackend = struct {
    reader: flat_concurrent_reader.ConcurrentReader,
    allocator: std.mem.Allocator,
    scratch: std.ArrayList(u8) = .{},

    const vtable = state_manager.StateBackend.VTable{
        .getAccount = getAccount,
        .getStorage = getStorage,
        .getCode = getCode,
        .hasStorage = hasStorage,
    };

    pub fn init(allocator: std.mem.Allocator, reader: flat_concurrent_reader.ConcurrentReader) FlatViewBackend {
        return .{ .reader = reader, .allocator = allocator };
    }

    pub fn deinit(self: *FlatViewBackend) void {
        self.scratch.deinit(self.allocator);
        self.* = undefined;
    }

    pub fn backend(self: *FlatViewBackend) state_manager.StateBackend {
        return .{ .ptr = @ptrCast(self), .vtable = &vtable };
    }

    fn mapError(err: anyerror) state_manager.StateBackendError {
        return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.Corrupt => error.Corrupt,
            else => error.Io,
        };
    }

    fn getAccount(
        ptr: *anyopaque,
        address: primitives.Address,
    ) state_manager.StateBackendError!?state_manager.AccountState {
        const self: *FlatViewBackend = @ptrCast(@alignCast(ptr));
        const record = self.reader.getAccount(address.bytes, &self.scratch, self.allocator) catch |err|
            return mapError(err);
        const account = record orelse return null;
        return .{
            .nonce = account.nonce,
            .balance = account.balance,
            .storage_root = account.storage_root,
            .code_hash = account.code_hash,
        };
    }

    fn getStorage(ptr: *anyopaque, address: primitives.Address, slot: u256) state_manager.StateBackendError!u256 {
        const self: *FlatViewBackend = @ptrCast(@alignCast(ptr));
        return self.reader.getStorage(address.bytes, slot, &self.scratch, self.allocator) catch |err|
            return mapError(err);
    }

    fn getCode(
        ptr: *anyopaque,
        code_hash: [32]u8,
        out: *std.ArrayList(u8),
        allocator: std.mem.Allocator,
    ) state_manager.StateBackendError!bool {
        const self: *FlatViewBackend = @ptrCast(@alignCast(ptr));
        return self.reader.getCode(code_hash, out, allocator) catch |err| return mapError(err);
    }

    fn hasStorage(ptr: *anyopaque, address: primitives.Address) state_manager.StateBackendError!bool {
        const self: *FlatViewBackend = @ptrCast(@alignCast(ptr));
        return self.reader.hasStorage(address.bytes, &self.scratch, self.allocator) catch |err|
            return mapError(err);
    }
};

test "FlatViewBackend gives a StateManager the same answers as FlatStateBackend" {
    const allocator = std.testing.allocator;
    const kv_mod = @import("../platform/kv.zig");
    const flat_db = @import("../flat/flat_db.zig");
    const flat_keys = @import("../flat/keys.zig");
    const flat_layer = @import("../flat/layer.zig");
    const state_backend = @import("../fullnode/state_backend.zig");

    var mem = kv_mod.MemKv.init(allocator);
    defer mem.deinit();
    var db = try flat_db.FlatDb.open(allocator, mem.backend(), .{ .cache_bytes = 4096 });
    defer db.deinit();
    const alice = primitives.Address{ .bytes = [_]u8{0xa1} ** 20 };
    const code = "\x60\x2a";
    const code_hash = flat_keys.keccak256(code);
    const h0 = db.persistedMarker().hash;
    const h1 = [_]u8{1} ** 32;
    var layer = flat_layer.BlockLayer.init(allocator, 1, h1, h0, [_]u8{2} ** 32);
    try layer.putAccount(flat_keys.accountHash(alice.bytes), .{
        .nonce = 4,
        .balance = 777,
        .storage_root = [_]u8{0x99} ** 32,
        .code_hash = code_hash,
    });
    try layer.putStorage(flat_keys.storageKeyFromRaw(alice.bytes, 5), 888);
    try layer.putCode(code_hash, code);
    try db.pushLayer(layer);
    try db.flushTo(h1, true);

    var view_backend = FlatViewBackend.init(allocator, try flat_concurrent_reader.ConcurrentReader.init(&db, h1));
    defer view_backend.deinit();
    var view = try state_manager.StateManager.init(allocator, null);
    defer view.deinit();
    view.attachBackend(view_backend.backend());

    var ordered_backend = state_backend.FlatStateBackend.init(&db, h1);
    var ordered = try state_manager.StateManager.init(allocator, null);
    defer ordered.deinit();
    ordered.attachBackend(ordered_backend.backend());

    const bob = primitives.Address{ .bytes = [_]u8{0xb2} ** 20 };
    for ([_]primitives.Address{ alice, bob }) |address| {
        try std.testing.expectEqual(try ordered.getBalance(address), try view.getBalance(address));
        try std.testing.expectEqual(try ordered.getNonce(address), try view.getNonce(address));
        try std.testing.expectEqual(try ordered.getStorage(address, 5), try view.getStorage(address, 5));
        try std.testing.expectEqualSlices(u8, try ordered.getCode(address), try view.getCode(address));
        try std.testing.expectEqual(try ordered.hasStorage(address), try view.hasStorage(address));
        try std.testing.expectEqual(try ordered.accountPresence(address), try view.accountPresence(address));
    }
    try std.testing.expectEqual(@as(u256, 777), try view.getBalance(alice));
}
