//! Dependencies a speculative transaction run actually had.
//!
//! A run on an isolated view reads parent state through `RecordingBackend`.
//! Every backend lookup is one dependency: the run's result is a function of
//! those answers and of nothing else in the state. Hints from a predictor
//! never enter this set.
const std = @import("std");
const primitives = @import("primitives");
const state_manager = @import("state-manager");

pub const Kind = enum(u8) {
    /// Account lookup: balance, nonce, code hash and existence.
    account,
    /// One storage slot. `SSTORE` records it too: it reads the old value.
    storage,
    /// EIP-7610 non-empty-storage check.
    has_storage,
    /// The transaction processor tested overlay presence of the address
    /// directly (EIP-161 touch deletion, EIP-7702 authority existence).
    probe,
};

pub const Dependency = struct {
    kind: Kind,
    address: primitives.Address,
    slot: u256 = 0,
};

/// Bounded, append-only dependency list of one run.
pub const ReadSet = struct {
    items: std.ArrayListUnmanaged(Dependency) = .empty,
    /// Most dependencies one run may record.
    limit: u32,
    /// Set when the run exceeded `limit` or allocation failed. The set is
    /// then incomplete and the result must be discarded.
    incomplete: bool = false,

    pub fn init(limit: u32) ReadSet {
        std.debug.assert(limit > 0);
        return .{ .limit = limit };
    }

    pub fn deinit(self: *ReadSet, allocator: std.mem.Allocator) void {
        self.items.deinit(allocator);
        self.* = undefined;
    }

    /// Returns false when the dependency could not be kept.
    pub fn record(self: *ReadSet, allocator: std.mem.Allocator, dependency: Dependency) bool {
        if (self.incomplete) return false;
        if (self.items.items.len >= self.limit) {
            self.incomplete = true;
            return false;
        }
        self.items.append(allocator, dependency) catch {
            self.incomplete = true;
            return false;
        };
        return true;
    }
};

/// `StateBackend` that records each lookup before forwarding it to `inner`.
///
/// A lookup fails with `error.Io` once the read set is incomplete or the run
/// is cancelled. The failure reaches the transaction processor as a state
/// error, which ends the run; its result is discarded.
pub const RecordingBackend = struct {
    inner: state_manager.StateBackend,
    reads: *ReadSet,
    allocator: std.mem.Allocator,
    cancelled: *const std.atomic.Value(bool),

    const vtable = state_manager.StateBackend.VTable{
        .getAccount = getAccount,
        .getStorage = getStorage,
        .getCode = getCode,
        .hasStorage = hasStorage,
    };

    pub fn backend(self: *RecordingBackend) state_manager.StateBackend {
        return .{ .ptr = @ptrCast(self), .vtable = &vtable };
    }

    fn note(self: *RecordingBackend, dependency: Dependency) state_manager.StateBackendError!void {
        if (self.cancelled.load(.acquire)) return error.Io;
        if (!self.reads.record(self.allocator, dependency)) return error.Io;
    }

    fn getAccount(
        ptr: *anyopaque,
        address: primitives.Address,
    ) state_manager.StateBackendError!?state_manager.AccountState {
        const self: *RecordingBackend = @ptrCast(@alignCast(ptr));
        try self.note(.{ .kind = .account, .address = address });
        return self.inner.getAccount(address);
    }

    fn getStorage(ptr: *anyopaque, address: primitives.Address, slot: u256) state_manager.StateBackendError!u256 {
        const self: *RecordingBackend = @ptrCast(@alignCast(ptr));
        try self.note(.{ .kind = .storage, .address = address, .slot = slot });
        return self.inner.getStorage(address, slot);
    }

    /// Bytecode is addressed by its hash, so it depends on no mutable state:
    /// the account lookup that produced the hash is the dependency.
    fn getCode(
        ptr: *anyopaque,
        code_hash: [32]u8,
        out: *std.ArrayList(u8),
        allocator: std.mem.Allocator,
    ) state_manager.StateBackendError!bool {
        const self: *RecordingBackend = @ptrCast(@alignCast(ptr));
        if (self.cancelled.load(.acquire)) return error.Io;
        return self.inner.getCode(code_hash, out, allocator);
    }

    fn hasStorage(ptr: *anyopaque, address: primitives.Address) state_manager.StateBackendError!bool {
        const self: *RecordingBackend = @ptrCast(@alignCast(ptr));
        try self.note(.{ .kind = .has_storage, .address = address });
        return self.inner.hasStorage(address);
    }
};

test "RecordingBackend records account, storage and has-storage lookups made through a StateManager" {
    const allocator = std.testing.allocator;
    var memory = state_manager.MemoryStateBackend.init(allocator);
    defer memory.deinit();
    const alice = primitives.Address{ .bytes = [_]u8{0xa1} ** 20 };
    try memory.putAccount(alice, .{
        .nonce = 3,
        .balance = 50,
        .code_hash = primitives.State.EMPTY_CODE_HASH,
        .storage_root = primitives.State.EMPTY_TRIE_ROOT,
    });
    try memory.putStorage(alice, 7, 99);

    var reads = ReadSet.init(16);
    defer reads.deinit(allocator);
    var cancelled = std.atomic.Value(bool).init(false);
    var recording = RecordingBackend{
        .inner = memory.backend(),
        .reads = &reads,
        .allocator = allocator,
        .cancelled = &cancelled,
    };
    var view = try state_manager.StateManager.init(allocator, null);
    defer view.deinit();
    view.attachBackend(recording.backend());

    try std.testing.expectEqual(@as(u256, 50), try view.getBalance(alice));
    try std.testing.expectEqual(@as(u64, 3), try view.getNonce(alice));
    try std.testing.expectEqual(@as(u256, 99), try view.getStorage(alice, 7));
    _ = try view.hasStorage(alice);

    // The second account field came from the view's own read cache.
    try std.testing.expectEqual(@as(usize, 3), reads.items.items.len);
    try std.testing.expectEqual(Kind.account, reads.items.items[0].kind);
    try std.testing.expectEqual(Kind.storage, reads.items.items[1].kind);
    try std.testing.expectEqual(@as(u256, 7), reads.items.items[1].slot);
    try std.testing.expectEqual(Kind.has_storage, reads.items.items[2].kind);

    // A write the view never read still records nothing: writes are the overlay.
    try view.setStorage(alice, 8, 1);
    try std.testing.expectEqual(@as(usize, 3), reads.items.items.len);
}

test "RecordingBackend fails lookups once the read set is full or the run is cancelled" {
    const allocator = std.testing.allocator;
    var memory = state_manager.MemoryStateBackend.init(allocator);
    defer memory.deinit();

    var reads = ReadSet.init(1);
    defer reads.deinit(allocator);
    var cancelled = std.atomic.Value(bool).init(false);
    var recording = RecordingBackend{
        .inner = memory.backend(),
        .reads = &reads,
        .allocator = allocator,
        .cancelled = &cancelled,
    };
    const backend = recording.backend();
    const a = primitives.Address{ .bytes = [_]u8{1} ** 20 };

    _ = try backend.getStorage(a, 1);
    try std.testing.expectError(error.Io, backend.getStorage(a, 2));
    try std.testing.expect(reads.incomplete);

    var fresh = ReadSet.init(8);
    defer fresh.deinit(allocator);
    recording.reads = &fresh;
    cancelled.store(true, .release);
    try std.testing.expectError(error.Io, backend.getAccount(a));
    try std.testing.expectEqual(@as(usize, 0), fresh.items.items.len);
}
