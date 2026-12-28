//! Immutable per-block state & trie diff layer (Nethermind FlatDB Layer-1).
//!
//! Each executed block produces one `BlockLayer` holding only the accounts,
//! storage slots, bytecodes, storage-wipe barriers, and PathTrie nodes mutated
//! by that block. Layers form a parent-linked tree in `LayerTree` above the
//! persisted disk base, making unfinalized reorgs and side branches O(diff).
const std = @import("std");
const codec = @import("codec.zig");
const read_cache = @import("read_cache.zig");

const Hash32Ctx = read_cache.FixedBytesContext(32);
const Hash64Ctx = read_cache.FixedBytesContext(64);
const load_pct = std.hash_map.default_max_load_percentage;

pub const BlockLayer = struct {
    allocator: std.mem.Allocator,
    block_number: u64,
    block_hash: [32]u8,
    parent_hash: [32]u8,
    state_root: [32]u8,
    /// Hashed address -> new account record (`null` = deleted tombstone).
    accounts: std.HashMapUnmanaged([32]u8, ?codec.AccountRecord, Hash32Ctx, load_pct) = .empty,
    /// `account_hash || slot_hash` -> new slot value (`0` = deleted).
    storage: std.HashMapUnmanaged([64]u8, u256, Hash64Ctx, load_pct) = .empty,
    /// Accounts whose storage was wiped in this block (pre-Cancun SELFDESTRUCT / CREATE2).
    wiped_storage: std.HashMapUnmanaged([32]u8, void, Hash32Ctx, load_pct) = .empty,
    /// `code_hash` -> owned bytecode slice.
    codes: std.HashMapUnmanaged([32]u8, []u8, Hash32Ctx, load_pct) = .empty,
    /// `trie_accounts` path key -> owned node RLP (`null` = deleted node).
    trie_accounts: std.StringHashMapUnmanaged(?[]u8) = .empty,
    /// `trie_storage` (`account_hash || path`) -> owned node RLP (`null` = deleted node).
    trie_storage: std.StringHashMapUnmanaged(?[]u8) = .empty,
    // Own trie slices outside the maps so a move of BlockLayer is harmless.
    // Each key keeps its first location until publication. Both maps share pages.
    first: ?*Page = null,
    tail: ?*Page = null,
    discarded_bytes: usize = 0,
    page_bytes: usize = 0,
    extra: std.DoublyLinkedList = .{},
    approx_bytes: usize = 0,
    // Set only by LayerTree. The tree owns each node at a stable address.
    parent_ptr: ?*BlockLayer = null,
    layer_seq: u64 = 0,
    layer_depth: u32 = 1,
    in_overlay: bool = false,

    pub fn init(
        allocator: std.mem.Allocator,
        block_number: u64,
        block_hash: [32]u8,
        parent_hash: [32]u8,
        state_root: [32]u8,
    ) BlockLayer {
        return .{
            .allocator = allocator,
            .block_number = block_number,
            .block_hash = block_hash,
            .parent_hash = parent_hash,
            .state_root = state_root,
        };
    }

    pub fn deinit(self: *BlockLayer) void {
        self.accounts.deinit(self.allocator);
        self.storage.deinit(self.allocator);
        self.wiped_storage.deinit(self.allocator);
        var code_it = self.codes.valueIterator();
        while (code_it.next()) |bytes| self.allocator.free(bytes.*);
        self.codes.deinit(self.allocator);
        self.trie_accounts.deinit(self.allocator);
        self.trie_storage.deinit(self.allocator);
        while (self.extra.popFirst()) |link| {
            const owner: *Extra = @fieldParentPtr("link", link);
            self.allocator.free(owner.allocation());
        }
        self.releasePages(self.first);
    }

    pub fn reserveAccounts(self: *BlockLayer, additional: u32) !void {
        try self.accounts.ensureUnusedCapacity(self.allocator, additional);
    }

    pub fn putAccount(self: *BlockLayer, account_hash: [32]u8, record: ?codec.AccountRecord) !void {
        const gop = try self.accounts.getOrPut(self.allocator, account_hash);
        if (!gop.found_existing) self.approx_bytes += 160;
        gop.value_ptr.* = record;
    }

    /// Reserve space without publishing slots or charging their logical size.
    pub fn reserveStorage(self: *BlockLayer, additional: u32) !void {
        try self.storage.ensureUnusedCapacity(self.allocator, additional);
    }

    pub fn putStorage(self: *BlockLayer, storage_key: [64]u8, value: u256) !void {
        const gop = try self.storage.getOrPut(self.allocator, storage_key);
        if (!gop.found_existing) self.approx_bytes += 112;
        gop.value_ptr.* = value;
    }

    pub fn markStorageWiped(self: *BlockLayer, account_hash: [32]u8) !void {
        const gop = try self.wiped_storage.getOrPut(self.allocator, account_hash);
        if (!gop.found_existing) self.approx_bytes += 48;
        // Purge any pre-wipe storage slots already staged in this layer for `account_hash`.
        var to_remove = std.ArrayList([64]u8).empty;
        defer to_remove.deinit(self.allocator);
        var sit = self.storage.keyIterator();
        while (sit.next()) |sk| {
            if (std.mem.eql(u8, sk[0..32], &account_hash)) {
                try to_remove.append(self.allocator, sk.*);
            }
        }
        for (to_remove.items) |sk| {
            if (self.storage.remove(sk)) self.approx_bytes -|= 112;
        }
    }

    pub fn putCode(self: *BlockLayer, code_hash: [32]u8, bytes: []const u8) !void {
        if (self.codes.contains(code_hash)) return;
        const owned = try self.allocator.dupe(u8, bytes);
        errdefer self.allocator.free(owned);
        try self.codes.put(self.allocator, code_hash, owned);
        self.approx_bytes += 48 + owned.len;
    }

    pub fn putTrieAccount(self: *BlockLayer, key: []const u8, value: ?[]const u8) !void {
        try self.putTrieNode(&self.trie_accounts, key, value);
    }

    /// Reserve map space without taking ownership of any paths or values.
    pub fn reserveTrieStorage(self: *BlockLayer, additional: u32) !void {
        try self.trie_storage.ensureUnusedCapacity(self.allocator, additional);
    }

    pub fn putTrieStorage(self: *BlockLayer, key: []const u8, value: ?[]const u8) !void {
        try self.putTrieNode(&self.trie_storage, key, value);
    }

    // Records are [map bit | key size][u16 span][key][inline value].
    // Only discarded inline bytes make a page sparse. Growing values are
    // owned independently so no live slice moves while the trie is built.
    const Page = struct {
        next: ?*Page = null,
        used: usize = 0,
        size: usize,
        fn allocation(self: *Page) []align(@alignOf(Page)) u8 {
            return @as([*]align(@alignOf(Page)) u8, @ptrCast(self))[0..self.size];
        }
        fn data(self: *Page) []u8 {
            return self.allocation()[@sizeOf(Page)..];
        }
        fn capacity(self: *Page) usize {
            return self.size - @sizeOf(Page);
        }
    };
    const header: usize = 3;
    // A compact trie path and an RLP branch fit comfortably. Longer inputs
    // use separate storage so neither bound is a restriction on the caller.
    const max_record = 1024;

    fn releasePages(self: *BlockLayer, head: ?*Page) void {
        var cursor = head;
        while (cursor) |page| {
            cursor = page.next;
            self.page_bytes -= page.size;
            self.allocator.free(page.allocation());
        }
    }

    // Only keys and values that cannot fit inline need individual ownership.
    // Keep one link per live allocation. No index survives deletion.
    const Extra = struct {
        link: std.DoublyLinkedList.Node = .{},
        size: usize,

        fn allocation(self: *Extra) []align(@alignOf(Extra)) u8 {
            return @as([*]align(@alignOf(Extra)) u8, @ptrCast(self))[0..self.size];
        }
    };

    fn ownExtra(self: *BlockLayer, data: []const u8) ![]u8 {
        if (data.len == 0) return &.{};
        const size = std.math.add(usize, @sizeOf(Extra), data.len) catch return error.OutOfMemory;
        const raw = try self.allocator.alignedAlloc(u8, .of(Extra), size);
        const owner: *Extra = @ptrCast(raw.ptr);
        owner.* = .{ .size = size };
        self.extra.prepend(&owner.link);
        const bytes = raw[@sizeOf(Extra)..];
        @memcpy(bytes, data);
        return bytes;
    }

    fn dropExtra(self: *BlockLayer, data: []u8) void {
        // Only nonempty slices created by ownExtra reach here. Their
        // allocation always starts exactly one header before the payload.
        std.debug.assert(data.len != 0);
        const owner: *Extra = @ptrCast(@alignCast(data.ptr - @sizeOf(Extra)));
        std.debug.assert(owner.size == @sizeOf(Extra) + data.len);
        self.extra.remove(&owner.link);
        self.allocator.free(owner.allocation());
    }

    fn appendRecord(self: *BlockLayer, len: usize) ![]u8 {
        if (self.tail == null or self.tail.?.capacity() - self.tail.?.used < len) {
            // Grow through size classes so even very small layers can
            // retain their last page. Subsequent pages never shrink.
            const size: usize = if (self.tail) |prev|
                @min(16 * 1024, prev.size * 2)
            else if (len + @sizeOf(Page) <= 1024) 1024 else 2048;
            std.debug.assert(len <= max_record and size >= @sizeOf(Page) + len);
            const bytes = try self.allocator.alignedAlloc(u8, .of(Page), size);
            const page: *Page = @ptrCast(bytes.ptr);
            page.* = .{ .size = size };
            self.page_bytes += size;
            if (self.tail) |prev| prev.next = page else self.first = page;
            self.tail = page;
        }
        const page = self.tail.?;
        defer page.used += len;
        return page.data()[page.used..][0..len];
    }

    fn putTrieNode(
        self: *BlockLayer,
        map: *std.StringHashMapUnmanaged(?[]u8),
        key: []const u8,
        value: ?[]const u8,
    ) !void {
        const entry = try map.getOrPut(self.allocator, key);
        errdefer if (!entry.found_existing) map.removeByPtr(entry.key_ptr);
        const len = if (value) |v| v.len else 0;
        if (entry.found_existing) {
            const old = entry.value_ptr.*;
            const n = if (old) |v| v.len else 0;
            // Inline values immediately follow the owned key. Every extra
            // value has its own header between the key and its first byte.
            const k = entry.key_ptr.*;
            const external = n != 0 and k.ptr + k.len != old.?.ptr;
            if (len != 0 and len <= n and !external) {
                const dst = old.?[0..len];
                @memmove(dst, value.?);
                entry.value_ptr.* = dst;
                self.discarded_bytes += n - len;
            } else {
                entry.value_ptr.* = if (value) |v| try self.ownExtra(v) else null;
                if (external) {
                    self.dropExtra(old.?);
                } else self.discarded_bytes += n;
            }
            self.approx_bytes = self.approx_bytes - n + len;
            return;
        }
        if (key.len > 127) {
            const k = try self.ownExtra(key);
            errdefer self.dropExtra(k);
            entry.value_ptr.* = if (value) |v| try self.ownExtra(v) else null;
            entry.key_ptr.* = k;
        } else {
            const separate = len > max_record - header - key.len;
            const big = if (separate) try self.ownExtra(value.?) else null;
            errdefer if (big) |bytes| self.dropExtra(bytes);
            const inline_len = if (separate) 0 else len;
            const buf = try self.appendRecord(header + key.len + inline_len);
            buf[0] = @as(u8, @intCast(key.len)) | if (map == &self.trie_storage) @as(u8, 128) else 0;
            std.mem.writeInt(u16, buf[1..3], @intCast(buf.len), .little);
            const k = buf[header..][0..key.len];
            @memcpy(k, key);
            const v = buf[header + key.len ..];
            if (inline_len > 0) @memcpy(v, value.?);
            entry.key_ptr.* = k;
            entry.value_ptr.* = if (separate) big else if (value != null) v else null;
        }
        self.approx_bytes += 32 + key.len + len;
    }

    /// Called only after successful ownership transfer and before the first
    /// overlay borrow. Shrinking records keep their original order. The
    /// destination can never pass unread data. Once the destination reaches
    /// the source page, at least the original record still fits. Rebind both
    /// map slices before freeing the unused suffix of the page list.
    pub fn reclaimTrieSpace(self: *BlockLayer) void {
        // Bound the scan by the amount of discarded data.
        if (self.discarded_bytes < 4096 or self.discarded_bytes < self.page_bytes / 16) return;
        var dst = self.first.?;
        var written: usize = 0;
        var src: ?*Page = self.first;
        while (src) |page| : (src = page.next) {
            var at: usize = 0;
            while (at < page.used) {
                const record = page.data()[at..];
                const span = std.mem.readInt(u16, record[1..3], .little);
                const prefix = header + (record[0] & 127);
                const key = record[header..prefix];
                const map = if (record[0] & 128 != 0) &self.trie_storage else &self.trie_accounts;
                const entry = map.getEntry(key).?;
                const v = entry.value_ptr.*;
                const follows = if (v) |bytes|
                    bytes.len == 0 or (span > prefix and bytes.ptr == record[prefix..].ptr)
                else
                    false;
                const size = prefix + if (follows) v.?.len else 0;
                std.debug.assert(size <= span);
                while (dst.capacity() - written < size) {
                    std.debug.assert(dst != page);
                    dst.used = written;
                    dst = dst.next.?;
                    written = 0;
                }
                std.debug.assert(dst != page or written <= at);
                const out = dst.data()[written..][0..size];
                @memmove(out, record[0..size]);
                std.mem.writeInt(u16, out[1..3], @intCast(size), .little);
                entry.key_ptr.* = out[header..prefix];
                if (follows) entry.value_ptr.* = out[prefix..];
                written += size;
                at += span;
            }
        }
        dst.used = written;
        self.releasePages(dst.next);
        dst.next = null;
        self.tail = dst;
        self.discarded_bytes = 0;
    }
};

test "BlockLayer stores flat diffs, wipes, code, and trie nodes without leaks" {
    const allocator = std.testing.allocator;
    var layer = BlockLayer.init(allocator, 1, @as([32]u8, @splat(1)), @as([32]u8, @splat(0)), @as([32]u8, @splat(2)));
    defer layer.deinit();

    const ah = @as([32]u8, @splat(0xaa));
    const sk = @as([32]u8, @splat(0xaa)) ++ @as([32]u8, @splat(0xbb));
    try layer.putAccount(ah, .{ .nonce = 1, .balance = 50 });
    try layer.putStorage(sk, 111);
    try layer.markStorageWiped(ah);
    try std.testing.expect(layer.storage.get(sk) == null);
    try layer.putStorage(sk, 999);
    try layer.putCode(@as([32]u8, @splat(0xcc)), "\x60\x00");
    try layer.putTrieAccount("p1", "node-v1");
    try layer.putTrieAccount("p1", "node-v2");
    try layer.putTrieStorage("sp1", null);

    try std.testing.expectEqual(@as(u64, 1), layer.accounts.get(ah).?.?.nonce);
    try std.testing.expectEqual(@as(u256, 999), layer.storage.get(sk).?);
    try std.testing.expect(layer.wiped_storage.contains(ah));
    try std.testing.expectEqualStrings("node-v2", layer.trie_accounts.get("p1").?.?);
    try std.testing.expect(layer.trie_storage.get("sp1").? == null);
    try std.testing.expect(layer.approx_bytes > 0);
}

test "BlockLayer reserved trie storage owns paths, replaces values and accounts for tombstones" {
    var layer = BlockLayer.init(std.testing.allocator, 1, @splat(1), @splat(0), @splat(2));
    defer layer.deinit();
    try layer.reserveTrieStorage(64);
    const capacity = layer.trie_storage.capacity();
    try std.testing.expectEqual(@as(usize, 0), layer.approx_bytes);
    try std.testing.expectEqual(@as(u32, 0), layer.trie_storage.count());
    var key = @as([33]u8, @splat(0));
    var value = @as([32]u8, @splat(0));
    for (0..64) |i| {
        key[32] = @intCast(i);
        value[0] = @intCast(i);
        try layer.putTrieStorage(&key, &value);
    }
    try std.testing.expectEqual(capacity, layer.trie_storage.capacity());
    try std.testing.expectEqual(@as(usize, 64 * (32 + 33 + 32)), layer.approx_bytes);
    key[32] = 7;
    try std.testing.expectEqual(@as(u8, 7), layer.trie_storage.get(&key).?.?[0]);
    try layer.putTrieStorage(&key, null);
    try std.testing.expect(layer.trie_storage.get(&key).? == null);
    try layer.putTrieStorage(&key, "new");
    try std.testing.expectEqualStrings("new", layer.trie_storage.get(&key).?.?);
    try std.testing.expectEqual(@as(u32, 64), layer.trie_storage.count());
    try std.testing.expectEqual(@as(usize, 64 * (32 + 33 + 32) - 32 + 3), layer.approx_bytes);
}

fn testLayerFailure(allocator: std.mem.Allocator) !void {
    var layer = BlockLayer.init(allocator, 5, @splat(0), @splat(1), @splat(2));
    defer layer.deinit();
    var expected: usize = 0;
    var value: [777]u8 = @splat(77);
    for (0..77) |i| {
        var key = [_]u8{ 5, 4, @intCast(i) };
        layer.putTrieStorage(&key, &value) catch |e| {
            try std.testing.expectEqual(i, layer.trie_storage.count());
            try std.testing.expect(!layer.trie_storage.contains(&key));
            try std.testing.expectEqual(expected, layer.approx_bytes);
            return e;
        };
        expected += 32 + key.len + value.len;
        const old = layer.trie_storage.get(&key).?.?;
        layer.putTrieStorage(&key, old[1..]) catch |e| {
            try std.testing.expectEqual(value.len, layer.trie_storage.get(&key).?.?.len);
            try std.testing.expectEqual(expected, layer.approx_bytes);
            return e;
        };
        expected -= 1;
        try std.testing.expectEqual(expected, layer.approx_bytes);
        key[0] = 0;
        value[0] +%= 1;
    }
    var moved = layer;
    layer = BlockLayer.init(allocator, 5, @splat(0), @splat(1), @splat(2));
    defer moved.deinit();
    try moved.putTrieAccount("", null);
    try moved.putTrieAccount("", "");
    try std.testing.expectEqual(0, moved.trie_accounts.get("").?.?.len);
    try std.testing.expectEqual(77, moved.trie_storage.count());
    try std.testing.expectEqual(expected + 32, moved.approx_bytes);
}
test "BlockLayer handles failed growth, reusing old bytes, moves and empty values" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, testLayerFailure, .{});
}

fn testOversizeFailure(allocator: std.mem.Allocator) !void {
    var layer = BlockLayer.init(allocator, 1, @splat(1), @splat(0), @splat(2));
    defer layer.deinit();
    const large = @as([2048]u8, @splat(13));
    const long_key = @as([128]u8, @splat(77));
    layer.putTrieAccount("", &large) catch |err| {
        try std.testing.expectEqual(0, layer.trie_accounts.count());
        try std.testing.expect(layer.first == null and layer.extra.first == null);
        try std.testing.expectEqual(0, layer.approx_bytes);
        return err;
    };
    const old = layer.trie_accounts.get("").?.?;
    layer.putTrieAccount("", old[1..]) catch |err| {
        try std.testing.expectEqualSlices(u8, &large, layer.trie_accounts.get("").?.?);
        return err;
    };
    try layer.putTrieStorage(&long_key, &large);
    try layer.putTrieStorage(&long_key, null);
    try layer.putTrieAccount("", "");
    try std.testing.expectEqual(0, layer.trie_accounts.get("").?.?.len);
    try std.testing.expect(layer.trie_storage.get(&long_key).? == null);
}

test "BlockLayer rolls back a large value if page allocation fails" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, testOversizeFailure, .{});
}

test "BlockLayer compacts sparse pages in place and drops individual overflow allocations" {
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var layer = BlockLayer.init(failing.allocator(), 1, @splat(1), @splat(0), @splat(2));
    defer layer.deinit();
    const n = 512;
    var keep: [n]bool = undefined;
    const value = @as([512]u8, @splat(51));
    var key: [4]u8 = undefined;
    for (0..n) |i| {
        std.mem.writeInt(u32, &key, @intCast(i), .little);
        const old = layer.tail;
        try layer.putTrieStorage(&key, &value);
        keep[i] = layer.tail != old;
        if (!keep[i]) {
            try layer.putTrieStorage(&key, &(@as([513]u8, @splat(4))));
            try layer.putTrieStorage(&key, null);
        }
    }
    try std.testing.expect(layer.extra.first == null);
    try layer.putTrieAccount("path", "v");
    try layer.putTrieAccount("path", "promoted");
    try layer.putTrieAccount("", "");
    const before = layer.page_bytes;
    failing.fail_index = failing.alloc_index;
    layer.reclaimTrieSpace();
    try std.testing.expect(!failing.has_induced_failure);
    try std.testing.expect(layer.page_bytes < before / 2);
    try std.testing.expectEqualStrings("promoted", layer.trie_accounts.get("path").?.?);
    try std.testing.expectEqual(0, layer.trie_accounts.get("").?.?.len);
    for (0..n) |i| {
        std.mem.writeInt(u32, &key, @intCast(i), .little);
        const got = layer.trie_storage.get(&key).?;
        if (keep[i]) try std.testing.expectEqualSlices(u8, &value, got.?) else try std.testing.expect(got == null);
    }
    try layer.putTrieAccount("path", null);
    try std.testing.expect(layer.extra.first == null);
}
