//! Node identity helpers for the P2P service: `--bootnodes` parsing and the
//! persistent `<datadir>/nodekey`.
const std = @import("std");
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
    const dir_path = datadir orelse return enode.NodeKey.generate(std.crypto.random);
    var dir = try std.fs.cwd().makeOpenPath(dir_path, .{});
    defer dir.close();
    if (dir.readFileAlloc(allocator, nodekey_file_name, 256)) |text| {
        defer allocator.free(text);
        return enode.NodeKey.fromPrivateKey(try enode.parseNodeKeyHex(text));
    } else |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    }
    const key = try enode.NodeKey.generate(std.crypto.random);
    const hex = enode.formatNodeKeyHex(key.private_key);
    const file = try dir.createFile(nodekey_file_name, .{ .truncate = true, .mode = 0o600 });
    defer file.close();
    try file.writeAll(&hex);
    try file.sync();
    return key;
}
