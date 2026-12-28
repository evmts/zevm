//! Pluggable Ethereum world-state store abstraction.
//!
//! Mirrors Guillotine Mini's dual pattern:
//! - **Comptime static dispatch** via `checkStateStore(comptime S: type)` for
//!   zero-overhead hot-path specialization (`Node(comptime config)`).
//! - **Fat-pointer VTable** via `StateStoreInterface` for runtime polymorphism
//!   (in-memory, forked overlay, verified light-proof store, or persistent DB).
//!
//! `VoltaireStateStore` encapsulates all direct `state_manager.StateManager`
//! journal/cache accesses in one adapter so core runtime code does not reach
//! into `journaled_state.*` internals.
const std = @import("std");
const primitives = @import("primitives");
const state_manager = @import("state-manager");
const zevm_build_options = @import("zevm_build_options");

pub const Error = error{
    StateReadFailed,
    StateWriteFailed,
    SnapshotNotFound,
    OutOfMemory,
};

const required_methods = [_][]const u8{
    "getBalance",
    "setBalance",
    "getNonce",
    "setNonce",
    "getCode",
    "setCode",
    "getStorage",
    "setStorage",
    "accountExists",
    "deleteAccount",
    "checkpoint",
    "commit",
    "revert",
    "snapshot",
    "revertToSnapshot",
};

/// Returns the first missing method name, or null if `S` satisfies the
/// comptime `StateStore` contract.
pub fn missingStateStoreMember(comptime S: type) ?[]const u8 {
    inline for (required_methods) |name| {
        if (!@hasDecl(S, name)) return name;
        if (@typeInfo(@TypeOf(@field(S, name))) != .@"fn") return name;
    }
    return null;
}

/// Comptime check verifying that `S` implements the `StateStore` contract.
pub fn checkStateStore(comptime S: type) void {
    if (comptime missingStateStoreMember(S)) |name| {
        @compileError("StateStore type '" ++ @typeName(S) ++ "' does not implement required method '" ++ name ++ "'");
    }
}

/// Fat-pointer VTable interface for runtime-polymorphic state backends.
pub const StateStoreInterface = struct {
    ptr: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        getBalance: *const fn (ptr: *anyopaque, address: primitives.Address) anyerror!u256,
        setBalance: *const fn (ptr: *anyopaque, address: primitives.Address, balance: u256) anyerror!void,
        getNonce: *const fn (ptr: *anyopaque, address: primitives.Address) anyerror!u64,
        setNonce: *const fn (ptr: *anyopaque, address: primitives.Address, nonce: u64) anyerror!void,
        getCode: *const fn (ptr: *anyopaque, address: primitives.Address) anyerror![]const u8,
        setCode: *const fn (ptr: *anyopaque, address: primitives.Address, code: []const u8) anyerror!void,
        getStorage: *const fn (ptr: *anyopaque, address: primitives.Address, slot: u256) anyerror!u256,
        setStorage: *const fn (ptr: *anyopaque, address: primitives.Address, slot: u256, value: u256) anyerror!void,
        accountExists: *const fn (ptr: *anyopaque, address: primitives.Address) anyerror!bool,
        deleteAccount: *const fn (ptr: *anyopaque, address: primitives.Address) anyerror!void,
        checkpoint: *const fn (ptr: *anyopaque) anyerror!void,
        commit: *const fn (ptr: *anyopaque) void,
        revert: *const fn (ptr: *anyopaque) void,
        snapshot: *const fn (ptr: *anyopaque) anyerror!u64,
        revertToSnapshot: *const fn (ptr: *anyopaque, snapshot_id: u64) anyerror!void,
    };

    pub fn getBalance(self: StateStoreInterface, address: primitives.Address) anyerror!u256 {
        return self.vtable.getBalance(self.ptr, address);
    }

    pub fn setBalance(self: StateStoreInterface, address: primitives.Address, balance: u256) anyerror!void {
        return self.vtable.setBalance(self.ptr, address, balance);
    }

    pub fn getNonce(self: StateStoreInterface, address: primitives.Address) anyerror!u64 {
        return self.vtable.getNonce(self.ptr, address);
    }

    pub fn setNonce(self: StateStoreInterface, address: primitives.Address, nonce: u64) anyerror!void {
        return self.vtable.setNonce(self.ptr, address, nonce);
    }

    pub fn getCode(self: StateStoreInterface, address: primitives.Address) anyerror![]const u8 {
        return self.vtable.getCode(self.ptr, address);
    }

    pub fn setCode(self: StateStoreInterface, address: primitives.Address, code: []const u8) anyerror!void {
        return self.vtable.setCode(self.ptr, address, code);
    }

    pub fn getStorage(self: StateStoreInterface, address: primitives.Address, slot: u256) anyerror!u256 {
        return self.vtable.getStorage(self.ptr, address, slot);
    }

    pub fn setStorage(self: StateStoreInterface, address: primitives.Address, slot: u256, value: u256) anyerror!void {
        return self.vtable.setStorage(self.ptr, address, slot, value);
    }

    pub fn accountExists(self: StateStoreInterface, address: primitives.Address) anyerror!bool {
        return self.vtable.accountExists(self.ptr, address);
    }

    pub fn deleteAccount(self: StateStoreInterface, address: primitives.Address) anyerror!void {
        return self.vtable.deleteAccount(self.ptr, address);
    }

    pub fn checkpoint(self: StateStoreInterface) anyerror!void {
        return self.vtable.checkpoint(self.ptr);
    }

    pub fn commit(self: StateStoreInterface) void {
        self.vtable.commit(self.ptr);
    }

    pub fn revert(self: StateStoreInterface) void {
        self.vtable.revert(self.ptr);
    }

    pub fn snapshot(self: StateStoreInterface) anyerror!u64 {
        return self.vtable.snapshot(self.ptr);
    }

    pub fn revertToSnapshot(self: StateStoreInterface, snapshot_id: u64) anyerror!void {
        return self.vtable.revertToSnapshot(self.ptr, snapshot_id);
    }
};

/// Zero-overhead adapter exposing Voltaire's `StateManager` through the
/// `StateStore` comptime contract and `StateStoreInterface` VTable.
pub const VoltaireStateStore = struct {
    state: *state_manager.StateManager,

    const vtable = StateStoreInterface.VTable{
        .getBalance = getBalanceVTable,
        .setBalance = setBalanceVTable,
        .getNonce = getNonceVTable,
        .setNonce = setNonceVTable,
        .getCode = getCodeVTable,
        .setCode = setCodeVTable,
        .getStorage = getStorageVTable,
        .setStorage = setStorageVTable,
        .accountExists = accountExistsVTable,
        .deleteAccount = deleteAccountVTable,
        .checkpoint = checkpointVTable,
        .commit = commitVTable,
        .revert = revertVTable,
        .snapshot = snapshotVTable,
        .revertToSnapshot = revertToSnapshotVTable,
    };

    pub fn init(state: *state_manager.StateManager) VoltaireStateStore {
        return .{ .state = state };
    }

    pub fn interface(self: *VoltaireStateStore) StateStoreInterface {
        return .{
            .ptr = @ptrCast(self),
            .vtable = &vtable,
        };
    }

    pub fn getBalance(self: *VoltaireStateStore, address: primitives.Address) anyerror!u256 {
        return self.state.getBalance(address);
    }

    pub fn setBalance(self: *VoltaireStateStore, address: primitives.Address, balance: u256) anyerror!void {
        return self.state.setBalance(address, balance);
    }

    pub fn getNonce(self: *VoltaireStateStore, address: primitives.Address) anyerror!u64 {
        return self.state.getNonce(address);
    }

    pub fn setNonce(self: *VoltaireStateStore, address: primitives.Address, nonce: u64) anyerror!void {
        return self.state.setNonce(address, nonce);
    }

    pub fn getCode(self: *VoltaireStateStore, address: primitives.Address) anyerror![]const u8 {
        return self.state.getCode(address);
    }

    pub fn setCode(self: *VoltaireStateStore, address: primitives.Address, code: []const u8) anyerror!void {
        return self.state.setCode(address, code);
    }

    pub fn getStorage(self: *VoltaireStateStore, address: primitives.Address, slot: u256) anyerror!u256 {
        return self.state.getStorage(address, slot);
    }

    pub fn setStorage(self: *VoltaireStateStore, address: primitives.Address, slot: u256, value: u256) anyerror!void {
        return self.state.setStorage(address, slot, value);
    }

    pub fn accountExists(self: *VoltaireStateStore, address: primitives.Address) anyerror!bool {
        if (!zevm_build_options.light_only_wasm and self.state.hasBackend()) {
            return (try self.state.accountPresence(address)) != .absent;
        }
        if ((try self.state.getBalance(address)) != 0) return true;
        if ((try self.state.getNonce(address)) != 0) return true;
        if ((try self.state.getCode(address)).len != 0) return true;
        return self.state.journaled_state.account_cache.get(address) != null;
    }

    /// Encapsulates local vs. forked/disk-backed account deletion (tombstone semantics) so
    /// callers never reach directly into `journaled_state.*`.
    pub fn deleteAccount(self: *VoltaireStateStore, address: primitives.Address) anyerror!void {
        if (!zevm_build_options.light_only_wasm and self.state.hasBackend()) {
            try self.state.deleteAccount(address);
            return;
        }
        const journal = &self.state.journaled_state;
        if (journal.fork_backend == null) {
            _ = try journal.account_cache.delete(address);
            _ = try journal.contract_cache.delete(address);
            try journal.storage_cache.deleteAccount(address);
        } else {
            try journal.putAccount(address, .{
                .nonce = 0,
                .balance = 0,
                .code_hash = primitives.Hash.ZERO,
                .storage_root = primitives.Hash.ZERO,
            });
            try self.state.setCode(address, &.{});
            try self.state.markStorageCleared(address);
        }
    }

    pub fn checkpoint(self: *VoltaireStateStore) anyerror!void {
        return self.state.checkpoint();
    }

    pub fn commit(self: *VoltaireStateStore) void {
        self.state.commit();
    }

    pub fn revert(self: *VoltaireStateStore) void {
        self.state.revert();
    }

    pub fn snapshot(self: *VoltaireStateStore) anyerror!u64 {
        return self.state.snapshot();
    }

    pub fn revertToSnapshot(self: *VoltaireStateStore, snapshot_id: u64) anyerror!void {
        return self.state.revertToSnapshot(snapshot_id);
    }

    pub fn hasForkBackend(self: *const VoltaireStateStore) bool {
        return self.state.journaled_state.fork_backend != null;
    }

    fn getBalanceVTable(ptr: *anyopaque, address: primitives.Address) anyerror!u256 {
        const self: *VoltaireStateStore = @ptrCast(@alignCast(ptr));
        return self.getBalance(address);
    }
    fn setBalanceVTable(ptr: *anyopaque, address: primitives.Address, balance: u256) anyerror!void {
        const self: *VoltaireStateStore = @ptrCast(@alignCast(ptr));
        return self.setBalance(address, balance);
    }
    fn getNonceVTable(ptr: *anyopaque, address: primitives.Address) anyerror!u64 {
        const self: *VoltaireStateStore = @ptrCast(@alignCast(ptr));
        return self.getNonce(address);
    }
    fn setNonceVTable(ptr: *anyopaque, address: primitives.Address, nonce: u64) anyerror!void {
        const self: *VoltaireStateStore = @ptrCast(@alignCast(ptr));
        return self.setNonce(address, nonce);
    }
    fn getCodeVTable(ptr: *anyopaque, address: primitives.Address) anyerror![]const u8 {
        const self: *VoltaireStateStore = @ptrCast(@alignCast(ptr));
        return self.getCode(address);
    }
    fn setCodeVTable(ptr: *anyopaque, address: primitives.Address, code: []const u8) anyerror!void {
        const self: *VoltaireStateStore = @ptrCast(@alignCast(ptr));
        return self.setCode(address, code);
    }
    fn getStorageVTable(ptr: *anyopaque, address: primitives.Address, slot: u256) anyerror!u256 {
        const self: *VoltaireStateStore = @ptrCast(@alignCast(ptr));
        return self.getStorage(address, slot);
    }
    fn setStorageVTable(ptr: *anyopaque, address: primitives.Address, slot: u256, value: u256) anyerror!void {
        const self: *VoltaireStateStore = @ptrCast(@alignCast(ptr));
        return self.setStorage(address, slot, value);
    }
    fn accountExistsVTable(ptr: *anyopaque, address: primitives.Address) anyerror!bool {
        const self: *VoltaireStateStore = @ptrCast(@alignCast(ptr));
        return self.accountExists(address);
    }
    fn deleteAccountVTable(ptr: *anyopaque, address: primitives.Address) anyerror!void {
        const self: *VoltaireStateStore = @ptrCast(@alignCast(ptr));
        return self.deleteAccount(address);
    }
    fn checkpointVTable(ptr: *anyopaque) anyerror!void {
        const self: *VoltaireStateStore = @ptrCast(@alignCast(ptr));
        return self.checkpoint();
    }
    fn commitVTable(ptr: *anyopaque) void {
        const self: *VoltaireStateStore = @ptrCast(@alignCast(ptr));
        self.commit();
    }
    fn revertVTable(ptr: *anyopaque) void {
        const self: *VoltaireStateStore = @ptrCast(@alignCast(ptr));
        self.revert();
    }
    fn snapshotVTable(ptr: *anyopaque) anyerror!u64 {
        const self: *VoltaireStateStore = @ptrCast(@alignCast(ptr));
        return self.snapshot();
    }
    fn revertToSnapshotVTable(ptr: *anyopaque, snapshot_id: u64) anyerror!void {
        const self: *VoltaireStateStore = @ptrCast(@alignCast(ptr));
        return self.revertToSnapshot(snapshot_id);
    }
};

comptime {
    checkStateStore(VoltaireStateStore);
}

test "VoltaireStateStore satisfies comptime contract and VTable operations" {
    var sm = try state_manager.StateManager.init(std.testing.allocator, null);
    defer sm.deinit();

    var store = VoltaireStateStore.init(&sm);
    const iface = store.interface();
    const addr = primitives.Address{ .bytes = @as([20]u8, @splat(0x11)) };

    try iface.setBalance(addr, 500);
    try iface.setNonce(addr, 3);
    try iface.setStorage(addr, 7, 99);
    try std.testing.expectEqual(@as(u256, 500), try iface.getBalance(addr));
    try std.testing.expectEqual(@as(u64, 3), try iface.getNonce(addr));
    try std.testing.expectEqual(@as(u256, 99), try iface.getStorage(addr, 7));
    try std.testing.expect(try iface.accountExists(addr));

    try iface.checkpoint();
    try iface.setBalance(addr, 999);
    try std.testing.expectEqual(@as(u256, 999), try iface.getBalance(addr));
    iface.revert();
    try std.testing.expectEqual(@as(u256, 500), try iface.getBalance(addr));

    try iface.deleteAccount(addr);
    try std.testing.expectEqual(@as(u256, 0), try iface.getBalance(addr));
}
