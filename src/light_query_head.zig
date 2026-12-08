const std = @import("std");
const runtime = @import("node/runtime.zig");
const rpc = @import("rpc/parse.zig");
const blob_fee = @import("blob_fee.zig");
const primitives = @import("primitives");

pub const Selector = union(enum) {
    number: runtime.LightReadSelector,
    hash: [32]u8,

    pub fn parse(v: std.json.Value, allow_hash: bool) !Selector {
        if (v == .string and allow_hash and rpc.isHash32(v.string)) return .{ .hash = try rpc.parseHash32Value(v) };
        const selector = try rpc.parseLightBlockSelectorValue(v);
        return .{ .number = switch (selector) {
            .number => |n| .{ .number = n },
            .earliest => .earliest,
            .safe => .safe,
            .finalized => .finalized,
            .latest => .latest,
            .pending => return error.ModeUnsupported,
        } };
    }

    pub fn resolve(self: Selector, rt: *const runtime.NodeRuntime) !runtime.LightReadHead {
        const head = switch (self) {
            .hash => |h| try rt.resolveLightBlockHash(h),
            .number => |tag| blk: {
                if (tag == .number and tag.number != 0) {
                    const latest = (try rt.resolveLightReadHead(.latest)).block_number;
                    if (tag.number > latest or latest - tag.number > runtime.LIGHT_RETAINED_HISTORY_BACKTRACK)
                        return error.InvalidParams;
                }
                break :blk try rt.resolveLightReadHead(tag);
            },
        };
        const e = head.execution orelse return error.ProofVerifyFailed;
        if (std.mem.allEqual(u8, &e.block_hash, 0) or e.block_number != head.block_number)
            return error.ProofVerifyFailed;
        if (!std.mem.eql(u8, &e.state_root, &head.state_root)) return error.ProofVerifyFailed;
        return head;
    }
};

pub fn ready(rt: *runtime.NodeRuntime) !void {
    if (!rt.isLightReady()) return error.LightNotReady;
    try rt.refreshLightSyncForRequest();
    if (!rt.isLightReady()) return error.LightNotReady;
}

pub fn executionFork(
    network: runtime.LightNetwork,
    execution: primitives.LightClientHeader.LightClientHeader.ExecutionPayloadHeaderFields,
) primitives.Hardfork {
    const cfg = network.executionConfig();
    return switch (execution.fork) {
        .bellatrix => .MERGE,
        .capella => .SHANGHAI,
        .deneb, .electra => if (execution.timestamp >= cfg.osaka_timestamp)
            .OSAKA
        else if (execution.timestamp >= cfg.prague_timestamp)
            .PRAGUE
        else
            .CANCUN,
    };
}

pub fn blobPrice(
    network: runtime.LightNetwork,
    execution: primitives.LightClientHeader.LightClientHeader.ExecutionPayloadHeaderFields,
) u256 {
    if (!execution.fork.hasBlobGasFields()) return 0;
    const fork = executionFork(network, execution);
    const params = blob_fee.blobParamsForFork(network.executionConfig(), fork, execution.timestamp);
    return params.baseFee(execution.excess_blob_gas);
}

test "light query selectors distinguish unsupported pending and malformed selectors" {
    try std.testing.expectError(error.ModeUnsupported, Selector.parse(.{ .string = "pending" }, true));
    try std.testing.expectError(error.InvalidParams, Selector.parse(.{ .string = "0x001" }, true));
    const hash = try Selector.parse(.{ .string = "0x" ++ (std.mem.asBytes(&@as([32][2]u8, @splat("ab".*)))) }, true);
    try std.testing.expectEqual(@as([32]u8, @splat(0xab)), hash.hash);
}

test "light query blob pricing changes at the network BPO timestamp" {
    var e = std.mem.zeroes(primitives.LightClientHeader.LightClientHeader.ExecutionPayloadHeaderFields);
    e.fork = .electra;
    e.timestamp = 1761017183;
    e.excess_blob_gas = 16_000_000;
    const before = blobPrice(.sepolia, e);
    e.timestamp += 1;
    const after = blobPrice(.sepolia, e);
    try std.testing.expect(after < before);
    try std.testing.expectEqual(before, blobPrice(.hoodi, e));
    e.fork = .capella;
    try std.testing.expectEqual(@as(u256, 0), blobPrice(.sepolia, e));
}

test "light query executionFork derives Prague/Osaka from verified timestamp even if wire tag says deneb" {
    var e = std.mem.zeroes(primitives.LightClientHeader.LightClientHeader.ExecutionPayloadHeaderFields);
    e.fork = .deneb;
    e.timestamp = runtime.LightNetwork.mainnet.executionConfig().prague_timestamp;
    try std.testing.expectEqual(primitives.Hardfork.PRAGUE, executionFork(.mainnet, e));
    e.timestamp = runtime.LightNetwork.mainnet.executionConfig().osaka_timestamp;
    try std.testing.expectEqual(primitives.Hardfork.OSAKA, executionFork(.mainnet, e));
}
