//! Differential tests: historical reads served from the datadir history index
//! must equal block replay, at the state level and at the JSON-RPC level.
const std = @import("std");
const primitives = @import("primitives");
const state_manager = @import("state-manager");
const runtime = @import("runtime.zig");
const history_index = @import("history_index.zig");
const block_builder = @import("../block_builder.zig");
const dispatcher = @import("../rpc/dispatcher.zig");
const dispatch_wiring = @import("../rpc/dispatch_wiring.zig");
const pipeline = @import("../rpc/pipeline.zig");
const fixtures = @import("runtime_full_fixtures_test.zig");

const sender = "0xf39fd6e51aad88f6f4ce6ab8827279cfffb92266";
const recipient = "0x00000000000000000000000000000000000000b0";
/// Constructor: SSTORE(0, 42), LOG0, return runtime `SSTORE(1, 7); LOG0; STOP`.
const init_code = "0x602a60005560006000a06a600760015560006000a000600052600b6015f3";
/// CREATE address of the sender's first transaction (nonce 0).
const contract = "0x5fbdb2315678afecb367f032d93f642f64180aa3";

/// Runtime `return SLOAD(0)`.
const getter_code = "0x60005460005260206000f3";

const deploy = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"eth_sendTransaction\",\"params\":[{\"from\":\"" ++ sender ++
    "\",\"data\":\"" ++ init_code ++ "\",\"gas\":\"0x30000\"}]}";
const poke = "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"eth_sendTransaction\",\"params\":[{\"from\":\"" ++ sender ++
    "\",\"to\":\"" ++ contract ++ "\",\"gas\":\"0x30000\"}]}";
const transfer = "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"eth_sendTransaction\",\"params\":[{\"from\":\"" ++
    sender ++ "\",\"to\":\"" ++ recipient ++ "\",\"value\":\"0x1234\"}]}";
const mine_one =
    \\{"jsonrpc":"2.0","id":4,"method":"anvil_mine","params":["0x1"]}
;
const mine_three =
    \\{"jsonrpc":"2.0","id":4,"method":"anvil_mine","params":["0x3"]}
;

fn rpc(allocator: std.mem.Allocator, rt: *runtime.NodeRuntime, body: []const u8) ![]u8 {
    var handlers = dispatcher.HandlerRegistry{};
    dispatch_wiring.install(&handlers, rt);
    return (try pipeline.handleJsonRpcBytes(allocator, body, &handlers, .{})) orelse error.MissingResponse;
}

fn send(allocator: std.mem.Allocator, rt: *runtime.NodeRuntime, body: []const u8) !void {
    const response = try rpc(allocator, rt, body);
    defer allocator.free(response);
    if (std.mem.find(u8, response, "\"error\"") != null) {
        std.log.err("rpc error for {s}: {s}", .{ body, response });
        return error.RpcFailed;
    }
}

fn addressOf(comptime hex: []const u8) primitives.Address {
    const bytes = comptime blk: {
        var out: [20]u8 = undefined;
        _ = std.fmt.hexToBytes(&out, hex[2..]) catch unreachable;
        break :blk out;
    };
    return .{ .bytes = bytes };
}

const watched = [_]primitives.Address{
    addressOf(sender),
    addressOf(recipient),
    addressOf(contract),
    // EIP-2935 history contract: written by every Prague block.
    addressOf("0x0000f90827f1c53a10cb7a02335b175320002935"),
};

/// Compares history against a from-genesis replay of block `number`.
fn expectMatchesReplay(allocator: std.mem.Allocator, rt: *runtime.NodeRuntime, number: u64) !void {
    const hash = rt.blockchain.getCanonicalHash(number) orelse return error.TestMissingBlock;
    // Detach the datadir so that replay cannot start from the history under test.
    const disk = rt.disk;
    rt.disk = null;
    var replayed = rt.replayStateToBlockHash(hash) catch |err| {
        rt.disk = disk;
        return err;
    };
    rt.disk = disk;
    defer replayed.deinit();
    var rebuilt = (try history_index.materialize(rt, number)) orelse return error.TestHistoryNotUsed;
    defer rebuilt.deinit();
    const replay_root = try block_builder.computeStateRoot(allocator, &replayed);
    const rebuilt_root = try block_builder.computeStateRoot(allocator, &rebuilt);
    try std.testing.expectEqualSlices(u8, &replay_root, &rebuilt_root);
    const block = (try rt.blockchain.getBlockByNumber(number)) orelse return error.TestMissingBlock;
    try std.testing.expectEqualSlices(u8, &block.header.state_root, &rebuilt_root);

    for (watched) |address| {
        const balance = try history_index.balanceAt(rt, number, address);
        try std.testing.expectEqual(try replayed.getBalance(address), balance);
        try std.testing.expectEqual(try replayed.getNonce(address), try history_index.nonceAt(rt, number, address));
        const code = try history_index.codeAt(allocator, rt, number, address);
        defer allocator.free(code);
        try std.testing.expectEqualSlices(u8, try replayed.getCode(address), code);
        for ([_]u256{ 0, 1, 5, number -| 1, number }) |slot| {
            const expected = try replayed.getStorage(address, slot);
            try std.testing.expectEqual(expected, try history_index.storageAt(rt, number, address, slot));
            try std.testing.expectEqual(expected, try rebuilt.getStorage(address, slot));
        }
    }
}

test "history index equals block replay at every block of a per-block chain" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmp.dir.realPathFileAlloc(std.testing.io, ".", allocator);
    defer allocator.free(path);
    var rt = try runtime.NodeRuntime.init(allocator, .{ .datadir = path, .history_retention = null });
    defer rt.deinit();
    for ([_][]const u8{ deploy, poke, transfer, mine_one, poke, transfer, mine_one }) |body| try send(allocator, &rt, body);
    try std.testing.expectEqual(@as(u64, 7), rt.head_block_number);
    var number: u64 = 0;
    while (number < rt.head_block_number) : (number += 1) {
        try std.testing.expect(try history_index.covers(&rt, number));
        try expectMatchesReplay(allocator, &rt, number);
    }
    // The head itself is always the live state, never a history read.
    try std.testing.expect(!try history_index.covers(&rt, rt.head_block_number));
    try std.testing.expect((try history_index.materialize(&rt, rt.head_block_number)) == null);
    // The contract did not exist before block 1 and slot 1 was first written in block 2.
    const target = addressOf(contract);
    try std.testing.expectEqual(@as(u256, 0), try history_index.storageAt(&rt, 0, target, 0));
    try std.testing.expectEqual(@as(u256, 42), try history_index.storageAt(&rt, 1, target, 0));
    try std.testing.expectEqual(@as(u256, 0), try history_index.storageAt(&rt, 1, target, 1));
    try std.testing.expectEqual(@as(u256, 7), try history_index.storageAt(&rt, 2, target, 1));
}

test "history index survives restart and falls back to replay for unrecorded blocks" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmp.dir.realPathFileAlloc(std.testing.io, ".", allocator);
    defer allocator.free(path);
    {
        var rt = try runtime.NodeRuntime.init(allocator, .{ .datadir = path, .history_retention = null });
        defer rt.deinit();
        // `anvil_mine 3` persists once for three blocks: blocks 3 and 4 have no
        // changeset of their own.
        for ([_][]const u8{ deploy, poke, mine_three, transfer }) |body| try send(allocator, &rt, body);
        try std.testing.expectEqual(@as(u64, 6), rt.head_block_number);
    }
    var rt = try runtime.NodeRuntime.init(allocator, .{ .datadir = path, .history_retention = null });
    defer rt.deinit();
    const expected_cover = [_]bool{ true, true, true, false, false, true };
    for (expected_cover, 0..) |expected, number| {
        try std.testing.expectEqual(expected, try history_index.covers(&rt, number));
        if (expected) try expectMatchesReplay(allocator, &rt, number);
    }
    // Uncovered blocks are answered by replay through the same entry points.
    const hash = rt.blockchain.getCanonicalHash(3).?;
    var replayed = try rt.replayStateToBlockHash(hash);
    defer replayed.deinit();
    const who = addressOf(sender);
    try std.testing.expectEqual(try replayed.getBalance(who), try history_index.balanceAt(&rt, 3, who));
    try std.testing.expectEqual(try replayed.getNonce(who), try history_index.nonceAt(&rt, 3, who));
}

const historical_queries = [_][]const u8{
    "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"eth_getBalance\",\"params\":[\"" ++ sender ++ "\",\"{s}\"]}",
    "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"eth_getBalance\",\"params\":[\"" ++ recipient ++ "\",\"{s}\"]}",
    "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"eth_getTransactionCount\",\"params\":[\"" ++ sender ++ "\",\"{s}\"]}",
    "{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"eth_getCode\",\"params\":[\"" ++ contract ++ "\",\"{s}\"]}",
    "{\"jsonrpc\":\"2.0\",\"id\":5,\"method\":\"eth_getStorageAt\",\"params\":[\"" ++ contract ++ "\",\"0x0\",\"{s}\"]}",
    "{\"jsonrpc\":\"2.0\",\"id\":6,\"method\":\"eth_getStorageAt\",\"params\":[\"" ++ contract ++ "\",\"0x1\",\"{s}\"]}",
    "{\"jsonrpc\":\"2.0\",\"id\":7,\"method\":\"eth_getProof\",\"params\":[\"" ++ contract ++
        "\",[\"0x0\",\"0x1\"],\"{s}\"]}",
    "{\"jsonrpc\":\"2.0\",\"id\":8,\"method\":\"eth_getProof\",\"params\":[\"" ++ recipient ++ "\",[],\"{s}\"]}",
    "{\"jsonrpc\":\"2.0\",\"id\":9,\"method\":\"eth_call\",\"params\":[{\"to\":\"" ++ contract ++
        "\"},\"{s}\",{\"" ++ contract ++ "\":{\"code\":\"" ++ getter_code ++ "\"}}]}",
    "{\"jsonrpc\":\"2.0\",\"id\":10,\"method\":\"eth_estimateGas\",\"params\":[{\"from\":\"" ++ sender ++
        "\",\"to\":\"" ++ contract ++ "\"},\"{s}\"]}",
    "{\"jsonrpc\":\"2.0\",\"id\":11,\"method\":\"eth_createAccessList\",\"params\":[{\"from\":\"" ++ sender ++
        "\",\"to\":\"" ++ contract ++ "\"},\"{s}\"]}",
};

/// Runs every historical query at every block and returns the joined responses.
fn captureHistorical(allocator: std.mem.Allocator, rt: *runtime.NodeRuntime) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var number: u64 = 0;
    while (number <= rt.head_block_number) : (number += 1) {
        var tag_buf: [20]u8 = undefined;
        const tag = try std.fmt.bufPrint(&tag_buf, "0x{x}", .{number});
        for (historical_queries) |template| {
            const body = try std.mem.replaceOwned(u8, allocator, template, "{s}", tag);
            defer allocator.free(body);
            const response = try rpc(allocator, rt, body);
            defer allocator.free(response);
            try std.testing.expect(std.mem.find(u8, response, "\"error\"") == null);
            try out.appendSlice(allocator, response);
            try out.append(allocator, '\n');
        }
    }
    return out.toOwnedSlice(allocator);
}

test "historical JSON-RPC answers are byte-identical with and without the history index" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmp.dir.realPathFileAlloc(std.testing.io, ".", allocator);
    defer allocator.free(path);
    const with_history = blk: {
        var rt = try runtime.NodeRuntime.init(allocator, .{ .datadir = path, .history_retention = null });
        defer rt.deinit();
        for ([_][]const u8{ deploy, poke, transfer, mine_one, poke }) |body| try send(allocator, &rt, body);
        try std.testing.expect(try history_index.covers(&rt, 2));
        break :blk try captureHistorical(allocator, &rt);
    };
    defer allocator.free(with_history);
    // Retention zero turns the index off: the same datadir now replays blocks.
    var rt = try runtime.NodeRuntime.init(allocator, .{ .datadir = path, .history_retention = 0 });
    defer rt.deinit();
    try std.testing.expectEqual(@as(u64, 5), rt.head_block_number);
    try std.testing.expect(!try history_index.covers(&rt, 2));
    const with_replay = try captureHistorical(allocator, &rt);
    defer allocator.free(with_replay);
    try std.testing.expectEqualStrings(with_replay, with_history);
}

test "history retention window prunes old blocks and replay still answers them" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmp.dir.realPathFileAlloc(std.testing.io, ".", allocator);
    defer allocator.free(path);
    var rt = try runtime.NodeRuntime.init(allocator, .{ .datadir = path, .history_retention = 2 });
    defer rt.deinit();
    for ([_][]const u8{ deploy, poke, transfer, mine_one, poke, transfer }) |body| try send(allocator, &rt, body);
    try std.testing.expectEqual(@as(u64, 6), rt.head_block_number);
    try std.testing.expectEqual(@as(u64, 4), rt.disk.?.history_floor);
    for ([_]bool{ false, false, false, false, true, true }, 0..) |expected, number| {
        try std.testing.expectEqual(expected, try history_index.covers(&rt, number));
        if (expected) try expectMatchesReplay(allocator, &rt, number);
    }
    const hash = rt.blockchain.getCanonicalHash(1).?;
    var replayed = try rt.replayStateToBlockHash(hash);
    defer replayed.deinit();
    const target = addressOf(contract);
    try std.testing.expectEqual(try replayed.getStorage(target, 0), try history_index.storageAt(&rt, 1, target, 0));
}

test "history keeps a dev override made at an unchanged head" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmp.dir.realPathFileAlloc(std.testing.io, ".", allocator);
    defer allocator.free(path);
    var rt = try runtime.NodeRuntime.init(allocator, .{ .datadir = path, .history_retention = null });
    defer rt.deinit();
    const set_slot = "{\"jsonrpc\":\"2.0\",\"id\":5,\"method\":\"anvil_setStorageAt\",\"params\":[\"" ++ contract ++
        "\",\"0x5\",\"0x00000000000000000000000000000000000000000000000000000000000000ff\"]}";
    for ([_][]const u8{ deploy, poke, set_slot, mine_one, mine_one }) |body| try send(allocator, &rt, body);
    const target = addressOf(contract);
    // Block 1 predates the override; block 2 is the head it was applied at.
    try std.testing.expectEqual(@as(u256, 0), try history_index.storageAt(&rt, 1, target, 5));
    try std.testing.expectEqual(@as(u256, 0xff), try history_index.storageAt(&rt, 2, target, 5));
    try std.testing.expectEqual(@as(u256, 0xff), try history_index.storageAt(&rt, 3, target, 5));
    try std.testing.expect(try history_index.covers(&rt, 2));
}

/// Sends `body` and returns the `result` string, owned by `allocator`.
fn resultString(allocator: std.mem.Allocator, rt: *runtime.NodeRuntime, body: []const u8) ![]u8 {
    const response = try rpc(allocator, rt, body);
    defer allocator.free(response);
    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, response, .{});
    defer parsed.deinit();
    const result = parsed.value.object.get("result") orelse {
        std.log.err("rpc error for {s}: {s}", .{ body, response });
        return error.RpcFailed;
    };
    return allocator.dupe(u8, result.string);
}

test "historical eth_call reads past contract state from the history index without block replay" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmp.dir.realPathFileAlloc(std.testing.io, ".", allocator);
    defer allocator.free(path);
    var rt = try runtime.NodeRuntime.init(allocator, .{ .datadir = path, .history_retention = null });
    defer rt.deinit();

    // Values are dev overrides made at each head. Block replay sees such an
    // override only from the next block on, so only the history index can
    // return the values expected below.
    const set_code = "{\"jsonrpc\":\"2.0\",\"id\":5,\"method\":\"anvil_setCode\",\"params\":[\"" ++ contract ++
        "\",\"" ++ getter_code ++ "\"]}";
    try send(allocator, &rt, set_code);
    var block: u64 = 0;
    while (block < 4) : (block += 1) {
        var buf: [256]u8 = undefined;
        const set_slot = try std.fmt.bufPrint(&buf, "{{\"jsonrpc\":\"2.0\",\"id\":6,\"method\":\"anvil_setStorageAt\"," ++
            "\"params\":[\"" ++ contract ++ "\",\"0x0\",\"0x{x:0>64}\"]}}", .{0x100 + block});
        try send(allocator, &rt, set_slot);
        try send(allocator, &rt, mine_one);
    }
    try std.testing.expectEqual(@as(u64, 4), rt.head_block_number);
    const seq = rt.disk.?.meta.?.seq;

    // Any order, with repeats, so cached states are entered and left as well.
    for ([_]u64{ 3, 1, 1, 0, 2, 4, 1 }) |number| {
        if (number < rt.head_block_number) try std.testing.expect(try history_index.covers(&rt, number));
        var buf: [256]u8 = undefined;
        const call = try std.fmt.bufPrint(&buf, "{{\"jsonrpc\":\"2.0\",\"id\":7,\"method\":\"eth_call\"," ++
            "\"params\":[{{\"to\":\"" ++ contract ++ "\"}},\"0x{x}\"]}}", .{number});
        const result = try resultString(allocator, &rt, call);
        defer allocator.free(result);
        var expected: [66]u8 = undefined;
        // Slot 0 was set to 0x100 + n while block n was the head; block 4 kept block 3's value.
        _ = try std.fmt.bufPrint(&expected, "0x{x:0>64}", .{0x100 + @as(u64, @min(number, 3))});
        try std.testing.expectEqualStrings(&expected, result);
    }
    try std.testing.expectEqual(seq, rt.disk.?.meta.?.seq);

    // The same past block by replay: block 1 was mined on 0x100, and 0x101 was
    // set after it.
    const hash = rt.blockchain.getCanonicalHash(1) orelse return error.TestMissingBlock;
    var replayed = try rt.replayStateToBlockHash(hash);
    defer replayed.deinit();
    try std.testing.expectEqual(@as(u256, 0x100), try replayed.getStorage(addressOf(contract), 0));
}

const reopen_queries = [_][]const u8{
    "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"eth_getStorageAt\",\"params\":[\"" ++ contract ++ "\",\"0x0\",\"latest\"]}",
    "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"eth_getBalance\",\"params\":[\"" ++ recipient ++ "\",\"latest\"]}",
    "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"eth_getCode\",\"params\":[\"" ++ contract ++ "\",\"latest\"]}",
    "{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"eth_call\",\"params\":[{\"to\":\"" ++ contract ++ "\"},\"latest\"]}",
};

/// Runs the latest-state queries and traces every transaction in the chain.
fn captureReopen(allocator: std.mem.Allocator, rt: *runtime.NodeRuntime) ![]u8 {
    var out = std.ArrayList(u8).empty;
    errdefer out.deinit(allocator);
    for (reopen_queries) |body| {
        const response = try rpc(allocator, rt, body);
        defer allocator.free(response);
        try out.appendSlice(allocator, response);
        try out.append(allocator, '\n');
    }
    var number: u64 = 1;
    while (number <= rt.head_block_number) : (number += 1) {
        for ([_][]const u8{ recipient, contract }) |who| {
            var read_buf: [256]u8 = undefined;
            const read = try std.fmt.bufPrint(&read_buf, "{{\"jsonrpc\":\"2.0\",\"id\":6,\"method\":\"eth_getBalance\"," ++
                "\"params\":[\"{s}\",\"0x{x}\"]}}", .{ who, number });
            const response = try rpc(allocator, rt, read);
            defer allocator.free(response);
            try out.appendSlice(allocator, response);
            try out.append(allocator, '\n');
        }
        var buf: [256]u8 = undefined;
        const trace = try std.fmt.bufPrint(&buf, "{{\"jsonrpc\":\"2.0\",\"id\":5,\"method\":\"debug_traceBlockByNumber\"," ++
            "\"params\":[\"0x{x}\",{{\"tracer\":\"callTracer\"}}]}}", .{number});
        const response = try rpc(allocator, rt, trace);
        defer allocator.free(response);
        try std.testing.expect(std.mem.find(u8, response, "\"error\":{\"code\"") == null);
        try out.appendSlice(allocator, response);
        try out.append(allocator, '\n');
    }
    return out.toOwnedSlice(allocator);
}

fn copyDirectory(allocator: std.mem.Allocator, from: std.Io.Dir, to: std.Io.Dir) !void {
    const io = std.testing.io;
    const source = try from.openDir(io, ".", .{ .iterate = true });
    defer source.close(io);
    var walker = try source.walk(allocator);
    defer walker.deinit();
    while (try walker.next(io)) |entry| switch (entry.kind) {
        .directory => try to.createDirPath(io, entry.path),
        else => try source.copyFile(entry.path, to, entry.path, io, .{}),
    };
}

/// A dev override is not part of any transaction, so only the datadir can
/// carry it across a restart.
fn expectOverridesSurviveReopen(engine: runtime.StorageEngine, stop: enum { close, crash }) !void {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var crashed = std.testing.tmpDir(.{});
    defer crashed.cleanup();
    const path = try tmp.dir.realPathFileAlloc(std.testing.io, ".", allocator);
    defer allocator.free(path);
    const crashed_path = try crashed.dir.realPathFileAlloc(std.testing.io, ".", allocator);
    defer allocator.free(crashed_path);
    var config = runtime.NodeConfig{ .datadir = path, .storage_engine = engine, .cache_mb = 16, .history_retention = null };

    const set_code = "{\"jsonrpc\":\"2.0\",\"id\":5,\"method\":\"anvil_setCode\",\"params\":[\"" ++ contract ++ "\",\"" ++ getter_code ++ "\"]}";
    const set_balance = "{\"jsonrpc\":\"2.0\",\"id\":5,\"method\":\"anvil_setBalance\",\"params\":[\"" ++ recipient ++ "\",\"0x4321\"]}";
    const set_slot = "{\"jsonrpc\":\"2.0\",\"id\":6,\"method\":\"anvil_setStorageAt\",\"params\":[\"" ++ contract ++
        "\",\"0x0\",\"0x00000000000000000000000000000000000000000000000000000000000000";
    const before = blk: {
        var rt = try runtime.NodeRuntime.init(allocator, config);
        defer rt.deinit();
        for ([_][]const u8{
            deploy,
            // Block 2 runs on two overrides and block 3 on a third.
            set_code,
            set_slot ++ "63\"]}",
            poke,
            set_slot ++ "64\"]}",
            poke,
            // Block 4 has no override of its own. Blocks 5 to 7 reach the disk
            // in one commit, so history has no entry for the first two.
            transfer,
            set_balance,
            mine_three,
            // The last override stays at the head.
            set_slot ++ "65\"]}",
        }) |body| try send(allocator, &rt, body);
        try std.testing.expectEqual(@as(u64, 7), rt.head_block_number);
        // A crash leaves only what earlier requests wrote. Copy those files
        // before `deinit` can add to them.
        if (stop == .crash) try copyDirectory(allocator, tmp.dir, crashed.dir);
        break :blk try captureReopen(allocator, &rt);
    };
    defer allocator.free(before);
    // The traces must show each override, not only agree with each other.
    for ([_][]const u8{ "0063\"", "0064\"", "0065\"" }) |value| {
        try std.testing.expect(std.mem.find(u8, before, value) != null);
    }

    if (stop == .crash) config.datadir = crashed_path;
    // The second reopen proves that opening the datadir keeps the overrides.
    for (0..2) |_| {
        var rt = try runtime.NodeRuntime.init(allocator, config);
        defer rt.deinit();
        try std.testing.expectEqual(@as(u64, 7), rt.head_block_number);
        const after = try captureReopen(allocator, &rt);
        defer allocator.free(after);
        try std.testing.expectEqualStrings(before, after);
    }

    // The next block runs on the overrides that waited at the head.
    var rt = try runtime.NodeRuntime.init(allocator, config);
    defer rt.deinit();
    try send(allocator, &rt, poke);
    const traced = try rpc(allocator, &rt, "{\"jsonrpc\":\"2.0\",\"id\":7,\"method\":\"debug_traceBlockByNumber\"," ++
        "\"params\":[\"0x8\",{\"tracer\":\"callTracer\"}]}");
    defer allocator.free(traced);
    try std.testing.expect(std.mem.find(u8, traced, "0065\"") != null);
}

test "dev overrides survive reopening a legacy_disk datadir" {
    try expectOverridesSurviveReopen(.legacy_disk, .close);
}

test "dev overrides survive reopening a flat_lsm datadir" {
    if (comptime !@import("runtime_full.zig").enabled) return error.SkipZigTest;
    try expectOverridesSurviveReopen(.flat_lsm, .close);
}

test "locally mined blocks and dev overrides survive a crash of a legacy_disk node" {
    try expectOverridesSurviveReopen(.legacy_disk, .crash);
}

test "locally mined blocks and dev overrides survive a crash of a flat_lsm node" {
    if (comptime !@import("runtime_full.zig").enabled) return error.SkipZigTest;
    try expectOverridesSurviveReopen(.flat_lsm, .crash);
}

test "a forkchoice rewind discards dev overrides for good on flat_lsm" {
    if (comptime !@import("runtime_full.zig").enabled) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    var datadir = try fixtures.TmpDatadir.init(allocator);
    defer datadir.deinit(allocator);
    const address = addressOf(recipient);
    const set_balance = "{\"jsonrpc\":\"2.0\",\"id\":5,\"method\":\"anvil_setBalance\",\"params\":[\"" ++ recipient ++ "\",\"0x4321\"]}";
    {
        var rt = try fixtures.openFull(allocator, datadir.path);
        defer rt.deinit();
        try send(allocator, &rt, mine_one);
        const target = rt.blockchain.getCanonicalHash(1).?;
        // Block 2 consumes the override. The saved record still names block 1.
        try send(allocator, &rt, set_balance);
        try send(allocator, &rt, mine_one);
        try std.testing.expectEqual(@as(u256, 0x4321), try rt.state.getBalance(address));

        try fixtures.EngineRpc.init(&rt).expectStatus(allocator, target, null, null, "\"VALID\"");
        try std.testing.expectEqual(@as(u64, 1), rt.head_block_number);
        try std.testing.expectEqual(@as(u256, 0), try rt.state.getBalance(address));
    }
    var rt = try fixtures.openFull(allocator, datadir.path);
    defer rt.deinit();
    try std.testing.expectEqual(@as(u64, 1), rt.head_block_number);
    try std.testing.expectEqual(@as(u256, 0), try rt.state.getBalance(address));
}
