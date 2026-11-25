const std = @import("std");
const primitives = @import("primitives");

/// Account state storage backed by a Merkle Patricia Trie.
///
/// Stores Ethereum accounts keyed by keccak256(address) in a secure trie,
/// providing O(log n) lookups and a deterministic state root hash.
pub const Accounts = struct {
    allocator: std.mem.Allocator,
    account_trie: primitives.Trie,

    pub fn init(allocator: std.mem.Allocator) Accounts {
        return .{
            .allocator = allocator,
            .account_trie = primitives.Trie.init(allocator),
        };
    }

    pub fn deinit(self: *Accounts) void {
        self.account_trie.deinit();
    }

    /// Retrieve an account by address. Returns null if the account does not exist.
    pub fn get(
        self: *Accounts,
        allocator: std.mem.Allocator,
        address: primitives.Address,
    ) !?primitives.AccountState.AccountState {
        _ = allocator;
        const hashed_key = primitives.Hash.keccak256(&address.bytes);
        const value = try self.account_trie.get(&hashed_key) orelse return null;
        return try decodeAccountStateBuf(value);
    }

    /// Insert or update an account at the given address.
    pub fn put(
        self: *Accounts,
        allocator: std.mem.Allocator,
        address: primitives.Address,
        account: *const primitives.AccountState.AccountState,
    ) !void {
        _ = allocator;
        const hashed_key = primitives.Hash.keccak256(&address.bytes);
        var buf: [110]u8 = undefined;
        const encoded = encodeAccountStateBuf(&buf, account);
        try self.account_trie.put(&hashed_key, encoded);
    }

    /// Remove an account at the given address.
    pub fn remove(self: *Accounts, address: primitives.Address) !void {
        const hashed_key = primitives.Hash.keccak256(&address.bytes);
        try self.account_trie.delete(&hashed_key);
    }

    /// Returns the Merkle root hash of the account trie, or null if empty.
    pub fn stateRoot(self: *const Accounts) ?[32]u8 {
        return self.account_trie.root_hash();
    }
};
fn encodeUintRlp(out: []u8, pos: usize, value: anytype) usize {
    if (value == 0) {
        out[pos] = 0x80;
        return pos + 1;
    }
    if (value < 0x80) {
        out[pos] = @intCast(value);
        return pos + 1;
    }
    const T = @TypeOf(value);
    const bit_len: usize = @bitSizeOf(T) - @as(usize, @clz(value));
    const byte_len: usize = (bit_len + 7) / 8;
    out[pos] = 0x80 + @as(u8, @intCast(byte_len));
    var i: usize = 0;
    while (i < byte_len) : (i += 1) {
        const shift: std.math.Log2Int(T) = @intCast((byte_len - 1 - i) * 8);
        out[pos + 1 + i] = @truncate(value >> shift);
    }
    return pos + 1 + byte_len;
}

fn uintRlpLen(value: anytype) usize {
    if (value == 0 or value < 0x80) return 1;
    const bit_len: usize = @bitSizeOf(@TypeOf(value)) - @as(usize, @clz(value));
    return 1 + (bit_len + 7) / 8;
}

fn encodeAccountStateBuf(out: *[110]u8, account: *const primitives.AccountState.AccountState) []const u8 {
    const payload_len: usize = uintRlpLen(account.nonce) + uintRlpLen(account.balance) + 33 + 33;
    // payload_len is always in [68, 108], so RLP list header is always 2 bytes: [0xf8, payload_len].
    out[0] = 0xf8;
    out[1] = @intCast(payload_len);
    var pos: usize = 2;
    pos = encodeUintRlp(out, pos, account.nonce);
    pos = encodeUintRlp(out, pos, account.balance);
    out[pos] = 0xa0;
    @memcpy(out[pos + 1 .. pos + 33], &account.storage_root);
    pos += 33;
    out[pos] = 0xa0;
    @memcpy(out[pos + 1 .. pos + 33], &account.code_hash);
    pos += 33;
    return out[0..pos];
}

fn decodeUintRlp(comptime T: type, data: []const u8, pos: *usize) error{InvalidAccountState}!T {
    if (pos.* >= data.len) return error.InvalidAccountState;
    const b = data[pos.*];
    if (b == 0x80) {
        pos.* += 1;
        return 0;
    }
    if (b == 0x00) return error.InvalidAccountState;
    if (b < 0x80) {
        pos.* += 1;
        return b;
    }
    if (b > 0x80 + @sizeOf(T)) return error.InvalidAccountState;
    const byte_len: usize = b - 0x80;
    pos.* += 1;
    if (pos.* + byte_len > data.len) return error.InvalidAccountState;
    if (data[pos.*] == 0) return error.InvalidAccountState;
    if (byte_len == 1 and data[pos.*] < 0x80) return error.InvalidAccountState;
    var value: T = 0;
    for (data[pos.* .. pos.* + byte_len]) |byte| {
        value = (value << 8) | byte;
    }
    pos.* += byte_len;
    return value;
}

fn decodeHash32Rlp(data: []const u8, pos: *usize) error{InvalidAccountState}![32]u8 {
    if (pos.* + 33 > data.len or data[pos.*] != 0xa0) return error.InvalidAccountState;
    pos.* += 1;
    var out: [32]u8 = undefined;
    @memcpy(&out, data[pos.* .. pos.* + 32]);
    pos.* += 32;
    return out;
}

/// Zero-allocation RLP decoder for canonical Ethereum account state
/// `[nonce, balance, storage_root, code_hash]`.
pub fn decodeAccountStateBuf(data: []const u8) error{InvalidAccountState}!primitives.AccountState.AccountState {
    if (data.len < 2) return error.InvalidAccountState;
    var pos: usize = 0;
    var payload_len: usize = 0;
    if (data[0] >= 0xc0 and data[0] <= 0xf7) {
        payload_len = data[0] - 0xc0;
        pos = 1;
    } else if (data[0] >= 0xf8) {
        const len_len: usize = data[0] - 0xf7;
        if (1 + len_len > data.len or len_len > @sizeOf(usize)) return error.InvalidAccountState;
        if (data[1] == 0) return error.InvalidAccountState;
        for (data[1 .. 1 + len_len]) |byte| {
            payload_len = (payload_len << 8) | byte;
        }
        if (payload_len < 56) return error.InvalidAccountState;
        pos = 1 + len_len;
    } else {
        return error.InvalidAccountState;
    }
    const total_len = std.math.add(usize, pos, payload_len) catch return error.InvalidAccountState;
    if (total_len != data.len) return error.InvalidAccountState;

    const nonce = try decodeUintRlp(u64, data, &pos);
    const balance = try decodeUintRlp(u256, data, &pos);
    const storage_root = try decodeHash32Rlp(data, &pos);
    const code_hash = try decodeHash32Rlp(data, &pos);
    if (pos != data.len) return error.InvalidAccountState;

    return .{
        .nonce = nonce,
        .balance = balance,
        .storage_root = storage_root,
        .code_hash = code_hash,
    };
}

test "Accounts put, get, update, remove, and deterministic stateRoot" {
    const allocator = std.testing.allocator;
    var accounts = Accounts.init(allocator);
    defer accounts.deinit();

    const addr = primitives.Address.fromU256(0x1234);
    try std.testing.expectEqual(@as(?[32]u8, null), accounts.stateRoot());
    try std.testing.expectEqual(
        @as(?primitives.AccountState.AccountState, null),
        try accounts.get(allocator, addr),
    );

    const initial = primitives.AccountState.AccountState.from(.{
        .nonce = 7,
        .balance = 42_000,
    });
    try accounts.put(allocator, addr, &initial);
    const loaded = (try accounts.get(allocator, addr)) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u64, 7), loaded.nonce);
    try std.testing.expectEqual(@as(u256, 42_000), loaded.balance);
    const root_after_insert = accounts.stateRoot() orelse return error.TestUnexpectedResult;

    const updated = primitives.AccountState.AccountState.from(.{
        .nonce = 8,
        .balance = 99_000,
    });
    try accounts.put(allocator, addr, &updated);
    const root_after_update = accounts.stateRoot() orelse return error.TestUnexpectedResult;
    try std.testing.expect(!std.mem.eql(u8, &root_after_insert, &root_after_update));

    try accounts.remove(addr);
    try std.testing.expectEqual(
        @as(?primitives.AccountState.AccountState, null),
        try accounts.get(allocator, addr),
    );
}
