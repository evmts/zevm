//! Per-block reverse changesets and the history index of a `--datadir`.
//!
//! When a commit moves the head from block `C` to block `B`, every account and
//! slot it really changed gets one changeset entry holding the value it had at
//! `C` (its pre-image), plus one index entry:
//!
//! ```text
//! h | T | subject  -> pre-image      i | subject | T -> (empty)
//! ```
//!
//! `T` is `C + 1` when the head advanced and `C` when it did not (a dev state
//! override at an unchanged head). The value of a subject at block `N` is the
//! pre-image stored under the smallest `T > N` that lists the subject, found
//! with one index seek; when no such `T` exists the subject has not changed
//! since `N` and the live value applies. A read therefore costs O(log) and a
//! full state reconstruction costs O(changes since N), with no re-execution.
//!
//! A commit that advances several blocks at once records only the state at
//! `C`; the blocks strictly between are marked as an unrecorded range (`g`)
//! and callers fall back to replay for them. A reorg to `C` folds the
//! changesets above `C` into the new one, oldest pre-image first, so history at
//! and below `C` stays exact. `prune` drops changesets at or below the floor.
const std = @import("std");
const primitives = @import("primitives");
const disk_state_store = @import("disk_state_store.zig");
const keys = @import("keys.zig");
const kv = @import("kv/db.zig");
const write_batch = @import("kv/write_batch.zig");

pub const account_image_len: usize = 1 + disk_state_store.account_record_len;

pub fn encodeAccountImage(previous: ?disk_state_store.AccountRecord) [account_image_len]u8 {
    var out = @as([account_image_len]u8, @splat(0));
    if (previous) |account| {
        out[0] = 1;
        out[1..].* = disk_state_store.encodeAccount(account);
    }
    return out;
}

pub fn decodeAccountImage(bytes: []const u8) !?disk_state_store.AccountRecord {
    if (bytes.len != account_image_len or bytes[0] > 1) return error.CorruptDataDir;
    if (bytes[0] == 0) return null;
    return try disk_state_store.decodeAccount(bytes[1..]);
}

/// One head movement: the stored head was `old_head`, the chain was cut back
/// to `base` (`base == old_head` without a reorg) and now ends at `new_head`.
pub const Transition = struct {
    old_head: u64,
    base: u64,
    new_head: u64,
};

/// Records `image` for `subject` unless one is already present. The map goes
/// from subject bytes to pre-image bytes in first-seen order.
fn addImage(
    arena: std.mem.Allocator,
    images: *std.StringArrayHashMapUnmanaged([]const u8),
    subject: []const u8,
    image: []const u8,
) !void {
    const slot = try images.getOrPut(arena, subject);
    if (slot.found_existing) return;
    slot.key_ptr.* = try arena.dupe(u8, subject);
    slot.value_ptr.* = try arena.dupe(u8, image);
}

/// Stages the changeset, index and range updates of one commit into `batch`.
pub fn record(
    allocator: std.mem.Allocator,
    db: *kv.Db,
    batch: *write_batch.WriteBatch,
    changes: *const disk_state_store.ChangeSet,
    t: Transition,
    /// History floor after this commit. A changeset at or below it could
    /// only serve blocks below the floor, so it is not written.
    floor: u64,
) !void {
    std.debug.assert(t.base <= t.old_head and t.base <= t.new_head);
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var images = std.StringArrayHashMapUnmanaged([]const u8){};
    // Older pre-images win, so fold dropped changesets (ascending) first.
    if (t.base < t.old_head) try foldAbove(allocator, arena, db, batch, &images, t.base);
    for (changes.accounts.items) |change| {
        const subject = keys.Subject.ofAccount(change.address);
        try addImage(arena, &images, subject.slice(), &encodeAccountImage(change.previous));
    }
    for (changes.storage.items) |change| {
        const subject = keys.Subject.ofStorage(change.key.address, change.key.slot);
        try addImage(arena, &images, subject.slice(), &disk_state_store.encodeSlotValue(change.previous));
    }

    const advanced = t.new_head > t.base;
    const target = if (advanced) t.base + 1 else t.base;
    // Genesis has no earlier block whose state a pre-image could describe.
    if (target == 0) return;
    const wanted = target > floor;
    for (images.keys(), images.values()) |subject_bytes, image| {
        if (!wanted) break;
        const subject = try keys.Subject.fromBytes(subject_bytes);
        const change_key = keys.change(target, &subject);
        // An existing entry under `target` is older than this commit: keep it.
        if (!advanced and try db.contains(change_key.slice())) continue;
        try batch.put(allocator, change_key.slice(), image);
        try batch.put(allocator, keys.index(&subject, target).slice(), "");
    }
    if (t.new_head > target) {
        var first: [8]u8 = undefined;
        std.mem.writeInt(u64, &first, target, .big);
        try batch.put(allocator, &keys.numbered(keys.gap_prefix, t.new_head - 1), &first);
    }
}

/// Deletes every changeset and unrecorded range above `base`, collecting the
/// oldest pre-image of each subject into `images`.
fn foldAbove(
    allocator: std.mem.Allocator,
    arena: std.mem.Allocator,
    db: *kv.Db,
    batch: *write_batch.WriteBatch,
    images: *std.StringArrayHashMapUnmanaged([]const u8),
    base: u64,
) !void {
    {
        var it = try db.iterator(&keys.numbered(keys.change_prefix, base + 1));
        defer it.deinit();
        while (try it.next()) |entry| {
            if (entry.key[0] != keys.change_prefix) break;
            const block = try keys.numberOf(entry.key);
            const subject = try keys.Subject.fromBytes(entry.key[9..]);
            try addImage(arena, images, subject.slice(), entry.value orelse return error.CorruptDataDir);
            try batch.delete(allocator, entry.key);
            try batch.delete(allocator, keys.index(&subject, block).slice());
        }
    }
    var it = try db.iterator(&keys.numbered(keys.gap_prefix, base + 1));
    defer it.deinit();
    while (try it.next()) |entry| {
        if (entry.key[0] != keys.gap_prefix) break;
        const value = entry.value orelse return error.CorruptDataDir;
        if (value.len != 8) return error.CorruptDataDir;
        try batch.delete(allocator, entry.key);
        // A range that starts at or below `base` keeps its lower part.
        if (std.mem.readInt(u64, value[0..8], .big) <= base) {
            try batch.put(allocator, &keys.numbered(keys.gap_prefix, base), value);
        }
    }
}

/// Stages deletion of every changeset at or below `floor` and every
/// unrecorded range that ends below it. `from` is the floor of the previous
/// prune: nothing at or below it is left, so the scan starts just above it
/// instead of stepping over every entry deleted earlier. Pass 0 to scan all.
pub fn prune(
    allocator: std.mem.Allocator,
    db: *kv.Db,
    batch: *write_batch.WriteBatch,
    from: u64,
    floor: u64,
) !u64 {
    std.debug.assert(from <= floor);
    var removed: u64 = 0;
    {
        var it = try db.iterator(&keys.numbered(keys.change_prefix, from +| 1));
        defer it.deinit();
        while (try it.next()) |entry| {
            if (entry.key[0] != keys.change_prefix) break;
            const block = try keys.numberOf(entry.key);
            if (block > floor) break;
            const subject = try keys.Subject.fromBytes(entry.key[9..]);
            try batch.delete(allocator, entry.key);
            try batch.delete(allocator, keys.index(&subject, block).slice());
            removed += 1;
        }
    }
    var it = try db.iterator(&keys.numbered(keys.gap_prefix, from));
    defer it.deinit();
    while (try it.next()) |entry| {
        if (entry.key[0] != keys.gap_prefix) break;
        // The floor block itself stays readable, so a range ending there is kept.
        if (try keys.numberOf(entry.key) >= floor) break;
        try batch.delete(allocator, entry.key);
    }
    return removed;
}

/// True when `block` lies in a range whose per-block state was not recorded.
pub fn inUnrecordedRange(db: *kv.Db, block: u64) !bool {
    var it = try db.iterator(&keys.numbered(keys.gap_prefix, block));
    defer it.deinit();
    const entry = (try it.next()) orelse return false;
    if (entry.key[0] != keys.gap_prefix) return false;
    const value = entry.value orelse return error.CorruptDataDir;
    if (value.len != 8) return error.CorruptDataDir;
    return std.mem.readInt(u64, value[0..8], .big) <= block;
}

/// Pre-image of `subject` as of the end of `block`, copied into `out`.
/// Returns false when the subject has not changed since: use the live value.
pub fn imageAt(db: *kv.Db, block: u64, subject: *const keys.Subject, out: *std.ArrayList(u8)) !bool {
    const start = keys.index(subject, std.math.add(u64, block, 1) catch return false);
    var changed_at: u64 = 0;
    {
        var it = try db.iterator(start.slice());
        defer it.deinit();
        const entry = (try it.next()) orelse return false;
        const prefix_len = 1 + subject.len;
        if (entry.key.len != prefix_len + 8) return false;
        if (!std.mem.eql(u8, entry.key[0..prefix_len], start.slice()[0..prefix_len])) return false;
        changed_at = std.mem.readInt(u64, entry.key[prefix_len..][0..8], .big);
    }
    std.debug.assert(changed_at > block);
    if (!try db.get(keys.change(changed_at, subject).slice(), out)) return error.CorruptDataDir;
    return true;
}

pub const AccountAt = union(enum) {
    /// Unchanged since the block: the live account applies.
    live,
    /// The account as it was; null when it did not exist.
    was: ?disk_state_store.AccountRecord,
};

pub fn accountAt(db: *kv.Db, block: u64, address: primitives.Address) !AccountAt {
    var scratch: std.ArrayList(u8) = .empty;
    defer scratch.deinit(db.allocator);
    const subject = keys.Subject.ofAccount(address);
    if (!try imageAt(db, block, &subject, &scratch)) return .live;
    return .{ .was = try decodeAccountImage(scratch.items) };
}

/// Slot value at the end of `block`; null when unchanged since (use the live value).
pub fn storageAt(db: *kv.Db, block: u64, address: primitives.Address, slot: u256) !?u256 {
    var scratch: std.ArrayList(u8) = .empty;
    defer scratch.deinit(db.allocator);
    const subject = keys.Subject.ofStorage(address, slot);
    if (!try imageAt(db, block, &subject, &scratch)) return null;
    return try disk_state_store.decodeSlotValue(scratch.items);
}

pub const Change = struct {
    block: u64,
    subject: keys.Subject,
    /// Pre-image bytes, valid until the next `next` or `deinit`.
    image: []const u8,
};

/// Walks changeset entries of blocks `> after` in ascending block order.
pub const ChangeIterator = struct {
    it: kv.Db.Iterator,

    pub fn init(db: *kv.Db, after: u64) !ChangeIterator {
        const first = std.math.add(u64, after, 1) catch return error.InvalidParams;
        return .{ .it = try db.iterator(&keys.numbered(keys.change_prefix, first)) };
    }

    pub fn deinit(self: *ChangeIterator) void {
        self.it.deinit();
    }

    pub fn next(self: *ChangeIterator) !?Change {
        const entry = (try self.it.next()) orelse return null;
        if (entry.key[0] != keys.change_prefix) return null;
        return .{
            .block = try keys.numberOf(entry.key),
            .subject = try keys.Subject.fromBytes(entry.key[9..]),
            .image = entry.value orelse return error.CorruptDataDir,
        };
    }
};
