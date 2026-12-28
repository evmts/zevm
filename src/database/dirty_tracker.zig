//! Tracks which parts of a live `StateManager` changed since the last
//! `--datadir` sync, so a sync writes the dirty set instead of diffing the
//! whole state against disk.
//!
//! Storage: the tracker installs itself as the storage cache's observer and
//! forwards every callback to the observer it replaced. It records each
//! touched slot and each address whose storage was invalidated wholesale. When
//! the runtime swaps the state or replaces the observer, `installed` turns
//! false and the next sync falls back to one full storage diff.
//!
//! Accounts: the state manager has no account observer, so the tracker keeps a
//! 128-bit fingerprint of the record last persisted for each account. A sync
//! compares fingerprints in memory and touches disk only for accounts whose
//! record changed.
const std = @import("std");
const primitives = @import("primitives");
const state_manager = @import("state-manager");
const disk_state_store = @import("disk_state_store.zig");

pub const Fingerprint = struct {
    hash: u128,
    /// Sync generation that last saw the account alive.
    epoch: u64,
};

pub fn fingerprint(record: disk_state_store.AccountRecord) u128 {
    const bytes = disk_state_store.encodeAccount(record);
    const low: u128 = std.hash.Wyhash.hash(0x9e37_79b9_7f4a_7c15, &bytes);
    const high: u128 = std.hash.Wyhash.hash(0xc2b2_ae3d_27d4_eb4f, &bytes);
    return (high << 64) | low;
}

pub const DirtyTracker = struct {
    allocator: std.mem.Allocator,
    inner: ?state_manager.StorageObserver = null,
    slots: std.AutoHashMapUnmanaged(disk_state_store.StorageKey, void) = .empty,
    /// Addresses whose whole storage must be re-diffed.
    addresses: std.AutoHashMapUnmanaged(primitives.Address, void) = .empty,
    /// True when storage tracking was lost: the next sync diffs all storage.
    all_storage: bool = true,
    accounts: std.AutoHashMapUnmanaged(primitives.Address, Fingerprint) = .empty,
    /// Accounts modified by a diff-tracked Engine FCU fast path since the last sync.
    dirty_accounts: std.AutoHashMapUnmanaged(primitives.Address, void) = .empty,
    /// True when `dirty_accounts` is an exact superset of account mutations since
    /// the last sync; cleared whenever any untracked mutation occurs.
    accounts_clean: bool = false,
    epoch: u64 = 0,

    pub fn init(allocator: std.mem.Allocator) DirtyTracker {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *DirtyTracker) void {
        self.slots.deinit(self.allocator);
        self.addresses.deinit(self.allocator);
        self.accounts.deinit(self.allocator);
        self.dirty_accounts.deinit(self.allocator);
    }

    /// Marks `address` as modified for incremental account sync. Out-of-memory
    /// degrades safely to a full account scan.
    pub fn recordDirtyAccount(self: *DirtyTracker, address: primitives.Address) void {
        if (!self.accounts_clean) return;
        self.dirty_accounts.put(self.allocator, address, {}) catch {
            self.accounts_clean = false;
            self.dirty_accounts.clearRetainingCapacity();
        };
    }

    /// Forces the next sync to perform a full account scan.
    pub fn invalidateAccounts(self: *DirtyTracker) void {
        self.accounts_clean = false;
        self.dirty_accounts.clearRetainingCapacity();
    }

    /// Marks account tracking clean after a sync staged every account change.
    pub fn resetAccounts(self: *DirtyTracker) void {
        self.dirty_accounts.clearRetainingCapacity();
        self.accounts_clean = true;
    }

    pub fn installed(self: *const DirtyTracker, cache: *const state_manager.StorageCache) bool {
        const current = cache.observer orelse return false;
        return current.ctx == @as(*const anyopaque, @ptrCast(self));
    }

    /// Wraps the cache's current observer. Storage tracking restarts as lost.
    pub fn install(self: *DirtyTracker, cache: *state_manager.StorageCache) void {
        if (self.installed(cache)) return;
        self.inner = cache.observer;
        cache.observer = .{
            .ctx = @ptrCast(self),
            .onSlot = onSlot,
            .onInvalidateAddr = onInvalidateAddr,
            .onInvalidateAll = onInvalidateAll,
        };
        self.all_storage = true;
    }

    /// Restores the wrapped observer.
    pub fn uninstall(self: *DirtyTracker, cache: *state_manager.StorageCache) void {
        if (!self.installed(cache)) return;
        cache.observer = self.inner;
        self.inner = null;
    }

    /// Marks storage clean after a sync staged every tracked change.
    pub fn resetStorage(self: *DirtyTracker) void {
        self.slots.clearRetainingCapacity();
        self.addresses.clearRetainingCapacity();
        self.all_storage = false;
    }

    fn onSlot(ctx: *anyopaque, address: primitives.Address, slot: u256, value: u256) void {
        const self: *DirtyTracker = @ptrCast(@alignCast(ctx));
        // Out of memory degrades to a full diff rather than losing the write.
        self.slots.put(self.allocator, .{ .address = address, .slot = slot }, {}) catch {
            self.all_storage = true;
        };
        if (self.inner) |inner| inner.onSlot(inner.ctx, address, slot, value);
    }

    fn onInvalidateAddr(ctx: *anyopaque, address: primitives.Address) void {
        const self: *DirtyTracker = @ptrCast(@alignCast(ctx));
        self.addresses.put(self.allocator, address, {}) catch {
            self.all_storage = true;
        };
        if (self.inner) |inner| inner.onInvalidateAddr(inner.ctx, address);
    }

    fn onInvalidateAll(ctx: *anyopaque) void {
        const self: *DirtyTracker = @ptrCast(@alignCast(ctx));
        self.all_storage = true;
        if (self.inner) |inner| inner.onInvalidateAll(inner.ctx);
    }
};

test "dirty tracker records slot writes, forwards them and detects replacement" {
    const allocator = std.testing.allocator;
    var cache = try state_manager.StorageCache.init(allocator);
    defer cache.deinit();
    const Inner = struct {
        slots: u32 = 0,
        invalidated: u32 = 0,
        fn onSlot(ctx: *anyopaque, _: primitives.Address, _: u256, _: u256) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.slots += 1;
        }
        fn onAddr(ctx: *anyopaque, _: primitives.Address) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.invalidated += 1;
        }
        fn onAll(ctx: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.invalidated += 100;
        }
    };
    var inner = Inner{};
    const inner_observer = state_manager.StorageObserver{
        .ctx = &inner,
        .onSlot = Inner.onSlot,
        .onInvalidateAddr = Inner.onAddr,
        .onInvalidateAll = Inner.onAll,
    };
    cache.observer = inner_observer;

    var tracker = DirtyTracker.init(allocator);
    defer tracker.deinit();
    tracker.install(&cache);
    try std.testing.expect(tracker.installed(&cache) and tracker.all_storage);
    tracker.resetStorage();

    const alice = primitives.Address{ .bytes = @as([20]u8, @splat(0xa1)) };
    try cache.put(alice, 3, 30);
    try cache.put(alice, 3, 30);
    try cache.put(alice, 4, 40);
    try cache.deleteAccount(alice);
    try std.testing.expectEqual(@as(u32, 2), tracker.slots.count());
    try std.testing.expect(tracker.addresses.contains(alice));
    try std.testing.expectEqual(@as(u32, 2), inner.slots);
    try std.testing.expectEqual(@as(u32, 1), inner.invalidated);
    try std.testing.expect(!tracker.all_storage);

    // The runtime re-attaching its own observer drops the tracker.
    cache.observer = inner_observer;
    try std.testing.expect(!tracker.installed(&cache));
    tracker.install(&cache);
    try std.testing.expect(tracker.all_storage);
    tracker.uninstall(&cache);
    try std.testing.expect(cache.observer.?.ctx == @as(*anyopaque, @ptrCast(&inner)));

    const record = disk_state_store.AccountRecord{ .nonce = 1 };
    try std.testing.expect(fingerprint(record) != fingerprint(.{ .nonce = 2 }));
    try std.testing.expectEqual(fingerprint(record), fingerprint(.{ .nonce = 1 }));
}
