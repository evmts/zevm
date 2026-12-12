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
        if (std.mem.find(u8, response, "\"error\"") != null) {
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

fn datadirPath(allocator: std.mem.Allocator, tmp: *std.testing.TmpDir) ![:0]u8 {
    return tmp.dir.realPathFileAlloc(std.testing.io, ".", allocator);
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
    try std.testing.expect(std.mem.find(u8, before.responses[5], "6007600155") != null);
    try std.testing.expect(std.mem.find(u8, before.responses[12], "\"logIndex\"") != null);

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

    var torn: std.ArrayList(u8) = .empty;
    defer torn.deinit(allocator);
    try wal.appendRecord(allocator, &torn, .kv_put, &(@as([300]u8, @splat(0x5a))));
    {
        var kv_dir = try tmp.dir.openDir(std.testing.io, disk_store.kv_dir_name, .{});
        defer kv_dir.close(std.testing.io);
        const file = try kv_dir.openFile(std.testing.io, kv.wal_name, .{ .mode = .read_write });
        defer file.close(std.testing.io);
        try file.writePositionalAll(std.testing.io, torn.items[0 .. torn.items.len / 2], try file.length(std.testing.io));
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
    try std.testing.expect(std.mem.find(u8, before.responses[8], "11\"") != null);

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

test "datadir Engine API skips disk sync on newPayload and persists via diff-driven FCU fast path across restart" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try datadirPath(allocator, &tmp);
    defer allocator.free(path);

    const before = blk: {
        var rt = try runtime.NodeRuntime.init(allocator, .{ .datadir = path });
        defer rt.deinit();
        const rpc = Rpc.init(&rt);
        const store = rt.disk.?;

        // Build a block via Engine API (deploying a contract with storage write + ETH transfer).
        const head0 = (try rt.blockchain.getBlockByNumber(0)).?;
        const head0_hex = try std.fmt.allocPrint(allocator, "0x{s}", .{std.fmt.bytesToHex(head0.hash, .lower)});
        defer allocator.free(head0_hex);

        // Disable automine so tx enters pool for engine_forkchoiceUpdated payload build.
        try rpc.ok(allocator, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"evm_setAutomine\",\"params\":[false]}");
        try rpc.ok(allocator, "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"eth_sendTransaction\",\"params\":[{\"from\":\"" ++
            sender ++ "\",\"data\":\"" ++ init_code ++ "\",\"gas\":\"0x30000\"}]}");

        // Trigger payload build via FCU with payloadAttributes.
        const fcu_build = try std.fmt.allocPrint(
            allocator,
            "{{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"engine_forkchoiceUpdatedV3\",\"params\":[{{\"headBlockHash\":\"{s}\",\"safeBlockHash\":\"{s}\",\"finalizedBlockHash\":\"{s}\"}},{{\"timestamp\":\"0x{x}\",\"prevRandao\":\"0x" ++ (std.mem.asBytes(&@as([32][2]u8, @splat("00".*)))) ++ "\",\"suggestedFeeRecipient\":\"" ++ recipient ++ "\",\"withdrawals\":[],\"parentBeaconBlockRoot\":\"0x" ++ (std.mem.asBytes(&@as([32][2]u8, @splat("00".*)))) ++ "\"}}]}}",
            .{ head0_hex, head0_hex, head0_hex, head0.header.timestamp + 12 },
        );
        defer allocator.free(fcu_build);
        const fcu_build_resp = try rpc.call(allocator, fcu_build);
        defer allocator.free(fcu_build_resp);

        const parsed_build = try std.json.parseFromSlice(std.json.Value, allocator, fcu_build_resp, .{});
        defer parsed_build.deinit();
        const payload_id = parsed_build.value.object.get("result").?.object.get("payloadId").?.string;

        // engine_getPayloadV3 must not write to disk.
        const seq_before_get = store.meta.?.seq;
        const get_req = try std.fmt.allocPrint(
            allocator,
            "{{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"engine_getPayloadV3\",\"params\":[\"{s}\"]}}",
            .{payload_id},
        );
        defer allocator.free(get_req);
        const get_resp = try rpc.call(allocator, get_req);
        defer allocator.free(get_resp);
        try std.testing.expectEqual(seq_before_get, store.meta.?.seq);

        const parsed_get = try std.json.parseFromSlice(std.json.Value, allocator, get_resp, .{});
        defer parsed_get.deinit();
        const payload_val = parsed_get.value.object.get("result").?.object.get("executionPayload").?;
        const block_hash = payload_val.object.get("blockHash").?.string;

        var payload_json = std.Io.Writer.Allocating.init(allocator);
        defer payload_json.deinit();
        try std.json.Stringify.value(payload_val, .{}, &payload_json.writer);

        // engine_newPayloadV3 must NOT scan or commit disk (non-canonical staging).
        const epoch_before_np = store.tracker.epoch;
        const np_req = try std.fmt.allocPrint(
            allocator,
            "{{\"jsonrpc\":\"2.0\",\"id\":5,\"method\":\"engine_newPayloadV3\",\"params\":[{s},[],\"0x" ++ (std.mem.asBytes(&@as([32][2]u8, @splat("00".*)))) ++ "\"]}}",
            .{payload_json.written()},
        );
        defer allocator.free(np_req);
        const np_resp = try rpc.call(allocator, np_req);
        defer allocator.free(np_resp);
        try std.testing.expect(std.mem.find(u8, np_resp, "\"VALID\"") != null);
        try std.testing.expectEqual(seq_before_get, store.meta.?.seq);
        try std.testing.expectEqual(epoch_before_np, store.tracker.epoch);

        // engine_forkchoiceUpdatedV3 promotes the block via diff-driven fast path
        // WITHOUT bumping tracker.epoch (no full 20k-account scan!).
        const fcu_commit = try std.fmt.allocPrint(
            allocator,
            "{{\"jsonrpc\":\"2.0\",\"id\":6,\"method\":\"engine_forkchoiceUpdatedV3\",\"params\":[{{\"headBlockHash\":\"{s}\",\"safeBlockHash\":\"{s}\",\"finalizedBlockHash\":\"{s}\"}},null]}}",
            .{ block_hash, block_hash, block_hash },
        );
        defer allocator.free(fcu_commit);
        const fcu_commit_resp = try rpc.call(allocator, fcu_commit);
        defer allocator.free(fcu_commit_resp);
        try std.testing.expect(std.mem.find(u8, fcu_commit_resp, "\"VALID\"") != null);
        try std.testing.expectEqual(@as(u64, 1), rt.engine_fcu_fast_path_blocks);
        try std.testing.expectEqual(epoch_before_np, store.tracker.epoch);
        try std.testing.expect(store.meta.?.seq > seq_before_get);
        try std.testing.expectEqual(@as(u64, 1), store.committed_head);

        // Verify persisted storage and balance directly in the KV store before detach.
        try std.testing.expectEqual(@as(u256, 42), try store.state.committedStorage(.{ .address = addressOf(contract), .slot = 0 }));
        const root_before = try runtime_disk.currentStateRoot(&rt);
        // Simulate sudden crash (drop store without final detach full scan).
        store.tracker.uninstall(&rt.state.journaled_state.storage_cache);
        store.deinit();
        allocator.destroy(store);
        rt.disk = null;
        break :blk root_before;
    };

    // Reopen from disk after simulated crash and verify exact state root, contract code, and storage!
    var reopened = try runtime.NodeRuntime.init(allocator, .{ .datadir = path });
    defer reopened.deinit();
    try std.testing.expectEqual(@as(u64, 1), reopened.head_block_number);
    try std.testing.expectEqualSlices(u8, &before, &(try runtime_disk.currentStateRoot(&reopened)));
    try std.testing.expectEqual(@as(u256, 42), try reopened.getStorage(addressOf(contract), 0));
    try std.testing.expect((try reopened.getCode(addressOf(contract))).len > 0);
}
