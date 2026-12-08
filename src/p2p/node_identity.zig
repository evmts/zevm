//! Node identity helpers for the P2P service: `--bootnodes` parsing and the
//! persistent `<datadir>/nodekey`.
const std = @import("std");
const native_io = @import("../platform/native/io.zig");
const entropy = @import("entropy.zig");
const enode = @import("enode.zig");

pub const nodekey_file_name = "nodekey";

/// Parses a comma-separated `--bootnodes` list into caller-owned enodes.
pub fn parseBootnodes(allocator: std.mem.Allocator, text: []const u8) ![]enode.Enode {
    var list = std.ArrayListUnmanaged(enode.Enode).empty;
    errdefer list.deinit(allocator);
    var it = std.mem.tokenizeScalar(u8, text, ',');
    while (it.next()) |item| {
        try list.append(allocator, try enode.Enode.parse(std.mem.trim(u8, item, " \t")));
    }
    return list.toOwnedSlice(allocator);
}

/// Loads `<datadir>/nodekey` (64 hex chars), creating it on first start.
/// Without a datadir the identity is ephemeral.
pub fn loadOrCreateNodeKey(allocator: std.mem.Allocator, datadir: ?[]const u8) !enode.NodeKey {
    const dir_path = datadir orelse return entropy.generateNodeKey();
    const io = native_io.handle();
    const dir = try std.Io.Dir.cwd().createDirPathOpen(io, dir_path, .{});
    defer dir.close(io);
    if (dir.readFileAlloc(io, nodekey_file_name, allocator, .limited(256 + 1))) |text| {
        defer allocator.free(text);
        return enode.NodeKey.fromPrivateKey(try enode.parseNodeKeyHex(text));
    } else |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    }
    const key = try entropy.generateNodeKey();
    const hex = enode.formatNodeKeyHex(key.private_key);
    const file = try dir.createFile(io, nodekey_file_name, .{ .truncate = true, .permissions = .fromMode(0o600) });
    defer file.close(io);
    try file.writeStreamingAll(io, &hex);
    try file.sync(io);
    return key;
}

test "parseBootnodes handles empty, whitespace-trimmed lists, and rejects malformed enodes" {
    const empty = try parseBootnodes(std.testing.allocator, "");
    defer std.testing.allocator.free(empty);
    try std.testing.expectEqual(@as(usize, 0), empty.len);

    const k1 = try enode.NodeKey.fromPrivateKey(@as([32]u8, @splat(0x11)));
    const k2 = try enode.NodeKey.fromPrivateKey(@as([32]u8, @splat(0x22)));
    const e1 = enode.Enode{
        .pubkey = k1.public_key,
        .ip = .{ 127, 0, 0, 1 },
        .tcp_port = 30303,
        .udp_port = 30303,
    };
    const e2 = enode.Enode{
        .pubkey = k2.public_key,
        .ip = .{ 10, 0, 0, 2 },
        .tcp_port = 30304,
        .udp_port = 30305,
    };
    const s1 = try e1.format(std.testing.allocator);
    defer std.testing.allocator.free(s1);
    const s2 = try e2.format(std.testing.allocator);
    defer std.testing.allocator.free(s2);
    const list_text = try std.fmt.allocPrint(std.testing.allocator, " {s} , \t{s} ", .{ s1, s2 });
    defer std.testing.allocator.free(list_text);

    const parsed = try parseBootnodes(std.testing.allocator, list_text);
    defer std.testing.allocator.free(parsed);
    try std.testing.expectEqual(@as(usize, 2), parsed.len);
    try std.testing.expectEqualSlices(u8, &k1.public_key, &parsed[0].pubkey);
    try std.testing.expectEqual(@as(u16, 30303), parsed[0].tcp_port);
    try std.testing.expectEqualSlices(u8, &k2.public_key, &parsed[1].pubkey);
    try std.testing.expectEqual(@as(u16, 30304), parsed[1].tcp_port);
    try std.testing.expectEqual(@as(u16, 30305), parsed[1].udp_port);

    try std.testing.expectError(error.InvalidScheme, parseBootnodes(std.testing.allocator, "not-an-enode"));
}

test "loadOrCreateNodeKey persists key across restarts in datadir and generates ephemeral when null" {
    const eph = try loadOrCreateNodeKey(std.testing.allocator, null);
    try std.testing.expect(!std.mem.allEqual(u8, &eph.private_key, 0));

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir_path = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(dir_path);

    const created = try loadOrCreateNodeKey(std.testing.allocator, dir_path);
    const reloaded = try loadOrCreateNodeKey(std.testing.allocator, dir_path);
    try std.testing.expectEqualSlices(u8, &created.private_key, &reloaded.private_key);
    try std.testing.expectEqualSlices(u8, &created.public_key, &reloaded.public_key);
}
