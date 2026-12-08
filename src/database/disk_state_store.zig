//! `DiskStateStore`: the durable world state behind `--datadir`.
//!
//! Committed accounts, storage slots and bytecode live only in the on-disk KV
//! store and are read through its bounded block cache. The only state held in
//! memory is the overlay of writes staged since the last commit, so memory
//! grows with the size of one batch, not with the size of the world state.
//!
//! `collectWrites` turns the overlay into KV mutations. It compares every
//! staged value with the committed one, drops no-ops, and reports the previous
//! value of each real change so `history_store` can record a reverse changeset.
//!
//! The store satisfies the `database.checkStateStore` contract. Slices returned
//! by `getCode` and `codeByHash` stay valid until the next call on the store.
const std = @import("std");
const primitives = @import("primitives");
const state_store = @import("state_store.zig");
const keys = @import("keys.zig");
const kv = @import("kv/db.zig");
const write_batch = @import("kv/write_batch.zig");

pub const empty_code_hash: [32]u8 = primitives.State.EMPTY_CODE_HASH;
pub const empty_storage_root: [32]u8 = primitives.State.EMPTY_TRIE_ROOT;

pub const AccountRecord = struct {
    nonce: u64 = 0,
    balance: u256 = 0,
    code_hash: [32]u8 = empty_code_hash,
    storage_root: [32]u8 = empty_storage_root,
};

pub const StorageKey = struct {
    address: primitives.Address,
    slot: u256,
};

pub const account_record_len: usize = 8 + 32 + 32 + 32;

pub fn encodeAccount(record: AccountRecord) [account_record_len]u8 {
    var out: [account_record_len]u8 = undefined;
    std.mem.writeInt(u64, out[0..8], record.nonce, .little);
    std.mem.writeInt(u256, out[8..40], record.balance, .little);
    out[40..72].* = record.code_hash;
    out[72..104].* = record.storage_root;
    return out;
}

pub fn decodeAccount(bytes: []const u8) !AccountRecord {
    if (bytes.len != account_record_len) return error.CorruptDataDir;
    return .{
        .nonce = std.mem.readInt(u64, bytes[0..8], .little),
        .balance = std.mem.readInt(u256, bytes[8..40], .little),
        .code_hash = bytes[40..72].*,
        .storage_root = bytes[72..104].*,
    };
}

pub fn encodeSlotValue(value: u256) [32]u8 {
    var out: [32]u8 = undefined;
    std.mem.writeInt(u256, &out, value, .big);
    return out;
}

pub fn decodeSlotValue(bytes: []const u8) !u256 {
    if (bytes.len != 32) return error.CorruptDataDir;
    return std.mem.readInt(u256, bytes[0..32], .big);
}

pub const AccountChange = struct {
    address: primitives.Address,
    /// Null when the account did not exist before the change.
    previous: ?AccountRecord,
};

pub const StorageChange = struct {
    key: StorageKey,
    previous: u256,
};

/// Previous values of everything one commit really changed.
pub const ChangeSet = struct {
    accounts: std.ArrayListUnmanaged(AccountChange) = .empty,
    storage: std.ArrayListUnmanaged(StorageChange) = .empty,

    pub fn deinit(self: *ChangeSet, allocator: std.mem.Allocator) void {
        self.accounts.deinit(allocator);
        self.storage.deinit(allocator);
    }
};

const Undo = union(enum) {
    /// `had_entry` is false when the overlay had no entry for the address.
    account: struct { address: primitives.Address, had_entry: bool, staged: ?AccountRecord },
    storage: struct { key: StorageKey, staged: ?u256 },
};

pub const DiskStateStore = struct {
    allocator: std.mem.Allocator,
    db: *kv.Db,
    /// Staged account writes; a null value stages a deletion.
    accounts: std.AutoHashMapUnmanaged(primitives.Address, ?AccountRecord) = .empty,
    /// Staged slot writes; zero stages a deletion.
    storage: std.AutoHashMapUnmanaged(StorageKey, u256) = .empty,
    /// Staged bytecode not yet known to be on disk.
    codes: std.AutoHashMapUnmanaged([32]u8, []u8) = .empty,
    undo_log: std.ArrayListUnmanaged(Undo) = .empty,
    checkpoints: std.ArrayListUnmanaged(usize) = .empty,
    snapshots: std.AutoHashMapUnmanaged(u64, usize) = .empty,
    next_snapshot_id: u64 = 1,
    scratch: std.ArrayList(u8) = .empty,
    code_scratch: std.ArrayList(u8) = .empty,

    pub fn init(allocator: std.mem.Allocator, db: *kv.Db) DiskStateStore {
        return .{ .allocator = allocator, .db = db };
    }

    pub fn deinit(self: *DiskStateStore) void {
        self.freeCodes();
        self.codes.deinit(self.allocator);
        self.accounts.deinit(self.allocator);
        self.storage.deinit(self.allocator);
        self.undo_log.deinit(self.allocator);
        self.checkpoints.deinit(self.allocator);
        self.snapshots.deinit(self.allocator);
        self.scratch.deinit(self.allocator);
        self.code_scratch.deinit(self.allocator);
    }

    fn freeCodes(self: *DiskStateStore) void {
        var it = self.codes.valueIterator();
        while (it.next()) |bytes| self.allocator.free(bytes.*);
        self.codes.clearRetainingCapacity();
    }

    // ---- account-level primitives used by the runtime sync ----

    pub fn committedAccount(self: *DiskStateStore, address: primitives.Address) !?AccountRecord {
        if (!try self.db.get(&keys.account(address), &self.scratch)) return null;
        return try decodeAccount(self.scratch.items);
    }

    pub fn committedStorage(self: *DiskStateStore, key: StorageKey) !u256 {
        if (!try self.db.get(&keys.storage(key.address, key.slot), &self.scratch)) return 0;
        return decodeSlotValue(self.scratch.items);
    }

    pub fn getAccount(self: *DiskStateStore, address: primitives.Address) !?AccountRecord {
        if (self.accounts.get(address)) |staged| return staged;
        return self.committedAccount(address);
    }

    fn stageAccount(self: *DiskStateStore, address: primitives.Address, record: ?AccountRecord) !void {
        try self.undo_log.ensureUnusedCapacity(self.allocator, 1);
        const previous = try self.accounts.fetchPut(self.allocator, address, record);
        self.undo_log.appendAssumeCapacity(.{ .account = .{
            .address = address,
            .had_entry = previous != null,
            .staged = if (previous) |kv_entry| kv_entry.value else null,
        } });
    }

    pub fn putAccount(self: *DiskStateStore, address: primitives.Address, record: AccountRecord) !void {
        try self.stageAccount(address, record);
    }

    pub fn hasCode(self: *DiskStateStore, hash: [32]u8) !bool {
        if (std.mem.eql(u8, &hash, &empty_code_hash) or self.codes.contains(hash)) return true;
        return self.db.contains(&keys.code(hash));
    }

    /// Stores `code` under its keccak hash (deduplicated) and returns the hash.
    pub fn putCode(self: *DiskStateStore, code: []const u8) ![32]u8 {
        if (code.len == 0) return empty_code_hash;
        var hash: [32]u8 = undefined;
        std.crypto.hash.sha3.Keccak256.hash(code, &hash, .{});
        if (try self.hasCode(hash)) return hash;
        const owned = try self.allocator.dupe(u8, code);
        errdefer self.allocator.free(owned);
        try self.codes.put(self.allocator, hash, owned);
        return hash;
    }

    /// Bytecode stored under `hash`; empty for an account without code. A hash
    /// that names code the store does not hold is corruption, never "no code".
    pub fn codeByHash(self: *DiskStateStore, hash: [32]u8) ![]const u8 {
        if (self.codes.get(hash)) |staged| return staged;
        if (std.mem.eql(u8, &hash, &empty_code_hash) or std.mem.allEqual(u8, &hash, 0)) return &.{};
        if (!try self.db.get(&keys.code(hash), &self.code_scratch)) return error.CorruptDataDir;
        return self.code_scratch.items;
    }

    pub fn putStorageValue(self: *DiskStateStore, key: StorageKey, value: u256) !void {
        try self.undo_log.ensureUnusedCapacity(self.allocator, 1);
        const previous = try self.storage.fetchPut(self.allocator, key, value);
        self.undo_log.appendAssumeCapacity(.{ .storage = .{
            .key = key,
            .staged = if (previous) |kv_entry| kv_entry.value else null,
        } });
    }

    /// Stages zero for every committed or staged slot of `address`.
    pub fn clearStorage(self: *DiskStateStore, address: primitives.Address) !void {
        var doomed = std.ArrayListUnmanaged(u256).empty;
        defer doomed.deinit(self.allocator);
        const prefix = keys.storageOf(address);
        {
            var it = try self.db.iterator(&prefix);
            defer it.deinit();
            while (try it.next()) |entry| {
                if (!std.mem.startsWith(u8, entry.key, &prefix)) break;
                if (entry.key.len != 53) return error.CorruptDataDir;
                try doomed.append(self.allocator, std.mem.readInt(u256, entry.key[21..53], .big));
            }
        }
        var staged = self.storage.iterator();
        while (staged.next()) |entry| {
            const same = std.mem.eql(u8, &entry.key_ptr.address.bytes, &address.bytes);
            if (same and entry.value_ptr.* != 0) try doomed.append(self.allocator, entry.key_ptr.slot);
        }
        for (doomed.items) |slot| try self.putStorageValue(.{ .address = address, .slot = slot }, 0);
    }

    // ---- StateStore contract (database.checkStateStore) ----

    pub fn getBalance(self: *DiskStateStore, address: primitives.Address) anyerror!u256 {
        return ((try self.getAccount(address)) orelse AccountRecord{}).balance;
    }

    pub fn setBalance(self: *DiskStateStore, address: primitives.Address, balance: u256) anyerror!void {
        var record = (try self.getAccount(address)) orelse AccountRecord{};
        record.balance = balance;
        try self.putAccount(address, record);
    }

    pub fn getNonce(self: *DiskStateStore, address: primitives.Address) anyerror!u64 {
        return ((try self.getAccount(address)) orelse AccountRecord{}).nonce;
    }

    pub fn setNonce(self: *DiskStateStore, address: primitives.Address, nonce: u64) anyerror!void {
        var record = (try self.getAccount(address)) orelse AccountRecord{};
        record.nonce = nonce;
        try self.putAccount(address, record);
    }

    pub fn getCode(self: *DiskStateStore, address: primitives.Address) anyerror![]const u8 {
        const record = (try self.getAccount(address)) orelse return &.{};
        return self.codeByHash(record.code_hash);
    }

    pub fn setCode(self: *DiskStateStore, address: primitives.Address, code: []const u8) anyerror!void {
        var record = (try self.getAccount(address)) orelse AccountRecord{};
        record.code_hash = try self.putCode(code);
        try self.putAccount(address, record);
    }

    pub fn getStorage(self: *DiskStateStore, address: primitives.Address, slot: u256) anyerror!u256 {
        const key = StorageKey{ .address = address, .slot = slot };
        if (self.storage.get(key)) |staged| return staged;
        return self.committedStorage(key);
    }

    pub fn setStorage(self: *DiskStateStore, address: primitives.Address, slot: u256, value: u256) anyerror!void {
        try self.putStorageValue(.{ .address = address, .slot = slot }, value);
    }

    pub fn accountExists(self: *DiskStateStore, address: primitives.Address) anyerror!bool {
        return (try self.getAccount(address)) != null;
    }

    pub fn deleteAccount(self: *DiskStateStore, address: primitives.Address) anyerror!void {
        try self.clearStorage(address);
        try self.stageAccount(address, null);
    }

    pub fn checkpoint(self: *DiskStateStore) anyerror!void {
        try self.checkpoints.append(self.allocator, self.undo_log.items.len);
    }

    pub fn commit(self: *DiskStateStore) void {
        _ = self.checkpoints.pop();
        if (self.checkpoints.items.len == 0 and self.snapshots.count() == 0) {
            self.undo_log.clearRetainingCapacity();
        }
    }

    pub fn revert(self: *DiskStateStore) void {
        const mark = self.checkpoints.pop() orelse return;
        self.rollbackTo(mark);
    }

    pub fn snapshot(self: *DiskStateStore) anyerror!u64 {
        const id = self.next_snapshot_id;
        try self.snapshots.put(self.allocator, id, self.undo_log.items.len);
        self.next_snapshot_id += 1;
        return id;
    }

    pub fn revertToSnapshot(self: *DiskStateStore, snapshot_id: u64) anyerror!void {
        const entry = self.snapshots.fetchRemove(snapshot_id) orelse return error.SnapshotNotFound;
        self.rollbackTo(entry.value);
        // Snapshots taken after this one were reverted with it.
        while (self.snapshotAbove(entry.value)) |stale| _ = self.snapshots.remove(stale);
    }

    fn snapshotAbove(self: *const DiskStateStore, mark: usize) ?u64 {
        var it = self.snapshots.iterator();
        while (it.next()) |snap| if (snap.value_ptr.* > mark) return snap.key_ptr.*;
        return null;
    }

    /// Restores overlay entries. Every restored key already has a slot in its
    /// map (the write being undone created it), so no allocation can fail.
    /// A checkpoint mark above the log was already undone by a snapshot revert.
    fn rollbackTo(self: *DiskStateStore, mark: usize) void {
        while (self.undo_log.items.len > mark) {
            const entry = self.undo_log.pop() orelse break;
            switch (entry) {
                .account => |a| if (a.had_entry) {
                    self.accounts.putAssumeCapacity(a.address, a.staged);
                } else {
                    _ = self.accounts.remove(a.address);
                },
                .storage => |s| if (s.staged) |staged| {
                    self.storage.putAssumeCapacity(s.key, staged);
                } else {
                    _ = self.storage.remove(s.key);
                },
            }
        }
    }

    // ---- commit support used by `DiskStore` ----

    pub fn hasPendingChanges(self: *const DiskStateStore) bool {
        return self.accounts.count() > 0 or self.storage.count() > 0 or self.codes.count() > 0;
    }

    /// Appends the KV mutations for every staged value that differs from the
    /// committed one, and records each previous value in `changes`.
    pub fn collectWrites(
        self: *DiskStateStore,
        batch: *write_batch.WriteBatch,
        changes: *ChangeSet,
    ) !void {
        const allocator = self.allocator;
        var code_it = self.codes.iterator();
        while (code_it.next()) |entry| {
            const key = keys.code(entry.key_ptr.*);
            if (!try self.db.contains(&key)) try batch.put(allocator, &key, entry.value_ptr.*);
        }
        var acct_it = self.accounts.iterator();
        while (acct_it.next()) |entry| {
            const previous = try self.committedAccount(entry.key_ptr.*);
            if (std.meta.eql(previous, entry.value_ptr.*)) continue;
            const key = keys.account(entry.key_ptr.*);
            if (entry.value_ptr.*) |record| {
                try batch.put(allocator, &key, &encodeAccount(record));
            } else try batch.delete(allocator, &key);
            try changes.accounts.append(allocator, .{ .address = entry.key_ptr.*, .previous = previous });
        }
        var slot_it = self.storage.iterator();
        while (slot_it.next()) |entry| {
            const previous = try self.committedStorage(entry.key_ptr.*);
            if (previous == entry.value_ptr.*) continue;
            const key = keys.storage(entry.key_ptr.address, entry.key_ptr.slot);
            if (entry.value_ptr.* != 0) {
                try batch.put(allocator, &key, &encodeSlotValue(entry.value_ptr.*));
            } else try batch.delete(allocator, &key);
            try changes.storage.append(allocator, .{ .key = entry.key_ptr.*, .previous = previous });
        }
    }

    /// Drops the overlay and journal after a durable commit.
    pub fn clearPending(self: *DiskStateStore) void {
        self.freeCodes();
        self.accounts.clearRetainingCapacity();
        self.storage.clearRetainingCapacity();
        self.undo_log.clearRetainingCapacity();
        self.checkpoints.clearRetainingCapacity();
        self.snapshots.clearRetainingCapacity();
    }
};

comptime {
    state_store.checkStateStore(DiskStateStore);
}

const TestDb = struct {
    tmp: std.testing.TmpDir,
    db: kv.Db,

    fn init(self: *TestDb) !void {
        self.tmp = std.testing.tmpDir(.{});
        errdefer self.tmp.cleanup();
        const path = try self.tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
        defer std.testing.allocator.free(path);
        self.db = try kv.Db.open(std.testing.allocator, path, .{});
    }

    fn deinit(self: *TestDb) void {
        self.db.deinit();
        self.tmp.cleanup();
    }
};

fn commitForTest(store: *DiskStateStore, changes: *ChangeSet) !void {
    var batch = write_batch.WriteBatch{};
    defer batch.deinit(store.allocator);
    try store.collectWrites(&batch, changes);
    try store.db.write(&batch);
    store.clearPending();
}

test "disk state store satisfies the StateStore contract with journaling" {
    const allocator = std.testing.allocator;
    var env: TestDb = undefined;
    try env.init();
    defer env.deinit();
    var store = DiskStateStore.init(allocator, &env.db);
    defer store.deinit();
    const alice = primitives.Address{ .bytes = @as([20]u8, @splat(0xa1)) };

    try store.setBalance(alice, 100);
    try store.setNonce(alice, 2);
    try store.setCode(alice, &[_]u8{ 0x60, 0x00 });
    try store.setStorage(alice, 1, 42);
    try std.testing.expectEqual(@as(u256, 100), try store.getBalance(alice));
    try std.testing.expectEqualSlices(u8, &[_]u8{ 0x60, 0x00 }, try store.getCode(alice));

    try store.checkpoint();
    try store.setBalance(alice, 5);
    try store.setStorage(alice, 1, 0);
    store.revert();
    try std.testing.expectEqual(@as(u256, 100), try store.getBalance(alice));
    try std.testing.expectEqual(@as(u256, 42), try store.getStorage(alice, 1));

    const snap = try store.snapshot();
    try store.deleteAccount(alice);
    try std.testing.expect(!try store.accountExists(alice));
    try std.testing.expectEqual(@as(u256, 0), try store.getStorage(alice, 1));
    try store.revertToSnapshot(snap);
    try std.testing.expect(try store.accountExists(alice));
    try std.testing.expectEqual(@as(u256, 42), try store.getStorage(alice, 1));
    try std.testing.expectError(error.SnapshotNotFound, store.revertToSnapshot(snap));
}

test "disk state store commits real changes only and reports their pre-images" {
    const allocator = std.testing.allocator;
    var env: TestDb = undefined;
    try env.init();
    defer env.deinit();
    var store = DiskStateStore.init(allocator, &env.db);
    defer store.deinit();
    const bob = primitives.Address{ .bytes = @as([20]u8, @splat(0xb0)) };
    try store.setBalance(bob, 7);
    try store.setCode(bob, "code");
    try store.setStorage(bob, 9, 99);
    try store.setStorage(bob, 10, 0);
    {
        var changes = ChangeSet{};
        defer changes.deinit(allocator);
        try commitForTest(&store, &changes);
        try std.testing.expect(!store.hasPendingChanges());
        try std.testing.expectEqual(@as(usize, 1), changes.accounts.items.len);
        try std.testing.expect(changes.accounts.items[0].previous == null);
        // Slot 10 was staged as zero over an absent slot: not a change.
        try std.testing.expectEqual(@as(usize, 1), changes.storage.items.len);
    }
    // The overlay is empty now, so every read below comes from disk.
    try std.testing.expectEqual(@as(u256, 7), try store.getBalance(bob));
    try std.testing.expectEqualStrings("code", try store.getCode(bob));
    try std.testing.expectEqual(@as(u256, 99), try store.getStorage(bob, 9));

    try store.setBalance(bob, 7);
    try store.setStorage(bob, 9, 100);
    try store.deleteAccount(bob);
    var changes = ChangeSet{};
    defer changes.deinit(allocator);
    try commitForTest(&store, &changes);
    try std.testing.expectEqual(@as(u256, 7), changes.accounts.items[0].previous.?.balance);
    try std.testing.expectEqual(@as(usize, 1), changes.storage.items.len);
    try std.testing.expectEqual(@as(u256, 99), changes.storage.items[0].previous);
    try std.testing.expect(!try store.accountExists(bob));
    try std.testing.expectEqual(@as(u256, 0), try store.getStorage(bob, 9));
    try std.testing.expectEqualStrings("code", try store.codeByHash((try store.putCode("code"))));
}

test {
    _ = @import("disk_state_store_test.zig");
}
