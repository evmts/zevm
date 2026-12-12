//! Light-mode subscription behavior against the in-process fixture chain.
const std = @import("std");
const native_net = @import("platform/native/net.zig");
const native_io = @import("platform/native/io.zig");
const fixture = @import("light_fixture_test.zig");
const subscriptions = @import("rpc/subscriptions.zig");
const dispatcher = @import("rpc/dispatcher.zig");
const dispatch_wiring = @import("rpc/dispatch_wiring.zig");
const server = @import("rpc/server.zig");
const platform = @import("platform/root.zig");
const j = @import("light_query_json.zig");
const primitives = @import("primitives");

fn subscribe(
    manager: *subscriptions.SubscriptionManager,
    client: *subscriptions.Client,
    comptime params_json: []const u8,
) !void {
    const allocator = std.testing.allocator;
    const params = try std.json.parseFromSlice(std.json.Value, allocator, params_json, .{});
    defer params.deinit();
    const id = try manager.subscribeWith(client, allocator, params.value, .{ .allow_pending = false });
    allocator.free(id.string);
}

/// Next queued notification's `params.result`, or null when the queue is empty.
fn takeResult(
    a: std.mem.Allocator,
    manager: *subscriptions.SubscriptionManager,
    client: *subscriptions.Client,
) !?std.json.Value {
    const bytes = (try manager.take(client)) orelse return null;
    defer client.allocator.free(bytes);
    const frame = try std.json.parseFromSliceLeaky(std.json.Value, a, bytes, .{ .allocate = .alloc_always });
    try std.testing.expectEqualStrings("eth_subscription", frame.object.get("method").?.string);
    return frame.object.get("params").?.object.get("result").?;
}

test "light newHeads publishes each verified header once, oldest first, across a gap" {
    var chain: fixture.Chain = undefined;
    try chain.init(std.testing.allocator);
    defer chain.deinit();
    var rt = try fixture.initRuntime(&chain, .{ .checkpoint = chain.checkpoint() });
    defer rt.deinit();
    try rt.startLightSync();

    var scratch = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer scratch.deinit();
    const a = scratch.allocator();
    var client: subscriptions.Client = .{ .allocator = std.testing.allocator };
    rt.rpc_subscriptions.attach(&client);
    defer rt.rpc_subscriptions.detach(&client);
    try subscribe(&rt.rpc_subscriptions, &client, "[\"newHeads\"]");

    // Nothing is published until consensus sync verifies a newer head.
    try rt.advanceLightSync();
    try std.testing.expect((try takeResult(a, &rt.rpc_subscriptions, &client)) == null);

    const first_number = chain.headNumber() + 1;
    try chain.addEmptyBlock();
    const first_hash = chain.headHash();
    try chain.addEmptyBlock();
    try rt.advanceLightSync();

    const first = (try takeResult(a, &rt.rpc_subscriptions, &client)).?;
    try std.testing.expectEqual(first_number, try j.num(u64, first, "number"));
    try std.testing.expectEqual(first_hash, try j.fixed(32, try j.field(first, "hash")));
    try std.testing.expect(!first.object.contains("transactions"));
    try std.testing.expect(first.object.contains("stateRoot") and first.object.contains("requestsHash"));
    const second = (try takeResult(a, &rt.rpc_subscriptions, &client)).?;
    try std.testing.expectEqual(first_number + 1, try j.num(u64, second, "number"));
    try std.testing.expectEqual(chain.headHash(), try j.fixed(32, try j.field(second, "hash")));
    try std.testing.expectEqual(first_hash, try j.fixed(32, try j.field(second, "parentHash")));
    try std.testing.expect((try takeResult(a, &rt.rpc_subscriptions, &client)) == null);

    // Advancing again without a new head publishes nothing.
    chain.advanceClock(12);
    try rt.advanceLightSync();
    try std.testing.expect((try takeResult(a, &rt.rpc_subscriptions, &client)) == null);
}

test "light newHeads withholds a header that fails verification on every execution endpoint" {
    var chain: fixture.Chain = undefined;
    try chain.init(std.testing.allocator);
    defer chain.deinit();
    chain.endpoint("execution.test", .lying);
    var rt = try fixture.initRuntime(&chain, .{ .checkpoint = chain.checkpoint() });
    defer rt.deinit();
    try rt.startLightSync();

    var scratch = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer scratch.deinit();
    var client: subscriptions.Client = .{ .allocator = std.testing.allocator };
    rt.rpc_subscriptions.attach(&client);
    defer rt.rpc_subscriptions.detach(&client);
    try subscribe(&rt.rpc_subscriptions, &client, "[\"newHeads\"]");

    try chain.addEmptyBlock();
    try rt.advanceLightSync();
    try std.testing.expectEqual(chain.headNumber(), rt.head_block_number);
    try std.testing.expect((try takeResult(scratch.allocator(), &rt.rpc_subscriptions, &client)) == null);
}

fn vector(a: std.mem.Allocator, comptime file: []const u8) !std.json.Value {
    const input = std.Io.Dir.cwd().readFileAlloc(native_io.handle(), "lib/execution-apis/tests/" ++ file, a, .limited(1 << 20)) catch |err| switch (err) {
        error.FileNotFound => return error.SkipZigTest,
        else => return err,
    };
    var lines = std.mem.tokenizeScalar(u8, input, '\n');
    while (lines.next()) |line| {
        if (!std.mem.startsWith(u8, line, "<< ")) continue;
        return j.field(try std.json.parseFromSliceLeaky(std.json.Value, a, line[3..], .{}), "result");
    }
    return error.InvalidFixture;
}

test "light logs subscriptions receive receipt-verified logs that match their filter" {
    var scratch = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer scratch.deinit();
    const a = scratch.allocator();
    const block = try vector(a, "eth_getBlockByNumber/get-latest.io");
    const batch = try vector(a, "eth_getBlockReceipts/get-block-receipts-latest.io");
    var execution = std.mem.zeroes(primitives.LightClientHeader.LightClientHeader.ExecutionPayloadHeaderFields);
    execution.fork = .electra;
    execution.block_hash = try j.fixed(32, try j.field(block, "hash"));
    execution.state_root = try j.fixed(32, try j.field(block, "stateRoot"));
    execution.logs_bloom = try j.fixed(256, try j.field(block, "logsBloom"));
    execution.receipts_root = try j.fixed(32, try j.field(block, "receiptsRoot"));
    execution.block_number = try j.num(u64, block, "number");
    execution.base_fee_per_gas = try j.num(u256, block, "baseFeePerGas");

    var expected: usize = 0;
    var address: []const u8 = "";
    for (batch.array.items) |receipt| {
        for ((try j.field(receipt, "logs")).array.items) |entry| {
            const candidate = (try j.field(entry, "address")).string;
            if (address.len == 0) address = candidate;
            if (std.ascii.eqlIgnoreCase(address, candidate)) expected += 1;
        }
    }
    try std.testing.expect(expected > 0);

    var chain: fixture.Chain = undefined;
    try chain.init(std.testing.allocator);
    defer chain.deinit();
    var rt = try fixture.initRuntime(&chain, .{ .checkpoint = chain.checkpoint() });
    defer rt.deinit();
    try rt.startLightSync();

    var matching: subscriptions.Client = .{ .allocator = std.testing.allocator };
    rt.rpc_subscriptions.attach(&matching);
    defer rt.rpc_subscriptions.detach(&matching);
    var other: subscriptions.Client = .{ .allocator = std.testing.allocator };
    rt.rpc_subscriptions.attach(&other);
    defer rt.rpc_subscriptions.detach(&other);
    const filter = try std.fmt.allocPrint(a, "[\"logs\",{{\"address\":\"{s}\"}}]", .{address});
    const params = try std.json.parseFromSliceLeaky(std.json.Value, a, filter, .{});
    _ = try rt.rpc_subscriptions.subscribeWith(&matching, a, params, .{ .allow_pending = false });
    try subscribe(&rt.rpc_subscriptions, &other, "[\"logs\",{\"address\":\"0x" ++ (std.mem.asBytes(&@as([20][2]u8, @splat("ee".*)))) ++ "\"}]");

    try chain.addBlock(
        execution,
        try std.json.Stringify.valueAlloc(a, block, .{}),
        try std.json.Stringify.valueAlloc(a, batch, .{}),
    );
    try rt.advanceLightSync();

    var received: usize = 0;
    while (try takeResult(a, &rt.rpc_subscriptions, &matching)) |entry| : (received += 1) {
        try std.testing.expect(std.ascii.eqlIgnoreCase(address, (try j.field(entry, "address")).string));
        try std.testing.expectEqual(execution.block_hash, try j.fixed(32, try j.field(entry, "blockHash")));
        try std.testing.expect(!(try j.field(entry, "removed")).bool);
    }
    try std.testing.expectEqual(expected, received);
    try std.testing.expect((try takeResult(a, &rt.rpc_subscriptions, &other)) == null);
}

const handshake = "GET / HTTP/1.1\r\nHost: localhost\r\nUpgrade: WebSocket\r\n" ++
    "Connection: keep-alive, Upgrade\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n" ++
    "Sec-WebSocket-Version: 13\r\n\r\n";

const Socket = struct {
    stream: native_net.Stream,
    reader: std.Io.net.Stream.Reader,
    buffer: [8192]u8 = undefined,

    fn upgrade(self: *Socket, address: native_net.Address) !void {
        self.stream = try native_net.tcpConnectToAddress(address);
        errdefer self.stream.close();
        try native_net.setSocketTimeout(self.stream.handle, 10 * std.time.ms_per_s, std.posix.SO.RCVTIMEO);
        self.reader = self.stream.reader(&self.buffer);
        try self.stream.writeAll(handshake);
        const reader = &self.reader.interface;
        var end: usize = 0;
        while (true) : (end += 1) {
            const prefix = try reader.peek(end + 4);
            if (!std.mem.eql(u8, prefix[end..], "\r\n\r\n")) continue;
            try std.testing.expect(std.mem.startsWith(u8, prefix, "HTTP/1.1 101"));
            reader.toss(prefix.len);
            return;
        }
    }

    fn rpc(self: *Socket, a: std.mem.Allocator, method: []const u8, params: []const u8) !std.json.Value {
        const text = try std.fmt.allocPrint(
            a,
            "{{\"jsonrpc\":\"2.0\",\"id\":7,\"method\":\"{s}\",\"params\":{s}}}",
            .{ method, params },
        );
        std.debug.assert(text.len < 126);
        const mask = [4]u8{ 9, 8, 7, 6 };
        const frame = try a.alloc(u8, 6 + text.len);
        frame[0] = 0x81;
        frame[1] = 0x80 | @as(u8, @intCast(text.len));
        @memcpy(frame[2..6], &mask);
        for (text, frame[6..], 0..) |byte, *out, i| out.* = byte ^ mask[i % 4];
        try self.stream.writeAll(frame);
        return self.read(a);
    }

    fn read(self: *Socket, a: std.mem.Allocator) !std.json.Value {
        const reader = &self.reader.interface;
        try std.testing.expectEqual(@as(u8, 0x81), try reader.takeByte());
        const marker = try reader.takeByte();
        const len: usize = switch (marker) {
            126 => try reader.takeInt(u16, .big),
            127 => @intCast(try reader.takeInt(u64, .big)),
            else => marker,
        };
        const body = try a.alloc(u8, len);
        try reader.readSliceAll(body);
        return std.json.parseFromSliceLeaky(std.json.Value, a, body, .{});
    }
};

test "light WebSocket clients follow verified heads in the background and cannot subscribe to pending" {
    var chain: fixture.Chain = undefined;
    try chain.init(std.testing.allocator);
    defer chain.deinit();
    var rt = try fixture.initRuntime(&chain, .{
        .checkpoint = chain.checkpoint(),
        .scheduler = platform.native.scheduler.NativeScheduler.stateless(),
        .advance_on_request = true,
    });
    defer rt.deinit();
    var handlers: dispatcher.HandlerRegistry = .{};
    dispatch_wiring.install(&handlers, &rt);
    var listener = try server.TestListener.init(std.testing.allocator, "127.0.0.1", &handlers);
    defer listener.deinit();
    try listener.start();

    var scratch = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer scratch.deinit();
    const a = scratch.allocator();
    var socket: Socket = undefined;
    try socket.upgrade(listener.address());
    defer socket.stream.close();

    const pending = try socket.rpc(a, "eth_subscribe", "[\"newPendingTransactions\"]");
    try std.testing.expectEqual(@as(i64, -32010), (try j.field(try j.field(pending, "error"), "code")).integer);
    const malformed = try socket.rpc(a, "eth_subscribe", "[\"newHeads\",{}]");
    try std.testing.expectEqual(@as(i64, -32602), (try j.field(try j.field(malformed, "error"), "code")).integer);
    const subscribed = try socket.rpc(a, "eth_subscribe", "[\"newHeads\"]");
    const id = (try j.field(subscribed, "result")).string;

    try rt.startBackgroundServices();
    var waited: usize = 0;
    while (!isReady(&rt) and waited < 500) : (waited += 1) native_io.sleep(10 * std.time.ns_per_ms);
    try std.testing.expect(isReady(&rt));

    try chain.addEmptyBlock();
    const frame = try socket.read(a);
    const notification = try j.field(frame, "params");
    try std.testing.expectEqualStrings(id, (try j.field(notification, "subscription")).string);
    const head = try j.field(notification, "result");
    try std.testing.expectEqual(chain.headNumber(), try j.num(u64, head, "number"));
    try std.testing.expectEqual(chain.headHash(), try j.fixed(32, try j.field(head, "hash")));

    const unsubscribe = try std.fmt.allocPrint(a, "[\"{s}\"]", .{id});
    try std.testing.expect((try j.field(try socket.rpc(a, "eth_unsubscribe", unsubscribe), "result")).bool);
}

fn isReady(rt: *@import("node/runtime.zig").NodeRuntime) bool {
    rt.runtime_mutex.lock();
    defer rt.runtime_mutex.unlock();
    return rt.isLightReady();
}
