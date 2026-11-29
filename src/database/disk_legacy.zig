//! Read-only loader for the version-1 `--datadir` layout, used once to
//! migrate an existing datadir into the KV store.
//!
//! ```text
//! state.wal      account / storage / code records, batches end in commit{seq}
//! chain.wal      canonical block and truncate records, same batching
//! snapshot.bin   compacted image: snapshot_header{seq}, records, commit{seq}
//! meta.json      chain identity + committed seq + head metadata
//! ```
//!
//! `meta.json` names the newest batch durable in both WALs; batches with
//! `snapshot_seq < seq <= meta.seq` are replayed and anything later ignored.
const std = @import("std");
const primitives = @import("primitives");
const wal = @import("wal.zig");
const disk_codec = @import("disk_codec.zig");
const disk_meta = @import("disk_meta.zig");
const disk_state_store = @import("disk_state_store.zig");
const block_record = @import("block_record.zig");

pub const state_wal_name = "state.wal";
pub const chain_wal_name = "chain.wal";
pub const snapshot_name = "snapshot.bin";
pub const snapshot_tmp_name = "snapshot.bin.tmp";
const max_file_bytes: usize = std.math.maxInt(usize);

pub const Legacy = struct {
    arena: std.heap.ArenaAllocator,
    meta: disk_meta.Meta,
    accounts: std.AutoHashMapUnmanaged(primitives.Address, disk_state_store.AccountRecord) = .empty,
    storage: std.AutoHashMapUnmanaged(disk_state_store.StorageKey, u256) = .empty,
    codes: std.AutoHashMapUnmanaged([32]u8, []const u8) = .empty,
    /// `blocks.items[i]` is canonical block `i + 1`.
    blocks: std.ArrayListUnmanaged(block_record.StoredBlock) = .empty,
    snapshot_seq: u64 = 0,

    pub fn deinit(self: *Legacy) void {
        self.arena.deinit();
    }

    fn apply(self: *Legacy, record: wal.Record) !void {
        const arena = self.arena.allocator();
        var r = disk_codec.Reader.init(record.payload);
        switch (record.tag) {
            .code => {
                const hash = try r.fixed(32);
                if (!self.codes.contains(hash)) try self.codes.put(arena, hash, try arena.dupe(u8, r.data[r.pos..]));
            },
            .account => {
                const address = try r.address();
                try self.accounts.put(arena, address, .{
                    .nonce = try r.int(u64),
                    .balance = try r.int(u256),
                    .code_hash = try r.fixed(32),
                    .storage_root = try r.fixed(32),
                });
            },
            .account_delete => _ = self.accounts.remove(try r.address()),
            .storage => {
                const key = disk_state_store.StorageKey{ .address = try r.address(), .slot = try r.int(u256) };
                const value = try r.int(u256);
                if (value == 0) {
                    _ = self.storage.remove(key);
                } else try self.storage.put(arena, key, value);
            },
            .block => {
                const block = try block_record.decode(arena, record.payload);
                if (block.number != self.blocks.items.len + 1) return error.CorruptDataDir;
                try self.blocks.append(arena, block);
            },
            .chain_truncate => {
                if (record.payload.len != 8) return error.CorruptRecord;
                const keep = std.mem.readInt(u64, record.payload[0..8], .little);
                if (keep < self.blocks.items.len) self.blocks.shrinkRetainingCapacity(@intCast(keep));
            },
            else => return error.CorruptRecord,
        }
    }

    fn loadSnapshot(self: *Legacy, dir: std.fs.Dir) !void {
        const arena = self.arena.allocator();
        const bytes = dir.readFileAlloc(arena, snapshot_name, max_file_bytes) catch |err| switch (err) {
            error.FileNotFound => return,
            else => return err,
        };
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
            try self.apply(record);
        }
        return error.CorruptSnapshot;
    }

    /// Replays the acknowledged batches newer than the snapshot. Every sequence
    /// in `(snapshot_seq, meta.seq]` must be present: a log that lost or damaged
    /// an acknowledged batch is refused, so stale state is never imported.
    fn replayWal(self: *Legacy, dir: std.fs.Dir, name: []const u8) !void {
        const arena = self.arena.allocator();
        const bytes = dir.readFileAlloc(arena, name, max_file_bytes) catch |err| switch (err) {
            error.FileNotFound => if (self.meta.seq > self.snapshot_seq) return error.CorruptDataDir else return,
            else => return err,
        };
        var last_seq = self.snapshot_seq;
        var batch = std.ArrayListUnmanaged(wal.Record).empty;
        var scanner = wal.Scanner.init(bytes);
        while (scanner.next()) |record| {
            if (record.tag != .commit) {
                try batch.append(arena, record);
                continue;
            }
            const seq = try readSeq(record.payload);
            if (seq > self.meta.seq) break;
            if (seq > self.snapshot_seq) {
                if (seq != last_seq + 1) return error.CorruptDataDir;
                for (batch.items) |item| try self.apply(item);
                last_seq = seq;
            }
            batch.clearRetainingCapacity();
        }
        if (last_seq != self.meta.seq) return error.CorruptDataDir;
    }
};

fn readSeq(payload: []const u8) !u64 {
    if (payload.len != 8) return error.CorruptRecord;
    return std.mem.readInt(u64, payload[0..8], .little);
}

pub fn present(dir: std.fs.Dir) bool {
    dir.access(disk_meta.file_name, .{}) catch return false;
    return true;
}

/// Loads the last committed version-1 state, or null when `dir` holds none.
pub fn load(allocator: std.mem.Allocator, dir: std.fs.Dir) !?Legacy {
    const meta = (try disk_meta.read(allocator, dir)) orelse return null;
    var legacy = Legacy{ .arena = std.heap.ArenaAllocator.init(allocator), .meta = meta };
    errdefer legacy.deinit();
    try legacy.loadSnapshot(dir);
    if (meta.seq < legacy.snapshot_seq) return error.CorruptDataDir;
    try legacy.replayWal(dir, state_wal_name);
    try legacy.replayWal(dir, chain_wal_name);
    if (meta.head_number != legacy.blocks.items.len) return error.CorruptDataDir;
    return legacy;
}

/// Deletes the version-1 files. `meta.json` goes last, so an interrupted
/// removal is detected and finished on the next open.
pub fn remove(dir: std.fs.Dir) !void {
    const names = [_][]const u8{
        state_wal_name, chain_wal_name, snapshot_name, snapshot_tmp_name, disk_meta.tmp_name, disk_meta.file_name,
    };
    for (names) |name| {
        dir.deleteFile(name) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => return err,
        };
    }
}
