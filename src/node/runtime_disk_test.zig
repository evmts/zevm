//! End-to-end `--datadir` tests: a node restarted against the same datadir
//! must answer every chain/state query byte-for-byte identically.
const std = @import("std");
const runtime = @import("runtime.zig");
const runtime_disk = @import("runtime_disk.zig");
const dispatcher = @import("../rpc/dispatcher.zig");
const dispatch_wiring = @import("../rpc/dispatch_wiring.zig");
const pipeline = @import("../rpc/pipeline.zig");
const wal = @import("../database/wal.zig");
const disk_store = @import("../database/disk_store.zig");
const kv = @import("../database/kv/db.zig");

const sender = "0xf39fd6e51aad88f6f4ce6ab8827279cfffb92266";
const recipient = "0x00000000000000000000000000000000000000b0";
/// Constructor: SSTORE(0, 42), LOG0, return runtime `SSTORE(1, 7); LOG0; STOP`.
const init_code = "0x602a60005560006000a06a600760015560006000a000600052600b6015f3";
/// CREATE address of the sender's first transaction (nonce 0).
const contract = "0x5fbdb2315678afecb367f032d93f642f64180aa3";

const Rpc = struct {
    handlers: dispatcher.HandlerRegistry = .{},

    fn init(rt: *runtime.NodeRuntime) Rpc {
        var rpc = Rpc{};
        dispatch_wiring.install(&rpc.handlers, rt);
        return rpc;
    }

    fn call(self: *const Rpc, allocator: std.mem.Allocator, body: []const u8) ![]u8 {
        const response = (try pipeline.handleJsonRpcBytes(allocator, body, &self.handlers, .{})) orelse
            return error.MissingResponse;
        if (std.mem.indexOf(u8, response, "\"error\"") != null) {
            std.log.err("rpc error for {s}: {s}", .{ body, response });
            allocator.free(response);
            return error.RpcFailed;
        }
        return response;
    }

    fn ok(self: *const Rpc, allocator: std.mem.Allocator, body: []const u8) !void {
        allocator.free(try self.call(allocator, body));
    }
};

const queries = [_][]const u8{
    \\{"jsonrpc":"2.0","id":1,"method":"eth_blockNumber","params":[]}
    ,
    \\{"jsonrpc":"2.0","id":2,"method":"eth_getBlockByNumber","params":["0x0",false]}
    ,
    \\{"jsonrpc":"2.0","id":3,"method":"eth_getBlockByNumber","params":["0x1",true]}
    ,
    \\{"jsonrpc":"2.0","id":4,"method":"eth_getBlockByNumber","params":["0x3",false]}
    ,
    \\{"jsonrpc":"2.0","id":5,"method":"eth_getBlockByNumber","params":["latest",false]}
    ,
    "{\"jsonrpc\":\"2.0\",\"id\":6,\"method\":\"eth_getCode\",\"params\":[\"" ++ contract ++ "\",\"latest\"]}",
    "{\"jsonrpc\":\"2.0\",\"id\":7,\"method\":\"eth_getStorageAt\",\"params\":[\"" ++ contract ++ "\",\"0x0\",\"latest\"]}",
    "{\"jsonrpc\":\"2.0\",\"id\":8,\"method\":\"eth_getStorageAt\",\"params\":[\"" ++ contract ++ "\",\"0x1\",\"latest\"]}",
    "{\"jsonrpc\":\"2.0\",\"id\":9,\"method\":\"eth_getStorageAt\",\"params\":[\"" ++ contract ++ "\",\"0x5\",\"latest\"]}",
    "{\"jsonrpc\":\"2.0\",\"id\":10,\"method\":\"eth_getBalance\",\"params\":[\"" ++ sender ++ "\",\"latest\"]}",
    "{\"jsonrpc\":\"2.0\",\"id\":11,\"method\":\"eth_getBalance\",\"params\":[\"" ++ recipient ++ "\",\"latest\"]}",
    "{\"jsonrpc\":\"2.0\",\"id\":12,\"method\":\"eth_getTransactionCount\",\"params\":[\"" ++ sender ++ "\",\"latest\"]}",
    \\{"jsonrpc":"2.0","id":13,"method":"eth_getLogs","params":[{"fromBlock":"0x0","toBlock":"latest"}]}
    ,
    \\{"jsonrpc":"2.0","id":14,"method":"eth_getBlockReceipts","params":["0x1"]}
    ,
    \\{"jsonrpc":"2.0","id":15,"method":"eth_getBlockReceipts","params":["0x2"]}
    ,
};

fn buildChain(allocator: std.mem.Allocator, rpc: *const Rpc) !void {
    try rpc.ok(allocator, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"eth_sendTransaction\",\"params\":[{\"from\":\"" ++
        sender ++ "\",\"data\":\"" ++ init_code ++ "\",\"gas\":\"0x30000\"}]}");
    try rpc.ok(allocator, "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"eth_sendTransaction\",\"params\":[{\"from\":\"" ++
        sender ++ "\",\"to\":\"" ++ contract ++ "\",\"gas\":\"0x30000\"}]}");
    try rpc.ok(allocator, "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"eth_sendTransaction\",\"params\":[{\"from\":\"" ++
        sender ++ "\",\"to\":\"" ++ recipient ++ "\",\"value\":\"0x1234\"}]}");
    try rpc.ok(allocator,
        \\{"jsonrpc":"2.0","id":4,"method":"anvil_mine","params":["0x2"]}
    );
    try rpc.ok(allocator, "{\"jsonrpc\":\"2.0\",\"id\":5,\"method\":\"anvil_setStorageAt\",\"params\":[\"" ++ contract ++
        "\",\"0x5\",\"0x00000000000000000000000000000000000000000000000000000000000000ff\"]}");
    try rpc.ok(allocator, "{\"jsonrpc\":\"2.0\",\"id\":6,\"method\":\"anvil_setBalance\",\"params\":[\"" ++
        recipient ++ "\",\"0xdead\"]}");
}

const Observed = struct {
    responses: [queries.len][]u8,
    state_root: [32]u8,

    fn capture(allocator: std.mem.Allocator, rt: *runtime.NodeRuntime) !Observed {
        const rpc = Rpc.init(rt);
        var out: Observed = .{ .responses = undefined, .state_root = try runtime_disk.currentStateRoot(rt) };
        var filled: usize = 0;
        errdefer for (out.responses[0..filled]) |r| allocator.free(r);
        while (filled < queries.len) : (filled += 1) {
            out.responses[filled] = try rpc.call(allocator, queries[filled]);
        }
        return out;
    }

    fn deinit(self: *Observed, allocator: std.mem.Allocator) void {
        for (self.responses) |r| allocator.free(r);
    }

    fn expectEqual(self: *const Observed, other: *const Observed) !void {
        try std.testing.expectEqualSlices(u8, &self.state_root, &other.state_root);
        for (self.responses, other.responses) |a, b| try std.testing.expectEqualStrings(a, b);
    }
};

fn datadirPath(allocator: std.mem.Allocator, tmp: *std.testing.TmpDir) ![]u8 {
    return tmp.dir.realpathAlloc(allocator, ".");
}

test "datadir restart restores chain, state, receipts and logs identically" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try datadirPath(allocator, &tmp);
    defer allocator.free(path);

    var before = blk: {
        var rt = try runtime.NodeRuntime.init(allocator, .{ .datadir = path });
        defer rt.deinit();
        const rpc = Rpc.init(&rt);
        try buildChain(allocator, &rpc);
        try std.testing.expectEqual(@as(u64, 5), rt.head_block_number);
        break :blk try Observed.capture(allocator, &rt);
    };
    defer before.deinit(allocator);
    try std.testing.expect(std.mem.indexOf(u8, before.responses[5], "6007600155") != null);
    try std.testing.expect(std.mem.indexOf(u8, before.responses[12], "\"logIndex\"") != null);

    var rt = try runtime.NodeRuntime.init(allocator, .{ .datadir = path });
    defer rt.deinit();
    try std.testing.expectEqual(@as(u64, 5), rt.head_block_number);
    var after = try Observed.capture(allocator, &rt);
    defer after.deinit(allocator);
    try before.expectEqual(&after);

    // The restarted node keeps extending the persisted chain.
    const rpc = Rpc.init(&rt);
    try rpc.ok(allocator,
        \\{"jsonrpc":"2.0","id":1,"method":"evm_mine","params":[]}
    );
    try std.testing.expectEqual(@as(u64, 6), rt.head_block_number);
}

test "datadir recovers from a torn WAL tail to the last committed block" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try datadirPath(allocator, &tmp);
    defer allocator.free(path);

    var before = blk: {
        var rt = try runtime.NodeRuntime.init(allocator, .{ .datadir = path });
        defer rt.deinit();
        const rpc = Rpc.init(&rt);
        try buildChain(allocator, &rpc);
        break :blk try Observed.capture(allocator, &rt);
    };
    defer before.deinit(allocator);

    var torn = std.ArrayList(u8){};
    defer torn.deinit(allocator);
    try wal.appendRecord(allocator, &torn, .kv_put, &([_]u8{0x5a} ** 300));
    {
        var kv_dir = try tmp.dir.openDir(disk_store.kv_dir_name, .{});
        defer kv_dir.close();
        const file = try kv_dir.openFile(kv.wal_name, .{ .mode = .read_write });
        defer file.close();
        try file.pwriteAll(torn.items[0 .. torn.items.len / 2], try file.getEndPos());
    }

    var rt = try runtime.NodeRuntime.init(allocator, .{ .datadir = path });
    defer rt.deinit();
    try std.testing.expect(rt.disk.?.recovered_torn_bytes > 0);
    var after = try Observed.capture(allocator, &rt);
    defer after.deinit(allocator);
    try before.expectEqual(&after);

    // Compaction keeps the same answers and survives another restart.
    try rt.disk.?.compact();
    try std.testing.expectEqual(@as(u64, 0), rt.disk.?.db.wal_len);
    var again = try Observed.capture(allocator, &rt);
    defer again.deinit(allocator);
    try before.expectEqual(&again);
}

test "datadir rejects a different chain id" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try datadirPath(allocator, &tmp);
    defer allocator.free(path);
    {
        var rt = try runtime.NodeRuntime.init(allocator, .{ .datadir = path });
        rt.deinit();
    }
    try std.testing.expectError(
        error.DataDirChainIdMismatch,
        runtime.NodeRuntime.init(allocator, .{ .datadir = path, .chain_id = 1 }),
    );
}

test "datadir is refused for fork and light modes" {
    try std.testing.expectError(
        error.DataDirUnsupportedMode,
        runtime.NodeRuntime.init(std.testing.allocator, .{ .datadir = "unused", .fork_url = "http://127.0.0.1:1" }),
    );
}

test "datadir sync stays exact after the runtime replaces the storage observer" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try datadirPath(allocator, &tmp);
    defer allocator.free(path);

    var before = blk: {
        var rt = try runtime.NodeRuntime.init(allocator, .{ .datadir = path });
        defer rt.deinit();
        const rpc = Rpc.init(&rt);
        try buildChain(allocator, &rpc);
        // What the runtime does after it swaps its state: its own observer goes
        // back in and the store's slot tracking is lost for the next sync.
        const cache = &rt.state.journaled_state.storage_cache;
        try std.testing.expect(rt.disk.?.tracker.installed(cache));
        cache.observer = rt.storage_trie_cache.observer();
        try std.testing.expect(!rt.disk.?.tracker.installed(cache));
        // One slot changes and one is cleared, each unseen by the tracker.
        try rpc.ok(allocator, "{\"jsonrpc\":\"2.0\",\"id\":7,\"method\":\"anvil_setStorageAt\",\"params\":[\"" ++ contract ++
            "\",\"0x5\",\"0x0000000000000000000000000000000000000000000000000000000000000011\"]}");
        cache.observer = rt.storage_trie_cache.observer();
        try rpc.ok(allocator, "{\"jsonrpc\":\"2.0\",\"id\":8,\"method\":\"anvil_setStorageAt\",\"params\":[\"" ++ contract ++
            "\",\"0x0\",\"0x0000000000000000000000000000000000000000000000000000000000000000\"]}");
        // Each sync reinstalled the tracker and ended with a clean slate.
        try std.testing.expect(rt.disk.?.tracker.installed(cache));
        try std.testing.expect(!rt.disk.?.tracker.all_storage);
        break :blk try Observed.capture(allocator, &rt);
    };
    defer before.deinit(allocator);
    try std.testing.expect(std.mem.indexOf(u8, before.responses[8], "11\"") != null);

    var rt = try runtime.NodeRuntime.init(allocator, .{ .datadir = path });
    defer rt.deinit();
    var after = try Observed.capture(allocator, &rt);
    defer after.deinit(allocator);
    try before.expectEqual(&after);
    const target = addressOf(contract);
    try std.testing.expectEqual(@as(u256, 0x11), try rt.disk.?.state.getStorage(target, 5));
    try std.testing.expectEqual(@as(u256, 0), try rt.disk.?.state.getStorage(target, 0));
}

fn addressOf(comptime hex: []const u8) @import("primitives").Address {
    const bytes = comptime blk: {
        var out: [20]u8 = undefined;
        _ = std.fmt.hexToBytes(&out, hex[2..]) catch unreachable;
        break :blk out;
    };
    return .{ .bytes = bytes };
}

test "datadir marks the store failed when a sync stops with writes staged" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try datadirPath(allocator, &tmp);
    defer allocator.free(path);
    const target = addressOf(contract);
    const committed = blk: {
        var rt = try runtime.NodeRuntime.init(allocator, .{ .datadir = path });
        defer rt.deinit();
        const store = rt.disk.?;
        const committed = try store.state.getBalance(target);
        try rt.setBalance(target, committed + 1);
        // The commit is refused after the new balance was staged.
        const chain_id = rt.chain_id;
        rt.chain_id += 1;
        try std.testing.expectError(error.ChainIdMismatch, runtime_disk.sync(&rt, store));
        rt.chain_id = chain_id;
        try std.testing.expect(store.failed);
        try std.testing.expectError(error.DiskStoreFailed, runtime_disk.sync(&rt, store));
        // Drop the store as a crash would: `detach` logs the failed final sync.
        store.tracker.uninstall(&rt.state.journaled_state.storage_cache);
        store.deinit();
        allocator.destroy(store);
        rt.disk = null;
        break :blk committed;
    };
    var rt = try runtime.NodeRuntime.init(allocator, .{ .datadir = path });
    defer rt.deinit();
    try std.testing.expectEqual(committed, try rt.getBalance(target));
}
