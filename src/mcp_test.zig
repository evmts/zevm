//! Unit and live loopback HTTP proxy tests for `src/mcp.zig`.
const std = @import("std");
const native_net = @import("platform/native/net.zig");
const mcp = @import("mcp.zig");

test "mcp security, MCP 2024-11-05 validation, strict origin allowlist, and live loopback HTTP proxy" {
    if (comptime !mcp.enabled) return;
    const allocator = std.testing.allocator;

    // 1. parseArgs validates flags & handles --help before env loading.
    const help_cfg = try mcp.parseArgs(allocator, &.{"--help"});
    try std.testing.expect(help_cfg.show_help);
    const ro_cfg = try mcp.parseArgs(allocator, &.{ "--read-only", "--allow-arbitrary-urls" });
    try std.testing.expect(ro_cfg.read_only);
    try std.testing.expect(ro_cfg.allow_arbitrary_urls);
    try std.testing.expectError(error.UnknownMcpFlag, mcp.parseArgs(allocator, &.{"--bogus"}));
    try std.testing.expectError(error.MissingMcpFlagValue, mcp.parseArgs(allocator, &.{"--rpc-url"}));

    // 2. Spawn live loopback mock server verifying JWT auth, RPC error -> isError:true, and explicit rpcUrl routing.
    const addr = try native_net.Address.parseIp("127.0.0.1", 0);
    var srv = try addr.listen(.{ .reuse_address = true });
    defer srv.deinit();
    const port = srv.listen_address.getPort();

    const MockNode = struct {
        server: *native_net.Server,
        saw_bearer: bool = false,
        fn run(self: *@This()) void {
            for (0..3) |i| {
                const conn = self.server.accept() catch return;
                defer conn.stream.close();
                var buf: [4096]u8 = undefined;
                const n = conn.stream.read(&buf) catch return;
                const req = buf[0..n];
                const body: []const u8 = switch (i) {
                    0 => blk: {
                        if (std.mem.find(u8, req, "Bearer eyJ") != null) self.saw_bearer = true;
                        break :blk "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"status\":\"VALID\"}}";
                    },
                    1 => "{\"jsonrpc\":\"2.0\",\"id\":1,\"error\":{\"code\":-32000,\"message\":\"reverted\"}}",
                    else => "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"storageEngine\":\"flat_lsm\",\"chainId\":999}}",
                };
                var hdr: [256]u8 = undefined;
                const h = std.fmt.bufPrint(&hdr, "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n", .{body.len}) catch return;
                conn.stream.writeAll(h) catch return;
                conn.stream.writeAll(body) catch return;
            }
        }
    };
    var mock = MockNode{ .server = &srv };
    const t = try std.Thread.spawn(.{}, MockNode.run, .{&mock});
    defer t.join();

    var url_buf: [64]u8 = undefined;
    const url = try std.fmt.bufPrint(&url_buf, "http://127.0.0.1:{d}", .{port});
    const cfg = mcp.McpConfig{
        .rpc_url = url,
        .engine_url = url,
        .metrics_url = "http://127.0.0.1:1",
        .jwt_secret = @as([32]u8, @splat(0x42)),
    };

    // Envelope validation: invalid jsonrpc, non-scalar id never echoed, null id rejected, initialize requires spec fields.
    const bad_ver = (try mcp.handleMessage(allocator, cfg, "{\"jsonrpc\":\"1.0\",\"id\":{},\"method\":\"ping\"}")).?;
    defer allocator.free(bad_ver);
    try std.testing.expect(std.mem.find(u8, bad_ver, "\"id\":null") != null);
    try std.testing.expect(std.mem.find(u8, bad_ver, "\"code\":-32600") != null);

    const null_id = (try mcp.handleMessage(allocator, cfg, "{\"jsonrpc\":\"2.0\",\"id\":null,\"method\":\"ping\"}")).?;
    defer allocator.free(null_id);
    try std.testing.expect(std.mem.find(u8, null_id, "\"code\":-32600") != null);

    const bad_init = (try mcp.handleMessage(allocator, cfg, "{\"jsonrpc\":\"2.0\",\"id\":10,\"method\":\"initialize\",\"params\":{}}")).?;
    defer allocator.free(bad_init);
    try std.testing.expect(std.mem.find(u8, bad_init, "\"code\":-32602") != null);

    // Missing clientInfo.version MUST be rejected per MCP 2024-11-05.
    const no_ver_init = (try mcp.handleMessage(
        allocator,
        cfg,
        "{\"jsonrpc\":\"2.0\",\"id\":15,\"method\":\"initialize\",\"params\":{\"protocolVersion\":\"2024-11-05\",\"capabilities\":{},\"clientInfo\":{\"name\":\"test\"}}}",
    )).?;
    defer allocator.free(no_ver_init);
    try std.testing.expect(std.mem.find(u8, no_ver_init, "\"code\":-32602") != null);

    const good_init = (try mcp.handleMessage(
        allocator,
        cfg,
        "{\"jsonrpc\":\"2.0\",\"id\":11,\"method\":\"initialize\",\"params\":{\"protocolVersion\":\"2024-11-05\",\"capabilities\":{},\"clientInfo\":{\"name\":\"test\",\"version\":\"1.0\"}}}",
    )).?;
    defer allocator.free(good_init);
    try std.testing.expect(std.mem.find(u8, good_init, "\"protocolVersion\":\"2024-11-05\"") != null);

    // --read-only MUST hide mutating tools from tools/list AND block zevm_rpc/zevm_engine_rpc with -32602.
    var read_only_cfg = cfg;
    read_only_cfg.read_only = true;
    const ro_list = (try mcp.handleMessage(
        allocator,
        read_only_cfg,
        "{\"jsonrpc\":\"2.0\",\"id\":20,\"method\":\"tools/list\"}",
    )).?;
    defer allocator.free(ro_list);
    try std.testing.expect(std.mem.find(u8, ro_list, "\"zevm_rpc\"") == null);
    try std.testing.expect(std.mem.find(u8, ro_list, "\"zevm_engine_rpc\"") == null);
    try std.testing.expect(std.mem.find(u8, ro_list, "\"zevm_node_health\"") != null);
    const ro_rpc = (try mcp.handleMessage(
        allocator,
        read_only_cfg,
        "{\"jsonrpc\":\"2.0\",\"id\":16,\"method\":\"tools/call\",\"params\":{\"name\":\"zevm_rpc\",\"arguments\":{\"method\":\"eth_chainId\"}}}",
    )).?;
    defer allocator.free(ro_rpc);
    try std.testing.expect(std.mem.find(u8, ro_rpc, "\"code\":-32602") != null);
    const ro_eng = (try mcp.handleMessage(
        allocator,
        read_only_cfg,
        "{\"jsonrpc\":\"2.0\",\"id\":17,\"method\":\"tools/call\",\"params\":{\"name\":\"zevm_engine_rpc\",\"arguments\":{\"method\":\"engine_exchangeCapabilities\"}}}",
    )).?;
    defer allocator.free(ro_eng);
    try std.testing.expect(std.mem.find(u8, ro_eng, "\"code\":-32602") != null);
    const ro_cli = (try mcp.handleMessage(
        allocator,
        read_only_cfg,
        "{\"jsonrpc\":\"2.0\",\"id\":18,\"method\":\"tools/call\",\"params\":{\"name\":\"zevm_cli_reference\",\"arguments\":{\"topic\":\"shadow\"}}}",
    )).?;
    defer allocator.free(ro_cli);
    try std.testing.expect(std.mem.find(u8, ro_cli, "\"isError\":false") != null);

    // resources/read MUST return JSON-RPC error -32000 when backend metrics endpoint is unreachable.
    const res_fail = (try mcp.handleMessage(
        allocator,
        cfg,
        "{\"jsonrpc\":\"2.0\",\"id\":19,\"method\":\"resources/read\",\"params\":{\"uri\":\"zevm://node/metrics\"}}",
    )).?;
    defer allocator.free(res_fail);
    try std.testing.expect(std.mem.find(u8, res_fail, "\"code\":-32000") != null);

    // Wrong-typed tool argument MUST return -32602 (never -32603!).
    const bad_topic = (try mcp.handleMessage(
        allocator,
        cfg,
        "{\"jsonrpc\":\"2.0\",\"id\":12,\"method\":\"tools/call\",\"params\":{\"name\":\"zevm_cli_reference\",\"arguments\":{\"topic\":123}}}",
    )).?;
    defer allocator.free(bad_topic);
    try std.testing.expect(std.mem.find(u8, bad_topic, "\"code\":-32602") != null);

    const bad_notif = (try mcp.handleMessage(allocator, cfg, "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"notifications/foo\"}")).?;
    defer allocator.free(bad_notif);
    try std.testing.expect(std.mem.find(u8, bad_notif, "\"code\":-32601") != null);

    const unknown_tool = (try mcp.handleMessage(allocator, cfg, "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"tools/call\",\"params\":{\"name\":\"missing\"}}")).?;
    defer allocator.free(unknown_tool);
    try std.testing.expect(std.mem.find(u8, unknown_tool, "\"code\":-32602") != null);

    const unknown_res = (try mcp.handleMessage(allocator, cfg, "{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"resources/read\",\"params\":{\"uri\":\"zevm://nope\"}}")).?;
    defer allocator.free(unknown_res);
    try std.testing.expect(std.mem.find(u8, unknown_res, "\"code\":-32002") != null);

    // Security 1: engineUrl override MUST be rejected with -32602.
    const hijack = (try mcp.handleMessage(
        allocator,
        cfg,
        "{\"jsonrpc\":\"2.0\",\"id\":5,\"method\":\"tools/call\",\"params\":{\"name\":\"zevm_engine_rpc\",\"arguments\":{\"method\":\"engine_exchangeCapabilities\",\"engineUrl\":\"http://evil.invalid\"}}}",
    )).?;
    defer allocator.free(hijack);
    try std.testing.expect(std.mem.find(u8, hijack, "\"code\":-32602") != null);

    // Security 2: non-loopback SSRF AND unrelated loopback port/path MUST be rejected with -32602!
    const ssrf_remote = (try mcp.handleMessage(
        allocator,
        cfg,
        "{\"jsonrpc\":\"2.0\",\"id\":6,\"method\":\"tools/call\",\"params\":{\"name\":\"zevm_rpc\",\"arguments\":{\"method\":\"eth_chainId\",\"rpcUrl\":\"http://169.254.169.254/latest\"}}}",
    )).?;
    defer allocator.free(ssrf_remote);
    try std.testing.expect(std.mem.find(u8, ssrf_remote, "\"code\":-32602") != null);

    const ssrf_loopback_docker = (try mcp.handleMessage(
        allocator,
        cfg,
        "{\"jsonrpc\":\"2.0\",\"id\":13,\"method\":\"tools/call\",\"params\":{\"name\":\"zevm_metrics\",\"arguments\":{\"metricsUrl\":\"http://127.0.0.1:2375/containers/json?x=\"}}}",
    )).?;
    defer allocator.free(ssrf_loopback_docker);
    try std.testing.expect(std.mem.find(u8, ssrf_loopback_docker, "\"code\":-32602") != null);

    // Security 3: path/query injection on configured origin MUST be rejected with -32602!
    const path_inj_req = try std.fmt.allocPrint(
        allocator,
        "{{\"jsonrpc\":\"2.0\",\"id\":14,\"method\":\"tools/call\",\"params\":{{\"name\":\"zevm_node_health\",\"arguments\":{{\"metricsUrl\":\"{s}/admin?q=1\"}}}}}}",
        .{url},
    );
    defer allocator.free(path_inj_req);
    const path_inj = (try mcp.handleMessage(allocator, cfg, path_inj_req)).?;
    defer allocator.free(path_inj);
    try std.testing.expect(std.mem.find(u8, path_inj, "\"code\":-32602") != null);

    // Live proxy 1: Engine RPC sends signed JWT bearer to operator-configured engine_url.
    const eng_ok = (try mcp.handleMessage(
        allocator,
        cfg,
        "{\"jsonrpc\":\"2.0\",\"id\":7,\"method\":\"tools/call\",\"params\":{\"name\":\"zevm_engine_rpc\",\"arguments\":{\"method\":\"engine_forkchoiceUpdatedV3\",\"params\":[]}}}",
    )).?;
    defer allocator.free(eng_ok);
    try std.testing.expect(std.mem.find(u8, eng_ok, "\"isError\":false") != null);

    // Live proxy 2: Upstream JSON-RPC error MUST return isError:true.
    const rpc_err = (try mcp.handleMessage(
        allocator,
        cfg,
        "{\"jsonrpc\":\"2.0\",\"id\":8,\"method\":\"tools/call\",\"params\":{\"name\":\"zevm_rpc\",\"arguments\":{\"method\":\"eth_call\",\"params\":[]}}}",
    )).?;
    defer allocator.free(rpc_err);
    try std.testing.expect(std.mem.find(u8, rpc_err, "\"isError\":true") != null);

    // Live proxy 3: Explicit configured rpcUrl queries RPC directly and unwraps `.result`.
    const direct_req = try std.fmt.allocPrint(
        allocator,
        "{{\"jsonrpc\":\"2.0\",\"id\":9,\"method\":\"tools/call\",\"params\":{{\"name\":\"zevm_storage_stats\",\"arguments\":{{\"rpcUrl\":\"{s}\"}}}}}}",
        .{url},
    );
    defer allocator.free(direct_req);
    const direct_resp = (try mcp.handleMessage(allocator, cfg, direct_req)).?;
    defer allocator.free(direct_resp);
    try std.testing.expect(std.mem.find(u8, direct_resp, "\"isError\":false") != null);
    try std.testing.expect(std.mem.find(u8, direct_resp, "flat_lsm") != null);
    try std.testing.expect(std.mem.find(u8, direct_resp, "\\\"jsonrpc\\\"") == null);
    try std.testing.expect(mock.saw_bearer);
}

test "mcp BufferedLineReader handles chunked reads, >8 MiB overflow draining, and subsequent valid lines" {
    if (comptime !mcp.enabled) return;
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    {
        const f = try tmp.dir.createFile(std.testing.io, "lines.ndjson", .{});
        defer f.close(std.testing.io);
        try f.writeStreamingAll(std.testing.io, "{\"first\":1}\n");
        const chunk = @as([4096]u8, @splat('A'));
        var written: usize = 0;
        while (written <= mcp.MAX_LINE_BYTES + 128) : (written += chunk.len) {
            try f.writeStreamingAll(std.testing.io, &chunk);
        }
        try f.writeStreamingAll(std.testing.io, "\n{\"after_overflow\":true}\n");
    }

    const rf = try tmp.dir.openFile(std.testing.io, "lines.ndjson", .{});
    defer rf.close(std.testing.io);
    var reader = mcp.BufferedLineReader{ .file = rf };
    var line_buf: std.ArrayList(u8) = .empty;
    defer line_buf.deinit(allocator);

    const r1 = try reader.nextLine(&line_buf, allocator);
    try std.testing.expectEqualStrings("{\"first\":1}", r1.line);

    const r2 = try reader.nextLine(&line_buf, allocator);
    try std.testing.expect(r2 == .too_long);

    const r3 = try reader.nextLine(&line_buf, allocator);
    try std.testing.expectEqualStrings("{\"after_overflow\":true}", r3.line);

    const r4 = try reader.nextLine(&line_buf, allocator);
    try std.testing.expect(r4 == .eof);
}

test "mcp --allow-arbitrary-urls permits alternate loopback rpcUrl while still blocking engineUrl override" {
    if (comptime !mcp.enabled) return;
    const allocator = std.testing.allocator;

    const addr = try native_net.Address.parseIp("127.0.0.1", 0);
    var srv = try addr.listen(.{ .reuse_address = true });
    defer srv.deinit();
    const port = srv.listen_address.getPort();

    const AltMock = struct {
        server: *native_net.Server,
        fn run(self: *@This()) void {
            const conn = self.server.accept() catch return;
            defer conn.stream.close();
            var buf: [2048]u8 = undefined;
            _ = conn.stream.read(&buf) catch return;
            const body = "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":\"0x1\"}";
            var hdr: [256]u8 = undefined;
            const h = std.fmt.bufPrint(&hdr, "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n", .{body.len}) catch return;
            conn.stream.writeAll(h) catch return;
            conn.stream.writeAll(body) catch return;
        }
    };
    var mock = AltMock{ .server = &srv };
    const t = try std.Thread.spawn(.{}, AltMock.run, .{&mock});
    defer t.join();

    const cfg = mcp.McpConfig{
        .rpc_url = "http://127.0.0.1:1",
        .engine_url = "http://127.0.0.1:2",
        .metrics_url = "http://127.0.0.1:3",
        .allow_arbitrary_urls = true,
    };

    const req = try std.fmt.allocPrint(
        allocator,
        "{{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{{\"name\":\"zevm_rpc\",\"arguments\":{{\"method\":\"eth_chainId\",\"rpcUrl\":\"http://127.0.0.1:{d}\"}}}}}}",
        .{port},
    );
    defer allocator.free(req);
    const resp = (try mcp.handleMessage(allocator, cfg, req)).?;
    defer allocator.free(resp);
    try std.testing.expect(std.mem.find(u8, resp, "\"isError\":false") != null);
    try std.testing.expect(std.mem.find(u8, resp, "0x1") != null);

    // Even with --allow-arbitrary-urls, engineUrl override MUST remain strictly forbidden!
    const eng_hijack = (try mcp.handleMessage(
        allocator,
        cfg,
        "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tools/call\",\"params\":{\"name\":\"zevm_engine_rpc\",\"arguments\":{\"method\":\"engine_exchangeCapabilities\",\"engineUrl\":\"http://127.0.0.1:9999\"}}}",
    )).?;
    defer allocator.free(eng_hijack);
    try std.testing.expect(std.mem.find(u8, eng_hijack, "\"code\":-32602") != null);
}
