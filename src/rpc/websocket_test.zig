const std = @import("std");
const builtin = @import("builtin");
const native_net = @import("../platform/native/net.zig");
const native_io = @import("../platform/native/io.zig");
const primitives = @import("primitives");
const dispatcher = @import("dispatcher.zig");
const dispatch_wiring = @import("dispatch_wiring.zig");
const runtime = @import("../node/runtime.zig");
const block_builder = @import("../block_builder.zig");
const server = @import("server.zig");

const handshake = "GET / HTTP/1.1\r\nHost: localhost\r\nUpgrade: WebSocket\r\n" ++
    "Connection: keep-alive, Upgrade\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n" ++
    "Sec-WebSocket-Version: 13\r\n";
const logger_address = "0x" ++ (std.mem.asBytes(&@as([19][2]u8, @splat("00".*)))) ++ "10";
const sender = "0xf39fd6e51aad88f6f4ce6ab8827279cfffb92266";

const Client = struct {
    stream: native_net.Stream,
    reader: std.Io.net.Stream.Reader,
    buffer: [4096]u8 = undefined,

    fn connect(self: *Client, address: native_net.Address) !void {
        self.stream = try native_net.tcpConnectToAddress(address);
        errdefer self.stream.close();
        const timeout = if (builtin.os.tag == .windows) @as(u32, 3000) else std.posix.timeval{ .sec = 3, .usec = 0 };
        try native_net.setsockopt(
            self.stream.handle,
            std.posix.SOL.SOCKET,
            std.posix.SO.RCVTIMEO,
            std.mem.asBytes(&timeout),
        );
        self.reader = self.stream.reader(&self.buffer);
    }

    fn upgrade(self: *Client, address: native_net.Address) !void {
        try self.connect(address);
        errdefer self.stream.close();
        try self.stream.writeAll(handshake ++ "\r\n");
        const head = try self.readHead();
        try std.testing.expect(std.mem.startsWith(u8, head, "HTTP/1.1 101 Switching Protocols"));
        try std.testing.expect(std.mem.find(u8, head, "s3pPLMBiTxaQ9kYGzzhZRbK+xOo=") != null);
    }

    fn readHead(self: *Client) ![]const u8 {
        const reader = &self.reader.interface;
        var end: usize = 0;
        while (end < self.buffer.len - 4) : (end += 1) {
            const prefix = try reader.peek(end + 4);
            if (std.mem.eql(u8, prefix[end..], "\r\n\r\n")) {
                reader.toss(prefix.len);
                return prefix;
            }
        }
        return error.InvalidHttpHead;
    }

    fn send(self: *Client, flags: u8, bytes: []const u8) !void {
        const mask = [4]u8{ 4, 3, 2, 1 };
        var header: [14]u8 = undefined;
        header[0] = flags;
        var used: usize = 2;
        if (bytes.len < 126) {
            header[1] = 0x80 | @as(u8, @intCast(bytes.len));
        } else if (bytes.len <= 65535) {
            header[1] = 0xfe;
            std.mem.writeInt(u16, header[2..4], @intCast(bytes.len), .big);
            used = 4;
        } else {
            header[1] = 0xff;
            std.mem.writeInt(u64, header[2..10], bytes.len, .big);
            used = 10;
        }
        @memcpy(header[used..][0..4], &mask);
        const masked = try std.testing.allocator.dupe(u8, bytes);
        defer std.testing.allocator.free(masked);
        for (masked, 0..) |*byte, i| byte.* ^= mask[i % mask.len];
        try self.stream.writeAll(header[0 .. used + 4]);
        try self.stream.writeAll(masked);
    }

    fn receive(self: *Client, flags: u8) ![]u8 {
        const reader = &self.reader.interface;
        try std.testing.expectEqual(flags, try reader.takeByte());
        const marker = try reader.takeByte();
        try std.testing.expect(marker < 128);
        const len: usize = switch (marker) {
            126 => try reader.takeInt(u16, .big),
            127 => @intCast(try reader.takeInt(u64, .big)),
            else => marker,
        };
        const body = try std.testing.allocator.alloc(u8, len);
        errdefer std.testing.allocator.free(body);
        try reader.readSliceAll(body);
        return body;
    }

    fn readJson(self: *Client) !std.json.Parsed(std.json.Value) {
        const body = try self.receive(0x81);
        defer std.testing.allocator.free(body);
        return std.json.parseFromSlice(std.json.Value, std.testing.allocator, body, .{ .allocate = .alloc_always });
    }

    fn rpc(self: *Client, method: []const u8, params: []const u8) !std.json.Parsed(std.json.Value) {
        const request = try std.fmt.allocPrint(
            std.testing.allocator,
            "{{\"jsonrpc\":\"2.0\",\"id\":42,\"method\":\"{s}\",\"params\":{s}}}",
            .{ method, params },
        );
        defer std.testing.allocator.free(request);
        try self.send(0x81, request);
        const response = try self.readJson();
        errdefer response.deinit();
        try std.testing.expectEqual(@as(i64, 42), response.value.object.get("id").?.integer);
        return response;
    }

    fn expectNoFrame(self: *Client) !void {
        try std.testing.expectEqual(@as(usize, 0), self.reader.interface.bufferedLen());
        var fds = [_]native_net.PollFd{.{ .fd = self.stream.handle, .events = native_net.POLL.IN, .revents = 0 }};
        try std.testing.expectEqual(@as(usize, 0), try native_net.poll(&fds, 80));
    }
};

fn notification(value: std.json.Value, subscription_id: []const u8) !std.json.Value {
    try std.testing.expectEqualStrings("eth_subscription", value.object.get("method").?.string);
    const params = value.object.get("params").?.object;
    try std.testing.expectEqualStrings(subscription_id, params.get("subscription").?.string);
    return params.get("result").?;
}

fn submit(client: *Client, comptime data: []const u8) !std.json.Parsed(std.json.Value) {
    return client.rpc("eth_sendTransaction", "[{\"from\":\"" ++ sender ++ "\",\"to\":\"" ++ logger_address ++
        "\",\"gas\":\"0x186a0\",\"data\":\"" ++ data ++ "\"}]");
}

test "WebSocket upgrades, dispatches fragmented batches, returns pong and echoes close" {
    var rt = try runtime.NodeRuntime.init(std.testing.allocator, null);
    defer rt.deinit();
    var handlers: dispatcher.HandlerRegistry = .{};
    dispatch_wiring.install(&handlers, &rt);
    var listener = try server.TestListener.init(std.testing.allocator, "127.0.0.1", &handlers);
    defer listener.deinit();
    try listener.start();

    var client: Client = undefined;
    try client.upgrade(listener.address());
    defer client.stream.close();
    try client.send(0x01, "[{\"jsonrpc\":\"2.0\",\"id\":1,");
    try client.send(0x89, "hello");
    const pong = try client.receive(0x8a);
    defer std.testing.allocator.free(pong);
    try std.testing.expectEqualStrings("hello", pong);
    try client.send(0x8a, "");
    try client.send(0x80, "\"method\":\"eth_chainId\"},{\"jsonrpc\":\"2.0\",\"method\":\"eth_chainId\"}]");
    const response = try client.readJson();
    defer response.deinit();
    try std.testing.expectEqual(@as(usize, 1), response.value.array.items.len);
    try std.testing.expectEqualStrings("0x7a69", response.value.array.items[0].object.get("result").?.string);
    try client.send(0x88, "\x03\xe8");
    const close = try client.receive(0x88);
    defer std.testing.allocator.free(close);
    try std.testing.expectEqualStrings("\x03\xe8", close);
}

test "WebSocket subscribers receive mined heads, matched logs and pending transaction shapes" {
    const allocator = std.testing.allocator;
    var rt = try runtime.NodeRuntime.init(allocator, .{ .mining_config = .manual });
    defer rt.deinit();
    try rt.setCode(try primitives.Address.fromHex(logger_address), &.{ 0x5f, 0x35, 0x5f, 0x5f, 0xa1, 0x00 });
    var handlers: dispatcher.HandlerRegistry = .{};
    dispatch_wiring.install(&handlers, &rt);
    var listener = try server.TestListener.init(allocator, "127.0.0.1", &handlers);
    defer listener.deinit();
    try listener.start();

    var watcher: Client = undefined;
    try watcher.upgrade(listener.address());
    defer watcher.stream.close();
    var producer: Client = undefined;
    try producer.upgrade(listener.address());
    var producer_open = true;
    defer if (producer_open) producer.stream.close();

    const heads = try watcher.rpc("eth_subscribe", "[\"newHeads\"]");
    defer heads.deinit();
    const logs = try watcher.rpc("eth_subscribe", "[\"logs\",{\"address\":\"" ++ logger_address ++
        "\",\"topics\":[\"0x" ++ (std.mem.asBytes(&@as([31][2]u8, @splat("00".*)))) ++ "01\"]}]");
    defer logs.deinit();
    const pending = try watcher.rpc("eth_subscribe", "[\"newPendingTransactions\"]");
    defer pending.deinit();
    const full = try producer.rpc("eth_subscribe", "[\"newPendingTransactions\",true]");
    defer full.deinit();

    const nonmatch = try submit(&producer, "0x" ++ (std.mem.asBytes(&@as([31][2]u8, @splat("00".*)))) ++ "02");
    defer nonmatch.deinit();
    const first_hash = nonmatch.value.object.get("result").?.string;
    const pending_hash = try watcher.readJson();
    defer pending_hash.deinit();
    const pending_obj = try producer.readJson();
    defer pending_obj.deinit();
    try std.testing.expectEqualStrings(first_hash, (try notification(pending_hash.value, id(pending))).string);
    const pending_tx = (try notification(pending_obj.value, id(full))).object;
    try std.testing.expectEqualStrings(first_hash, pending_tx.get("hash").?.string);
    try std.testing.expect(std.ascii.eqlIgnoreCase(sender, pending_tx.get("from").?.string));
    try std.testing.expect(pending_tx.get("blockHash").? == .null);

    var unsubscribe_params: [64]u8 = undefined;
    const unsub = try watcher.rpc(
        "eth_unsubscribe",
        try std.fmt.bufPrint(&unsubscribe_params, "[\"{s}\"]", .{id(pending)}),
    );
    defer unsub.deinit();
    try std.testing.expect(unsub.value.object.get("result").?.bool);
    const matching = try submit(&producer, "0x" ++ (std.mem.asBytes(&@as([31][2]u8, @splat("00".*)))) ++ "01");
    defer matching.deinit();
    const pending_full = try producer.readJson();
    defer pending_full.deinit();
    try watcher.expectNoFrame();

    const mined = try producer.rpc("evm_mine", "[]");
    defer mined.deinit();
    try std.testing.expect(mined.value.object.contains("result"));
    const head_frame = try watcher.readJson();
    defer head_frame.deinit();
    const head = (try notification(head_frame.value, id(heads))).object;
    try std.testing.expectEqualStrings("0x1", head.get("number").?.string);
    try std.testing.expect(!head.contains("transactions"));
    const log_frame = try watcher.readJson();
    defer log_frame.deinit();
    const entry = (try notification(log_frame.value, id(logs))).object;
    try std.testing.expectEqualStrings(logger_address, entry.get("address").?.string);
    const matching_tx_hash = matching.value.object.get("result").?.string;
    try std.testing.expectEqualStrings(matching_tx_hash, entry.get("transactionHash").?.string);
    try std.testing.expectEqualStrings(head.get("hash").?.string, entry.get("blockHash").?.string);
    try watcher.expectNoFrame();

    producer.stream.close();
    producer_open = false;
    var remaining: usize = 100;
    while (listener.activeConnectionCountForTest() != 1 and remaining != 0) : (remaining -= 1) {
        native_io.sleep(5 * std.time.ns_per_ms);
    }
    try std.testing.expectEqual(@as(usize, 1), listener.activeConnectionCountForTest());
    listener.stop();
    try std.testing.expect(!rt.rpc_subscriptions.hasClients());
    try std.testing.expectEqual(@as(usize, 0), listener.activeConnectionCountForTest());
}

fn id(response: std.json.Parsed(std.json.Value)) []const u8 {
    return response.value.object.get("result").?.string;
}

test "WebSocket limits reject unmasked and oversized messages and enforce Host and Origin" {
    var handlers: dispatcher.HandlerRegistry = .{};
    var listener = try server.TestListener.initWithLimits(std.testing.allocator, "127.0.0.1", &handlers, .{
        .max_body_bytes = 8,
    });
    defer listener.deinit();
    try listener.start();

    const credentials = .{
        .{ "GET / HTTP/1.1\r\nHost: localhost\r\n\r\n", "HTTP/1.1 405" },
        .{ handshake ++ "Host: localhost\r\n\r\n", "HTTP/1.1 400" },
        .{ handshake ++ "Origin: https://other.example\r\n\r\n", "HTTP/1.1 403" },
        .{ handshake ++ "Sec-WebSocket-Version: 12\r\n\r\n", "HTTP/1.1 400" },
    };
    inline for (credentials) |case| {
        var client: Client = undefined;
        try client.connect(listener.address());
        defer client.stream.close();
        try client.stream.writeAll(case[0]);
        try std.testing.expect(std.mem.startsWith(u8, try client.readHead(), case[1]));
    }

    const invalid = .{
        .{ "\x81\x00", "\x03\xea" },
        .{ "\x81\x89", "\x03\xf1" },
    };
    inline for (invalid) |case| {
        var client: Client = undefined;
        try client.upgrade(listener.address());
        defer client.stream.close();
        try client.stream.writeAll(case[0]);
        const close = try client.receive(0x88);
        defer std.testing.allocator.free(close);
        try std.testing.expectEqualStrings(case[1], close);
    }

    var client: Client = undefined;
    try client.upgrade(listener.address());
    defer client.stream.close();
    try client.send(0x01, "12345");
    try client.send(0x80, "6789");
    const close = try client.receive(0x88);
    defer std.testing.allocator.free(close);
    try std.testing.expectEqualStrings("\x03\xf1", close);
}

test "newHeads reports Engine promotions in canonical order after import" {
    const allocator = std.testing.allocator;
    var source = try runtime.NodeRuntime.init(allocator, null);
    defer source.deinit();
    try source.mineBlocks(2, 1);

    var rt = try runtime.NodeRuntime.init(allocator, null);
    defer rt.deinit();
    var handlers: dispatcher.HandlerRegistry = .{};
    dispatch_wiring.install(&handlers, &rt);
    var listener = try server.TestListener.init(allocator, "127.0.0.1", &handlers);
    defer listener.deinit();
    try listener.start();

    var watcher: Client = undefined;
    try watcher.upgrade(listener.address());
    defer watcher.stream.close();
    const heads = try watcher.rpc("eth_subscribe", "[\"newHeads\"]");
    defer heads.deinit();

    try importAndPromote(&rt, &source, &watcher);
    for ([_][]const u8{ "0x1", "0x2" }) |number| {
        const frame = try watcher.readJson();
        defer frame.deinit();
        const head = (try notification(frame.value, id(heads))).object;
        try std.testing.expectEqualStrings(number, head.get("number").?.string);
    }
    try watcher.expectNoFrame();
}

fn importAndPromote(rt: *runtime.NodeRuntime, source: *runtime.NodeRuntime, watcher: *Client) !void {
    rt.runtime_mutex.lock();
    defer rt.runtime_mutex.unlock();
    var parent = rt.blockchain.getBlockByNumberLocal(0).?;
    for (1..3) |number| {
        const template = source.blockchain.getBlockByNumberLocal(number).?;
        // The dev miner accepts an initial base-fee override. Engine imports
        // require each child to use the parent-derived EIP-1559 base fee.
        var header = template.header;
        header.parent_hash = parent.hash;
        header.base_fee_per_gas = try block_builder.expectedBaseFeePerGas(&parent.header);
        const block = try primitives.Block.from(&header, &template.body, rt.allocator);
        const result = try rt.importEnginePayloadBlock(block, block.header.requests_hash);
        try std.testing.expectEqual(.valid, result.status);
        parent = block;
    }
    try watcher.expectNoFrame();
    const head = parent.hash;
    try std.testing.expectEqual(.valid, (try rt.setEngineCanonicalHead(head)).status);
    try std.testing.expectEqual(.valid, (try rt.setEngineCanonicalHead(head)).status);
}
