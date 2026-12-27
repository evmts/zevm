const std = @import("std");
const jsonrpc = @import("jsonrpc");
const dispatcher = @import("dispatcher.zig");

fn failingMethodHandler(allocator: std.mem.Allocator, method_name: []const u8, params: ?std.json.Value) anyerror!std.json.Value {
    _ = allocator;
    _ = method_name;
    _ = params;
    return error.HandlerFailed;
}

test "zevm imports voltaire jsonrpc module" {
    try std.testing.expect(@hasDecl(jsonrpc, "eth"));
    try std.testing.expect(@hasDecl(jsonrpc, "debug"));
    try std.testing.expect(@hasDecl(jsonrpc, "engine"));
    try std.testing.expect(@hasDecl(jsonrpc, "envelope"));
}

test "dispatch unknown method returns -32601" {
    var request = jsonrpc.envelope.RequestEnvelope{
        .jsonrpc = try std.testing.allocator.dupe(u8, "2.0"),
        .id = .{ .integer = 1 },
        .method = try std.testing.allocator.dupe(u8, "no_such_method"),
        .params = null,
    };
    defer request.deinit(std.testing.allocator);

    const handlers = dispatcher.HandlerRegistry{};
    const response = try dispatcher.dispatch(std.testing.allocator, request, &handlers);

    try std.testing.expect(response.error_value != null);
    try std.testing.expectEqual(@as(i32, jsonrpc.envelope.ErrorCode.METHOD_NOT_FOUND), response.error_value.?.code);
}

test "dispatch unknown prefixed methods return -32601" {
    const handlers = dispatcher.HandlerRegistry{};
    const methods = [_][]const u8{
        "zevm_noSuchMethod",
        "dev_noSuchMethod",
        "anvil_noSuchMethod",
        "hardhat_noSuchMethod",
        "evm_noSuchMethod",
    };

    for (methods, 0..) |method, index| {
        var request = jsonrpc.envelope.RequestEnvelope{
            .jsonrpc = try std.testing.allocator.dupe(u8, "2.0"),
            .id = .{ .integer = @intCast(index + 10) },
            .method = try std.testing.allocator.dupe(u8, method),
            .params = null,
        };
        defer request.deinit(std.testing.allocator);

        const response = try dispatcher.dispatch(std.testing.allocator, request, &handlers);
        try std.testing.expect(response.error_value != null);
        try std.testing.expectEqual(@as(i32, jsonrpc.envelope.ErrorCode.METHOD_NOT_FOUND), response.error_value.?.code);
    }
}

test "dispatch recognized eth/debug/engine method with no handler returns -32601" {
    const handlers = dispatcher.HandlerRegistry{};

    {
        var request = jsonrpc.envelope.RequestEnvelope{
            .jsonrpc = try std.testing.allocator.dupe(u8, "2.0"),
            .id = .{ .integer = 11 },
            .method = try std.testing.allocator.dupe(u8, "eth_blockNumber"),
            .params = null,
        };
        defer request.deinit(std.testing.allocator);

        const response = try dispatcher.dispatch(std.testing.allocator, request, &handlers);
        try std.testing.expect(response.error_value != null);
        try std.testing.expectEqual(@as(i32, jsonrpc.envelope.ErrorCode.METHOD_NOT_FOUND), response.error_value.?.code);
    }

    {
        var request = jsonrpc.envelope.RequestEnvelope{
            .jsonrpc = try std.testing.allocator.dupe(u8, "2.0"),
            .id = .{ .integer = 12 },
            .method = try std.testing.allocator.dupe(u8, "debug_getBadBlocks"),
            .params = null,
        };
        defer request.deinit(std.testing.allocator);

        const response = try dispatcher.dispatch(std.testing.allocator, request, &handlers);
        try std.testing.expect(response.error_value != null);
        try std.testing.expectEqual(@as(i32, jsonrpc.envelope.ErrorCode.METHOD_NOT_FOUND), response.error_value.?.code);
    }

    {
        var params_array = std.json.Array.init(std.testing.allocator);
        defer params_array.deinit();
        try params_array.append(.null);

        var request = jsonrpc.envelope.RequestEnvelope{
            .jsonrpc = try std.testing.allocator.dupe(u8, "2.0"),
            .id = .{ .integer = 13 },
            .method = try std.testing.allocator.dupe(u8, "engine_exchangeCapabilities"),
            .params = .{ .array = params_array },
        };
        defer request.deinit(std.testing.allocator);

        const response = try dispatcher.dispatch(std.testing.allocator, request, &handlers);
        try std.testing.expect(response.error_value != null);
        try std.testing.expectEqual(@as(i32, jsonrpc.envelope.ErrorCode.METHOD_NOT_FOUND), response.error_value.?.code);
    }

    {
        var request = jsonrpc.envelope.RequestEnvelope{
            .jsonrpc = try std.testing.allocator.dupe(u8, "2.0"),
            .id = .{ .integer = 14 },
            .method = try std.testing.allocator.dupe(u8, "zevm_reset"),
            .params = null,
        };
        defer request.deinit(std.testing.allocator);

        const response = try dispatcher.dispatch(std.testing.allocator, request, &handlers);
        try std.testing.expect(response.error_value != null);
        try std.testing.expectEqual(@as(i32, jsonrpc.envelope.ErrorCode.METHOD_NOT_FOUND), response.error_value.?.code);
    }
}

test "dispatch invalid params shape returns -32602" {
    const params_array = std.json.Array.init(std.testing.allocator);

    var request = jsonrpc.envelope.RequestEnvelope{
        .jsonrpc = try std.testing.allocator.dupe(u8, "2.0"),
        .id = .{ .integer = 21 },
        .method = try std.testing.allocator.dupe(u8, "eth_getBalance"),
        .params = .{ .array = params_array },
    };
    defer request.deinit(std.testing.allocator);

    const handlers = dispatcher.HandlerRegistry{};
    const response = try dispatcher.dispatch(std.testing.allocator, request, &handlers);

    try std.testing.expect(response.error_value != null);
    try std.testing.expectEqual(@as(i32, jsonrpc.envelope.ErrorCode.INVALID_PARAMS), response.error_value.?.code);
}

test "dispatch validates zevm_setRpcUrl params" {
    var request = jsonrpc.envelope.RequestEnvelope{
        .jsonrpc = try std.testing.allocator.dupe(u8, "2.0"),
        .id = .{ .integer = 22 },
        .method = try std.testing.allocator.dupe(u8, "zevm_setRpcUrl"),
        .params = .{ .array = std.json.Array.init(std.testing.allocator) },
    };
    defer request.deinit(std.testing.allocator);

    const handlers = dispatcher.HandlerRegistry{};
    const response = try dispatcher.dispatch(std.testing.allocator, request, &handlers);
    try std.testing.expect(response.error_value != null);
    try std.testing.expectEqual(@as(i32, jsonrpc.envelope.ErrorCode.INVALID_PARAMS), response.error_value.?.code);
}

test "dispatch handler failure maps to -32603" {
    var request = jsonrpc.envelope.RequestEnvelope{
        .jsonrpc = try std.testing.allocator.dupe(u8, "2.0"),
        .id = .{ .integer = 31 },
        .method = try std.testing.allocator.dupe(u8, "eth_blockNumber"),
        .params = null,
    };
    defer request.deinit(std.testing.allocator);

    const handlers = dispatcher.HandlerRegistry{
        .on_method = &failingMethodHandler,
    };

    const response = try dispatcher.dispatch(std.testing.allocator, request, &handlers);

    try std.testing.expect(response.error_value != null);
    try std.testing.expectEqual(@as(i32, jsonrpc.envelope.ErrorCode.INTERNAL_ERROR), response.error_value.?.code);
}

test "dispatch preserves integer|string|null id in error responses" {
    const handlers = dispatcher.HandlerRegistry{};

    {
        var request = jsonrpc.envelope.RequestEnvelope{
            .jsonrpc = try std.testing.allocator.dupe(u8, "2.0"),
            .id = .{ .integer = 100 },
            .method = try std.testing.allocator.dupe(u8, "unknown"),
            .params = null,
        };
        defer request.deinit(std.testing.allocator);

        const response = try dispatcher.dispatch(std.testing.allocator, request, &handlers);
        try std.testing.expect(response.id != null);
        try std.testing.expect(response.id.? == .integer);
        try std.testing.expectEqual(@as(i64, 100), response.id.?.integer);
    }

    {
        var request = jsonrpc.envelope.RequestEnvelope{
            .jsonrpc = try std.testing.allocator.dupe(u8, "2.0"),
            .id = .{ .string = try std.testing.allocator.dupe(u8, "req-abc") },
            .method = try std.testing.allocator.dupe(u8, "unknown"),
            .params = null,
        };
        defer request.deinit(std.testing.allocator);

        const response = try dispatcher.dispatch(std.testing.allocator, request, &handlers);
        try std.testing.expect(response.id != null);
        try std.testing.expect(response.id.? == .string);
        try std.testing.expectEqualStrings("req-abc", response.id.?.string);
    }

    {
        var request = jsonrpc.envelope.RequestEnvelope{
            .jsonrpc = try std.testing.allocator.dupe(u8, "2.0"),
            .id = .{ .null_value = {} },
            .method = try std.testing.allocator.dupe(u8, "unknown"),
            .params = null,
        };
        defer request.deinit(std.testing.allocator);

        const response = try dispatcher.dispatch(std.testing.allocator, request, &handlers);
        try std.testing.expect(response.id != null);
        try std.testing.expect(response.id.? == .null_value);
    }
}

var injected_submission_error: anyerror = error.HandlerFailed;

fn injectedErrorHandler(allocator: std.mem.Allocator, method_name: []const u8, params: ?std.json.Value) anyerror!std.json.Value {
    _ = allocator;
    _ = method_name;
    _ = params;
    return injected_submission_error;
}

test "eth_sendRawTransaction rejections caused by the transaction are -32000 with a reason, not -32603" {
    const allocator = std.testing.allocator;
    const cases = [_]struct { err: anyerror, message: []const u8 }{
        .{ .err = error.NonceMismatch, .message = "nonce too low" },
        .{ .err = error.InsufficientBalance, .message = "insufficient funds for gas * price + value" },
        .{ .err = error.IntrinsicGasExceedsLimit, .message = "intrinsic gas too low" },
        .{ .err = error.BlockGasLimitExceeded, .message = "exceeds block gas limit" },
        .{ .err = error.ChainIdMismatch, .message = "invalid chain id for signer" },
        .{ .err = error.GasPriceBelowMinimum, .message = "transaction underpriced" },
        .{ .err = error.SenderRecoveryFailed, .message = "invalid sender" },
        .{ .err = error.InitcodeTooLarge, .message = "max initcode size exceeded" },
        .{ .err = error.DecodeFailed, .message = "invalid transaction encoding" },
        .{ .err = error.UnsupportedTxType, .message = "transaction type not supported" },
        .{ .err = error.TooManyBlobs, .message = "too many blobs in transaction" },
        .{ .err = error.BlobWrapperVersionMismatch, .message = "blob sidecar version not supported at this fork" },
    };
    const handlers = dispatcher.HandlerRegistry{ .on_method = injectedErrorHandler };
    var params = std.json.Array.init(allocator);
    defer params.deinit();
    try params.append(.{ .string = "0x02" });

    for (cases) |case| {
        injected_submission_error = case.err;
        var request = jsonrpc.envelope.RequestEnvelope{
            .jsonrpc = try allocator.dupe(u8, "2.0"),
            .id = .{ .integer = 7 },
            .method = try allocator.dupe(u8, "eth_sendRawTransaction"),
            .params = .{ .array = params },
        };
        defer request.deinit(allocator);

        const response = try dispatcher.dispatch(allocator, request, &handlers);
        try std.testing.expect(response.error_value != null);
        try std.testing.expectEqual(@as(i32, -32000), response.error_value.?.code);
        try std.testing.expectEqualStrings(case.message, response.error_value.?.message);
    }

    // The same error from an unrelated method stays an internal error.
    injected_submission_error = error.NonceMismatch;
    var other = jsonrpc.envelope.RequestEnvelope{
        .jsonrpc = try allocator.dupe(u8, "2.0"),
        .id = .{ .integer = 8 },
        .method = try allocator.dupe(u8, "eth_chainId"),
        .params = null,
    };
    defer other.deinit(allocator);
    const other_response = try dispatcher.dispatch(allocator, other, &handlers);
    try std.testing.expectEqual(@as(i32, jsonrpc.envelope.ErrorCode.INTERNAL_ERROR), other_response.error_value.?.code);
}
