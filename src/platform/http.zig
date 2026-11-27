//! Platform-agnostic HTTP and JSON-RPC transport service interfaces.
//!
//! Unifies upstream communication across Beacon API, light execution proofs,
//! fork reads, and rebase tracking without importing `std.http`, `std.net`,
//! `std.posix`, or `std.Thread` into core modules.
const std = @import("std");

pub const Method = enum {
    GET,
    POST,
};

pub const Header = struct {
    name: []const u8,
    value: []const u8,
};

pub const OwnedHeader = struct {
    name: []u8,
    value: []u8,

    pub fn deinit(self: *OwnedHeader, allocator: std.mem.Allocator) void {
        allocator.free(self.name);
        allocator.free(self.value);
    }
};

pub const Request = struct {
    method: Method = .GET,
    url: []const u8,
    headers: []const Header = &.{},
    body: []const u8 = &.{},
    max_response_bytes: usize = 4 * 1024 * 1024,
    idle_timeout_ms: u32 = 15_000,
    total_timeout_ms: u32 = 30_000,
};

pub const Response = struct {
    status: u16,
    body: []u8,
    headers: []OwnedHeader = &.{},

    pub fn deinit(self: *Response, allocator: std.mem.Allocator) void {
        allocator.free(self.body);
        for (self.headers) |*hdr| hdr.deinit(allocator);
        if (self.headers.len > 0) allocator.free(self.headers);
        self.* = undefined;
    }

    /// Case-insensitive response header lookup.
    pub fn header(self: *const Response, name: []const u8) ?[]const u8 {
        for (self.headers) |hdr| {
            if (std.ascii.eqlIgnoreCase(hdr.name, name)) return hdr.value;
        }
        return null;
    }
};

pub const Error = error{
    OutOfMemory,
    TransportUnavailable,
    InvalidUrl,
    UpstreamTimeout,
    NetworkFailed,
    ResponseTooLarge,
    InvalidResponse,
};

pub const HttpTransport = struct {
    ptr: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        send: *const fn (
            ptr: *anyopaque,
            allocator: std.mem.Allocator,
            request: Request,
        ) Error!Response,
    };

    pub fn send(
        self: HttpTransport,
        allocator: std.mem.Allocator,
        request: Request,
    ) Error!Response {
        return self.vtable.send(self.ptr, allocator, request);
    }
};

/// Canonical JSON-RPC upstream request shared by fork reads and light proofs.
pub const RpcRequest = struct {
    url: []const u8,
    method: []const u8,
    params_json: []const u8,
};

pub const RpcTransport = struct {
    ptr: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        call: *const fn (
            ptr: *anyopaque,
            allocator: std.mem.Allocator,
            request: RpcRequest,
        ) anyerror![]u8,
    };

    pub fn call(
        self: RpcTransport,
        allocator: std.mem.Allocator,
        request: RpcRequest,
    ) anyerror![]u8 {
        return self.vtable.call(self.ptr, allocator, request);
    }
};

/// Freestanding default transport that always reports `error.TransportUnavailable`.
pub const NullHttpTransport = struct {
    var instance: u8 = 0;

    const vtable = HttpTransport.VTable{
        .send = send,
    };

    pub fn transport() HttpTransport {
        return .{
            .ptr = @ptrCast(&instance),
            .vtable = &vtable,
        };
    }

    fn send(_: *anyopaque, _: std.mem.Allocator, _: Request) Error!Response {
        return error.TransportUnavailable;
    }
};

/// Extracts the raw JSON `result` field from a JSON-RPC 2.0 response payload.
pub fn extractJsonRpcResult(allocator: std.mem.Allocator, response_body: []const u8) ![]u8 {
    const parsed = std.json.parseFromSlice(std.json.Value, allocator, response_body, .{}) catch {
        return error.InvalidResponse;
    };
    defer parsed.deinit();

    const root = switch (parsed.value) {
        .object => |obj| obj,
        else => return error.InvalidResponse,
    };
    if (root.get("error") != null) return error.NetworkFailed;
    const result_val = root.get("result") orelse return error.InvalidResponse;

    var out = std.Io.Writer.Allocating.init(allocator);
    errdefer out.deinit();
    try std.json.Stringify.value(result_val, .{}, &out.writer);
    return out.toOwnedSlice();
}

/// Sends a JSON-RPC 2.0 POST request over any injected `HttpTransport` and
/// returns the serialized `result` payload.
pub fn sendJsonRpc(
    transport: HttpTransport,
    allocator: std.mem.Allocator,
    request: RpcRequest,
    max_response_bytes: usize,
) ![]u8 {
    const request_body = try std.fmt.allocPrint(
        allocator,
        "{{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"{s}\",\"params\":{s}}}",
        .{ request.method, request.params_json },
    );
    defer allocator.free(request_body);

    const headers = [_]Header{
        .{ .name = "content-type", .value = "application/json" },
    };

    var response = try transport.send(allocator, .{
        .method = .POST,
        .url = request.url,
        .headers = &headers,
        .body = request_body,
        .max_response_bytes = max_response_bytes,
    });
    defer response.deinit(allocator);

    if (response.status != 200) return error.NetworkFailed;
    return extractJsonRpcResult(allocator, response.body);
}

/// Deterministic in-memory mock transport for unit tests.
pub const MockHttpTransport = struct {
    pub const Entry = struct {
        url_contains: []const u8,
        status: u16 = 200,
        body: []const u8,
        headers: []const Header = &.{},
    };

    entries: []const Entry,
    calls: usize = 0,

    const vtable = HttpTransport.VTable{
        .send = sendVTable,
    };

    pub fn transport(self: *MockHttpTransport) HttpTransport {
        return .{
            .ptr = @ptrCast(self),
            .vtable = &vtable,
        };
    }

    fn sendVTable(ptr: *anyopaque, allocator: std.mem.Allocator, request: Request) Error!Response {
        const self: *MockHttpTransport = @ptrCast(@alignCast(ptr));
        self.calls += 1;
        for (self.entries) |entry| {
            if (std.mem.indexOf(u8, request.url, entry.url_contains) != null) {
                if (entry.body.len > request.max_response_bytes) return error.ResponseTooLarge;
                const body = try allocator.dupe(u8, entry.body);
                errdefer allocator.free(body);

                var owned_headers: []OwnedHeader = &.{};
                if (entry.headers.len > 0) {
                    owned_headers = try allocator.alloc(OwnedHeader, entry.headers.len);
                    var initialized: usize = 0;
                    errdefer {
                        for (owned_headers[0..initialized]) |*h| h.deinit(allocator);
                        allocator.free(owned_headers);
                    }
                    for (entry.headers, 0..) |hdr, i| {
                        const name = try allocator.dupe(u8, hdr.name);
                        errdefer allocator.free(name);
                        const value = try allocator.dupe(u8, hdr.value);
                        owned_headers[i] = .{ .name = name, .value = value };
                        initialized += 1;
                    }
                }
                return .{
                    .status = entry.status,
                    .body = body,
                    .headers = owned_headers,
                };
            }
        }
        return error.NetworkFailed;
    }
};

test "NullHttpTransport returns TransportUnavailable" {
    const t = NullHttpTransport.transport();
    try std.testing.expectError(error.TransportUnavailable, t.send(std.testing.allocator, .{
        .url = "http://localhost:8545",
    }));
}

test "MockHttpTransport serves responses and sendJsonRpc extracts result" {
    var mock = MockHttpTransport{
        .entries = &.{
            .{
                .url_contains = "rpc.example",
                .body = "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":\"0x2a\"}",
                .headers = &.{.{ .name = "Eth-Consensus-Version", .value = "electra" }},
            },
        },
    };
    const t = mock.transport();

    var resp = try t.send(std.testing.allocator, .{ .url = "https://rpc.example/beacon" });
    defer resp.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(u16, 200), resp.status);
    try std.testing.expectEqualStrings("electra", resp.header("eth-consensus-version").?);

    const result = try sendJsonRpc(t, std.testing.allocator, .{
        .url = "https://rpc.example",
        .method = "eth_blockNumber",
        .params_json = "[]",
    }, 1024);
    defer std.testing.allocator.free(result);
    try std.testing.expectEqualStrings("\"0x2a\"", result);
    try std.testing.expectEqual(@as(usize, 2), mock.calls);
}
