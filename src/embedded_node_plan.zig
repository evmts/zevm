//! Splits a `zevm_node_begin` request into the items `embedded_node.zig`
//! runs one at a time, and decides which items need a rollback probe.
const std = @import("std");
const rpc_pipeline = @import("rpc/pipeline.zig");

pub const Item = struct {
    request: []const u8,
    /// JSON-encoded request id, used for an error envelope.
    id_json: []const u8,
    notification: bool,
    /// May change snapshot state and read the fork: probe before the real run.
    probe: bool,
};

/// A request split into items. `batch` answers with a JSON array.
pub const Plan = struct {
    arena: std.heap.ArenaAllocator,
    items: []const Item,
    batch: bool,

    pub fn deinit(self: *Plan) void {
        self.arena.deinit();
    }
};

/// Methods that skip the probe and run directly. Reads change no node
/// state, so re-running one after a paused attempt is safe. Filter,
/// subscription, snapshot, and reset methods change state a probe snapshot
/// does not restore (filter tables, snapshot ids) and read no forked state,
/// so they run once. Every other method in a forked node is probed first.
const no_probe_methods = [_][]const u8{
    "eth_chainId",              "net_version",                     "web3_clientVersion",
    "eth_blockNumber",          "eth_getBalance",                  "eth_getCode",
    "eth_getStorageAt",         "eth_getTransactionCount",         "eth_getProof",
    "eth_call",                 "eth_estimateGas",                 "eth_createAccessList",
    "eth_simulateV1",           "eth_getBlockByNumber",            "eth_getBlockByHash",
    "eth_getTransactionByHash", "eth_getTransactionReceipt",       "eth_getLogs",
    "eth_feeHistory",           "eth_gasPrice",                    "eth_maxPriorityFeePerGas",
    "eth_blobBaseFee",          "eth_accounts",                    "eth_syncing",
    "eth_coinbase",             "debug_traceCall",                 "zevm_nodeInfo",
    "anvil_nodeInfo",           "eth_newFilter",                   "eth_newBlockFilter",
    "eth_getFilterChanges",     "eth_newPendingTransactionFilter", "eth_getFilterLogs",
    "eth_uninstallFilter",      "eth_subscribe",                   "eth_unsubscribe",
    "evm_snapshot",             "anvil_snapshot",                  "zevm_snapshot",
    "evm_revert",               "anvil_revert",                    "zevm_revert",
    "anvil_reset",              "hardhat_reset",                   "zevm_reset",
};

/// Splits a batch into items. Input the pipeline rejects as a whole
/// (malformed, over limits, empty or oversized batch) stays one item so the
/// pipeline answers it. Fails only on allocation.
pub fn planRequest(gpa: std.mem.Allocator, raw: []const u8) !Plan {
    var arena = std.heap.ArenaAllocator.init(gpa);
    errdefer arena.deinit();
    const a = arena.allocator();
    const within = rpc_pipeline.withinJsonLimits(
        raw,
        rpc_pipeline.DEFAULT_MAX_JSON_DEPTH,
        rpc_pipeline.DEFAULT_MAX_JSON_VALUES,
    );
    const value: ?std.json.Value = if (!within) null else parseValue(a, raw) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => null,
    };
    const elements: []const std.json.Value = if (value) |v| switch (v) {
        .array => |array| array.items,
        else => &.{},
    } else &.{};
    if (elements.len > 0 and elements.len <= rpc_pipeline.DEFAULT_MAX_BATCH_SIZE) {
        const items = try a.alloc(Item, elements.len);
        for (elements, items) |element, *item| {
            // A nested array is one invalid member. Replaying it verbatim
            // would give the pipeline a second top-level executable batch.
            const raw_item = if (element == .array) "null" else try std.json.Stringify.valueAlloc(a, element, .{});
            item.* = try planItem(a, raw_item, element);
        }
        return .{ .arena = arena, .items = items, .batch = true };
    }
    const items = try a.alloc(Item, 1);
    items[0] = try planItem(a, try a.dupe(u8, raw), value orelse .null);
    return .{ .arena = arena, .items = items, .batch = false };
}

fn parseValue(a: std.mem.Allocator, raw: []const u8) !std.json.Value {
    return std.json.parseFromSliceLeaky(std.json.Value, a, raw, .{});
}

fn planItem(a: std.mem.Allocator, request: []const u8, value: std.json.Value) !Item {
    var item = Item{ .request = request, .id_json = "null", .notification = false, .probe = false };
    if (value != .object) return item;
    const raw_id = value.object.get("id");
    if (raw_id) |id| {
        item.id_json = try std.json.Stringify.valueAlloc(a, id, .{});
    }
    const method = rpc_pipeline.requestMethod(value.object) orelse return item;
    item.notification = raw_id == null;
    item.probe = for (no_probe_methods) |name| {
        if (std.mem.eql(u8, name, method)) break false;
    } else true;
    return item;
}

test "planRequest splits a batch and probes only state-changing methods" {
    const raw = "[{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"eth_newBlockFilter\"}," ++
        "{\"jsonrpc\":\"2.0\",\"id\":\"a\",\"method\":\"evm_mine\"}," ++
        "{\"jsonrpc\":\"2.0\",\"method\":\"eth_chainId\"},7]";
    var plan = try planRequest(std.testing.allocator, raw);
    defer plan.deinit();
    try std.testing.expect(plan.batch);
    try std.testing.expectEqual(@as(usize, 4), plan.items.len);
    try std.testing.expect(!plan.items[0].probe);
    try std.testing.expectEqualStrings("1", plan.items[0].id_json);
    try std.testing.expect(plan.items[1].probe);
    try std.testing.expectEqualStrings("\"a\"", plan.items[1].id_json);
    try std.testing.expect(plan.items[2].notification and !plan.items[2].probe);
    try std.testing.expectEqualStrings("7", plan.items[3].request);
}

test "planRequest does not silence or probe malformed request objects" {
    const raw =
        \\[{},{"method":"evm_mine"},{"jsonrpc":"1.0","method":"evm_mine"},{"jsonrpc":"2.0","method":false},{"id":4}]
    ;
    var plan = try planRequest(std.testing.allocator, raw);
    defer plan.deinit();
    try std.testing.expectEqual(@as(usize, 5), plan.items.len);
    try std.testing.expectEqualStrings("4", plan.items[4].id_json);
    for (plan.items) |item| {
        try std.testing.expect(!item.notification and !item.probe);
    }
}

test "planRequest keeps malformed and empty batches whole for the pipeline" {
    inline for (.{ "{", "[]", "\"x\"" }) |raw| {
        var plan = try planRequest(std.testing.allocator, raw);
        defer plan.deinit();
        try std.testing.expect(!plan.batch);
        try std.testing.expectEqualStrings(raw, plan.items[0].request);
    }
}

test "planRequest never dispatches a nested batch as a standalone request" {
    const a = std.testing.allocator;
    const raw =
        \\[[{"jsonrpc":"2.0","id":8,"method":"evm_mine"}],[],7,{"jsonrpc":"2.0","method":"eth_chainId"}]
    ;
    var plan = try planRequest(a, raw);
    defer plan.deinit();
    const Handler = struct {
        fn unexpected(_: std.mem.Allocator, _: []const u8, _: ?std.json.Value) anyerror!std.json.Value {
            return error.TestUnexpectedResult;
        }
    };
    const registry = @import("rpc/dispatcher.zig").HandlerRegistry{ .on_method = Handler.unexpected };
    try std.testing.expectEqual(@as(usize, 4), plan.items.len);
    for (plan.items[0..3]) |item| {
        try std.testing.expect(!item.probe and !item.notification);
        const result = (try rpc_pipeline.handleJsonRpcBytes(a, item.request, &registry, .{})).?;
        defer a.free(result);
        try std.testing.expectEqualStrings(
            \\{"jsonrpc":"2.0","id":null,"error":{"code":-32600,"message":"Invalid Request"}}
        , result);
    }
    try std.testing.expect(plan.items[3].notification);
}

test "only valid no-id calls disappear from both planner and pipeline (9997720)" {
    const a = std.testing.allocator;
    const registry = @import("rpc/dispatcher.zig").HandlerRegistry{};
    const versions = [_][]const u8{ "null", "2", "\"1.0\"", "\"2.0\"" };
    const methods = [_][]const u8{ "null", "0", "[]", "\"unknown\"" };
    for (versions, 0..) |version, i| {
        for (methods, 0..) |method, j| {
            for ([_][]const u8{ "", ",\"id\":null", ",\"id\":1" }, 0..) |id, k| {
                var buffer: [96]u8 = undefined;
                const raw = try std.fmt.bufPrint(&buffer, "{{\"jsonrpc\":{s},\"method\":{s}{s}}}", .{ version, method, id });
                var plan = try planRequest(a, raw);
                defer plan.deinit();
                const silent = i == 3 and j == 3 and k == 0;
                try std.testing.expectEqual(silent, plan.items[0].notification);
                const response = try rpc_pipeline.handleJsonRpcBytes(a, raw, &registry, .{});
                defer if (response) |bytes| a.free(bytes);
                try std.testing.expectEqual(silent, response == null);
            }
        }
    }
}
