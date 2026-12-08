//! Key schema of the `--datadir` KV store. One leading byte selects a table;
//! block numbers are big-endian so keys sort by height.
//!
//! ```text
//! m                              head metadata (meta JSON)
//! f                              history floor (u64 LE)
//! a | address                    account record
//! s | address | slot             storage value (non-zero slots only)
//! c | code hash                  bytecode
//! b | number                     canonical block record (RLP + receipts)
//! n | number                     canonical block hash
//! h | block | kind | subject     pre-image of `subject` before `block`
//! i | kind | subject | block     history index: blocks that changed `subject`
//! g | last                       unrecorded block range: value = first (u64 BE)
//! ```
//!
//! `kind` is `a` (subject = address) or `s` (subject = address | slot).
const std = @import("std");
const primitives = @import("primitives");

pub const meta = "m";
pub const history_floor = "f";
pub const account_prefix: u8 = 'a';
pub const storage_prefix: u8 = 's';
pub const code_prefix: u8 = 'c';
pub const block_prefix: u8 = 'b';
pub const block_hash_prefix: u8 = 'n';
pub const change_prefix: u8 = 'h';
pub const index_prefix: u8 = 'i';
pub const gap_prefix: u8 = 'g';

pub const kind_account: u8 = 'a';
pub const kind_storage: u8 = 's';
pub const account_subject_len: usize = 1 + 20;
pub const storage_subject_len: usize = 1 + 20 + 32;
pub const max_subject_len: usize = storage_subject_len;
pub const max_key_len: usize = 1 + 8 + max_subject_len;

pub fn account(address: primitives.Address) [21]u8 {
    var out: [21]u8 = undefined;
    out[0] = account_prefix;
    out[1..].* = address.bytes;
    return out;
}

pub fn storage(address: primitives.Address, slot: u256) [53]u8 {
    var out: [53]u8 = undefined;
    out[0] = storage_prefix;
    out[1..21].* = address.bytes;
    std.mem.writeInt(u256, out[21..53], slot, .big);
    return out;
}

/// Prefix shared by every storage key of `address`.
pub fn storageOf(address: primitives.Address) [21]u8 {
    var out: [21]u8 = undefined;
    out[0] = storage_prefix;
    out[1..].* = address.bytes;
    return out;
}

pub fn code(hash: [32]u8) [33]u8 {
    var out: [33]u8 = undefined;
    out[0] = code_prefix;
    out[1..].* = hash;
    return out;
}

pub fn numbered(prefix: u8, number: u64) [9]u8 {
    var out: [9]u8 = undefined;
    out[0] = prefix;
    std.mem.writeInt(u64, out[1..9], number, .big);
    return out;
}

/// `kind | address` or `kind | address | slot`: what a history entry describes.
pub const Subject = struct {
    buf: [max_subject_len]u8 = undefined,
    len: usize = 0,

    pub fn ofAccount(owner: primitives.Address) Subject {
        var out = Subject{ .len = account_subject_len };
        out.buf[0] = kind_account;
        out.buf[1..21].* = owner.bytes;
        return out;
    }

    pub fn ofStorage(owner: primitives.Address, slot_number: u256) Subject {
        var out = Subject{ .len = storage_subject_len };
        out.buf[0] = kind_storage;
        out.buf[1..21].* = owner.bytes;
        std.mem.writeInt(u256, out.buf[21..53], slot_number, .big);
        return out;
    }

    pub fn fromBytes(bytes: []const u8) !Subject {
        const expected: usize = if (bytes.len == 0) 0 else switch (bytes[0]) {
            kind_account => account_subject_len,
            kind_storage => storage_subject_len,
            else => 0,
        };
        if (expected == 0 or bytes.len != expected) return error.CorruptDataDir;
        var out = Subject{ .len = bytes.len };
        @memcpy(out.buf[0..bytes.len], bytes);
        return out;
    }

    pub fn slice(self: *const Subject) []const u8 {
        return self.buf[0..self.len];
    }

    pub fn kind(self: *const Subject) u8 {
        return self.buf[0];
    }

    pub fn address(self: *const Subject) primitives.Address {
        return .{ .bytes = self.buf[1..21].* };
    }

    pub fn slot(self: *const Subject) u256 {
        std.debug.assert(self.kind() == kind_storage);
        return std.mem.readInt(u256, self.buf[21..53], .big);
    }
};

pub const Key = struct {
    buf: [max_key_len]u8 = undefined,
    len: usize = 0,

    pub fn slice(self: *const Key) []const u8 {
        return self.buf[0..self.len];
    }
};

/// `h | block | subject`.
pub fn change(block: u64, subject: *const Subject) Key {
    var out = Key{ .len = 9 + subject.len };
    out.buf[0..9].* = numbered(change_prefix, block);
    @memcpy(out.buf[9..out.len], subject.slice());
    return out;
}

/// `i | subject | block`.
pub fn index(subject: *const Subject, block: u64) Key {
    var out = Key{ .len = 1 + subject.len + 8 };
    out.buf[0] = index_prefix;
    @memcpy(out.buf[1 .. 1 + subject.len], subject.slice());
    std.mem.writeInt(u64, out.buf[1 + subject.len ..][0..8], block, .big);
    return out;
}

/// Block number stored at `key[1..9]` of a numbered key.
pub fn numberOf(key: []const u8) !u64 {
    if (key.len < 9) return error.CorruptDataDir;
    return std.mem.readInt(u64, key[1..9], .big);
}

test "history keys sort by block within one subject" {
    const alice = primitives.Address{ .bytes = @as([20]u8, @splat(0xa1)) };
    const subject = Subject.ofStorage(alice, 7);
    const low = index(&subject, 255);
    const high = index(&subject, 256);
    try std.testing.expect(std.mem.order(u8, low.slice(), high.slice()) == .lt);
    try std.testing.expect(std.mem.startsWith(u8, high.slice(), low.slice()[0 .. low.len - 8]));

    const entry = change(300, &subject);
    try std.testing.expectEqual(@as(u64, 300), try numberOf(entry.slice()));
    const parsed = try Subject.fromBytes(entry.slice()[9..]);
    try std.testing.expectEqual(@as(u256, 7), parsed.slot());
    try std.testing.expectEqualSlices(u8, &alice.bytes, &parsed.address().bytes);
    try std.testing.expectError(error.CorruptDataDir, Subject.fromBytes("zz"));
    try std.testing.expect(std.mem.startsWith(u8, &storage(alice, 1), &storageOf(alice)));
}
