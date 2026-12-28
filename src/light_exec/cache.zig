//! Immutable EVM host pinned to one verified execution root and block number.
//! The EVM host ABI has no error return. A failure poisons the entire request,
//! including subsequent gas probes and reads from reverted call frames.
const std = @import("std");
const primitives = @import("primitives");
const evm = @import("guillotine_mini");
const proof = @import("../light_proof.zig");

pub const LightProofHost = struct {
    allocator: std.mem.Allocator,
    source: proof.ProofSource,
    root: [32]u8,
    block_tag: []const u8,
    accounts: std.AutoHashMapUnmanaged(primitives.Address, primitives.AccountState.AccountState) = .empty,
    slots: std.AutoHashMapUnmanaged(Slot, u256) = .empty,
    codes: std.AutoHashMapUnmanaged([32]u8, []u8) = .empty,
    failure: ?anyerror = null,

    const Slot = struct { address: primitives.Address, key: u256 };

    pub fn deinit(self: *LightProofHost) void {
        var codes = self.codes.valueIterator();
        while (codes.next()) |code| self.allocator.free(code.*);
        self.codes.deinit(self.allocator);
        self.slots.deinit(self.allocator);
        self.accounts.deinit(self.allocator);
    }

    pub fn host(self: *LightProofHost) evm.HostInterface {
        return .{ .ptr = self, .vtable = &vtable };
    }

    pub fn account(self: *LightProofHost, address: primitives.Address) !primitives.AccountState.AccountState {
        if (self.failure) |err| return err;
        if (self.accounts.get(address)) |cached| return cached;
        const value = try proof.readAccount(self.allocator, self.source, self.root, address, self.block_tag);
        try self.accounts.put(self.allocator, address, value);
        return value;
    }

    pub fn storage(self: *LightProofHost, address: primitives.Address, slot: u256) !u256 {
        const leaf = try self.account(address);
        if (std.mem.eql(u8, &leaf.storage_root, &primitives.AccountState.EMPTY_TRIE_ROOT)) return 0;
        const key = Slot{ .address = address, .key = slot };
        if (self.slots.get(key)) |cached| return cached;
        const value = try proof.readStorage(self.allocator, self.source, self.root, address, slot, self.block_tag);
        try self.slots.put(self.allocator, key, value);
        return value;
    }

    fn codeBytes(self: *LightProofHost, address: primitives.Address) ![]const u8 {
        const leaf = try self.account(address);
        if (std.mem.eql(u8, &leaf.code_hash, &primitives.AccountState.EMPTY_CODE_HASH)) return &.{};
        if (self.codes.get(leaf.code_hash)) |cached| return cached;
        const code = try proof.readCodeByHash(self.allocator, self.source, leaf.code_hash, address, self.block_tag);
        errdefer self.allocator.free(code);
        try self.codes.put(self.allocator, leaf.code_hash, code);
        return code;
    }

    pub fn fail(self: *LightProofHost, err: anyerror) void {
        if (self.failure == null) self.failure = err;
    }

    fn from(ptr: *anyopaque) *LightProofHost {
        return @ptrCast(@alignCast(ptr));
    }

    fn readLeaf(ptr: *anyopaque, address: primitives.Address) ?primitives.AccountState.AccountState {
        return from(ptr).account(address) catch |err| {
            from(ptr).fail(err);
            return null;
        };
    }

    fn balance(ptr: *anyopaque, address: primitives.Address) u256 {
        return (readLeaf(ptr, address) orelse return 0).balance;
    }

    fn nonce(ptr: *anyopaque, address: primitives.Address) u64 {
        return (readLeaf(ptr, address) orelse return 0).nonce;
    }

    fn readCode(ptr: *anyopaque, address: primitives.Address) []const u8 {
        return from(ptr).codeBytes(address) catch |err| {
            from(ptr).fail(err);
            return &.{};
        };
    }

    fn readSlot(ptr: *anyopaque, address: primitives.Address, key: u256) u256 {
        return from(ptr).storage(address, key) catch |err| {
            from(ptr).fail(err);
            return 0;
        };
    }

    fn hasStorage(ptr: *anyopaque, address: primitives.Address) bool {
        const leaf = readLeaf(ptr, address) orelse return false;
        return !std.mem.eql(u8, &leaf.storage_root, &primitives.AccountState.EMPTY_TRIE_ROOT);
    }

    // StateOverlayHost determines EIP-161 existence from the effective balance,
    // nonce and code. It also asks the base host about otherwise-empty accounts.
    fn exists(_: *anyopaque, _: primitives.Address) bool {
        return false;
    }

    fn rejectWord(ptr: *anyopaque, _: primitives.Address, _: u256) void {
        from(ptr).fail(error.ReadOnlyState);
    }
    fn rejectNonce(ptr: *anyopaque, _: primitives.Address, _: u64) void {
        from(ptr).fail(error.ReadOnlyState);
    }
    fn rejectCode(ptr: *anyopaque, _: primitives.Address, _: []const u8) void {
        from(ptr).fail(error.ReadOnlyState);
    }
    fn rejectSlot(ptr: *anyopaque, _: primitives.Address, _: u256, _: u256) void {
        from(ptr).fail(error.ReadOnlyState);
    }

    const vtable: evm.HostInterface.VTable = .{
        .getBalance = balance,
        .getNonce = nonce,
        .getCode = readCode,
        .getStorage = readSlot,
        .accountHasStorage = hasStorage,
        .accountExists = exists,
        .setBalance = rejectWord,
        .setNonce = rejectNonce,
        .setCode = rejectCode,
        .setStorage = rejectSlot,
    };
};

test "LightProofHost sticky poison, read-only write rejection, and empty-trie/code short-circuits" {
    const DummyResolver = struct {
        calls: usize = 0,
        fn resolve(
            ctx: ?*anyopaque,
            _: std.mem.Allocator,
            _: proof.RpcRequest,
        ) anyerror![]u8 {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.calls += 1;
            return error.SourceUnavailable;
        }
    };

    var dummy = DummyResolver{};
    const addr = primitives.Address.fromU256(0x1234);

    // Pre-seeded account with EMPTY_TRIE_ROOT and EMPTY_CODE_HASH must short-circuit without RPC calls.
    var host_state = LightProofHost{
        .allocator = std.testing.allocator,
        .source = .{
            .url = "http://127.0.0.1:0",
            .resolver = .{ .context = &dummy, .resolve = DummyResolver.resolve },
        },
        .root = @as([32]u8, @splat(0xaa)),
        .block_tag = "latest",
    };
    defer host_state.deinit();
    try host_state.accounts.put(std.testing.allocator, addr, .{
        .nonce = 4,
        .balance = 777,
        .storage_root = primitives.AccountState.EMPTY_TRIE_ROOT,
        .code_hash = primitives.AccountState.EMPTY_CODE_HASH,
    });

    const iface = host_state.host();
    try std.testing.expectEqual(@as(u256, 777), iface.getBalance(addr));
    try std.testing.expectEqual(@as(u64, 4), iface.getNonce(addr));
    try std.testing.expectEqual(@as(usize, 0), iface.getCode(addr).len);
    try std.testing.expectEqual(@as(u256, 0), iface.getStorage(addr, 99));
    try std.testing.expect(!iface.accountHasStorage(addr));
    try std.testing.expectEqual(@as(usize, 0), dummy.calls);
    try std.testing.expectEqual(@as(?anyerror, null), host_state.failure);

    // Any state mutation poisons the host with error.ReadOnlyState and stays sticky.
    iface.setBalance(addr, 1);
    try std.testing.expectEqual(@as(?anyerror, error.ReadOnlyState), host_state.failure);
    try std.testing.expectError(error.ReadOnlyState, host_state.account(addr));
    // Subsequent errors must not overwrite the first failure cause.
    host_state.fail(error.SourceUnavailable);
    try std.testing.expectEqual(@as(?anyerror, error.ReadOnlyState), host_state.failure);
}
