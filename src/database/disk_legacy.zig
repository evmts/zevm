//! Loader and archiver for the version-1 `--datadir` layout, used once to
//! migrate an existing datadir into the KV store. The loader only reads; the
//! archiver moves the files aside and never deletes them.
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
const native_io = @import("../platform/native/io.zig");
const primitives = @import("primitives");
const wal = @import("wal.zig");
const disk_codec = @import("disk_codec.zig");
const disk_meta = @import("disk_meta.zig");
const disk_state_store = @import("disk_state_store.zig");
const block_record = @import("block_record.zig");
const durable = @import("kv/durable.zig");

pub const state_wal_name = "state.wal";
pub const chain_wal_name = "chain.wal";
pub const snapshot_name = "snapshot.bin";
pub const snapshot_tmp_name = "snapshot.bin.tmp";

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

    fn loadSnapshot(self: *Legacy, dir: std.Io.Dir) !void {
        const arena = self.arena.allocator();
        const bytes = dir.readFileAlloc(native_io.handle(), snapshot_name, arena, .unlimited) catch |err| switch (err) {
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
    fn replayWal(self: *Legacy, dir: std.Io.Dir, name: []const u8) !void {
        const arena = self.arena.allocator();
        const bytes = dir.readFileAlloc(native_io.handle(), name, arena, .unlimited) catch |err| switch (err) {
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

/// Loads the last committed version-1 state, or null when `dir` holds none.
pub fn load(allocator: std.mem.Allocator, dir: std.Io.Dir) !?Legacy {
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

/// Files of the version-1 layout, in the order `archive` moves them.
/// `meta.json` goes last: while it is still in place the datadir reads as
/// version 1, so an interrupted archive is detected and finished on the next
/// open.
pub const file_names = [_][]const u8{
    state_wal_name, chain_wal_name, snapshot_name, snapshot_tmp_name, disk_meta.tmp_name, disk_meta.file_name,
};

pub const archive_dir_name = "legacy-v1";
const max_archives: u32 = 1000;

/// Name of the directory the version-1 files are moved into: `legacy-v1`, or
/// `legacy-v1.<n>` when earlier complete archives exist. A directory without
/// `meta.json` is an archive that was interrupted, and is resumed.
fn archiveName(dir: std.Io.Dir, buf: *[32]u8) ![]const u8 {
    var index: u32 = 0;
    while (index < max_archives) : (index += 1) {
        const name = if (index == 0)
            try std.fmt.bufPrint(buf, "{s}", .{archive_dir_name})
        else
            try std.fmt.bufPrint(buf, "{s}.{d}", .{ archive_dir_name, index });
        const existing = dir.openDir(native_io.handle(), name, .{}) catch |err| switch (err) {
            error.FileNotFound => return name,
            else => return err,
        };
        defer existing.close(native_io.handle());
        existing.access(native_io.handle(), disk_meta.file_name, .{}) catch |err| switch (err) {
            error.FileNotFound => return name,
            else => return err,
        };
    }
    return error.TooManyLegacyArchives;
}

/// Moves the version-1 files into an archive directory inside `dir`. Nothing
/// is deleted: the archive is a complete version-1 datadir that the previous
/// release can open after it is moved back. Renames stay on one file system,
/// so each file is either in place or in the archive, never partial.
pub fn archive(dir: std.Io.Dir) !void {
    var name_buf: [32]u8 = undefined;
    const name = try archiveName(dir, &name_buf);
    try dir.createDirPath(native_io.handle(), name);
    const target = try dir.openDir(native_io.handle(), name, .{});
    defer target.close(native_io.handle());
    for (file_names) |file_name| {
        dir.rename(file_name, target, file_name, native_io.handle()) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => return err,
        };
    }
    try durable.syncDir(target);
    try durable.syncDir(dir);
}

test {
    _ = @import("disk_legacy_test.zig");
}
