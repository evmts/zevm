//! Crash-safe `--datadir` store: append-only WALs plus a compacted snapshot.
//!
//! Layout inside `<datadir>/`:
//!
//! ```text
//! state.wal      account / storage / code records, batches end in commit{seq}
//! chain.wal      canonical block (+receipts) and truncate records, same batching
//! snapshot.bin   compacted full image: snapshot_header{seq}, records, commit{seq}
//! meta.json      chain identity + committed seq + head metadata (temp + rename)
//! ```
//!
//! A commit appends one batch to each WAL, fsyncs both, then atomically
//! replaces `meta.json`. `meta.json` is written last, so its `seq` names the
//! newest batch present in both WALs. Recovery replays batches with
//! `snapshot_seq < seq <= meta.seq` and truncates anything after: a torn or
//! never-acknowledged batch from a power loss is discarded, never replayed.
const std = @import("std");
const wal = @import("wal.zig");
const disk_codec = @import("disk_codec.zig");
const disk_meta = @import("disk_meta.zig");
const disk_state_store = @import("disk_state_store.zig");

pub const Meta = disk_meta.Meta;
pub const DiskStateStore = disk_state_store.DiskStateStore;

pub const state_wal_name = "state.wal";
pub const chain_wal_name = "chain.wal";
pub const snapshot_name = "snapshot.bin";
pub const snapshot_tmp_name = "snapshot.bin.tmp";
const max_file_bytes: usize = @min(std.math.maxInt(usize), 4 * 1024 * 1024 * 1024);

/// One canonical block as persisted: full block RLP plus encoded receipts.
pub const StoredBlock = struct {
    number: u64,
    hash: [32]u8,
    requests_hash: ?[32]u8,
    rlp: []u8,
    receipts: []u8,

    pub fn deinit(self: *StoredBlock, allocator: std.mem.Allocator) void {
        allocator.free(self.rlp);
        allocator.free(self.receipts);
    }
};

pub const DiskStore = struct {
    allocator: std.mem.Allocator,
    dir: std.fs.Dir,
    state: DiskStateStore,
    /// `blocks.items[i]` is canonical block number `i + 1` (genesis is implied).
    blocks: std.ArrayListUnmanaged(StoredBlock) = .empty,
    meta: ?Meta = null,
    snapshot_seq: u64 = 0,
    state_wal: std.fs.File,
    chain_wal: std.fs.File,
    pending_chain: std.ArrayListUnmanaged(u8) = .empty,
    recovered_torn_bytes: u64 = 0,
    /// Set when a commit failed part-way; the in-memory mirror may then be
    /// ahead of disk, so every later commit is refused.
    failed: bool = false,

    /// Opens (creating if needed) `path` and recovers the last committed state.
    pub fn open(allocator: std.mem.Allocator, path: []const u8) !DiskStore {
        try std.fs.cwd().makePath(path);
        // syncDir fsyncs this descriptor. Without `iterate`, Linux opens the
        // directory with O_PATH, and fsync on an O_PATH descriptor is EBADF.
        var dir = try std.fs.cwd().openDir(path, .{ .iterate = true });
        errdefer dir.close();
        const state_file = try dir.createFile(state_wal_name, .{ .read = true, .truncate = false });
        errdefer state_file.close();
        const chain_file = try dir.createFile(chain_wal_name, .{ .read = true, .truncate = false });
        errdefer chain_file.close();
        try syncDir(dir);
        var store = DiskStore{
            .allocator = allocator,
            .dir = dir,
            .state = DiskStateStore.init(allocator),
            .state_wal = state_file,
            .chain_wal = chain_file,
        };
        errdefer store.releaseMemory();
        try store.recover();
        return store;
    }

    pub fn deinit(self: *DiskStore) void {
        self.releaseMemory();
        self.state_wal.close();
        self.chain_wal.close();
        self.dir.close();
    }

    fn releaseMemory(self: *DiskStore) void {
        for (self.blocks.items) |*block| block.deinit(self.allocator);
        self.blocks.deinit(self.allocator);
        self.pending_chain.deinit(self.allocator);
        self.state.deinit();
    }

    pub fn hasData(self: *const DiskStore) bool {
        return self.meta != null;
    }

    pub fn headNumber(self: *const DiskStore) u64 {
        return self.blocks.items.len;
    }

    pub fn blockAt(self: *const DiskStore, number: u64) ?*const StoredBlock {
        if (number == 0 or number > self.blocks.items.len) return null;
        return &self.blocks.items[@intCast(number - 1)];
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
        if (number != self.blocks.items.len + 1) return error.NonContiguousBlock;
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
        try self.blocks.ensureUnusedCapacity(self.allocator, 1);
        try encodeBlockRecord(self.allocator, &self.pending_chain, &stored);
        self.blocks.appendAssumeCapacity(stored);
    }

    /// Stages removal of every stored block above `keep_through` (a reorg).
    pub fn truncateChain(self: *DiskStore, keep_through: u64) !void {
        if (self.failed) return error.DiskStoreFailed;
        if (keep_through >= self.blocks.items.len) return;
        var payload: [8]u8 = undefined;
        std.mem.writeInt(u64, &payload, keep_through, .little);
        try wal.appendRecord(self.allocator, &self.pending_chain, .chain_truncate, &payload);
        self.dropBlocksAbove(keep_through);
    }

    fn dropBlocksAbove(self: *DiskStore, keep_through: u64) void {
        while (self.blocks.items.len > keep_through) {
            var block = self.blocks.pop() orelse break;
            block.deinit(self.allocator);
        }
    }

    pub fn hasPendingChanges(self: *const DiskStore) bool {
        return self.pending_chain.items.len > 0 or self.state.hasPendingChanges();
    }

    // ---- durability ----

    /// Durably commits staged state + chain records and the new head `meta`.
    pub fn commit(self: *DiskStore, meta: Meta) !void {
        if (self.failed) return error.DiskStoreFailed;
        if (self.meta) |current| {
            if (!self.hasPendingChanges() and current.eql(meta)) return;
            if (current.chain_id != meta.chain_id) return error.ChainIdMismatch;
        }
        const seq = (if (self.meta) |m| m.seq else self.snapshot_seq) + 1;
        var next = meta;
        next.seq = seq;

        self.failed = true;
        var state_batch = std.ArrayList(u8){};
        defer state_batch.deinit(self.allocator);
        try self.state.drainBatch(&state_batch);
        try appendCommit(self.allocator, &state_batch, seq);
        try appendCommit(self.allocator, &self.pending_chain, seq);

        try appendDurable(self.state_wal, state_batch.items);
        try appendDurable(self.chain_wal, self.pending_chain.items);
        try disk_meta.writeAtomic(self.allocator, self.dir, next);
        try syncDir(self.dir);
        self.pending_chain.clearRetainingCapacity();
        self.state.clearJournal();
        self.meta = next;
        self.failed = false;
    }

    /// Writes a fresh snapshot (temp file + fsync + rename) and empties both
    /// WALs, bounding disk usage to one image of the current state.
    pub fn compact(self: *DiskStore) !void {
        if (self.failed) return error.DiskStoreFailed;
        const meta = self.meta orelse return;
        if (self.hasPendingChanges()) return error.UncommittedChanges;
        var image = std.ArrayList(u8){};
        defer image.deinit(self.allocator);
        var seq_bytes: [8]u8 = undefined;
        std.mem.writeInt(u64, &seq_bytes, meta.seq, .little);
        try wal.appendRecord(self.allocator, &image, .snapshot_header, &seq_bytes);
        try self.state.writeFull(&image);
        for (self.blocks.items) |*block| try encodeBlockRecord(self.allocator, &image, block);
        try appendCommit(self.allocator, &image, meta.seq);

        {
            const tmp = try self.dir.createFile(snapshot_tmp_name, .{ .truncate = true });
            defer tmp.close();
            try tmp.writeAll(image.items);
            try tmp.sync();
        }
        try self.dir.rename(snapshot_tmp_name, snapshot_name);
        try syncDir(self.dir);
        self.snapshot_seq = meta.seq;
        // Old batches all have seq <= snapshot_seq; dropping them is safe even
        // if we crash before both truncations land.
        try truncateFile(self.state_wal, 0);
        try truncateFile(self.chain_wal, 0);
    }

    // ---- recovery ----

    fn recover(self: *DiskStore) !void {
        self.meta = try disk_meta.read(self.allocator, self.dir);
        try self.loadSnapshot();
        const committed = if (self.meta) |m| m.seq else 0;
        if (committed < self.snapshot_seq) return error.CorruptDataDir;
        const state_replay = try self.replayWal(self.state_wal, committed);
        const chain_replay = try self.replayWal(self.chain_wal, committed);
        self.recovered_torn_bytes += state_replay.torn_bytes + chain_replay.torn_bytes;
        if (self.meta) |m| {
            if (m.head_number != self.blocks.items.len) return error.CorruptDataDir;
        }
    }

    fn loadSnapshot(self: *DiskStore) !void {
        const bytes = self.dir.readFileAlloc(self.allocator, snapshot_name, max_file_bytes) catch |err| switch (err) {
            error.FileNotFound => return,
            else => return err,
        };
        defer self.allocator.free(bytes);
        var scanner = wal.Scanner.init(bytes);
        const header = scanner.next() orelse return error.CorruptSnapshot;
        if (header.tag != .snapshot_header or header.payload.len != 8) return error.CorruptSnapshot;
        const seq = std.mem.readInt(u64, header.payload[0..8], .little);
        while (scanner.next()) |record| {
            if (record.tag == .commit) {
                const commit_seq = readSeq(record.payload) catch return error.CorruptSnapshot;
                if (commit_seq != seq or scanner.torn()) return error.CorruptSnapshot;
                self.snapshot_seq = seq;
                return;
            }
            try self.applyRecord(record);
        }
        return error.CorruptSnapshot;
    }

    const ReplayOutcome = struct {
        torn_bytes: u64,
        last_seq: u64,
    };

    /// Replays committed batches newer than the snapshot; truncates the file
    /// after the last batch with `seq <= committed`. Requires every committed
    /// sequence number in `(snapshot_seq, committed]` to be present before
    /// truncating so silent WAL loss or mid-file corruption never boots stale state.
    fn replayWal(self: *DiskStore, file: std.fs.File, committed: u64) !ReplayOutcome {
        const bytes = try readWholeFile(self.allocator, file);
        defer self.allocator.free(bytes);
        var batch = std.ArrayListUnmanaged(wal.Record).empty;
        defer batch.deinit(self.allocator);
        var keep_len: usize = 0;
        var last_seq: u64 = self.snapshot_seq;
        var scanner = wal.Scanner.init(bytes);
        while (scanner.next()) |record| {
            if (record.tag != .commit) {
                try batch.append(self.allocator, record);
                continue;
            }
            const seq = try readSeq(record.payload);
            if (seq > committed) break;
            if (seq > self.snapshot_seq) {
                if (seq != last_seq + 1) return error.CorruptDataDir;
                for (batch.items) |item| try self.applyRecord(item);
                last_seq = seq;
            }
            batch.clearRetainingCapacity();
            keep_len = record.end_offset;
        }
        if (committed > self.snapshot_seq and last_seq != committed) {
            return error.CorruptDataDir;
        }
        try truncateFile(file, keep_len);
        return .{ .torn_bytes = bytes.len - keep_len, .last_seq = last_seq };
    }

    fn applyRecord(self: *DiskStore, record: wal.Record) !void {
        switch (record.tag) {
            .block => {
                var block = try decodeBlockRecord(self.allocator, record.payload);
                errdefer block.deinit(self.allocator);
                if (block.number != self.blocks.items.len + 1) return error.CorruptDataDir;
                try self.blocks.append(self.allocator, block);
            },
            .chain_truncate => {
                if (record.payload.len != 8) return error.CorruptRecord;
                self.dropBlocksAbove(std.mem.readInt(u64, record.payload[0..8], .little));
            },
            .commit, .snapshot_header => return error.CorruptRecord,
            else => try self.state.applyRecord(record.tag, record.payload),
        }
    }
};

fn appendCommit(allocator: std.mem.Allocator, out: *std.ArrayList(u8), seq: u64) !void {
    var payload: [8]u8 = undefined;
    std.mem.writeInt(u64, &payload, seq, .little);
    try wal.appendRecord(allocator, out, .commit, &payload);
}

fn readSeq(payload: []const u8) !u64 {
    if (payload.len != 8) return error.CorruptRecord;
    return std.mem.readInt(u64, payload[0..8], .little);
}

fn encodeBlockRecord(allocator: std.mem.Allocator, out: *std.ArrayList(u8), block: *const StoredBlock) !void {
    var payload = std.ArrayList(u8){};
    defer payload.deinit(allocator);
    const w = disk_codec.Writer{ .allocator = allocator, .out = &payload };
    try w.int(u64, block.number);
    try w.bytes(&block.hash);
    try w.optHash(block.requests_hash);
    try w.blob(block.rlp);
    try w.blob(block.receipts);
    try wal.appendRecord(allocator, out, .block, payload.items);
}

fn decodeBlockRecord(allocator: std.mem.Allocator, payload: []const u8) !StoredBlock {
    var r = disk_codec.Reader.init(payload);
    const number = try r.int(u64);
    const hash = try r.fixed(32);
    const requests_hash = try r.optHash();
    const rlp = try allocator.dupe(u8, try r.blob());
    errdefer allocator.free(rlp);
    const receipts = try allocator.dupe(u8, try r.blob());
    errdefer allocator.free(receipts);
    if (!r.done()) return error.CorruptRecord;
    return .{ .number = number, .hash = hash, .requests_hash = requests_hash, .rlp = rlp, .receipts = receipts };
}

fn readWholeFile(allocator: std.mem.Allocator, file: std.fs.File) ![]u8 {
    const size = try file.getEndPos();
    if (size > max_file_bytes) return error.FileTooBig;
    const bytes = try allocator.alloc(u8, @intCast(size));
    errdefer allocator.free(bytes);
    const read = try file.preadAll(bytes, 0);
    if (read != bytes.len) return error.UnexpectedEndOfFile;
    return bytes;
}

fn appendDurable(file: std.fs.File, bytes: []const u8) !void {
    const end = try file.getEndPos();
    try file.pwriteAll(bytes, end);
    try file.sync();
}

fn truncateFile(file: std.fs.File, len: u64) !void {
    if ((try file.getEndPos()) == len) return;
    try file.setEndPos(len);
    try file.sync();
}

fn syncDir(dir: std.fs.Dir) !void {
    std.posix.fsync(dir.fd) catch |err| switch (err) {
        // Some virtual or read-only filesystems refuse fsync on directories;
        // real hardware I/O errors (EIO) must still propagate.
        error.AccessDenied => return,
        else => return err,
    };
}

test {
    _ = @import("disk_store_test.zig");
}
