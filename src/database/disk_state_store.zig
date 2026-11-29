//! `DiskStateStore`: the durable world-state mirror behind `--datadir`.
//!
//! It holds the last committed world state (accounts, storage, deduplicated
//! bytecode) in memory, satisfies the `database.checkStateStore` contract, and
//! tracks which keys changed since the last `drainBatch`. `DiskStore` turns
//! each drained batch into checksummed WAL records, so disk writes stay
//! proportional to what changed rather than to total state size.
const std = @import("std");
const primitives = @import("primitives");
const state_store = @import("state_store.zig");
const wal = @import("wal.zig");
const disk_codec = @import("disk_codec.zig");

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

const Undo = union(enum) {
    account: struct { address: primitives.Address, previous: ?AccountRecord },
    storage: struct { key: StorageKey, previous: ?u256 },
};

pub const DiskStateStore = struct {
    allocator: std.mem.Allocator,
    accounts: std.AutoHashMapUnmanaged(primitives.Address, AccountRecord) = .empty,
    storage: std.AutoHashMapUnmanaged(StorageKey, u256) = .empty,
    codes: std.AutoHashMapUnmanaged([32]u8, []u8) = .empty,
    dirty_accounts: std.AutoHashMapUnmanaged(primitives.Address, void) = .empty,
    dirty_storage: std.AutoHashMapUnmanaged(StorageKey, void) = .empty,
    new_codes: std.ArrayListUnmanaged([32]u8) = .empty,
    undo_log: std.ArrayListUnmanaged(Undo) = .empty,
    checkpoints: std.ArrayListUnmanaged(usize) = .empty,
    snapshots: std.AutoHashMapUnmanaged(u64, usize) = .empty,
    next_snapshot_id: u64 = 1,

    pub fn init(allocator: std.mem.Allocator) DiskStateStore {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *DiskStateStore) void {
        var code_it = self.codes.valueIterator();
        while (code_it.next()) |bytes| self.allocator.free(bytes.*);
        self.codes.deinit(self.allocator);
        self.accounts.deinit(self.allocator);
        self.storage.deinit(self.allocator);
        self.dirty_accounts.deinit(self.allocator);
        self.dirty_storage.deinit(self.allocator);
        self.new_codes.deinit(self.allocator);
        self.undo_log.deinit(self.allocator);
        self.checkpoints.deinit(self.allocator);
        self.snapshots.deinit(self.allocator);
    }

    // ---- account-level primitives used by the runtime sync ----

    pub fn getAccount(self: *const DiskStateStore, address: primitives.Address) ?AccountRecord {
        return self.accounts.get(address);
    }

    pub fn putAccount(self: *DiskStateStore, address: primitives.Address, record: AccountRecord) !void {
        try self.undo_log.ensureUnusedCapacity(self.allocator, 1);
        try self.dirty_accounts.put(self.allocator, address, {});
        const previous = try self.accounts.fetchPut(self.allocator, address, record);
        self.undo_log.appendAssumeCapacity(.{ .account = .{
            .address = address,
            .previous = if (previous) |kv| kv.value else null,
        } });
    }

    /// Stores `code` under its keccak hash (deduplicated) and returns the hash.
    pub fn putCode(self: *DiskStateStore, code: []const u8) ![32]u8 {
        if (code.len == 0) return empty_code_hash;
        var hash: [32]u8 = undefined;
        std.crypto.hash.sha3.Keccak256.hash(code, &hash, .{});
        if (self.codes.contains(hash)) return hash;
        try self.new_codes.ensureUnusedCapacity(self.allocator, 1);
        const owned = try self.allocator.dupe(u8, code);
        errdefer self.allocator.free(owned);
        try self.codes.put(self.allocator, hash, owned);
        self.new_codes.appendAssumeCapacity(hash);
        return hash;
    }

    /// Inserts code loaded from disk without marking it dirty.
    pub fn loadCode(self: *DiskStateStore, hash: [32]u8, code: []const u8) !void {
        if (self.codes.contains(hash)) return;
        const owned = try self.allocator.dupe(u8, code);
        errdefer self.allocator.free(owned);
        try self.codes.put(self.allocator, hash, owned);
    }

    pub fn codeByHash(self: *const DiskStateStore, hash: [32]u8) []const u8 {
        return self.codes.get(hash) orelse &.{};
    }

    pub fn putStorageValue(self: *DiskStateStore, key: StorageKey, value: u256) !void {
        try self.undo_log.ensureUnusedCapacity(self.allocator, 1);
        try self.dirty_storage.put(self.allocator, key, {});
        const previous: ?u256 = if (value == 0)
            if (self.storage.fetchRemove(key)) |kv| kv.value else null
        else if (try self.storage.fetchPut(self.allocator, key, value)) |kv| kv.value else null;
        self.undo_log.appendAssumeCapacity(.{ .storage = .{ .key = key, .previous = previous } });
    }

    // ---- StateStore contract (database.checkStateStore) ----

    pub fn getBalance(self: *DiskStateStore, address: primitives.Address) anyerror!u256 {
        return (self.getAccount(address) orelse AccountRecord{}).balance;
    }

    pub fn setBalance(self: *DiskStateStore, address: primitives.Address, balance: u256) anyerror!void {
        var record = self.getAccount(address) orelse AccountRecord{};
        record.balance = balance;
        try self.putAccount(address, record);
    }

    pub fn getNonce(self: *DiskStateStore, address: primitives.Address) anyerror!u64 {
        return (self.getAccount(address) orelse AccountRecord{}).nonce;
    }

    pub fn setNonce(self: *DiskStateStore, address: primitives.Address, nonce: u64) anyerror!void {
        var record = self.getAccount(address) orelse AccountRecord{};
        record.nonce = nonce;
        try self.putAccount(address, record);
    }

    pub fn getCode(self: *DiskStateStore, address: primitives.Address) anyerror![]const u8 {
        const record = self.getAccount(address) orelse return &.{};
        return self.codeByHash(record.code_hash);
    }

    pub fn setCode(self: *DiskStateStore, address: primitives.Address, code: []const u8) anyerror!void {
        var record = self.getAccount(address) orelse AccountRecord{};
        record.code_hash = try self.putCode(code);
        try self.putAccount(address, record);
    }

    pub fn getStorage(self: *DiskStateStore, address: primitives.Address, slot: u256) anyerror!u256 {
        return self.storage.get(.{ .address = address, .slot = slot }) orelse 0;
    }

    pub fn setStorage(self: *DiskStateStore, address: primitives.Address, slot: u256, value: u256) anyerror!void {
        try self.putStorageValue(.{ .address = address, .slot = slot }, value);
    }

    pub fn accountExists(self: *DiskStateStore, address: primitives.Address) anyerror!bool {
        return self.accounts.contains(address);
    }

    pub fn deleteAccount(self: *DiskStateStore, address: primitives.Address) anyerror!void {
        var doomed = std.ArrayListUnmanaged(StorageKey).empty;
        defer doomed.deinit(self.allocator);
        var it = self.storage.keyIterator();
        while (it.next()) |key| {
            if (std.mem.eql(u8, &key.address.bytes, &address.bytes)) try doomed.append(self.allocator, key.*);
        }
        for (doomed.items) |key| try self.putStorageValue(key, 0);
        try self.undo_log.ensureUnusedCapacity(self.allocator, 1);
        try self.dirty_accounts.put(self.allocator, address, {});
        const previous = self.accounts.fetchRemove(address);
        self.undo_log.appendAssumeCapacity(.{ .account = .{
            .address = address,
            .previous = if (previous) |kv| kv.value else null,
        } });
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
    }

    fn rollbackTo(self: *DiskStateStore, mark: usize) void {
        std.debug.assert(mark <= self.undo_log.items.len);
        while (self.undo_log.items.len > mark) {
            const entry = self.undo_log.pop() orelse break;
            switch (entry) {
                .account => |a| if (a.previous) |prev| {
                    self.accounts.put(self.allocator, a.address, prev) catch |err| {
                        std.log.err("disk_state_store rollback put failed: {s}", .{@errorName(err)});
                    };
                } else {
                    _ = self.accounts.remove(a.address);
                },
                .storage => |s| if (s.previous) |prev| {
                    self.storage.put(self.allocator, s.key, prev) catch |err| {
                        std.log.err("disk_state_store rollback put failed: {s}", .{@errorName(err)});
                    };
                } else {
                    _ = self.storage.remove(s.key);
                },
            }
        }
    }

    /// Drops undo history after the runtime has flushed a durable batch: the
    /// mirror only ever rolls back within a single runtime sync.
    pub fn clearJournal(self: *DiskStateStore) void {
        self.undo_log.clearRetainingCapacity();
        self.checkpoints.clearRetainingCapacity();
        self.snapshots.clearRetainingCapacity();
    }

    pub fn hasPendingChanges(self: *const DiskStateStore) bool {
        return self.dirty_accounts.count() > 0 or self.dirty_storage.count() > 0 or self.new_codes.items.len > 0;
    }

    /// Serializes every key changed since the last drain as WAL records and
    /// clears the dirty sets.
    pub fn drainBatch(self: *DiskStateStore, out: *std.ArrayList(u8)) !void {
        var payload = std.ArrayList(u8){};
        defer payload.deinit(self.allocator);
        const w = disk_codec.Writer{ .allocator = self.allocator, .out = &payload };
        for (self.new_codes.items) |hash| {
            payload.clearRetainingCapacity();
            try w.bytes(&hash);
            try w.bytes(self.codeByHash(hash));
            try wal.appendRecord(self.allocator, out, .code, payload.items);
        }
        var acct_it = self.dirty_accounts.keyIterator();
        while (acct_it.next()) |address| {
            payload.clearRetainingCapacity();
            if (self.accounts.get(address.*)) |record| {
                try encodeAccount(w, address.*, record);
                try wal.appendRecord(self.allocator, out, .account, payload.items);
            } else {
                try w.bytes(&address.bytes);
                try wal.appendRecord(self.allocator, out, .account_delete, payload.items);
            }
        }
        var slot_it = self.dirty_storage.keyIterator();
        while (slot_it.next()) |key| {
            payload.clearRetainingCapacity();
            try encodeStorage(w, key.*, self.storage.get(key.*) orelse 0);
            try wal.appendRecord(self.allocator, out, .storage, payload.items);
        }
        self.new_codes.clearRetainingCapacity();
        self.dirty_accounts.clearRetainingCapacity();
        self.dirty_storage.clearRetainingCapacity();
    }

    /// Serializes the full state (for compaction snapshots).
    pub fn writeFull(self: *const DiskStateStore, out: *std.ArrayList(u8)) !void {
        var payload = std.ArrayList(u8){};
        defer payload.deinit(self.allocator);
        const w = disk_codec.Writer{ .allocator = self.allocator, .out = &payload };
        var code_it = self.codes.iterator();
        while (code_it.next()) |entry| {
            payload.clearRetainingCapacity();
            try w.bytes(entry.key_ptr);
            try w.bytes(entry.value_ptr.*);
            try wal.appendRecord(self.allocator, out, .code, payload.items);
        }
        var acct_it = self.accounts.iterator();
        while (acct_it.next()) |entry| {
            payload.clearRetainingCapacity();
            try encodeAccount(w, entry.key_ptr.*, entry.value_ptr.*);
            try wal.appendRecord(self.allocator, out, .account, payload.items);
        }
        var slot_it = self.storage.iterator();
        while (slot_it.next()) |entry| {
            payload.clearRetainingCapacity();
            try encodeStorage(w, entry.key_ptr.*, entry.value_ptr.*);
            try wal.appendRecord(self.allocator, out, .storage, payload.items);
        }
    }

    /// Applies one replayed state record without marking anything dirty.
    pub fn applyRecord(self: *DiskStateStore, tag: wal.Tag, payload: []const u8) !void {
        var r = disk_codec.Reader.init(payload);
        switch (tag) {
            .code => {
                const hash = try r.fixed(32);
                try self.loadCode(hash, r.data[r.pos..]);
            },
            .account => {
                const address = try r.address();
                const record = AccountRecord{
                    .nonce = try r.int(u64),
                    .balance = try r.int(u256),
                    .code_hash = try r.fixed(32),
                    .storage_root = try r.fixed(32),
                };
                try self.accounts.put(self.allocator, address, record);
            },
            .account_delete => _ = self.accounts.remove(try r.address()),
            .storage => {
                const key = StorageKey{ .address = try r.address(), .slot = try r.int(u256) };
                const value = try r.int(u256);
                if (value == 0) {
                    _ = self.storage.remove(key);
                } else {
                    try self.storage.put(self.allocator, key, value);
                }
            },
            else => return error.CorruptRecord,
        }
    }
};

fn encodeAccount(w: disk_codec.Writer, address: primitives.Address, record: AccountRecord) !void {
    try w.bytes(&address.bytes);
    try w.int(u64, record.nonce);
    try w.int(u256, record.balance);
    try w.bytes(&record.code_hash);
    try w.bytes(&record.storage_root);
}

fn encodeStorage(w: disk_codec.Writer, key: StorageKey, value: u256) !void {
    try w.bytes(&key.address.bytes);
    try w.int(u256, key.slot);
    try w.int(u256, value);
}

comptime {
    state_store.checkStateStore(DiskStateStore);
}

test "disk state store satisfies the StateStore contract with journaling" {
    const allocator = std.testing.allocator;
    var store = DiskStateStore.init(allocator);
    defer store.deinit();
    const alice = primitives.Address{ .bytes = [_]u8{0xa1} ** 20 };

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

test "disk state store drains dirty keys and replays them" {
    const allocator = std.testing.allocator;
    var store = DiskStateStore.init(allocator);
    defer store.deinit();
    const bob = primitives.Address{ .bytes = [_]u8{0xb0} ** 20 };
    try store.setBalance(bob, 7);
    try store.setCode(bob, "code");
    try store.setStorage(bob, 9, 99);

    var batch = std.ArrayList(u8){};
    defer batch.deinit(allocator);
    try store.drainBatch(&batch);
    try std.testing.expect(!store.hasPendingChanges());

    var replica = DiskStateStore.init(allocator);
    defer replica.deinit();
    var scanner = wal.Scanner.init(batch.items);
    while (scanner.next()) |record| try replica.applyRecord(record.tag, record.payload);
    try std.testing.expectEqual(@as(u256, 7), try replica.getBalance(bob));
    try std.testing.expectEqualStrings("code", try replica.getCode(bob));
    try std.testing.expectEqual(@as(u256, 99), try replica.getStorage(bob, 9));
}
