//! Operation-scoped HTTP replay for the single-threaded browser reactor.
//! An unanswered request yields to the host. The next step consumes the same
//! ordered transcript, including errors and POSTs, before issuing another request.
//! `keyed` replays answer by request instead of by position, for callers such
//! as fork reads that cache answers and skip already-fetched requests on retry.
const std = @import("std");
const http = @import("platform/http.zig");

const max_requests = 4096;
const max_transcript_bytes = 128 * 1024 * 1024;

const Exchange = struct {
    request_json: []u8,
    status: i32,
    headers_json: []u8,
    body: []u8,

    fn deinit(self: Exchange, allocator: std.mem.Allocator) void {
        allocator.free(self.request_json);
        allocator.free(self.headers_json);
        allocator.free(self.body);
    }
};

pub const Replay = struct {
    entries: std.ArrayList(Exchange) = .empty,
    cursor: usize = 0,
    bytes: usize = 0,
    pending: ?struct { json: []u8, response_limit: usize } = null,
    fault: ?anyerror = null,
    keyed: bool = false,

    const vtable = http.HttpTransport.VTable{ .send = send };
    const allocator = std.heap.c_allocator;

    pub fn transport(self: *Replay) http.HttpTransport {
        return .{ .ptr = self, .vtable = &vtable };
    }

    pub fn reset(self: *Replay) void {
        for (self.entries.items) |entry| entry.deinit(allocator);
        self.entries.deinit(allocator);
        if (self.pending) |request| allocator.free(request.json);
        self.* = .{ .keyed = self.keyed };
    }

    pub fn paused(self: *const Replay) bool {
        return self.pending != null or self.fault != null;
    }

    pub fn respond(self: *Replay, status: i32, headers_json: []const u8, body: []const u8) !void {
        const request = self.pending orelse return error.NoPendingRequest;
        if (status < -2 or (status > 0 and (status < 200 or status > 599))) return error.InvalidResponse;
        if (body.len > request.response_limit or headers_json.len > 64 * 1024) return error.ResponseTooLarge;
        const added_bytes = body.len + headers_json.len;
        if (added_bytes > max_transcript_bytes - self.bytes) return error.TranscriptTooLarge;
        const headers = try allocator.dupe(u8, headers_json);
        errdefer allocator.free(headers);
        const payload = try allocator.dupe(u8, body);
        self.entries.appendAssumeCapacity(.{
            .request_json = request.json,
            .status = status,
            .headers_json = headers,
            .body = payload,
        });
        self.bytes += added_bytes;
        self.pending = null;
    }

    fn send(ptr: *anyopaque, target_allocator: std.mem.Allocator, request: http.Request) http.Error!http.Response {
        const self: *Replay = @ptrCast(@alignCast(ptr));
        if (self.paused()) return error.TransportUnavailable;

        const json = std.json.Stringify.valueAlloc(allocator, request, .{}) catch |err| {
            self.fault = err;
            return error.OutOfMemory;
        };
        if (self.keyed) {
            for (self.entries.items) |entry| {
                if (!std.mem.eql(u8, entry.request_json, json)) continue;
                allocator.free(json);
                return readResponse(target_allocator, entry);
            }
        } else if (self.cursor < self.entries.items.len) {
            defer allocator.free(json);
            const entry = self.entries.items[self.cursor];
            self.cursor += 1;
            if (!std.mem.eql(u8, entry.request_json, json)) {
                self.fault = error.ReplayDiverged;
                return error.InvalidResponse;
            }
            return readResponse(target_allocator, entry);
        }

        self.recordRequest(json, request.max_response_bytes) catch |err| {
            allocator.free(json);
            self.fault = err;
            return error.TransportUnavailable;
        };
        return error.TransportUnavailable;
    }

    fn recordRequest(self: *Replay, json: []u8, response_limit: usize) !void {
        if (self.entries.items.len >= max_requests or json.len > max_transcript_bytes - self.bytes) {
            return error.TranscriptTooLarge;
        }
        try self.entries.ensureUnusedCapacity(allocator, 1);
        self.bytes += json.len;
        self.pending = .{ .json = json, .response_limit = response_limit };
    }
};

fn readResponse(allocator: std.mem.Allocator, entry: Exchange) http.Error!http.Response {
    const status: u16 = switch (entry.status) {
        -2 => return error.UpstreamTimeout,
        -1 => return error.ResponseTooLarge,
        0 => return error.NetworkFailed,
        else => @intCast(entry.status),
    };
    const parsed = std.json.parseFromSlice([]http.Header, allocator, entry.headers_json, .{}) catch |err| {
        return if (err == error.OutOfMemory) error.OutOfMemory else error.InvalidResponse;
    };
    defer parsed.deinit();

    var result = http.Response{ .status = status, .body = try allocator.dupe(u8, entry.body) };
    errdefer result.deinit(allocator);
    if (parsed.value.len == 0) return result;

    const headers = try allocator.alloc(http.OwnedHeader, parsed.value.len);
    errdefer allocator.free(headers);
    var initialized: usize = 0;
    errdefer for (headers[0..initialized]) |*header| header.deinit(allocator);
    for (parsed.value, headers) |header, *out| {
        const name = try allocator.dupe(u8, header.name);
        errdefer allocator.free(name);
        out.* = .{ .name = name, .value = try allocator.dupe(u8, header.value) };
        initialized += 1;
    }
    result.headers = headers;
    return result;
}

test "browser HTTP replay sends one request per step and preserves ordered POST outcomes" {
    var replay = Replay{};
    defer replay.reset();
    const transport = replay.transport();
    const allocator = std.testing.allocator;
    const first = http.Request{ .method = .POST, .url = "https://execution.example/", .body = "first" };
    const second = http.Request{ .method = .POST, .url = first.url, .body = "second" };

    try std.testing.expectError(error.TransportUnavailable, transport.send(allocator, first));
    try std.testing.expectError(error.TransportUnavailable, transport.send(allocator, second));
    try std.testing.expect(std.mem.indexOf(u8, replay.pending.?.json, "first") != null);
    try replay.respond(503, "[]", "unavailable");
    var response = try transport.send(allocator, first);
    defer response.deinit(allocator);
    try std.testing.expectEqual(@as(u16, 503), response.status);
    try std.testing.expectEqualStrings("unavailable", response.body);
    try std.testing.expectError(error.TransportUnavailable, transport.send(allocator, second));
    try replay.respond(0, "[]", "");
    replay.cursor = 0;
    try std.testing.expectError(error.InvalidResponse, transport.send(allocator, second));
    try std.testing.expectEqual(error.ReplayDiverged, replay.fault.?);
}

test "keyed browser HTTP replay answers by request and ignores order" {
    var replay = Replay{ .keyed = true };
    defer replay.reset();
    const transport = replay.transport();
    const allocator = std.testing.allocator;
    const first = http.Request{ .method = .POST, .url = "https://rpc.example/", .body = "first" };
    const second = http.Request{ .method = .POST, .url = first.url, .body = "second" };

    try std.testing.expectError(error.TransportUnavailable, transport.send(allocator, first));
    try replay.respond(200, "[]", "one");
    try std.testing.expectError(error.TransportUnavailable, transport.send(allocator, second));
    try replay.respond(200, "[]", "two");

    // A retry that skips `first` still gets `second`'s answer.
    var response = try transport.send(allocator, second);
    defer response.deinit(allocator);
    try std.testing.expectEqualStrings("two", response.body);
    var again = try transport.send(allocator, first);
    defer again.deinit(allocator);
    try std.testing.expectEqualStrings("one", again.body);
    try std.testing.expect(replay.fault == null);

    replay.reset();
    try std.testing.expect(replay.keyed);
    try std.testing.expectEqual(@as(usize, 0), replay.entries.items.len);
}
