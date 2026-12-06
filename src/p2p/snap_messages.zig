//! snap/1 wire protocol messages and RLP codecs.
//!
//! Message codes are relative to the snap capability offset (after the RLPx
//! base protocol and `eth`). Every `encode` returns RLP bytes the caller owns.
//! Every `decode` validates the full input, rejects trailing bytes and wrong
//! shapes with `error.InvalidRlp` / `error.InvalidMessage`, and never crashes.
//! Requests with only fixed-size fields decode without allocating; messages
//! that hold slices copy the input into `backing` and must be `deinit`ed.
//!
//! Account bodies travel in the slim form (see snap_account.zig) as raw RLP
//! lists; storage slot data is the raw RLP item stored in the storage trie.
//! Spec: https://github.com/ethereum/devp2p/blob/master/caps/snap.md
const std = @import("std");
const rlp = @import("eth68_rlp.zig");
const account = @import("snap_account.zig");

pub const protocol_version: u32 = 1;
/// Number of message codes the capability reserves (0x00..0x07).
pub const protocol_length: u64 = 8;

pub const MessageCode = enum(u8) {
    get_account_range = 0x00,
    account_range = 0x01,
    get_storage_ranges = 0x02,
    storage_ranges = 0x03,
    get_byte_codes = 0x04,
    byte_codes = 0x05,
    get_trie_nodes = 0x06,
    trie_nodes = 0x07,
};

pub const Error = rlp.Error;
pub const Account = account.Account;
pub const empty_storage_root = account.empty_storage_root;
pub const empty_code_hash = account.empty_code_hash;
pub const encodeSlim = account.encodeSlim;
pub const decodeSlim = account.decodeSlim;
pub const encodeFull = account.encodeFull;
pub const decodeFull = account.decodeFull;

fn finish(out: *std.ArrayList(u8), allocator: std.mem.Allocator) ![]u8 {
    try rlp.endList(out, allocator, 0);
    return out.toOwnedSlice(allocator);
}

fn appendStrings(out: *std.ArrayList(u8), allocator: std.mem.Allocator, items: []const []const u8) !void {
    const start = rlp.beginList(out);
    for (items) |bytes| try rlp.appendString(out, allocator, bytes);
    try rlp.endList(out, allocator, start);
}

/// Payloads of a list of byte strings, as slices of `data`.
fn collectStrings(allocator: std.mem.Allocator, data: []const u8, list: rlp.Item) ![]const []const u8 {
    var iter = try rlp.ListIter.init(data, list);
    const items = try allocator.alloc([]const u8, try iter.count());
    errdefer allocator.free(items);
    for (items) |*slot| {
        const item = try iter.need();
        if (item.is_list) return error.InvalidRlp;
        slot.* = item.payload(data);
    }
    return items;
}

/// GetAccountRange (0x00): `[request_id, root, origin, limit, response_bytes]`.
pub const GetAccountRange = struct {
    request_id: u64,
    root: [32]u8,
    origin: [32]u8,
    limit: [32]u8,
    response_bytes: u64,

    pub fn encode(self: GetAccountRange, allocator: std.mem.Allocator) ![]u8 {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(allocator);
        try rlp.appendUint(&out, allocator, self.request_id);
        try rlp.appendString(&out, allocator, &self.root);
        try rlp.appendString(&out, allocator, &self.origin);
        try rlp.appendString(&out, allocator, &self.limit);
        try rlp.appendUint(&out, allocator, self.response_bytes);
        return finish(&out, allocator);
    }

    pub fn decode(data: []const u8) Error!GetAccountRange {
        var iter = try rlp.openMessage(data);
        var msg: GetAccountRange = undefined;
        msg.request_id = try rlp.decodeUint(u64, data, try iter.need());
        msg.root = try rlp.decodeFixed(32, data, try iter.need());
        msg.origin = try rlp.decodeFixed(32, data, try iter.need());
        msg.limit = try rlp.decodeFixed(32, data, try iter.need());
        msg.response_bytes = try rlp.decodeUint(u64, data, try iter.need());
        try iter.finish();
        return msg;
    }
};

pub const AccountEntry = struct {
    hash: [32]u8,
    /// Raw RLP list: the slim account body.
    body: []const u8,
};

/// AccountRange (0x01): `[request_id, [[hash, body], ...], [proof_node, ...]]`.
pub const AccountRange = struct {
    request_id: u64,
    accounts: []const AccountEntry,
    proof: []const []const u8,
    /// Decode-only storage that `accounts` and `proof` point into.
    backing: []u8 = &.{},

    pub fn encode(self: AccountRange, allocator: std.mem.Allocator) ![]u8 {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(allocator);
        try rlp.appendUint(&out, allocator, self.request_id);
        const list_start = rlp.beginList(&out);
        for (self.accounts) |entry| {
            if (entry.body.len == 0 or entry.body[0] < 0xc0) return error.InvalidMessage;
            const start = rlp.beginList(&out);
            try rlp.appendString(&out, allocator, &entry.hash);
            try rlp.appendRaw(&out, allocator, entry.body);
            try rlp.endList(&out, allocator, start);
        }
        try rlp.endList(&out, allocator, list_start);
        try appendStrings(&out, allocator, self.proof);
        return finish(&out, allocator);
    }

    pub fn decode(allocator: std.mem.Allocator, data: []const u8) !AccountRange {
        const backing = try allocator.dupe(u8, data);
        errdefer allocator.free(backing);
        var iter = try rlp.openMessage(backing);
        const request_id = try rlp.decodeUint(u64, backing, try iter.need());
        var entry_iter = try rlp.ListIter.init(backing, try iter.need());
        const accounts = try allocator.alloc(AccountEntry, try entry_iter.countMin(rlp.hash_pair_item_len));
        errdefer allocator.free(accounts);
        for (accounts) |*entry| {
            var pair = try rlp.ListIter.init(backing, try entry_iter.need());
            entry.hash = try rlp.decodeFixed(32, backing, try pair.need());
            entry.body = (try rlp.expectList(try pair.need())).raw(backing);
            try pair.finish();
        }
        const proof = try collectStrings(allocator, backing, try iter.need());
        errdefer allocator.free(proof);
        try iter.finish();
        return .{ .request_id = request_id, .accounts = accounts, .proof = proof, .backing = backing };
    }

    pub fn deinit(self: *AccountRange, allocator: std.mem.Allocator) void {
        allocator.free(self.accounts);
        allocator.free(self.proof);
        allocator.free(self.backing);
        self.* = .{ .request_id = 0, .accounts = &.{}, .proof = &.{} };
    }
};

fn appendOptionalHash(out: *std.ArrayList(u8), allocator: std.mem.Allocator, hash: ?[32]u8) !void {
    if (hash) |*value| return rlp.appendString(out, allocator, value);
    try rlp.appendString(out, allocator, "");
}

/// Empty string => null; shorter strings are left-padded like geth's `BytesToHash`.
fn decodeOptionalHash(data: []const u8, item: rlp.Item) Error!?[32]u8 {
    if (item.is_list) return error.InvalidRlp;
    const bytes = item.payload(data);
    if (bytes.len == 0) return null;
    if (bytes.len > 32) return error.InvalidMessage;
    var hash: [32]u8 = @splat(0);
    @memcpy(hash[32 - bytes.len ..], bytes);
    return hash;
}

/// GetStorageRanges (0x02):
/// `[request_id, root, [account_hash, ...], origin, limit, response_bytes]`.
/// `origin` / `limit` are byte strings; empty means "from the start" / "to the end".
pub const GetStorageRanges = struct {
    request_id: u64,
    root: [32]u8,
    accounts: []const [32]u8,
    origin: ?[32]u8 = null,
    limit: ?[32]u8 = null,
    response_bytes: u64,

    pub fn encode(self: GetStorageRanges, allocator: std.mem.Allocator) ![]u8 {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(allocator);
        try rlp.appendUint(&out, allocator, self.request_id);
        try rlp.appendString(&out, allocator, &self.root);
        try rlp.appendHashes(&out, allocator, self.accounts);
        try appendOptionalHash(&out, allocator, self.origin);
        try appendOptionalHash(&out, allocator, self.limit);
        try rlp.appendUint(&out, allocator, self.response_bytes);
        return finish(&out, allocator);
    }

    pub fn decode(allocator: std.mem.Allocator, data: []const u8) !GetStorageRanges {
        var iter = try rlp.openMessage(data);
        const request_id = try rlp.decodeUint(u64, data, try iter.need());
        const root = try rlp.decodeFixed(32, data, try iter.need());
        const accounts = try rlp.decodeHashes(allocator, data, try iter.need());
        errdefer allocator.free(accounts);
        const origin = try decodeOptionalHash(data, try iter.need());
        const limit = try decodeOptionalHash(data, try iter.need());
        const response_bytes = try rlp.decodeUint(u64, data, try iter.need());
        try iter.finish();
        return .{
            .request_id = request_id,
            .root = root,
            .accounts = accounts,
            .origin = origin,
            .limit = limit,
            .response_bytes = response_bytes,
        };
    }

    pub fn deinit(self: *GetStorageRanges, allocator: std.mem.Allocator) void {
        allocator.free(self.accounts);
        self.accounts = &.{};
    }
};

pub const SlotEntry = struct {
    hash: [32]u8,
    /// Raw RLP item: the slot value exactly as stored in the storage trie.
    data: []const u8,
};

/// StorageRanges (0x03):
/// `[request_id, [[[slot_hash, slot_data], ...], ...], [proof_node, ...]]`,
/// one inner list per requested account, in request order.
pub const StorageRanges = struct {
    request_id: u64,
    slots: []const []const SlotEntry,
    proof: []const []const u8,
    /// Decode-only storage: `backing` owns the bytes, `flat` owns the entries.
    backing: []u8 = &.{},
    flat: []SlotEntry = &.{},

    pub fn encode(self: StorageRanges, allocator: std.mem.Allocator) ![]u8 {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(allocator);
        try rlp.appendUint(&out, allocator, self.request_id);
        const list_start = rlp.beginList(&out);
        for (self.slots) |account_slots| {
            const account_start = rlp.beginList(&out);
            for (account_slots) |entry| {
                _ = try rlp.single(entry.data);
                const start = rlp.beginList(&out);
                try rlp.appendString(&out, allocator, &entry.hash);
                // Per devp2p snap/1 (`StorageRanges` 0x03) and go-ethereum `StorageData.Body []byte`,
                // slot data travels as an RLP byte string wrapping the RLP-encoded trie slot value.
                try rlp.appendString(&out, allocator, entry.data);
                try rlp.endList(&out, allocator, start);
            }
            try rlp.endList(&out, allocator, account_start);
        }
        try rlp.endList(&out, allocator, list_start);
        try appendStrings(&out, allocator, self.proof);
        return finish(&out, allocator);
    }

    pub fn decode(allocator: std.mem.Allocator, data: []const u8) !StorageRanges {
        const backing = try allocator.dupe(u8, data);
        errdefer allocator.free(backing);
        var iter = try rlp.openMessage(backing);
        const request_id = try rlp.decodeUint(u64, backing, try iter.need());
        const outer = try rlp.expectList(try iter.need());
        var account_iter = try rlp.ListIter.init(backing, outer);
        const slots = try allocator.alloc([]const SlotEntry, try account_iter.count());
        errdefer allocator.free(slots);
        var total: usize = 0;
        while (try account_iter.next()) |list| total += try (try rlp.ListIter.init(backing, list)).count();
        // Every slot pair encodes in at least `hash_pair_item_len` bytes of `outer`.
        if (total > outer.payload_len / rlp.hash_pair_item_len) return error.InvalidRlp;

        const flat = try allocator.alloc(SlotEntry, total);
        errdefer allocator.free(flat);
        var cursor: usize = 0;
        account_iter = try rlp.ListIter.init(backing, outer);
        for (slots) |*group| {
            var slot_iter = try rlp.ListIter.init(backing, try account_iter.need());
            const first = cursor;
            while (try slot_iter.next()) |pair_item| : (cursor += 1) {
                var pair = try rlp.ListIter.init(backing, pair_item);
                flat[cursor].hash = try rlp.decodeFixed(32, backing, try pair.need());
                const data_item = try pair.need();
                if (data_item.is_list) return error.InvalidRlp;
                const payload = data_item.payload(backing);
                _ = try rlp.single(payload);
                flat[cursor].data = payload;
                try pair.finish();
            }
            group.* = flat[first..cursor];
        }
        std.debug.assert(cursor == total);
        const proof = try collectStrings(allocator, backing, try iter.need());
        errdefer allocator.free(proof);
        try iter.finish();
        return .{ .request_id = request_id, .slots = slots, .proof = proof, .backing = backing, .flat = flat };
    }

    pub fn deinit(self: *StorageRanges, allocator: std.mem.Allocator) void {
        allocator.free(self.slots);
        allocator.free(self.proof);
        allocator.free(self.flat);
        allocator.free(self.backing);
        self.* = .{ .request_id = 0, .slots = &.{}, .proof = &.{} };
    }
};

/// GetByteCodes (0x04): `[request_id, [code_hash, ...], response_bytes]`.
pub const GetByteCodes = struct {
    request_id: u64,
    hashes: []const [32]u8,
    response_bytes: u64,

    pub fn encode(self: GetByteCodes, allocator: std.mem.Allocator) ![]u8 {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(allocator);
        try rlp.appendUint(&out, allocator, self.request_id);
        try rlp.appendHashes(&out, allocator, self.hashes);
        try rlp.appendUint(&out, allocator, self.response_bytes);
        return finish(&out, allocator);
    }

    pub fn decode(allocator: std.mem.Allocator, data: []const u8) !GetByteCodes {
        var iter = try rlp.openMessage(data);
        const request_id = try rlp.decodeUint(u64, data, try iter.need());
        const hashes = try rlp.decodeHashes(allocator, data, try iter.need());
        errdefer allocator.free(hashes);
        const response_bytes = try rlp.decodeUint(u64, data, try iter.need());
        try iter.finish();
        return .{ .request_id = request_id, .hashes = hashes, .response_bytes = response_bytes };
    }

    pub fn deinit(self: *GetByteCodes, allocator: std.mem.Allocator) void {
        allocator.free(self.hashes);
        self.hashes = &.{};
    }
};

/// A response that is `[request_id, [bytes, ...]]`: ByteCodes and TrieNodes.
pub fn BytesResponse(comptime code: MessageCode) type {
    return struct {
        const Self = @This();
        pub const message_code = code;
        request_id: u64,
        items: []const []const u8,
        /// Decode-only storage that `items` points into.
        backing: []u8 = &.{},

        pub fn encode(self: Self, allocator: std.mem.Allocator) ![]u8 {
            var out: std.ArrayList(u8) = .empty;
            errdefer out.deinit(allocator);
            try rlp.appendUint(&out, allocator, self.request_id);
            try appendStrings(&out, allocator, self.items);
            return finish(&out, allocator);
        }

        pub fn decode(allocator: std.mem.Allocator, data: []const u8) !Self {
            const backing = try allocator.dupe(u8, data);
            errdefer allocator.free(backing);
            var iter = try rlp.openMessage(backing);
            const request_id = try rlp.decodeUint(u64, backing, try iter.need());
            const items = try collectStrings(allocator, backing, try iter.need());
            errdefer allocator.free(items);
            try iter.finish();
            return .{ .request_id = request_id, .items = items, .backing = backing };
        }

        pub fn deinit(self: *Self, allocator: std.mem.Allocator) void {
            allocator.free(self.items);
            allocator.free(self.backing);
            self.* = .{ .request_id = 0, .items = &.{} };
        }
    };
}

/// ByteCodes (0x05): `[request_id, [code, ...]]`.
pub const ByteCodes = BytesResponse(.byte_codes);
/// TrieNodes (0x07): `[request_id, [node, ...]]`.
pub const TrieNodes = BytesResponse(.trie_nodes);

/// GetTrieNodes (0x06): `[request_id, root, [[path, ...], ...], response_bytes]`.
/// Each path set is `[account_path]` for an account-trie node, or
/// `[account_hash, slot_path, ...]` for nodes of that account's storage trie.
/// Paths are hex-prefix ("compact") encoded; a 32-byte first element is a key.
pub const GetTrieNodes = struct {
    request_id: u64,
    root: [32]u8,
    paths: []const []const []const u8,
    response_bytes: u64,
    /// Decode-only storage: `backing` owns the bytes, `flat` owns the slices.
    backing: []u8 = &.{},
    flat: [][]const u8 = &.{},

    pub fn encode(self: GetTrieNodes, allocator: std.mem.Allocator) ![]u8 {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(allocator);
        try rlp.appendUint(&out, allocator, self.request_id);
        try rlp.appendString(&out, allocator, &self.root);
        const start = rlp.beginList(&out);
        for (self.paths) |set| try appendStrings(&out, allocator, set);
        try rlp.endList(&out, allocator, start);
        try rlp.appendUint(&out, allocator, self.response_bytes);
        return finish(&out, allocator);
    }

    pub fn decode(allocator: std.mem.Allocator, data: []const u8) !GetTrieNodes {
        const backing = try allocator.dupe(u8, data);
        errdefer allocator.free(backing);
        var iter = try rlp.openMessage(backing);
        const request_id = try rlp.decodeUint(u64, backing, try iter.need());
        const root = try rlp.decodeFixed(32, backing, try iter.need());
        const outer = try rlp.expectList(try iter.need());
        var set_iter = try rlp.ListIter.init(backing, outer);
        const paths = try allocator.alloc([]const []const u8, try set_iter.count());
        errdefer allocator.free(paths);
        var total: usize = 0;
        while (try set_iter.next()) |set| total += try (try rlp.ListIter.init(backing, set)).count();

        const flat = try allocator.alloc([]const u8, total);
        errdefer allocator.free(flat);
        var cursor: usize = 0;
        set_iter = try rlp.ListIter.init(backing, outer);
        for (paths) |*set| {
            var path_iter = try rlp.ListIter.init(backing, try set_iter.need());
            const first = cursor;
            while (try path_iter.next()) |path| : (cursor += 1) {
                if (path.is_list) return error.InvalidRlp;
                flat[cursor] = path.payload(backing);
            }
            set.* = flat[first..cursor];
        }
        std.debug.assert(cursor == total);
        const response_bytes = try rlp.decodeUint(u64, backing, try iter.need());
        try iter.finish();
        return .{
            .request_id = request_id,
            .root = root,
            .paths = paths,
            .response_bytes = response_bytes,
            .backing = backing,
            .flat = flat,
        };
    }

    pub fn deinit(self: *GetTrieNodes, allocator: std.mem.Allocator) void {
        allocator.free(self.paths);
        allocator.free(self.flat);
        allocator.free(self.backing);
        self.* = .{ .request_id = 0, .root = @splat(0), .paths = &.{}, .response_bytes = 0 };
    }
};

test {
    _ = @import("snap_account.zig");
    _ = @import("snap_messages_test.zig");
}
