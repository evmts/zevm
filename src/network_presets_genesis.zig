//! Embedded genesis allocations for the trusted-mode network presets, and
//! their materialization as a Geth-format genesis JSON file.
//!
//! Only the native CLI (`src/main.zig`) and tests reference this file. Nothing
//! reachable from `src/browser.zig` imports it, so the wasm reactor does not
//! link the allocation blobs.
//!
//! The blobs are produced by `tools/gen_network_genesis.mjs` from go-ethereum
//! `core/genesis_alloc.go`. Each blob is one canonical RLP list of accounts
//! sorted by address; an account is a list of five byte strings:
//!
//!   address[20], balance (big-endian, minimal), nonce (big-endian, minimal),
//!   code, slots (slot_count * 64 bytes: key[32] then value[32], sorted by key).
const std = @import("std");
const native_io = @import("platform/native/io.zig");
const builtin = @import("builtin");
const cli = @import("cli.zig");
const log = @import("log.zig");
const network_presets = @import("network_presets.zig");

pub const Error = error{
    InvalidAllocBlob,
    UnsafeGenesisDir,
};

const SLOT_BYTES: usize = 64;
const HEX_DIGITS = "0123456789abcdef";

/// The embedded allocation of `network`. Only preset networks have one.
pub fn allocBlob(preset: *const network_presets.Preset) []const u8 {
    return switch (preset.network) {
        .mainnet => @embedFile("network_presets/mainnet.alloc.rlp"),
        .sepolia => @embedFile("network_presets/sepolia.alloc.rlp"),
        .hoodi => @embedFile("network_presets/hoodi.alloc.rlp"),
        // `network_presets.get` returns no preset for Holesky.
        .holesky => "",
    };
}

pub const Account = struct {
    address: *const [20]u8,
    /// Big-endian, no leading zero byte; empty means zero.
    balance: []const u8,
    nonce: u64,
    code: []const u8,
    /// `SLOT_BYTES` per slot: 32-byte key then 32-byte value.
    slots: []const u8,

    pub fn slotCount(self: Account) usize {
        return self.slots.len / SLOT_BYTES;
    }
};

const RlpItem = struct {
    is_list: bool,
    payload: []const u8,
};

/// Decodes the RLP item at `offset.*` and advances `offset` past it.
fn rlpTake(data: []const u8, offset: *usize) Error!RlpItem {
    if (offset.* >= data.len) return error.InvalidAllocBlob;
    const prefix = data[offset.*];
    if (prefix < 0x80) {
        const payload = data[offset.*..][0..1];
        offset.* += 1;
        return .{ .is_list = false, .payload = payload };
    }
    const is_list = prefix >= 0xc0;
    const short: usize = prefix - @as(u8, if (is_list) 0xc0 else 0x80);
    var start: usize = offset.* + 1;
    var len: usize = short;
    if (short > 55) {
        const len_bytes = short - 55;
        if (len_bytes > 4 or len_bytes > data.len - start) return error.InvalidAllocBlob;
        len = 0;
        for (data[start..][0..len_bytes]) |byte| len = (len << 8) | byte;
        // Canonical RLP uses the long form only above 55 bytes.
        if (len <= 55) return error.InvalidAllocBlob;
        start += len_bytes;
    }
    if (len > data.len - start) return error.InvalidAllocBlob;
    offset.* = start + len;
    std.debug.assert(offset.* <= data.len);
    return .{ .is_list = is_list, .payload = data[start..][0..len] };
}

fn rlpTakeString(data: []const u8, offset: *usize) Error![]const u8 {
    const item = try rlpTake(data, offset);
    if (item.is_list) return error.InvalidAllocBlob;
    return item.payload;
}

/// Big-endian integer without a leading zero byte, at most `max_len` bytes.
fn isMinimalInteger(bytes: []const u8, max_len: usize) bool {
    return bytes.len <= max_len and (bytes.len == 0 or bytes[0] != 0);
}

/// Walks the accounts of an allocation blob without allocating.
pub const AccountIterator = struct {
    /// Payload of the outer RLP list: the concatenated account items.
    accounts: []const u8,
    offset: usize,

    pub fn init(blob: []const u8) Error!AccountIterator {
        var offset: usize = 0;
        const outer = try rlpTake(blob, &offset);
        if (!outer.is_list or offset != blob.len) return error.InvalidAllocBlob;
        return .{ .accounts = outer.payload, .offset = 0 };
    }

    /// Returns the next account, or null after the last one.
    pub fn next(self: *AccountIterator) Error!?Account {
        if (self.offset == self.accounts.len) return null;
        const entry = try rlpTake(self.accounts, &self.offset);
        if (!entry.is_list) return error.InvalidAllocBlob;
        var cursor: usize = 0;
        const address = try rlpTakeString(entry.payload, &cursor);
        const balance = try rlpTakeString(entry.payload, &cursor);
        const nonce_bytes = try rlpTakeString(entry.payload, &cursor);
        const code = try rlpTakeString(entry.payload, &cursor);
        const slots = try rlpTakeString(entry.payload, &cursor);
        if (cursor != entry.payload.len or address.len != 20) return error.InvalidAllocBlob;
        if (!isMinimalInteger(balance, 32) or !isMinimalInteger(nonce_bytes, 8)) return error.InvalidAllocBlob;
        if (slots.len % SLOT_BYTES != 0) return error.InvalidAllocBlob;
        var nonce: u64 = 0;
        for (nonce_bytes) |byte| nonce = (nonce << 8) | byte;
        std.debug.assert(self.offset <= self.accounts.len);
        return .{ .address = address[0..20], .balance = balance, .nonce = nonce, .code = code, .slots = slots };
    }
};

fn appendHex(out: *std.ArrayList(u8), allocator: std.mem.Allocator, bytes: []const u8) !void {
    try out.ensureUnusedCapacity(allocator, bytes.len * 2);
    for (bytes) |byte| {
        out.appendAssumeCapacity(HEX_DIGITS[byte >> 4]);
        out.appendAssumeCapacity(HEX_DIGITS[byte & 0x0f]);
    }
}

/// Appends `"<key>":"0x<hex>"` with a leading comma.
fn appendHexField(
    out: *std.ArrayList(u8),
    allocator: std.mem.Allocator,
    comptime key: []const u8,
    bytes: []const u8,
) !void {
    try out.appendSlice(allocator, ",\"" ++ key ++ "\":\"0x");
    try appendHex(out, allocator, bytes);
    try out.append(allocator, '"');
}

fn appendAccount(out: *std.ArrayList(u8), allocator: std.mem.Allocator, account: Account) !void {
    try out.appendSlice(allocator, "\"0x");
    try appendHex(out, allocator, account.address);
    try out.appendSlice(allocator, "\":{\"balance\":\"0x");
    if (account.balance.len == 0) try out.append(allocator, '0');
    try appendHex(out, allocator, account.balance);
    try out.append(allocator, '"');
    if (account.nonce != 0) try out.print(allocator, ",\"nonce\":\"0x{x}\"", .{account.nonce});
    if (account.code.len > 0) try appendHexField(out, allocator, "code", account.code);
    if (account.slots.len > 0) {
        try out.appendSlice(allocator, ",\"storage\":{");
        var offset: usize = 0;
        while (offset < account.slots.len) : (offset += SLOT_BYTES) {
            if (offset > 0) try out.append(allocator, ',');
            try out.appendSlice(allocator, "\"0x");
            try appendHex(out, allocator, account.slots[offset..][0..32]);
            try out.appendSlice(allocator, "\":\"0x");
            try appendHex(out, allocator, account.slots[offset + 32 ..][0..32]);
            try out.append(allocator, '"');
        }
        try out.append(allocator, '}');
    }
    try out.append(allocator, '}');
}

/// Renders the preset as a Geth-format genesis JSON document that
/// `genesis_alloc.loadGenesisFile` accepts. Caller owns the result.
pub fn genesisJson(allocator: std.mem.Allocator, preset: *const network_presets.Preset) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    const header = preset.genesis;
    try out.print(allocator, "{{\"config\":{{\"chainId\":{d}", .{preset.chain_id});
    if (preset.chain_config.deposit_contract_address) |deposit| {
        try appendHexField(&out, allocator, "depositContractAddress", &deposit.bytes);
    }
    try out.print(allocator, "}},\"nonce\":\"0x{x}\",\"timestamp\":\"0x{x}\"", .{ header.nonce, header.timestamp });
    try appendHexField(&out, allocator, "extraData", header.extra_data);
    try out.print(allocator, ",\"gasLimit\":\"0x{x}\"", .{header.gas_limit});
    try out.print(allocator, ",\"difficulty\":\"0x{x}\"", .{header.difficulty});
    if (header.base_fee_per_gas) |base_fee| try out.print(allocator, ",\"baseFeePerGas\":\"0x{x}\"", .{base_fee});
    try out.appendSlice(allocator, ",\"alloc\":{");

    var accounts = try AccountIterator.init(allocBlob(preset));
    var written: u32 = 0;
    while (try accounts.next()) |account| : (written += 1) {
        if (written > 0) try out.append(allocator, ',');
        try appendAccount(&out, allocator, account);
    }
    std.debug.assert(written > 0);
    try out.appendSlice(allocator, "}}\n");
    return out.toOwnedSlice(allocator);
}

/// `genesis-<network>.json`, the file `materialize` writes.
pub fn genesisFileName(buffer: *[32]u8, preset: *const network_presets.Preset) []const u8 {
    return std.fmt.bufPrint(buffer, "genesis-{s}.json", .{preset.name()}) catch buffer[0..0];
}

/// Writes the preset genesis JSON to `<datadir>/genesis-<network>.json`, or
/// to a per-user temp directory when `datadir` is null, and returns its path
/// (caller owns). The write is atomic (temp file, fsync, rename) and repeats
/// on every start, so a stale or edited file never survives a restart.
pub fn materialize(
    allocator: std.mem.Allocator,
    preset: *const network_presets.Preset,
    datadir: ?[]const u8,
) ![]u8 {
    const json = try genesisJson(allocator, preset);
    defer allocator.free(json);

    const dir_path = if (datadir) |path| try allocator.dupe(u8, path) else try userTempDirPath(allocator);
    defer allocator.free(dir_path);
    // Open with `.iterate = true` so Linux does not use `O_PATH`, which rejects `fchmod`.
    var dir = try std.Io.Dir.cwd().createDirPathOpen(native_io.handle(), dir_path, .{ .open_options = .{ .iterate = true } });
    defer dir.close(native_io.handle());
    // A shared temp root is world-writable: refuse a directory another user
    // owns or can write, since the runtime re-reads the file after startup.
    if (datadir == null) try requirePrivateDir(dir);

    var name_buffer: [32]u8 = undefined;
    const file_name = genesisFileName(&name_buffer, preset);
    std.debug.assert(file_name.len > 0);
    try writeAtomic(dir, file_name, json);
    return std.fs.path.join(allocator, &.{ dir_path, file_name });
}

/// `$TMPDIR/zevm-<uid>` (`%TEMP%\zevm` on Windows). Caller owns the result.
pub fn userTempDirPath(allocator: std.mem.Allocator) ![]u8 {
    const is_windows = comptime builtin.os.tag == .windows;
    const root = native_io.getenv(if (is_windows) "TEMP" else "TMPDIR") orelse if (is_windows) "." else "/tmp";
    var leaf_buffer: [32]u8 = undefined;
    const leaf = if (is_windows)
        "zevm"
    else
        std.fmt.bufPrint(&leaf_buffer, "zevm-{d}", .{std.c.getuid()}) catch return error.UnsafeGenesisDir;
    return std.fs.path.join(allocator, &.{ root, leaf });
}

fn requirePrivateDir(dir: std.Io.Dir) !void {
    if (comptime builtin.os.tag == .windows) return;
    const mode = if (comptime builtin.os.tag == .linux) blk: {
        var stat: std.os.linux.Statx = undefined;
        const requested: std.os.linux.STATX = .{ .UID = true, .MODE = true };
        const result = std.os.linux.statx(dir.handle, "", std.os.linux.AT.EMPTY_PATH, requested, &stat);
        if (std.os.linux.errno(result) != .SUCCESS or !stat.mask.UID or !stat.mask.MODE) return error.UnsafeGenesisDir;
        if (stat.uid != std.c.getuid()) return error.UnsafeGenesisDir;
        break :blk stat.mode;
    } else blk: {
        var stat: std.c.Stat = undefined;
        if (std.c.fstat(dir.handle, &stat) != 0 or stat.uid != std.c.getuid()) return error.UnsafeGenesisDir;
        break :blk stat.mode;
    };
    if (mode & 0o077 != 0) try dir.setPermissions(native_io.handle(), .fromMode(0o700));
}

fn writeAtomic(dir: std.Io.Dir, file_name: []const u8, bytes: []const u8) !void {
    var tmp_buffer: [64]u8 = undefined;
    var nonce: u64 = undefined;
    try native_io.handle().randomSecure(std.mem.asBytes(&nonce));
    const tmp_name = try std.fmt.bufPrint(&tmp_buffer, "{s}.tmp-{x}", .{ file_name, nonce });
    const file = try dir.createFile(native_io.handle(), tmp_name, .{ .exclusive = true });
    errdefer dir.deleteFile(native_io.handle(), tmp_name) catch |cleanup_err| {
        log.warn(.startup, "preset_genesis_cleanup_failed file={s} error={s}", .{ tmp_name, @errorName(cleanup_err) });
    };
    {
        defer file.close(native_io.handle());
        try file.writeStreamingAll(native_io.handle(), bytes);
        try file.sync(native_io.handle());
    }
    try dir.rename(tmp_name, dir, file_name, native_io.handle());
}

test {
    _ = @import("network_presets_genesis_test.zig");
}
