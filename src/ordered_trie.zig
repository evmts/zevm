//! Streaming Merkle Patricia Trie root over keys fed in ascending order.
//!
//! `OrderedTrieBuilder` hashes each node as soon as no later key can change
//! it, so memory stays `O(key depth)` plus one buffered leaf. The root equals
//! `primitives.TrieHash.trie_root` over the same pairs, including the
//! Yellow Paper rule that a node whose RLP is shorter than 32 bytes is
//! embedded instead of hashed.
//!
//! `IndexTrieBuilder` adapts it to the transaction, receipt, and withdrawal
//! tries, whose key is `RLP(index)`. Values arrive in index order, which is
//! not key order:
//!
//! ```text
//! index      1 .. 127 | 0  | 128 .. 255 | 256 .. 65535  | 65536 ..
//! key bytes  01 .. 7f | 80 | 81 80..ff  | 82 0100..ffff | 83 010000..
//! ```
//!
//! `RLP(0)` is `0x80`, which sorts after the single-byte keys of 1..127 and
//! before every two-byte key. The adapter holds value 0 back until value 127
//! arrives or the list ends. Longer indexes need no reordering: the length
//! prefix grows with the index, and no key is a prefix of another.

const std = @import("std");
const primitives = @import("primitives");
const crypto = @import("crypto");

pub const Hash32 = [32]u8;

/// Longest key the builder accepts. `RLP(u64)` needs at most 9 bytes.
pub const MAX_KEY_BYTES: usize = 32;

/// Bytes reserved ahead of a buffered leaf value for the list header (at most
/// 9 bytes) and the hex-prefix path item (at most 34 bytes).
const LEAF_PREFIX_GAP: usize = 48;
/// Largest branch node: 3-byte list header, 16 hashed children, empty value.
const BRANCH_RLP_CAP: usize = 3 + 16 * 33 + 1;
/// Largest extension node: list header, 34-byte path item, hashed child.
const EXTENSION_RLP_CAP: usize = 2 + 34 + 33;

pub const Error = error{
    /// The key is not strictly greater than the previous key, or one key is
    /// a prefix of the other.
    KeyOrder,
    EmptyKey,
    KeyTooLong,
    EmptyValue,
    /// The builder already returned a root or failed.
    BuilderFinished,
    /// A precomputed leaf was hashed at a different depth than the trie needs.
    LeafDepthMismatch,
};

/// A child reference inside its parent: the node RLP when shorter than 32
/// bytes, else `0xa0 || keccak256(RLP)`. `len == 0` marks an empty slot.
pub const NodeRef = struct {
    buf: [33]u8 = undefined,
    len: u8 = 0,

    pub fn fromRlp(rlp: []const u8) NodeRef {
        std.debug.assert(rlp.len > 0);
        var ref: NodeRef = .{};
        if (rlp.len < 32) {
            @memcpy(ref.buf[0..rlp.len], rlp);
            ref.len = @intCast(rlp.len);
        } else {
            ref.buf[0] = 0xa0;
            ref.buf[1..33].* = crypto.Hash.keccak256(rlp);
            ref.len = 33;
        }
        return ref;
    }

    fn slice(self: *const NodeRef) []const u8 {
        return self.buf[0..self.len];
    }
};

/// An open branch node on the path of the latest key. `depth` is the nibble
/// position that selects among its children.
const Frame = struct {
    depth: u8,
    children: [16]NodeRef = [_]NodeRef{.{}} ** 16,

    fn set(self: *Frame, nibble: u8, ref: NodeRef) void {
        std.debug.assert(self.children[nibble].len == 0);
        self.children[nibble] = ref;
    }

    fn encode(self: *const Frame, out: *[BRANCH_RLP_CAP]u8) []const u8 {
        var payload_len: usize = 1;
        for (&self.children) |*child| payload_len += @max(@as(usize, 1), child.len);
        var pos = writeListHeader(out, payload_len);
        for (&self.children) |*child| {
            if (child.len == 0) {
                out[pos] = 0x80;
                pos += 1;
            } else {
                @memcpy(out[pos..][0..child.len], child.slice());
                pos += child.len;
            }
        }
        out[pos] = 0x80;
        return out[0 .. pos + 1];
    }
};

pub const OrderedTrieBuilder = struct {
    frames: std.ArrayList(Frame) = .empty,
    /// `[LEAF_PREFIX_GAP reserved][RLP string of the latest value]`.
    pending: std.ArrayList(u8) = .empty,
    pending_key: [MAX_KEY_BYTES]u8 = undefined,
    pending_key_len: u8 = 0,
    /// Set when the latest leaf arrived already hashed (`addHashedLeaf`).
    pending_ref: ?HashedLeaf = null,
    has_pending: bool = false,
    finished: bool = false,

    const HashedLeaf = struct { ref: NodeRef, start_nibble: usize };

    pub fn deinit(self: *OrderedTrieBuilder, allocator: std.mem.Allocator) void {
        self.frames.deinit(allocator);
        self.pending.deinit(allocator);
        self.* = .{ .finished = true };
    }

    /// Adds `key => value`. `key` must sort strictly after every earlier key
    /// and no key may be a prefix of another. The builder copies both. Any
    /// error leaves the builder finished.
    pub fn add(
        self: *OrderedTrieBuilder,
        allocator: std.mem.Allocator,
        key: []const u8,
        value: []const u8,
    ) (Error || std.mem.Allocator.Error)!void {
        errdefer self.finished = true;
        if (value.len == 0) return error.EmptyValue;
        try self.advance(allocator, key);
        self.pending.clearRetainingCapacity();
        try self.pending.ensureTotalCapacity(allocator, LEAF_PREFIX_GAP + 9 + value.len);
        self.pending.items.len = LEAF_PREFIX_GAP;
        appendRlpString(&self.pending, value);
        self.pending_ref = null;
        self.setPendingKey(key);
    }

    /// Adds a leaf whose reference the caller already computed with
    /// `leafRef(key, start_nibble, value)`. `finish` or the next `add` fails
    /// with `error.LeafDepthMismatch` when the trie places the leaf elsewhere.
    pub fn addHashedLeaf(
        self: *OrderedTrieBuilder,
        allocator: std.mem.Allocator,
        key: []const u8,
        start_nibble: usize,
        ref: NodeRef,
    ) (Error || std.mem.Allocator.Error)!void {
        errdefer self.finished = true;
        try self.advance(allocator, key);
        self.pending_ref = .{ .ref = ref, .start_nibble = start_nibble };
        self.setPendingKey(key);
    }

    /// Returns the root and finishes the builder.
    pub fn finish(
        self: *OrderedTrieBuilder,
        allocator: std.mem.Allocator,
    ) (Error || std.mem.Allocator.Error)!Hash32 {
        if (self.finished) return error.BuilderFinished;
        self.finished = true;
        if (!self.has_pending) {
            std.debug.assert(self.frames.items.len == 0);
            return primitives.State.EMPTY_TRIE_ROOT;
        }
        if (self.frames.items.len == 0) {
            if (self.pending_ref != null) return error.LeafDepthMismatch;
            return crypto.Hash.keccak256(self.pendingLeafRlp(0));
        }
        return (try self.close(allocator, -1)) orelse error.KeyOrder;
    }

    fn advance(self: *OrderedTrieBuilder, allocator: std.mem.Allocator, key: []const u8) !void {
        if (self.finished) return error.BuilderFinished;
        if (key.len == 0) return error.EmptyKey;
        if (key.len > MAX_KEY_BYTES) return error.KeyTooLong;
        if (!self.has_pending) return;
        const previous = self.pending_key[0..self.pending_key_len];
        const common = commonNibbles(previous, key);
        if (common >= @min(previous.len, key.len) * 2) return error.KeyOrder;
        if (nibbleAt(previous, common) >= nibbleAt(key, common)) return error.KeyOrder;
        const root = try self.close(allocator, @intCast(common));
        std.debug.assert(root == null);
    }

    fn setPendingKey(self: *OrderedTrieBuilder, key: []const u8) void {
        @memcpy(self.pending_key[0..key.len], key);
        self.pending_key_len = @intCast(key.len);
        self.has_pending = true;
    }

    fn topDepth(self: *const OrderedTrieBuilder) isize {
        const frames = self.frames.items;
        return if (frames.len == 0) -1 else frames[frames.len - 1].depth;
    }

    /// Seals the pending leaf and every open branch deeper than `keep`, the
    /// nibble count the pending key shares with the next key (`-1` at the
    /// end). Returns the root once the last branch closes.
    fn close(self: *OrderedTrieBuilder, allocator: std.mem.Allocator, keep: isize) !?Hash32 {
        const key = self.pending_key[0..self.pending_key_len];
        if (keep > self.topDepth()) {
            const depth: usize = @intCast(keep);
            try self.frames.append(allocator, .{ .depth = @intCast(depth) });
            const leaf = try self.pendingLeafRef(depth + 1);
            self.frames.items[self.frames.items.len - 1].set(nibbleAt(key, depth), leaf);
            return null;
        }
        const leaf_depth: usize = @intCast(self.topDepth());
        const leaf = try self.pendingLeafRef(leaf_depth + 1);
        self.frames.items[self.frames.items.len - 1].set(nibbleAt(key, leaf_depth), leaf);

        while (self.topDepth() > keep) {
            const frame = self.frames.pop().?;
            var branch_buf: [BRANCH_RLP_CAP]u8 = undefined;
            const branch_rlp = frame.encode(&branch_buf);
            const parent = @max(self.topDepth(), keep);
            var extension_buf: [EXTENSION_RLP_CAP]u8 = undefined;
            const path_start: usize = @intCast(parent + 1);
            const node_rlp = if (frame.depth > path_start)
                encodeExtension(&extension_buf, key, path_start, frame.depth - path_start, NodeRef.fromRlp(branch_rlp))
            else
                branch_rlp;
            if (parent < 0) return crypto.Hash.keccak256(node_rlp);
            if (parent > self.topDepth()) try self.frames.append(allocator, .{ .depth = @intCast(parent) });
            const top = &self.frames.items[self.frames.items.len - 1];
            top.set(nibbleAt(key, @intCast(parent)), NodeRef.fromRlp(node_rlp));
        }
        return null;
    }

    fn pendingLeafRef(self: *OrderedTrieBuilder, start_nibble: usize) Error!NodeRef {
        if (self.pending_ref) |hashed| {
            if (hashed.start_nibble != start_nibble) return error.LeafDepthMismatch;
            return hashed.ref;
        }
        return NodeRef.fromRlp(self.pendingLeafRlp(start_nibble));
    }

    /// Writes the list header and path item into the gap ahead of the
    /// buffered value and returns the complete leaf RLP.
    fn pendingLeafRlp(self: *OrderedTrieBuilder, start_nibble: usize) []const u8 {
        const key = self.pending_key[0..self.pending_key_len];
        var path_buf: [34]u8 = undefined;
        const path_item = writePathItem(&path_buf, key, start_nibble, key.len * 2 - start_nibble, true);
        const payload_len = path_item.len + (self.pending.items.len - LEAF_PREFIX_GAP);
        var header_buf: [9]u8 = undefined;
        const header_len = writeListHeader(&header_buf, payload_len);
        const start = LEAF_PREFIX_GAP - path_item.len - header_len;
        @memcpy(self.pending.items[start..][0..header_len], header_buf[0..header_len]);
        @memcpy(self.pending.items[start + header_len ..][0..path_item.len], path_item);
        return self.pending.items[start..];
    }
};

/// Reference of the leaf `key[start_nibble..] => value`, for callers that
/// hash leaves ahead of `OrderedTrieBuilder.addHashedLeaf`. `scratch` must
/// hold `leafRlpBound(value.len)` bytes.
pub fn leafRef(key: []const u8, start_nibble: usize, value: []const u8, scratch: []u8) NodeRef {
    std.debug.assert(key.len <= MAX_KEY_BYTES and start_nibble <= key.len * 2 and value.len > 0);
    var path_buf: [34]u8 = undefined;
    const path_item = writePathItem(&path_buf, key, start_nibble, key.len * 2 - start_nibble, true);
    const value_len = rlpStringLen(value);
    var pos = writeListHeader(scratch, path_item.len + value_len);
    @memcpy(scratch[pos..][0..path_item.len], path_item);
    pos += path_item.len;
    pos += writeRlpString(scratch[pos..], value);
    return NodeRef.fromRlp(scratch[0..pos]);
}

/// Upper bound of the leaf RLP for a value of `value_len` bytes.
pub fn leafRlpBound(value_len: usize) usize {
    return LEAF_PREFIX_GAP + 9 + value_len;
}

/// Streams the trie of `RLP(index) => value` with values fed in index order.
pub const IndexTrieBuilder = struct {
    trie: OrderedTrieBuilder = .{},
    count: u64 = 0,
    /// Value 0, held until its key `0x80` is next in key order.
    deferred_zero: std.ArrayList(u8) = .empty,

    /// Indexes above this one have keys that sort after `RLP(0)`.
    pub const LAST_INDEX_BEFORE_ZERO: u64 = 127;

    pub fn deinit(self: *IndexTrieBuilder, allocator: std.mem.Allocator) void {
        self.trie.deinit(allocator);
        self.deferred_zero.deinit(allocator);
    }

    /// Appends the value of index `count`. The builder copies `value`.
    pub fn append(
        self: *IndexTrieBuilder,
        allocator: std.mem.Allocator,
        value: []const u8,
    ) (Error || std.mem.Allocator.Error)!void {
        errdefer self.trie.finished = true;
        if (self.trie.finished) return error.BuilderFinished;
        if (value.len == 0) return error.EmptyValue;
        const index = self.count;
        if (index == 0) {
            try self.deferred_zero.appendSlice(allocator, value);
        } else {
            var key_buf: [9]u8 = undefined;
            try self.trie.add(allocator, indexKey(&key_buf, index), value);
            if (index == LAST_INDEX_BEFORE_ZERO) try self.flushZero(allocator);
        }
        self.count += 1;
    }

    pub fn finish(
        self: *IndexTrieBuilder,
        allocator: std.mem.Allocator,
    ) (Error || std.mem.Allocator.Error)!Hash32 {
        if (self.trie.finished) return error.BuilderFinished;
        errdefer self.trie.finished = true;
        if (self.count >= 1 and self.count <= LAST_INDEX_BEFORE_ZERO) try self.flushZero(allocator);
        std.debug.assert(self.deferred_zero.items.len == 0);
        return self.trie.finish(allocator);
    }

    fn flushZero(self: *IndexTrieBuilder, allocator: std.mem.Allocator) !void {
        try self.trie.add(allocator, &.{0x80}, self.deferred_zero.items);
        self.deferred_zero.clearAndFree(allocator);
    }
};

/// `RLP(index)`, the trie key of list element `index`.
pub fn indexKey(out: *[9]u8, index: u64) []const u8 {
    if (index == 0) {
        out[0] = 0x80;
        return out[0..1];
    }
    if (index < 0x80) {
        out[0] = @intCast(index);
        return out[0..1];
    }
    const byte_len: usize = (64 - @as(usize, @clz(index)) + 7) / 8;
    out[0] = 0x80 + @as(u8, @intCast(byte_len));
    for (0..byte_len) |i| out[1 + i] = @truncate(index >> @intCast((byte_len - 1 - i) * 8));
    return out[0 .. 1 + byte_len];
}

/// The list index whose key is at `position` in ascending key order, for a
/// list of `count` elements: 1..127, then 0, then 128 and up.
pub fn indexAtKeyPosition(position: u64, count: u64) u64 {
    std.debug.assert(position < count);
    const zero_position = @min(count - 1, IndexTrieBuilder.LAST_INDEX_BEFORE_ZERO);
    if (position < zero_position) return position + 1;
    if (position == zero_position) return 0;
    return position;
}

/// First nibble of the leaf path of the key at `position` in key order, for
/// a list of `count >= 2` elements: one past the longest prefix the key
/// shares with either neighbour.
pub fn indexLeafStartNibble(position: u64, count: u64) usize {
    std.debug.assert(position < count);
    var key_buf: [9]u8 = undefined;
    const key = indexKey(&key_buf, indexAtKeyPosition(position, count));
    var shared: usize = 0;
    var neighbour_buf: [9]u8 = undefined;
    if (position > 0) {
        shared = commonNibbles(key, indexKey(&neighbour_buf, indexAtKeyPosition(position - 1, count)));
    }
    if (position + 1 < count) {
        shared = @max(shared, commonNibbles(key, indexKey(&neighbour_buf, indexAtKeyPosition(position + 1, count))));
    }
    return if (count == 1) 0 else shared + 1;
}

/// Number of leading nibbles `a` and `b` share.
pub fn commonNibbles(a: []const u8, b: []const u8) usize {
    const limit = @min(a.len, b.len);
    var i: usize = 0;
    while (i < limit and a[i] == b[i]) : (i += 1) {}
    if (i == limit) return limit * 2;
    return i * 2 + @intFromBool((a[i] >> 4) == (b[i] >> 4));
}

fn nibbleAt(key: []const u8, position: usize) u8 {
    const byte = key[position >> 1];
    return if (position & 1 == 0) byte >> 4 else byte & 0x0f;
}

/// Writes the RLP item of the hex-prefix path `key[start..start + count]`.
fn writePathItem(out: *[34]u8, key: []const u8, start: usize, count: usize, is_leaf: bool) []const u8 {
    const path_len = count / 2 + 1;
    const body = if (path_len == 1) out[0..1] else out[1 .. 1 + path_len];
    const flag: u8 = if (is_leaf) 0x20 else 0x00;
    var position = start;
    if (count & 1 == 1) {
        body[0] = flag | 0x10 | nibbleAt(key, position);
        position += 1;
    } else {
        body[0] = flag;
    }
    for (body[1..]) |*byte| {
        byte.* = (nibbleAt(key, position) << 4) | nibbleAt(key, position + 1);
        position += 2;
    }
    // A one-byte path is below 0x80 and is its own RLP encoding.
    if (path_len == 1) return out[0..1];
    out[0] = 0x80 + @as(u8, @intCast(path_len));
    return out[0 .. 1 + path_len];
}

fn encodeExtension(
    out: *[EXTENSION_RLP_CAP]u8,
    key: []const u8,
    start: usize,
    count: usize,
    child: NodeRef,
) []const u8 {
    var path_buf: [34]u8 = undefined;
    const path_item = writePathItem(&path_buf, key, start, count, false);
    var pos = writeListHeader(out, path_item.len + child.len);
    @memcpy(out[pos..][0..path_item.len], path_item);
    pos += path_item.len;
    @memcpy(out[pos..][0..child.len], child.slice());
    return out[0 .. pos + child.len];
}

fn writeLength(out: []u8, short_base: u8, long_base: u8, len: usize) usize {
    if (len < 56) {
        out[0] = short_base + @as(u8, @intCast(len));
        return 1;
    }
    const len_bytes: usize = (@bitSizeOf(usize) - @as(usize, @clz(len)) + 7) / 8;
    out[0] = long_base + @as(u8, @intCast(len_bytes));
    for (0..len_bytes) |i| out[1 + i] = @truncate(len >> @intCast((len_bytes - 1 - i) * 8));
    return 1 + len_bytes;
}

fn writeListHeader(out: []u8, payload_len: usize) usize {
    return writeLength(out, 0xc0, 0xf7, payload_len);
}

fn rlpStringLen(bytes: []const u8) usize {
    if (bytes.len == 1 and bytes[0] < 0x80) return 1;
    var header: [9]u8 = undefined;
    return writeLength(&header, 0x80, 0xb7, bytes.len) + bytes.len;
}

fn writeRlpString(out: []u8, bytes: []const u8) usize {
    if (bytes.len == 1 and bytes[0] < 0x80) {
        out[0] = bytes[0];
        return 1;
    }
    const header_len = writeLength(out, 0x80, 0xb7, bytes.len);
    @memcpy(out[header_len..][0..bytes.len], bytes);
    return header_len + bytes.len;
}

/// Appends the RLP string of `bytes`; the caller reserved the capacity.
fn appendRlpString(list: *std.ArrayList(u8), bytes: []const u8) void {
    const start = list.items.len;
    list.items.len = start + rlpStringLen(bytes);
    const written = writeRlpString(list.items[start..], bytes);
    std.debug.assert(start + written == list.items.len);
}
