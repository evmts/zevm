const std = @import("std");
const primitives = @import("primitives");

/// Identity hash context for already-uniform Keccak-256 `[32]u8` code hashes.
/// Avoids running Wyhash over 32 random bytes on every lookup/insertion.
const CodeHashContext = struct {
    pub fn hash(_: @This(), key: primitives.Hash.Hash) u64 {
        return std.mem.readInt(u64, key[0..8], .little);
    }

    pub fn eql(_: @This(), a: primitives.Hash.Hash, b: primitives.Hash.Hash) bool {
        return std.mem.eql(u8, &a, &b);
    }
};

/// Contract bytecode storage keyed by code hash.
///
/// Maps keccak256(bytecode) -> bytecode, allowing contract code to be
/// shared across accounts that reference the same code hash.
pub const Contracts = struct {
    code: std.HashMapUnmanaged(primitives.Hash.Hash, []const u8, CodeHashContext, std.hash_map.default_max_load_percentage) = .empty,

    pub fn init() Contracts {
        return .{};
    }

    pub fn deinit(self: *Contracts, allocator: std.mem.Allocator) void {
        var it = self.code.valueIterator();
        while (it.next()) |v| {
            allocator.free(v.*);
        }
        self.code.deinit(allocator);
    }

    /// Retrieve contract bytecode by its code hash.
    pub fn get(self: *const Contracts, code_hash: primitives.Hash.Hash) ?[]const u8 {
        return self.code.get(code_hash);
    }

    /// Store contract bytecode keyed by its code hash.
    ///
    /// Probes the map before duplicating: content-addressed duplicates with
    /// identical bytes skip allocation entirely. When replacing existing bytes
    /// under the same key, allocates the replacement before freeing the old
    /// slice so OOM never leaves a dangling entry.
    pub fn put(
        self: *Contracts,
        allocator: std.mem.Allocator,
        code_hash: primitives.Hash.Hash,
        bytecode: []const u8,
    ) !void {
        const result = try self.code.getOrPut(allocator, code_hash);
        if (result.found_existing) {
            if (std.mem.eql(u8, result.value_ptr.*, bytecode)) return;
            const owned = try allocator.dupe(u8, bytecode);
            allocator.free(result.value_ptr.*);
            result.value_ptr.* = owned;
            return;
        }
        errdefer _ = self.code.remove(code_hash);
        result.value_ptr.* = try allocator.dupe(u8, bytecode);
    }

    /// Remove contract bytecode by its code hash.
    pub fn remove(self: *Contracts, allocator: std.mem.Allocator, code_hash: primitives.Hash.Hash) void {
        if (self.code.fetchRemove(code_hash)) |entry| {
            allocator.free(entry.value);
        }
    }
};

test "Contracts put, overwrite without leaks, get, and remove" {
    const allocator = std.testing.allocator;
    var contracts = Contracts.init();
    defer contracts.deinit(allocator);

    var code_hash: primitives.Hash.Hash = @as([32]u8, @splat(0xab));
    try std.testing.expectEqual(@as(?[]const u8, null), contracts.get(code_hash));

    try contracts.put(allocator, code_hash, &[_]u8{ 0x60, 0x00, 0x60, 0x00, 0xf3 });
    try std.testing.expectEqualSlices(
        u8,
        &[_]u8{ 0x60, 0x00, 0x60, 0x00, 0xf3 },
        contracts.get(code_hash).?,
    );

    // Overwriting an existing code hash frees the previous owned copy cleanly.
    try contracts.put(allocator, code_hash, &[_]u8{ 0x60, 0x2a, 0x60, 0x00, 0x52 });
    try std.testing.expectEqualSlices(
        u8,
        &[_]u8{ 0x60, 0x2a, 0x60, 0x00, 0x52 },
        contracts.get(code_hash).?,
    );

    contracts.remove(allocator, code_hash);
    try std.testing.expectEqual(@as(?[]const u8, null), contracts.get(code_hash));
    // Removing a missing key is a safe no-op.
    code_hash[0] = 0xcd;
    contracts.remove(allocator, code_hash);
}
