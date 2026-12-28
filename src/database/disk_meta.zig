//! Head metadata of a `--datadir` and the layout marker `meta.json`.
//!
//! `version` names the datadir layout:
//!
//! - `1`: the WAL-plus-snapshot layout. `meta.json` is the authoritative
//!   manifest and `seq` names the newest batch durable in both WALs.
//! - `2`: the key-value layout under `<datadir>/kv/`. The authoritative
//!   metadata is the `m` key of that store. `meta.json` is only a marker
//!   written once so that a version-1 binary refuses the directory with
//!   `UnsupportedDataDirVersion` instead of starting a new chain in it.
//!
//! Files are written via temp file + sync + rename, so readers only ever
//! observe a complete manifest.
const std = @import("std");
const native_io = @import("../platform/native/io.zig");
const durable = @import("kv/durable.zig");

pub const file_name = "meta.json";
pub const tmp_name = "meta.json.tmp";
/// The WAL-plus-snapshot layout.
pub const format_version: u32 = 1;
/// The key-value layout.
pub const kv_format_version: u32 = 2;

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
    return encodeVersion(allocator, meta, format_version);
}

pub fn encodeVersion(allocator: std.mem.Allocator, meta: Meta, version: u32) ![]u8 {
    const genesis_hex = std.fmt.bytesToHex(meta.genesis_hash, .lower);
    const head_hex = std.fmt.bytesToHex(meta.head_hash, .lower);
    return std.fmt.allocPrint(allocator,
        \\{{"version":{d},"chain_id":{d},"genesis_hash":"0x{s}","seq":{d},"head_block_number":{d},
    ++
        \\"head_block_hash":"0x{s}","head_block_timestamp":{d},"base_fee":"{d}","blob_base_fee":"{d}"}}
    ++ "\n", .{
        version,   meta.chain_id,       &genesis_hex,  meta.seq,           meta.head_number,
        &head_hex, meta.head_timestamp, meta.base_fee, meta.blob_base_fee,
    });
}

/// Decodes a version-1 manifest.
pub fn decode(allocator: std.mem.Allocator, bytes: []const u8) !Meta {
    return decodeVersion(allocator, bytes, format_version);
}

/// Decodes a manifest that must carry exactly `version`.
pub fn decodeVersion(allocator: std.mem.Allocator, bytes: []const u8, version: u32) !Meta {
    const parsed = std.json.parseFromSlice(MetaJson, allocator, bytes, .{}) catch return error.CorruptMeta;
    defer parsed.deinit();
    const v = parsed.value;
    if (v.version != version) return error.UnsupportedDataDirVersion;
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

const VersionJson = struct { version: u32 };

/// Layout version named by `<dir>/meta.json`, or null when the file is absent.
pub fn readVersion(allocator: std.mem.Allocator, dir: std.Io.Dir) !?u32 {
    const bytes = dir.readFileAlloc(native_io.handle(), file_name, allocator, .limited((64 * 1024) + 1)) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    defer allocator.free(bytes);
    const options = std.json.ParseOptions{ .ignore_unknown_fields = true };
    const parsed = std.json.parseFromSlice(VersionJson, allocator, bytes, options) catch return error.CorruptMeta;
    defer parsed.deinit();
    return parsed.value.version;
}

fn parseHash(text: []const u8) ![32]u8 {
    if (text.len != 66 or !std.mem.startsWith(u8, text, "0x")) return error.CorruptMeta;
    var out: [32]u8 = undefined;
    _ = std.fmt.hexToBytes(&out, text[2..]) catch return error.CorruptMeta;
    return out;
}

/// Returns null when no manifest exists (a fresh datadir).
pub fn read(allocator: std.mem.Allocator, dir: std.Io.Dir) !?Meta {
    const bytes = dir.readFileAlloc(native_io.handle(), file_name, allocator, .limited((64 * 1024) + 1)) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    defer allocator.free(bytes);
    return try decode(allocator, bytes);
}

/// Writes a version-1 manifest.
pub fn writeAtomic(allocator: std.mem.Allocator, dir: std.Io.Dir, meta: Meta) !void {
    return writeAtomicVersion(allocator, dir, meta, format_version);
}

pub fn writeAtomicVersion(allocator: std.mem.Allocator, dir: std.Io.Dir, meta: Meta, version: u32) !void {
    const bytes = try encodeVersion(allocator, meta, version);
    defer allocator.free(bytes);
    {
        const tmp = try dir.createFile(native_io.handle(), tmp_name, .{ .truncate = true });
        defer tmp.close(native_io.handle());
        try tmp.writeStreamingAll(native_io.handle(), bytes);
        try durable.syncFile(tmp, true);
    }
    try dir.rename(tmp_name, dir, file_name, native_io.handle());
    try durable.syncDir(dir);
}

test "disk meta json roundtrip" {
    const allocator = std.testing.allocator;
    const meta = Meta{
        .chain_id = 31337,
        .genesis_hash = @as([32]u8, @splat(0xab)),
        .seq = 4,
        .head_number = 5,
        .head_hash = @as([32]u8, @splat(0xcd)),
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

test "disk meta names its layout version and each decoder accepts only its own" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const meta = Meta{
        .chain_id = 1,
        .genesis_hash = @as([32]u8, @splat(0x01)),
        .head_number = 0,
        .head_hash = @as([32]u8, @splat(0x01)),
        .head_timestamp = 0,
        .base_fee = 1,
        .blob_base_fee = 1,
    };
    try std.testing.expectEqual(@as(?u32, null), try readVersion(allocator, tmp.dir));
    try writeAtomic(allocator, tmp.dir, meta);
    try std.testing.expectEqual(@as(?u32, 1), try readVersion(allocator, tmp.dir));
    try writeAtomicVersion(allocator, tmp.dir, meta, kv_format_version);
    try std.testing.expectEqual(@as(?u32, 2), try readVersion(allocator, tmp.dir));

    const marker = try tmp.dir.readFileAlloc(native_io.handle(), file_name, allocator, .limited(4096 + 1));
    defer allocator.free(marker);
    // What a version-1 binary does with a key-value datadir: refuse it.
    try std.testing.expectError(error.UnsupportedDataDirVersion, decode(allocator, marker));
    try std.testing.expect(meta.eql(try decodeVersion(allocator, marker, kv_format_version)));

    try tmp.dir.writeFile(native_io.handle(), .{ .sub_path = file_name, .data = "{\"version\":7,\"future\":true}" });
    try std.testing.expectEqual(@as(?u32, 7), try readVersion(allocator, tmp.dir));
    try tmp.dir.writeFile(native_io.handle(), .{ .sub_path = file_name, .data = "not json" });
    try std.testing.expectError(error.CorruptMeta, readVersion(allocator, tmp.dir));
}
