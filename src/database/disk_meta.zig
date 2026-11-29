//! `meta.json`: chain identity and committed head for a `--datadir`.
//!
//! Written via temp file + fsync + rename so readers only ever observe a
//! complete manifest. `seq` names the newest WAL batch that is durable in both
//! `state.wal` and `chain.wal`.
const std = @import("std");

pub const file_name = "meta.json";
pub const tmp_name = "meta.json.tmp";
pub const format_version: u32 = 1;

pub const Meta = struct {
    chain_id: u64,
    genesis_hash: [32]u8,
    seq: u64 = 0,
    head_number: u64,
    head_hash: [32]u8,
    head_timestamp: u64,
    base_fee: u256,
    blob_base_fee: u256,

    /// Equality ignoring `seq`.
    pub fn eql(a: Meta, b: Meta) bool {
        return a.chain_id == b.chain_id and
            std.mem.eql(u8, &a.genesis_hash, &b.genesis_hash) and
            a.head_number == b.head_number and
            std.mem.eql(u8, &a.head_hash, &b.head_hash) and
            a.head_timestamp == b.head_timestamp and
            a.base_fee == b.base_fee and
            a.blob_base_fee == b.blob_base_fee;
    }
};

const MetaJson = struct {
    version: u32,
    chain_id: u64,
    genesis_hash: []const u8,
    seq: u64,
    head_block_number: u64,
    head_block_hash: []const u8,
    head_block_timestamp: u64,
    base_fee: []const u8,
    blob_base_fee: []const u8,
};

pub fn encode(allocator: std.mem.Allocator, meta: Meta) ![]u8 {
    const genesis_hex = std.fmt.bytesToHex(meta.genesis_hash, .lower);
    const head_hex = std.fmt.bytesToHex(meta.head_hash, .lower);
    return std.fmt.allocPrint(allocator,
        \\{{"version":{d},"chain_id":{d},"genesis_hash":"0x{s}","seq":{d},"head_block_number":{d},
    ++
        \\"head_block_hash":"0x{s}","head_block_timestamp":{d},"base_fee":"{d}","blob_base_fee":"{d}"}}
    ++ "\n", .{
        format_version, meta.chain_id,       &genesis_hex,  meta.seq,           meta.head_number,
        &head_hex,      meta.head_timestamp, meta.base_fee, meta.blob_base_fee,
    });
}

pub fn decode(allocator: std.mem.Allocator, bytes: []const u8) !Meta {
    const parsed = std.json.parseFromSlice(MetaJson, allocator, bytes, .{}) catch return error.CorruptMeta;
    defer parsed.deinit();
    const v = parsed.value;
    if (v.version != format_version) return error.UnsupportedDataDirVersion;
    return .{
        .chain_id = v.chain_id,
        .genesis_hash = try parseHash(v.genesis_hash),
        .seq = v.seq,
        .head_number = v.head_block_number,
        .head_hash = try parseHash(v.head_block_hash),
        .head_timestamp = v.head_block_timestamp,
        .base_fee = std.fmt.parseInt(u256, v.base_fee, 10) catch return error.CorruptMeta,
        .blob_base_fee = std.fmt.parseInt(u256, v.blob_base_fee, 10) catch return error.CorruptMeta,
    };
}

fn parseHash(text: []const u8) ![32]u8 {
    if (text.len != 66 or !std.mem.startsWith(u8, text, "0x")) return error.CorruptMeta;
    var out: [32]u8 = undefined;
    _ = std.fmt.hexToBytes(&out, text[2..]) catch return error.CorruptMeta;
    return out;
}

/// Returns null when no manifest exists (a fresh datadir).
pub fn read(allocator: std.mem.Allocator, dir: std.fs.Dir) !?Meta {
    const bytes = dir.readFileAlloc(allocator, file_name, 64 * 1024) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    defer allocator.free(bytes);
    return try decode(allocator, bytes);
}

pub fn writeAtomic(allocator: std.mem.Allocator, dir: std.fs.Dir, meta: Meta) !void {
    const bytes = try encode(allocator, meta);
    defer allocator.free(bytes);
    {
        const tmp = try dir.createFile(tmp_name, .{ .truncate = true });
        defer tmp.close();
        try tmp.writeAll(bytes);
        try tmp.sync();
    }
    try dir.rename(tmp_name, file_name);
}

test "disk meta json roundtrip" {
    const allocator = std.testing.allocator;
    const meta = Meta{
        .chain_id = 31337,
        .genesis_hash = [_]u8{0xab} ** 32,
        .seq = 4,
        .head_number = 5,
        .head_hash = [_]u8{0xcd} ** 32,
        .head_timestamp = 1_700_000_000,
        .base_fee = 875_000_000,
        .blob_base_fee = 1,
    };
    const bytes = try encode(allocator, meta);
    defer allocator.free(bytes);
    const decoded = try decode(allocator, bytes);
    try std.testing.expect(meta.eql(decoded));
    try std.testing.expectEqual(@as(u64, 4), decoded.seq);
    try std.testing.expectError(error.CorruptMeta, decode(allocator, "{not json"));
}
