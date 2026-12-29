const std = @import("std");
const metrics = @import("metrics.zig");
const runtime_mod = @import("node/runtime.zig");

fn readAllStream(allocator: std.mem.Allocator, stream: std.net.Stream) ![]u8 {
    var resp = std.ArrayList(u8){};
    errdefer resp.deinit(allocator);
    var tmp: [4096]u8 = undefined;
    while (true) {
        const got = try stream.read(&tmp);
        if (got == 0) break;
        try resp.appendSlice(allocator, tmp[0..got]);
    }
    return resp.toOwnedSlice(allocator);
}

fn sendRawHttp(allocator: std.mem.Allocator, addr: std.net.Address, raw_req: []const u8) ![]u8 {
    const stream = try std.net.tcpConnectToAddress(addr);
    defer stream.close();
    // A regression must fail the test instead of deadlocking with the held runtime mutex.
    const timeout = std.posix.timeval{ .sec = 2, .usec = 0 };
    try std.posix.setsockopt(stream.handle, std.posix.SOL.SOCKET, std.posix.SO.RCVTIMEO, std.mem.asBytes(&timeout));
    try stream.writeAll(raw_req);
    return readAllStream(allocator, stream);
}

test "MetricsServer endpoints, loopback/Host checks, split reads, and wildcard deinit" {
    if (comptime !metrics.enabled) return;
    const allocator = std.testing.allocator;
    var rt = try runtime_mod.NodeRuntime.init(allocator, .{});
    defer rt.deinit();
    try std.testing.expect(metrics.isLoopbackAddress(try std.net.Address.parseIp("127.0.0.2", 6060)));
    try std.testing.expect(metrics.isLoopbackAddress(try std.net.Address.parseIp("::1", 6060)));
    try std.testing.expect(!metrics.isLoopbackAddress(try std.net.Address.parseIp("0.0.0.0", 6060)));
    {
        var wild = try metrics.MetricsServer.init(allocator, "0.0.0.0", 0, &rt);
        try wild.start();
        wild.deinit();
    }
    var srv = try metrics.MetricsServer.init(allocator, "localhost", 0, &rt);
    try srv.start();
    defer srv.deinit();
    for ([_][]const u8{ "/metrics", "/healthz", "/readyz", "/debug/otel", "/debug/storage", "/debug/shadow" }) |p| {
        var req_buf: [128]u8 = undefined;
        const req = try std.fmt.bufPrint(&req_buf, "GET {s} HTTP/1.1\r\nHost: localhost\r\n\r\n", .{p});
        const resp = try sendRawHttp(allocator, srv.server.listen_address, req);
        defer allocator.free(resp);
        try std.testing.expect(std.mem.startsWith(u8, resp, "HTTP/1.1 200 OK"));
    }
    {
        const stream = try std.net.tcpConnectToAddress(srv.server.listen_address);
        defer stream.close();
        try stream.writeAll("GET /heal");
        std.Thread.sleep(20 * std.time.ns_per_ms);
        try stream.writeAll("thz HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n");
        const resp = try readAllStream(allocator, stream);
        defer allocator.free(resp);
        try std.testing.expect(std.mem.startsWith(u8, resp, "HTTP/1.1 200 OK"));
    }

    // DNS-rebinding Host, missing/duplicate/malformed Host MUST be rejected!
    const host_cases = [_]struct { req: []const u8, prefix: []const u8 }{
        .{ .req = "GET /metrics HTTP/1.1\r\nHost: evil.example\r\n\r\n", .prefix = "HTTP/1.1 403 Forbidden" },
        .{ .req = "GET /metrics HTTP/1.1\r\n\r\n", .prefix = "HTTP/1.1 400 Bad Request" },
        .{
            .req = "GET /metrics HTTP/1.1\r\nHost: 127.0.0.1\r\nHost: evil.example\r\n\r\n",
            .prefix = "HTTP/1.1 400 Bad Request",
        },
        .{ .req = "GET /metrics HTTP/1.1\r\nHost: [localhost]\r\n\r\n", .prefix = "HTTP/1.1 400 Bad Request" },
        .{ .req = "GET /metrics HTTP/1.1\r\nHost : 127.0.0.1\r\n\r\n", .prefix = "HTTP/1.1 400 Bad Request" },
    };
    for (host_cases) |c| {
        const resp = try sendRawHttp(allocator, srv.server.listen_address, c.req);
        defer allocator.free(resp);
        try std.testing.expect(std.mem.startsWith(u8, resp, c.prefix));
    }

    // HEAD returns headers with zero body.
    const head_resp = try sendRawHttp(
        allocator,
        srv.server.listen_address,
        "HEAD /healthz HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n",
    );
    defer allocator.free(head_resp);
    try std.testing.expect(std.mem.startsWith(u8, head_resp, "HTTP/1.1 200 OK"));
    try std.testing.expect(std.mem.endsWith(u8, head_resp, "\r\n\r\n"));

    // /readyz returns 503 + status=not_ready when syncing even at non-zero head.
    rt.head_block_number = 100;
    rt.p2p_syncing.store(true, .seq_cst);
    const not_ready = try sendRawHttp(
        allocator,
        srv.server.listen_address,
        "GET /readyz HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n",
    );
    defer allocator.free(not_ready);
    try std.testing.expect(std.mem.startsWith(u8, not_ready, "HTTP/1.1 503 Service Unavailable"));
    try std.testing.expect(std.mem.indexOf(u8, not_ready, "\"status\":\"not_ready\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, not_ready, "\"ready\":false") != null);
}

fn request(addr: std.net.Address, comptime line: []const u8, comptime status: []const u8) ![]u8 {
    const allocator = std.testing.allocator;
    const resp = try sendRawHttp(allocator, addr, line ++ " HTTP/1.1\r\nHost: localhost\r\n\r\n");
    errdefer allocator.free(resp);
    try std.testing.expect(std.mem.startsWith(u8, resp, "HTTP/1.1 " ++ status ++ "\r\n"));
    return resp;
}

test "MetricsServer bounds snapshot waits, keeps diagnostics live and recovers after contention" {
    if (comptime !metrics.enabled) return;
    const allocator = std.testing.allocator;
    var rt = try runtime_mod.NodeRuntime.init(allocator, .{});
    defer rt.deinit();
    var srv = try metrics.MetricsServer.init(allocator, "localhost", 0, &rt);
    defer srv.deinit();
    try srv.start();
    const addr = srv.server.listen_address;
    const unavailable = "503 Service Unavailable";

    {
        rt.runtime_mutex.lock();
        defer rt.runtime_mutex.unlock();
        rt.head_block_number = 123;

        var timer = try std.time.Timer.start();
        const scrape = try request(addr, "GET /metrics", unavailable);
        defer allocator.free(scrape);
        try std.testing.expect(timer.read() >= 20 * std.time.ns_per_ms);
        try std.testing.expect(std.mem.endsWith(u8, scrape, "\r\n\r\nruntime_busy\n"));

        const live = try request(addr, "GET /healthz", "200 OK");
        defer allocator.free(live);
        const ready = try request(addr, "GET /readyz", unavailable);
        defer allocator.free(ready);
        try std.testing.expect(std.mem.indexOf(u8, live, "\"status\":\"ok\"") != null);
        try std.testing.expect(std.mem.indexOf(u8, ready, "\"status\":\"not_ready\"") != null);
        for ([_][]const u8{ live, ready }) |resp| {
            try std.testing.expect(std.mem.indexOf(u8, resp, "\"ready\":false") != null);
            try std.testing.expect(std.mem.indexOf(u8, resp, "\"notReadyReason\":\"runtime_busy\"") != null);
            try std.testing.expect(std.mem.indexOf(u8, resp, "\"snapshotAvailable\":false") != null);
            try std.testing.expect(std.mem.indexOf(u8, resp, "\"headBlock\"") == null);
        }
        const head = try request(addr, "HEAD /readyz", unavailable);
        defer allocator.free(head);
        try std.testing.expect(std.mem.endsWith(u8, head, "\r\n\r\n"));

        inline for (.{ "/debug/storage", "/debug/otel" }) |path| {
            const resp = try request(addr, "GET " ++ path, unavailable);
            defer allocator.free(resp);
            try std.testing.expect(std.mem.endsWith(u8, resp, "\r\n\r\n{\"error\":\"runtime_busy\"}"));
        }
        inline for (.{ "/debug/telemetry", "/debug/trace", "/debug/shadow" }) |path| {
            const resp = try request(addr, "GET " ++ path, "200 OK");
            defer allocator.free(resp);
            try std.testing.expect(std.mem.indexOf(u8, resp, "runtime_busy") == null);
        }
    }

    const recovered = try request(addr, "GET /readyz", "200 OK");
    defer allocator.free(recovered);
    try std.testing.expect(std.mem.indexOf(u8, recovered, "\"ready\":true") != null);
    try std.testing.expect(std.mem.indexOf(u8, recovered, "\"headBlock\":123") != null);
    const resumed_scrape = try request(addr, "GET /metrics", "200 OK");
    defer allocator.free(resumed_scrape);
    try std.testing.expect(std.mem.indexOf(u8, resumed_scrape, "zevm_chain_head_block 123\n") != null);
}
