//! Platform-agnostic persistence interfaces for checkpoints and startup artifacts.
//!
//! Replaces direct `std.fs.cwd()` calls in core modules with injectable
//! `CheckpointStore` and `ArtifactStore` services so native hosts use atomic
//! POSIX filesystem I/O while browsers, Cloudflare Workers, and tests inject
//! IndexedDB/KV or in-memory stores.
const std = @import("std");

pub const CheckpointStore = struct {
    ptr: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        load: *const fn (ptr: *anyopaque, allocator: std.mem.Allocator, key: []const u8) anyerror!?[32]u8,
        save: *const fn (ptr: *anyopaque, allocator: std.mem.Allocator, key: []const u8, checkpoint: [32]u8) anyerror!void,
        exists: *const fn (ptr: *anyopaque, key: []const u8) bool,
    };

    pub fn load(self: CheckpointStore, allocator: std.mem.Allocator, key: []const u8) anyerror!?[32]u8 {
        return self.vtable.load(self.ptr, allocator, key);
    }

    pub fn save(self: CheckpointStore, allocator: std.mem.Allocator, key: []const u8, checkpoint: [32]u8) anyerror!void {
        return self.vtable.save(self.ptr, allocator, key, checkpoint);
    }

    pub fn exists(self: CheckpointStore, key: []const u8) bool {
        return self.vtable.exists(self.ptr, key);
    }
};

pub const ArtifactStore = struct {
    ptr: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        readBytes: *const fn (
            ptr: *anyopaque,
            allocator: std.mem.Allocator,
            path: []const u8,
            max_bytes: usize,
        ) anyerror![]u8,
    };

    pub fn readBytes(
        self: ArtifactStore,
        allocator: std.mem.Allocator,
        path: []const u8,
        max_bytes: usize,
    ) anyerror![]u8 {
        return self.vtable.readBytes(self.ptr, allocator, path, max_bytes);
    }
};

/// In-memory checkpoint store for WASM hosts and deterministic unit tests.
pub const MemoryCheckpointStore = struct {
    allocator: std.mem.Allocator,
    entries: std.StringHashMapUnmanaged([32]u8) = .empty,

    const vtable = CheckpointStore.VTable{
        .load = loadVTable,
        .save = saveVTable,
        .exists = existsVTable,
    };

    pub fn init(allocator: std.mem.Allocator) MemoryCheckpointStore {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *MemoryCheckpointStore) void {
        var it = self.entries.keyIterator();
        while (it.next()) |key| self.allocator.free(key.*);
        self.entries.deinit(self.allocator);
        self.* = undefined;
    }

    pub fn store(self: *MemoryCheckpointStore) CheckpointStore {
        return .{
            .ptr = @ptrCast(self),
            .vtable = &vtable,
        };
    }

    fn loadVTable(ptr: *anyopaque, _: std.mem.Allocator, key: []const u8) anyerror!?[32]u8 {
        const self: *const MemoryCheckpointStore = @ptrCast(@alignCast(ptr));
        return self.entries.get(key);
    }

    fn saveVTable(ptr: *anyopaque, _: std.mem.Allocator, key: []const u8, checkpoint: [32]u8) anyerror!void {
        const self: *MemoryCheckpointStore = @ptrCast(@alignCast(ptr));
        if (self.entries.getPtr(key)) |existing| {
            existing.* = checkpoint;
            return;
        }
        const owned_key = try self.allocator.dupe(u8, key);
        errdefer self.allocator.free(owned_key);
        try self.entries.put(self.allocator, owned_key, checkpoint);
    }

    fn existsVTable(ptr: *anyopaque, key: []const u8) bool {
        const self: *const MemoryCheckpointStore = @ptrCast(@alignCast(ptr));
        return self.entries.contains(key);
    }
};

/// In-memory artifact store for genesis/RLP/fixture byte loading without a filesystem.
pub const MemoryArtifactStore = struct {
    allocator: std.mem.Allocator,
    files: std.StringHashMapUnmanaged([]u8) = .empty,

    const vtable = ArtifactStore.VTable{
        .readBytes = readBytesVTable,
    };

    pub fn init(allocator: std.mem.Allocator) MemoryArtifactStore {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *MemoryArtifactStore) void {
        var it = self.files.iterator();
        while (it.next()) |entry| {
            self.allocator.free(entry.key_ptr.*);
            self.allocator.free(entry.value_ptr.*);
        }
        self.files.deinit(self.allocator);
        self.* = undefined;
    }

    pub fn put(self: *MemoryArtifactStore, path: []const u8, content: []const u8) !void {
        const owned_val = try self.allocator.dupe(u8, content);
        errdefer self.allocator.free(owned_val);
        if (self.files.getPtr(path)) |existing| {
            self.allocator.free(existing.*);
            existing.* = owned_val;
            return;
        }
        const owned_key = try self.allocator.dupe(u8, path);
        errdefer self.allocator.free(owned_key);
        try self.files.put(self.allocator, owned_key, owned_val);
    }

    pub fn store(self: *MemoryArtifactStore) ArtifactStore {
        return .{
            .ptr = @ptrCast(self),
            .vtable = &vtable,
        };
    }

    fn readBytesVTable(
        ptr: *anyopaque,
        allocator: std.mem.Allocator,
        path: []const u8,
        max_bytes: usize,
    ) anyerror![]u8 {
        const self: *const MemoryArtifactStore = @ptrCast(@alignCast(ptr));
        const bytes = self.files.get(path) orelse return error.FileNotFound;
        if (bytes.len > max_bytes) return error.FileTooBig;
        return allocator.dupe(u8, bytes);
    }
};

test "MemoryCheckpointStore persists and overwrites checkpoints without filesystem" {
    var mem = MemoryCheckpointStore.init(std.testing.allocator);
    defer mem.deinit();
    const s = mem.store();

    try std.testing.expect(!s.exists("mainnet"));
    try std.testing.expectEqual(@as(?[32]u8, null), try s.load(std.testing.allocator, "mainnet"));

    const cp1 = @as([32]u8, @splat(0xaa));
    const cp2 = @as([32]u8, @splat(0xbb));
    try s.save(std.testing.allocator, "mainnet", cp1);
    try std.testing.expect(s.exists("mainnet"));
    try std.testing.expectEqualSlices(u8, &cp1, &(try s.load(std.testing.allocator, "mainnet")).?);

    try s.save(std.testing.allocator, "mainnet", cp2);
    try std.testing.expectEqualSlices(u8, &cp2, &(try s.load(std.testing.allocator, "mainnet")).?);
}

test "MemoryArtifactStore reads bounded byte slices" {
    var mem = MemoryArtifactStore.init(std.testing.allocator);
    defer mem.deinit();
    try mem.put("genesis.json", "{\"chainId\":1}");
    const s = mem.store();

    const data = try s.readBytes(std.testing.allocator, "genesis.json", 64);
    defer std.testing.allocator.free(data);
    try std.testing.expectEqualStrings("{\"chainId\":1}", data);
    try std.testing.expectError(error.FileTooBig, s.readBytes(std.testing.allocator, "genesis.json", 4));
    try std.testing.expectError(error.FileNotFound, s.readBytes(std.testing.allocator, "missing.json", 64));
}
