//! Crash-safe, disk-native `--datadir` store.
//!
//! Everything lives in one ordered KV store under `<datadir>/kv/` (see
//! `kv/db.zig` for the file layout and `keys.zig` for the key schema): world
//! state, canonical blocks with receipts, per-block reverse changesets with
//! their history index, and the head metadata.
//!
//! `commit` gathers the staged state writes, staged chain changes, the history
//! entries derived from them and the new head metadata into one KV batch. The
//! batch is appended to the KV write-ahead log and fsynced as a unit, so after
//! a crash the datadir holds either all of a commit or none of it. Nothing but
//! the staged batch and a bounded block cache is kept in memory.
//!
//! A version-1 datadir (`state.wal`, `chain.wal`, `snapshot.bin`,
//! `meta.json`) is migrated into the KV store the first time it is opened.
//! The import is verified before it is marked complete, the version-1 files
//! are then moved to `<datadir>/legacy-v1/` and never deleted, and `meta.json`
//! is rewritten as a version-2 marker that a version-1 binary refuses.
const std = @import("std");
const native_io = @import("../platform/native/io.zig");
const block_record = @import("block_record.zig");
const dirty_tracker = @import("dirty_tracker.zig");
const disk_legacy = @import("disk_legacy.zig");
const disk_meta = @import("disk_meta.zig");
const disk_state_store = @import("disk_state_store.zig");
const history_store = @import("history_store.zig");
const keys = @import("keys.zig");
const kv = @import("kv/db.zig");
const durable = @import("kv/durable.zig");
const write_batch = @import("kv/write_batch.zig");

pub const Meta = disk_meta.Meta;
pub const DiskStateStore = disk_state_store.DiskStateStore;
pub const StoredBlock = block_record.StoredBlock;

pub const kv_dir_name = "kv";
/// Default history window: reads older than this fall back to block replay.
pub const default_history_retention: u64 = 10_064;
/// Entries per KV batch while migrating a version-1 datadir.
const migrate_batch_entries: usize = 4096;

pub const Options = struct {
    /// Blocks of reverse changesets kept behind the head. Null keeps all of
    /// them; zero records none.
    history_retention: ?u64 = default_history_retention,
    kv: kv.Options = .{},
};

pub const DiskStore = struct {
    allocator: std.mem.Allocator,
    dir: std.Io.Dir,
    /// Heap-allocated so `state` can keep a stable pointer to it.
    db: *kv.Db,
    state: DiskStateStore,
    options: Options,
    meta: ?Meta = null,
    /// Canonical head number as committed on disk.
    committed_head: u64 = 0,
    /// Lowest head the staged batch cuts the chain back to, if any.
    truncate_to: ?u64 = null,
    /// Staged blocks; `staged.items[i]` is block `stagedBase() + 1 + i`.
    staged: std.ArrayListUnmanaged(StoredBlock) = .empty,
    /// Reads at blocks below the floor are not served from history.
    history_floor: u64 = 0,
    tracker: dirty_tracker.DirtyTracker,
    recovered_torn_bytes: u64 = 0,
    migrated_legacy: bool = false,
    /// Set once history was cleared while retention is zero.
    history_cleared: bool = false,
    /// Set when a commit failed part-way; every later commit is refused.
    failed: bool = false,
    scratch: std.ArrayList(u8) = .empty,

    pub fn open(allocator: std.mem.Allocator, path: []const u8) !DiskStore {
        return openWithOptions(allocator, path, .{});
    }

    /// Opens (creating if needed) `path` and recovers the last committed state.
    pub fn openWithOptions(allocator: std.mem.Allocator, path: []const u8, options: Options) !DiskStore {
        try std.Io.Dir.cwd().createDirPath(native_io.handle(), path);
        const dir = try std.Io.Dir.cwd().openDir(native_io.handle(), path, .{ .iterate = true });
        errdefer dir.close(native_io.handle());
        const kv_path = try std.Io.Dir.path.join(allocator, &.{ path, kv_dir_name });
        defer allocator.free(kv_path);
        const db = try allocator.create(kv.Db);
        errdefer allocator.destroy(db);
        db.* = try kv.Db.open(allocator, kv_path, options.kv);
        errdefer db.deinit();
        try durable.syncDir(dir);
        var store = DiskStore{
            .allocator = allocator,
            .dir = dir,
            .db = db,
            .state = DiskStateStore.init(allocator, db),
            .options = options,
            .tracker = dirty_tracker.DirtyTracker.init(allocator),
            .recovered_torn_bytes = db.recovered_torn_bytes,
        };
        errdefer store.releaseMemory();
        try store.recover();
        return store;
    }

    pub fn deinit(self: *DiskStore) void {
        self.releaseMemory();
        self.db.deinit();
        self.allocator.destroy(self.db);
        self.dir.close(native_io.handle());
    }

    fn releaseMemory(self: *DiskStore) void {
        self.dropStaged();
        self.staged.deinit(self.allocator);
        self.state.deinit();
        self.tracker.deinit();
        self.scratch.deinit(self.allocator);
    }

    fn dropStaged(self: *DiskStore) void {
        for (self.staged.items) |*block| block.deinit(self.allocator);
        self.staged.clearRetainingCapacity();
        self.truncate_to = null;
    }

    /// Recognizes the datadir layout by its explicit version and brings it to
    /// the key-value layout:
    ///
    /// ```text
    /// meta.json   kv has meta   action
    /// absent      no            fresh datadir
    /// version 1   no            import (verified), then archive and mark
    /// version 1   yes           import finished earlier: archive and mark
    /// absent      yes           write the marker
    /// version 2   yes           nothing to do
    /// version 2   no            error.CorruptDataDir
    /// other       any           error.UnsupportedDataDirVersion
    /// ```
    ///
    /// The version-1 files are read-only until the import is durable and
    /// verified, so an interrupted conversion leaves them usable and the next
    /// open repeats it from the start.
    fn recover(self: *DiskStore) !void {
        const layout = try disk_meta.readVersion(self.allocator, self.dir);
        if (layout) |version| {
            const known = version == disk_meta.format_version or version == disk_meta.kv_format_version;
            if (!known) return error.UnsupportedDataDirVersion;
        }
        const legacy_present = layout != null and layout.? == disk_meta.format_version;
        var has_meta = try self.db.contains(keys.meta);
        if (!has_meta and legacy_present) {
            var legacy = (try disk_legacy.load(self.allocator, self.dir)) orelse return error.CorruptDataDir;
            defer legacy.deinit();
            // Keys of an interrupted earlier attempt may describe an older
            // version-1 state; start from an empty store every time.
            try self.clearStore();
            try self.importLegacy(&legacy);
            self.migrated_legacy = true;
            has_meta = true;
        }
        if (!has_meta) {
            if (layout != null) return error.CorruptDataDir;
            return;
        }
        if (!try self.db.get(keys.meta, &self.scratch)) return error.CorruptDataDir;
        const meta = try disk_meta.decodeVersion(self.allocator, self.scratch.items, disk_meta.kv_format_version);
        if (legacy_present) try disk_legacy.archive(self.dir);
        if (layout == null or legacy_present) try self.writeMarker(meta);
        self.meta = meta;
        self.committed_head = meta.head_number;
        if (try self.db.get(keys.history_floor, &self.scratch)) {
            if (self.scratch.items.len != 8) return error.CorruptDataDir;
            self.history_floor = std.mem.readInt(u64, self.scratch.items[0..8], .little);
        }
        if (self.committed_head > 0 and (try self.blockHashAt(self.committed_head)) == null) {
            return error.CorruptDataDir;
        }
    }

    /// Writes the layout marker `meta.json` (see `disk_meta.zig`).
    fn writeMarker(self: *DiskStore, meta: Meta) !void {
        try disk_meta.writeAtomicVersion(self.allocator, self.dir, meta, disk_meta.kv_format_version);
    }

    /// Deletes every key of the store, a bounded batch at a time.
    fn clearStore(self: *DiskStore) !void {
        var batch = write_batch.WriteBatch{};
        defer batch.deinit(self.allocator);
        while (true) {
            batch.clear();
            {
                var it = try self.db.iterator("");
                defer it.deinit();
                while (batch.count < migrate_batch_entries) {
                    const entry = (try it.next()) orelse break;
                    try batch.delete(self.allocator, entry.key);
                }
            }
            if (batch.count == 0) return;
            try self.db.write(&batch);
        }
    }

    /// Copies a version-1 datadir into the KV store. The meta key is written
    /// last, so a crash mid-way leaves no meta and the import simply reruns.
    fn importLegacy(self: *DiskStore, legacy: *disk_legacy.Legacy) !void {
        const allocator = self.allocator;
        var batch = write_batch.WriteBatch{};
        defer batch.deinit(allocator);
        var code_it = legacy.codes.iterator();
        while (code_it.next()) |entry| {
            try batch.put(allocator, &keys.code(entry.key_ptr.*), entry.value_ptr.*);
            try self.flushMigration(&batch, false);
        }
        var acct_it = legacy.accounts.iterator();
        while (acct_it.next()) |entry| {
            const record = disk_state_store.encodeAccount(entry.value_ptr.*);
            try batch.put(allocator, &keys.account(entry.key_ptr.*), &record);
            try self.flushMigration(&batch, false);
        }
        var slot_it = legacy.storage.iterator();
        while (slot_it.next()) |entry| {
            const key = keys.storage(entry.key_ptr.address, entry.key_ptr.slot);
            try batch.put(allocator, &key, &disk_state_store.encodeSlotValue(entry.value_ptr.*));
            try self.flushMigration(&batch, false);
        }
        for (legacy.blocks.items) |block| {
            self.scratch.clearRetainingCapacity();
            try block_record.encode(
                allocator,
                &self.scratch,
                block.number,
                block.hash,
                block.requests_hash,
                block.rlp,
                block.receipts,
            );
            try batch.put(allocator, &keys.numbered(keys.block_prefix, block.number), self.scratch.items);
            try batch.put(allocator, &keys.numbered(keys.block_hash_prefix, block.number), &block.hash);
            try self.flushMigration(&batch, true);
        }
        try self.flushMigration(&batch, true);
        try self.verifyImport(legacy);
        // No changesets exist for the migrated chain: history starts at its head.
        var floor: [8]u8 = undefined;
        std.mem.writeInt(u64, &floor, legacy.meta.head_number, .little);
        try batch.put(allocator, keys.history_floor, &floor);
        const meta_bytes = try disk_meta.encodeVersion(allocator, legacy.meta, disk_meta.kv_format_version);
        defer allocator.free(meta_bytes);
        try batch.put(allocator, keys.meta, meta_bytes);
        try self.db.write(&batch);
    }

    /// Reads every imported record back from the store and compares it with
    /// the version-1 source. The meta key, which marks the import complete, is
    /// written only after this passes.
    fn verifyImport(self: *DiskStore, legacy: *disk_legacy.Legacy) !void {
        var code_it = legacy.codes.iterator();
        while (code_it.next()) |entry| {
            if (!try self.db.get(&keys.code(entry.key_ptr.*), &self.scratch)) return error.MigrationVerifyFailed;
            if (!std.mem.eql(u8, self.scratch.items, entry.value_ptr.*)) return error.MigrationVerifyFailed;
        }
        var acct_it = legacy.accounts.iterator();
        while (acct_it.next()) |entry| {
            const stored = (try self.state.committedAccount(entry.key_ptr.*)) orelse return error.MigrationVerifyFailed;
            if (!std.meta.eql(stored, entry.value_ptr.*)) return error.MigrationVerifyFailed;
        }
        var slot_it = legacy.storage.iterator();
        while (slot_it.next()) |entry| {
            const stored = try self.state.committedStorage(entry.key_ptr.*);
            if (stored != entry.value_ptr.*) return error.MigrationVerifyFailed;
        }
        for (legacy.blocks.items) |block| {
            const key = keys.numbered(keys.block_hash_prefix, block.number);
            if (!try self.db.get(&key, &self.scratch)) return error.MigrationVerifyFailed;
            if (!std.mem.eql(u8, self.scratch.items, &block.hash)) return error.MigrationVerifyFailed;
        }
    }

    fn flushMigration(self: *DiskStore, batch: *write_batch.WriteBatch, force: bool) !void {
        if (!force and batch.count < migrate_batch_entries) return;
        try self.db.write(batch);
        batch.clear();
    }

    pub fn hasData(self: *const DiskStore) bool {
        return self.meta != null;
    }

    fn stagedBase(self: *const DiskStore) u64 {
        return @min(self.committed_head, self.truncate_to orelse self.committed_head);
    }

    /// Head number including staged blocks and truncation.
    pub fn headNumber(self: *const DiskStore) u64 {
        return self.stagedBase() + self.staged.items.len;
    }

    pub fn blockHashAt(self: *DiskStore, number: u64) !?[32]u8 {
        if (number == 0 or number > self.headNumber()) return null;
        const base = self.stagedBase();
        if (number > base) return self.staged.items[@intCast(number - base - 1)].hash;
        const key = keys.numbered(keys.block_hash_prefix, number);
        if (!try self.db.get(&key, &self.scratch)) return error.CorruptDataDir;
        if (self.scratch.items.len != 32) return error.CorruptDataDir;
        return self.scratch.items[0..32].*;
    }

    /// Returns an owned copy of canonical block `number`, or null when absent.
    pub fn readBlock(self: *DiskStore, allocator: std.mem.Allocator, number: u64) !?StoredBlock {
        if (number == 0 or number > self.headNumber()) return null;
        const base = self.stagedBase();
        if (number > base) {
            const block = &self.staged.items[@intCast(number - base - 1)];
            const rlp = try allocator.dupe(u8, block.rlp);
            errdefer allocator.free(rlp);
            return .{
                .number = block.number,
                .hash = block.hash,
                .requests_hash = block.requests_hash,
                .rlp = rlp,
                .receipts = try allocator.dupe(u8, block.receipts),
            };
        }
        if (!try self.db.get(&keys.numbered(keys.block_prefix, number), &self.scratch)) return error.CorruptDataDir;
        var block = try block_record.decode(allocator, self.scratch.items);
        if (block.number != number) {
            block.deinit(allocator);
            return error.CorruptDataDir;
        }
        return block;
    }

    // ---- staging (not durable until `commit`) ----

    /// Stages canonical block `number`, which must extend the stored chain.
    pub fn appendBlock(
        self: *DiskStore,
        number: u64,
        hash: [32]u8,
        requests_hash: ?[32]u8,
        rlp: []const u8,
        receipts: []const u8,
    ) !void {
        if (self.failed) return error.DiskStoreFailed;
        if (number != self.headNumber() + 1) return error.NonContiguousBlock;
        var stored = StoredBlock{
            .number = number,
            .hash = hash,
            .requests_hash = requests_hash,
            .rlp = try self.allocator.dupe(u8, rlp),
            .receipts = undefined,
        };
        errdefer self.allocator.free(stored.rlp);
        stored.receipts = try self.allocator.dupe(u8, receipts);
        errdefer self.allocator.free(stored.receipts);
        try self.staged.append(self.allocator, stored);
    }

    /// Stages removal of every stored block above `keep_through` (a reorg).
    pub fn truncateChain(self: *DiskStore, keep_through: u64) !void {
        if (self.failed) return error.DiskStoreFailed;
        if (keep_through >= self.headNumber()) return;
        const base = self.stagedBase();
        if (keep_through >= base) {
            while (self.staged.items.len > keep_through - base) {
                var block = self.staged.pop() orelse break;
                block.deinit(self.allocator);
            }
            return;
        }
        for (self.staged.items) |*block| block.deinit(self.allocator);
        self.staged.clearRetainingCapacity();
        self.truncate_to = keep_through;
    }

    pub fn hasPendingChanges(self: *const DiskStore) bool {
        return self.staged.items.len > 0 or self.truncate_to != null or self.state.hasPendingChanges();
    }

    // ---- durability ----

    /// Durably commits staged state + chain changes and the new head `meta`.
    pub fn commit(self: *DiskStore, meta: Meta) !void {
        if (self.failed) return error.DiskStoreFailed;
        if (self.meta) |current| {
            if (current.chain_id != meta.chain_id) return error.ChainIdMismatch;
        }
        if (meta.head_number != self.headNumber()) return error.HeadNumberMismatch;
        const allocator = self.allocator;
        var batch = write_batch.WriteBatch{};
        defer batch.deinit(allocator);
        var changes = disk_state_store.ChangeSet{};
        defer changes.deinit(allocator);
        try self.state.collectWrites(&batch, &changes);
        const chain_staged = self.staged.items.len > 0 or self.truncate_to != null;
        if (batch.count == 0 and !chain_staged) {
            if (self.meta) |current| if (current.eql(meta)) return self.state.clearPending();
        }

        self.failed = true;
        const transition = history_store.Transition{
            .old_head = self.committed_head,
            .base = self.stagedBase(),
            .new_head = meta.head_number,
        };
        try self.stageChain(&batch, transition);
        try self.stageHistory(&batch, &changes, transition);
        var next = meta;
        next.seq = (if (self.meta) |m| m.seq else 0) + 1;
        const meta_bytes = try disk_meta.encodeVersion(allocator, next, disk_meta.kv_format_version);
        defer allocator.free(meta_bytes);
        try batch.put(allocator, keys.meta, meta_bytes);
        try self.db.write(&batch);
        // The first commit also marks the directory as a key-value datadir.
        if (self.meta == null) try self.writeMarker(next);

        self.meta = next;
        self.committed_head = next.head_number;
        self.dropStaged();
        self.state.clearPending();
        self.failed = false;
    }

    fn stageChain(self: *DiskStore, batch: *write_batch.WriteBatch, t: history_store.Transition) !void {
        const allocator = self.allocator;
        var number = t.base + 1;
        while (number <= t.old_head) : (number += 1) {
            try batch.delete(allocator, &keys.numbered(keys.block_prefix, number));
            try batch.delete(allocator, &keys.numbered(keys.block_hash_prefix, number));
        }
        for (self.staged.items) |block| {
            self.scratch.clearRetainingCapacity();
            try block_record.encode(
                allocator,
                &self.scratch,
                block.number,
                block.hash,
                block.requests_hash,
                block.rlp,
                block.receipts,
            );
            try batch.put(allocator, &keys.numbered(keys.block_prefix, block.number), self.scratch.items);
            try batch.put(allocator, &keys.numbered(keys.block_hash_prefix, block.number), &block.hash);
        }
    }

    fn stageHistory(
        self: *DiskStore,
        batch: *write_batch.WriteBatch,
        changes: *const disk_state_store.ChangeSet,
        t: history_store.Transition,
    ) !void {
        const retention = self.options.history_retention;
        const previous = self.history_floor;
        var floor = previous;
        const disabled = retention != null and retention.? == 0;
        if (disabled or t.base < previous) {
            // History is off, or a reorg reached below the pruned window so
            // the pre-images at its base are gone: restart history at the head.
            floor = t.new_head;
            // With history off nothing is recorded, so one full clear suffices.
            if (!(disabled and self.history_cleared)) {
                _ = try history_store.prune(self.allocator, self.db, batch, 0, std.math.maxInt(u64));
            }
            self.history_cleared = disabled;
        } else {
            if (retention) |window| floor = @max(floor, t.new_head -| window);
            try history_store.record(self.allocator, self.db, batch, changes, t, floor);
            if (floor > previous) _ = try history_store.prune(self.allocator, self.db, batch, previous, floor);
        }
        if (floor == self.history_floor) return;
        var bytes: [8]u8 = undefined;
        std.mem.writeInt(u64, &bytes, floor, .little);
        try batch.put(self.allocator, keys.history_floor, &bytes);
        self.history_floor = floor;
    }

    /// True when reads at `block` can be answered from the history index.
    pub fn historyCovers(self: *DiskStore, block: u64) !bool {
        if (block < self.history_floor or block > self.committed_head) return false;
        // The configured window applies at once, before the next commit prunes.
        if (self.options.history_retention) |window| {
            if (block < self.committed_head and block < self.committed_head -| window) return false;
            if (window == 0 and block < self.committed_head) return false;
        }
        return !try history_store.inUnrecordedRange(self.db, block);
    }

    /// Flushes the memtable and merges all tables into one, bounding disk
    /// usage to one image of the live data. The KV log is empty afterwards.
    pub fn compact(self: *DiskStore) !void {
        if (self.failed) return error.DiskStoreFailed;
        if (self.hasPendingChanges()) return error.UncommittedChanges;
        try self.db.compactAll();
    }
};

test {
    _ = @import("disk_store_test.zig");
}
