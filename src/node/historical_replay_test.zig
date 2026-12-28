//! Past-block reads that no history record answers replay blocks. These tests
//! compare each replayed block with the values read while it was the head and
//! with the state root its own header commits to.
const std = @import("std");
const primitives = @import("primitives");
const runtime = @import("runtime.zig");
const history_index = @import("history_index.zig");
const block_builder = @import("../block_builder.zig");
const dispatcher = @import("../rpc/dispatcher.zig");
const dispatch_wiring = @import("../rpc/dispatch_wiring.zig");
const pipeline = @import("../rpc/pipeline.zig");
const server = @import("../rpc/server.zig");

/// Dev account 0, the default block beneficiary.
const coinbase = "0xf39fd6e51aad88f6f4ce6ab8827279cfffb92266";
/// Dev account 1.
const funder = "0x70997970c51812dc3a010c7d01b50e0d17dc79c8";
/// No key: it can only send while impersonated.
const keyless = "0xabababababababababababababababababababab";
const payee = "0x00000000000000000000000000000000000000b0";
/// CREATE address of the funder's first transaction (nonce 0).
const recorder = "0x8464135c8f25da09e49bc8782676a84730c318bc";
/// With empty calldata `SSTORE(0, CALLER)`, otherwise `return SLOAD(0)`.
const recorder_code = "3615600d575f545f5260205ff35b335f5500";
const recorder_init = "0x71" ++ recorder_code ++ "5f526012600ef3";
const one_ether = "\"0xde0b6b3a7640000\"";

fn request(comptime method: []const u8, comptime params: []const u8) []const u8 {
    return "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"" ++ method ++ "\",\"params\":[" ++ params ++ "]}";
}

fn transfer(comptime from: []const u8, comptime to: []const u8, comptime value: []const u8) []const u8 {
    return request(
        "eth_sendTransaction",
        "{\"from\":\"" ++ from ++ "\",\"to\":\"" ++ to ++ "\",\"value\":" ++ value ++ "}",
    );
}

fn record(comptime from: []const u8) []const u8 {
    return request(
        "eth_sendTransaction",
        "{\"from\":\"" ++ from ++ "\",\"to\":\"" ++ recorder ++ "\",\"gas\":\"0x30000\"}",
    );
}

const deploy = request(
    "eth_sendTransaction",
    "{\"from\":\"" ++ funder ++ "\",\"data\":\"" ++ recorder_init ++ "\",\"gas\":\"0x30000\"}",
);
const impersonate = request("hardhat_impersonateAccount", "\"" ++ keyless ++ "\"");
const mine = request("anvil_mine", "\"0x1\"");
/// More than any dev account holds at genesis.
const large_balance = "\"0xd3c21bcecceda1000000\"";
const large_payment = "\"0x152d02c7e14af6800000\"";

/// Keyless account funded by a transaction, so no dev override is involved.
const impersonated_chain = [_][]const u8{
    deploy,          transfer(funder, keyless, one_ether),   impersonate,
    record(keyless), transfer(keyless, payee, "\"0x1234\""), mine,
};

fn addressOf(comptime hex: []const u8) primitives.Address {
    const bytes = comptime blk: {
        var out: [20]u8 = undefined;
        _ = std.fmt.hexToBytes(&out, hex[2..]) catch unreachable;
        break :blk out;
    };
    return .{ .bytes = bytes };
}

fn send(rt: *runtime.NodeRuntime, body: []const u8) !void {
    const allocator = std.testing.allocator;
    var handlers = dispatcher.HandlerRegistry{};
    dispatch_wiring.install(&handlers, rt);
    const response = (try pipeline.handleJsonRpcBytes(allocator, body, &handlers, .{})) orelse
        return error.MissingResponse;
    defer allocator.free(response);
    if (std.mem.find(u8, response, "\"error\"") != null) {
        std.log.err("rpc error for {s}: {s}", .{ body, response });
        return error.RpcFailed;
    }
}

const Observation = struct {
    balances: [4]u256,
    nonces: [4]u64,
    recorded_caller: u256,

    fn take(state: anytype) !Observation {
        var seen: Observation = undefined;
        inline for (.{ coinbase, funder, keyless, payee }, 0..) |hex, i| {
            seen.balances[i] = try state.getBalance(addressOf(hex));
            seen.nonces[i] = try state.getNonce(addressOf(hex));
        }
        seen.recorded_caller = try state.getStorage(addressOf(recorder), 0);
        return seen;
    }
};

const Observations = std.ArrayList(Observation);

/// Sends each request and observes every new block while it is the head.
fn run(rt: *runtime.NodeRuntime, seen: *Observations, bodies: []const []const u8) !void {
    const allocator = std.testing.allocator;
    if (seen.items.len == 0) try seen.append(allocator, try Observation.take(&rt.state));
    for (bodies) |body| {
        const head = rt.head_block_number;
        try send(rt, body);
        if (rt.head_block_number == head) continue;
        try std.testing.expectEqual(head + 1, rt.head_block_number);
        try seen.append(allocator, try Observation.take(&rt.state));
    }
}

fn expectBlockState(rt: *runtime.NodeRuntime, number: u64, expected: Observation, state: anytype) !void {
    try std.testing.expectEqual(expected, try Observation.take(state));
    const block = rt.blockchain.getBlockByNumberLocal(number) orelse return error.TestMissingBlock;
    const root = try block_builder.computeStateRoot(std.testing.allocator, state);
    try std.testing.expectEqualSlices(u8, &block.header.state_root, &root);
}

/// Descending reads rebuild every block, ascending reads extend the cache.
fn expectPastBlocks(rt: *runtime.NodeRuntime, seen: []const Observation) !void {
    const head = rt.head_block_number;
    try std.testing.expectEqual(head + 1, seen.len);
    var step: u64 = 0;
    while (step < 2 * head) : (step += 1) {
        const number = if (step < head) head - 1 - step else step - head;
        try std.testing.expect(!try history_index.covers(rt, number));
        try expectBlockState(rt, number, seen[number], try rt.readStateAtBlock(number));

        var by_number = try rt.replayStateToBlock(number);
        defer by_number.deinit();
        try expectBlockState(rt, number, seen[number], &by_number);
        const hash = rt.blockchain.getCanonicalHash(number) orelse return error.TestMissingBlock;
        var by_hash = try rt.replayStateToBlockHash(hash);
        defer by_hash.deinit();
        try expectBlockState(rt, number, seen[number], &by_hash);
    }
}

test "past-block reads replay an impersonated transaction with its recorded sender" {
    // The coinbase nonce matches the impersonated nonce in the first chain and
    // not in the second, where a guessed sender fails instead of misreading.
    const chains = [_][]const []const u8{
        &impersonated_chain,
        &([_][]const u8{transfer(coinbase, payee, "\"0x1\"")} ++ impersonated_chain),
    };
    for (chains) |bodies| {
        var rt = try runtime.NodeRuntime.init(std.testing.allocator, null);
        defer rt.deinit();
        var seen: Observations = .empty;
        defer seen.deinit(std.testing.allocator);
        try run(&rt, &seen, bodies);
        const caller = std.mem.readInt(u160, &addressOf(keyless).bytes, .big);
        try std.testing.expectEqual(@as(u256, caller), seen.items[seen.items.len - 1].recorded_caller);
        try expectPastBlocks(&rt, seen.items);
    }
}

test "past-block reads resume from the state saved when a dev override preceded a block" {
    // The last transaction of each chain is invalid or behaves differently
    // without the override before it.
    const chains = [_][]const []const u8{
        // The usual impersonation recipe: fund the account, impersonate, send.
        &.{
            deploy,      request("anvil_setBalance", "\"" ++ keyless ++ "\"," ++ large_balance),
            impersonate, record(keyless),
            mine,        transfer(keyless, payee, large_payment),
        },
        &.{
            transfer(coinbase, payee, "\"0x1\""),
            request("hardhat_setBalance", "\"" ++ funder ++ "\"," ++ large_balance),
            transfer(funder, payee, large_payment),
        },
        &.{ mine, request("hardhat_setNonce", "\"" ++ funder ++ "\",\"0x7\""), transfer(funder, payee, "\"0x1\"") },
        &.{ mine, request("anvil_setCode", "\"" ++ recorder ++ "\",\"0x" ++ recorder_code ++ "\""), record(funder) },
        &.{
            mine,
            request("anvil_setStorageAt", "\"" ++ recorder ++ "\",\"0x0\",\"0x" ++ (std.mem.asBytes(&@as([31][2]u8, @splat("00".*)))) ++ "2a\""),
            mine,
        },
    };
    for (chains) |bodies| {
        var rt = try runtime.NodeRuntime.init(std.testing.allocator, null);
        defer rt.deinit();
        var seen: Observations = .empty;
        defer seen.deinit(std.testing.allocator);
        try run(&rt, &seen, bodies);
        try run(&rt, &seen, &.{ mine, transfer(coinbase, payee, "\"0x2\""), mine });
        try expectPastBlocks(&rt, seen.items);
    }
}

test "past-block reads follow the restored chain after a snapshot revert" {
    var rt = try runtime.NodeRuntime.init(std.testing.allocator, null);
    defer rt.deinit();
    var seen: Observations = .empty;
    defer seen.deinit(std.testing.allocator);
    try run(&rt, &seen, &impersonated_chain);
    const kept = seen.items.len;
    const snapshot_id = try rt.snapshot();

    const fund_payee = request("anvil_setBalance", "\"" ++ payee ++ "\"," ++ large_balance);
    try run(&rt, &seen, &.{ fund_payee, transfer(keyless, payee, "\"0x5\""), mine });
    try expectPastBlocks(&rt, seen.items);

    try std.testing.expect(try rt.revertToSnapshot(snapshot_id));
    seen.shrinkRetainingCapacity(kept);
    try expectPastBlocks(&rt, seen.items);
    try run(&rt, &seen, &.{ transfer(keyless, payee, "\"0x6\""), fund_payee, mine, mine });
    try expectPastBlocks(&rt, seen.items);
}

test "a replay fails instead of guessing the sender when its receipt is gone" {
    var rt = try runtime.NodeRuntime.init(std.testing.allocator, null);
    defer rt.deinit();
    var seen: Observations = .empty;
    defer seen.deinit(std.testing.allocator);
    try run(&rt, &seen, &impersonated_chain);
    // Block 3 holds the first impersonated transaction.
    rt.receipt_index.removeBlockReceipts(std.testing.allocator, rt.blockchain.getCanonicalHash(3).?);

    try expectBlockState(&rt, 2, seen.items[2], try rt.readStateAtBlock(2));
    for ([_]u64{ 3, 4 }) |number| {
        try std.testing.expectError(error.HistoricalStateUnavailable, rt.readStateAtBlock(number));
        try std.testing.expectError(error.HistoricalStateUnavailable, rt.replayStateToBlock(number));
    }
    // The failed replays leave no half-built state behind.
    try expectBlockState(&rt, 2, seen.items[2], try rt.readStateAtBlock(2));
}

test "a reopened datadir replays impersonated transactions with their stored senders" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmp.dir.realPathFileAlloc(std.testing.io, ".", allocator);
    defer allocator.free(path);
    var seen: Observations = .empty;
    defer seen.deinit(allocator);
    {
        var rt = try runtime.NodeRuntime.init(allocator, .{ .datadir = path, .history_retention = null });
        defer rt.deinit();
        try run(&rt, &seen, &impersonated_chain);
        for (seen.items[0..rt.head_block_number], 0..) |expected, number| {
            try std.testing.expect(try history_index.covers(&rt, number));
            try expectBlockState(&rt, number, expected, try rt.readStateAtBlock(number));
        }
    }
    // Retention zero turns the records off, so the same chain is replayed.
    var rt = try runtime.NodeRuntime.init(allocator, .{ .datadir = path, .history_retention = 0 });
    defer rt.deinit();
    try expectPastBlocks(&rt, seen.items);
}

/// One HTTP POST to the node's own loopback listener.
fn post(url: []const u8, body: []const u8) ![]u8 {
    const allocator = std.testing.allocator;
    var client = std.http.Client{ .allocator = allocator, .io = std.testing.io };
    defer client.deinit();
    var response = std.Io.Writer.Allocating.init(allocator);
    defer response.deinit();
    const reply = try client.fetch(.{
        .location = .{ .url = url },
        .method = .POST,
        .payload = body,
        .keep_alive = false,
        .headers = .{ .content_type = .{ .override = "application/json" } },
        .response_writer = &response.writer,
    });
    try std.testing.expectEqual(std.http.Status.ok, reply.status);
    return response.toOwnedSlice();
}

/// Answers of every state-backed read at `tag`, one response per line.
fn readAll(url: []const u8, tag: []const u8) ![]u8 {
    const allocator = std.testing.allocator;
    const queries = [_][]const u8{
        request("eth_getBalance", "\"" ++ keyless ++ "\",\"{s}\""),
        request("eth_getBalance", "\"" ++ coinbase ++ "\",\"{s}\""),
        request("eth_getTransactionCount", "\"" ++ keyless ++ "\",\"{s}\""),
        request("eth_getTransactionCount", "\"" ++ coinbase ++ "\",\"{s}\""),
        request("eth_getCode", "\"" ++ recorder ++ "\",\"{s}\""),
        request("eth_getStorageAt", "\"" ++ recorder ++ "\",\"0x0\",\"{s}\""),
        request("eth_getProof", "\"" ++ keyless ++ "\",[],\"{s}\""),
        request("eth_getProof", "\"" ++ recorder ++ "\",[\"0x0\"],\"{s}\""),
        request("eth_call", "{\"to\":\"" ++ recorder ++ "\",\"data\":\"0x01\"},\"{s}\""),
    };
    var out = std.ArrayList(u8).empty;
    errdefer out.deinit(allocator);
    for (queries) |template| {
        const body = try std.mem.replaceOwned(u8, allocator, template, "{s}", tag);
        defer allocator.free(body);
        const response = try post(url, body);
        defer allocator.free(response);
        try std.testing.expect(std.mem.find(u8, response, "\"error\"") == null);
        try out.appendSlice(allocator, response);
        try out.append(allocator, '\n');
    }
    return out.toOwnedSlice(allocator);
}

test "loopback JSON-RPC answers for a past block equal the answers it gave as the head" {
    const allocator = std.testing.allocator;
    var rt = try runtime.NodeRuntime.init(allocator, null);
    defer rt.deinit();
    var handlers = dispatcher.HandlerRegistry{};
    dispatch_wiring.install(&handlers, &rt);
    var listener = try server.TestListener.init(allocator, "127.0.0.1", &handlers);
    defer listener.deinit();
    try listener.start();
    var url_buffer: [64]u8 = undefined;
    const url = try std.fmt.bufPrint(&url_buffer, "http://127.0.0.1:{d}/", .{listener.address().getPort()});

    var answers = std.ArrayList([]u8).empty;
    defer {
        for (answers.items) |answer| allocator.free(answer);
        answers.deinit(allocator);
    }
    try answers.append(allocator, try readAll(url, "latest"));
    const recipe = [_][]const u8{
        transfer(coinbase, payee, "\"0x1\""),
        deploy,
        request("anvil_setBalance", "\"" ++ keyless ++ "\"," ++ one_ether),
        impersonate,
        record(keyless),
        transfer(keyless, payee, "\"0x1234\""),
        mine,
    };
    for (recipe) |body| {
        const head = rt.head_block_number;
        const response = try post(url, body);
        defer allocator.free(response);
        try std.testing.expect(std.mem.find(u8, response, "\"error\"") == null);
        if (rt.head_block_number != head) try answers.append(allocator, try readAll(url, "latest"));
    }
    try std.testing.expectEqual(@as(usize, 6), answers.items.len);
    for ([_]usize{ 4, 3, 2, 1, 0, 1, 2, 3, 4 }) |number| {
        var tag_buffer: [20]u8 = undefined;
        const past = try readAll(url, try std.fmt.bufPrint(&tag_buffer, "0x{x}", .{number}));
        defer allocator.free(past);
        try std.testing.expectEqualStrings(answers.items[number], past);
    }
}

test "warm replay skips missing receipts before the nearest override checkpoint" {
    var rt = try runtime.NodeRuntime.init(std.testing.allocator, null);
    defer rt.deinit();
    var seen: Observations = .empty;
    defer seen.deinit(std.testing.allocator);
    try run(&rt, &seen, &impersonated_chain);
    const fund = request("anvil_setBalance", "\"" ++ payee ++ "\"," ++ large_balance);
    try run(&rt, &seen, &.{ fund, mine, mine, mine });
    rt.receipt_index.removeBlockReceipts(std.testing.allocator, rt.blockchain.getCanonicalHash(3).?);

    const target = rt.head_block_number - 1;
    try expectBlockState(&rt, 2, seen.items[2], try rt.readStateAtBlock(2));
    try expectBlockState(&rt, target, seen.items[target], try rt.readStateAtBlock(target));
    var cold = try rt.replayStateToBlock(target);
    defer cold.deinit();
    try expectBlockState(&rt, target, seen.items[target], &cold);
}
