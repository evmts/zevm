//! Step-based ABI for the browser light node. Network I/O runs in the host
//! between reactor calls. Every step runs with the same inputs and clock.
const std = @import("std");
const browser_http = @import("browser_http.zig");
const light_endpoints = @import("light_endpoints.zig");
const node = @import("node/node.zig");
const node_runtime = @import("node/runtime.zig");
const platform = @import("platform/root.zig");
const rpc_dispatcher = @import("rpc/dispatcher.zig");
const rpc_pipeline = @import("rpc/pipeline.zig");
const rpc_wiring = @import("rpc/dispatch_wiring.zig");

const allocator = std.heap.c_allocator;
const ok = 0;
const invalid = 1;
const pending = 2;
const failed = 7;

const Action = enum(u32) { sync = 1, rpc = 2 };

const Config = struct {
    network: node_runtime.LightNetwork = .mainnet,
    consensus_rpc_url: []const u8,
    execution_rpc_url: []const u8,
    checkpoint: ?[]const u8 = null,
};

const LightClient = struct {
    node: node.BrowserLightNode,
    clock: platform.ManualClock = .{},
    http: browser_http.Replay = .{},
    operation: ?struct { action: Action, input: []u8 } = null,
    handlers: rpc_dispatcher.HandlerRegistry = .{},

    fn reset(self: *LightClient) void {
        if (self.operation) |op| allocator.free(op.input);
        self.operation = null;
        self.http.reset();
    }

    fn sync(self: *LightClient) !void {
        const rt = self.node.runtime();
        const light = if (rt.light) |*state| state else return error.NotLightMode;
        // Reserve the retained finalized and safe head slots before
        // running consensus, so publishing a successful step cannot allocate.
        try light.retained_heads.ensureUnusedCapacity(allocator, 2);
        const checkpoint = light.engine;
        const result = if (checkpoint.has_verified_store) rt.advanceLightSync() else rt.startLightSync();
        if (result) |_| {
            return;
        } else |err| {
            // A pending fetch unwinds through the normal transport error path.
            // Replay starts from the last committed sync store.
            light.engine = checkpoint;
            if (!self.http.paused() and !checkpoint.has_verified_store) light.engine.status = .err;
            return err;
        }
    }
};

export fn zevm_light_create(config_json: ?[*:0]const u8) ?*LightClient {
    const raw = config_json orelse return null;
    const parsed = std.json.parseFromSlice(Config, allocator, std.mem.span(raw), .{}) catch return null;
    defer parsed.deinit();
    const config = parsed.value;
    if (!validEndpointList(config.consensus_rpc_url) or !validEndpointList(config.execution_rpc_url)) return null;
    const checkpoint = if (config.checkpoint) |hex| parseCheckpoint(hex) orelse return null else null;

    const client = allocator.create(LightClient) catch return null;
    client.* = .{ .node = undefined };
    client.node.init(allocator, .{
        .mode = .light,
        .light = .{
            .network = config.network,
            .consensus_rpc_url = config.consensus_rpc_url,
            .proof_rpc_url = config.execution_rpc_url,
            .checkpoint = checkpoint,
            .advance_on_request = false,
        },
        .platform = .{
            .clock = client.clock.clock(),
            .http = client.http.transport(),
        },
    }) catch {
        allocator.destroy(client);
        return null;
    };
    rpc_wiring.install(&client.handlers, client.node.runtime());
    return client;
}

export fn zevm_light_destroy(client: ?*LightClient) void {
    const self = client orelse return;
    self.reset();
    self.node.deinit();
    allocator.destroy(self);
}

export fn zevm_light_begin(
    client: ?*LightClient,
    action: u32,
    unix_seconds: u64,
    input: ?[*]const u8,
    input_len: usize,
) c_int {
    const self = client orelse return invalid;
    const kind = std.enums.fromInt(Action, action) orelse return invalid;
    const raw = readSlice(input, input_len) orelse return invalid;
    self.reset();
    const bytes = allocator.dupe(u8, raw) catch return failed;
    self.operation = .{ .action = kind, .input = bytes };
    self.clock.unix_seconds = unix_seconds;
    return ok;
}

export fn zevm_light_step(client: ?*LightClient, output: ?*?[*]u8, length: ?*usize) c_int {
    const self = client orelse return invalid;
    const out = output orelse return invalid;
    const len = length orelse return invalid;
    out.* = null;
    len.* = 0;
    const operation = self.operation orelse return invalid;
    if (self.http.pending != null) return invalid;
    self.http.cursor = 0;

    const step = switch (operation.action) {
        .sync => syncStep(self),
        .rpc => rpcStep(self, operation.input),
    };
    var response: ?[]u8 = null;
    defer if (response) |bytes| allocator.free(bytes);
    const step_error: ?anyerror = blk: {
        response = step catch |err| break :blk err;
        break :blk null;
    };

    if (self.http.pending) |request| {
        std.debug.assert(self.http.fault == null);
        const descriptor = allocator.dupe(u8, request.json) catch {
            self.reset();
            return failed;
        };
        setOutput(out, len, descriptor);
        return pending;
    }

    defer self.reset();
    if (self.http.fault != null or self.http.cursor != self.http.entries.items.len) {
        return reportError(out, len, self.http.fault orelse error.ReplayDiverged);
    }
    if (step_error) |err| return reportError(out, len, err);
    if (response) |body| {
        setOutput(out, len, body);
        response = null;
    }
    return ok;
}

export fn zevm_light_respond(
    client: ?*LightClient,
    status: i32,
    headers: ?[*]const u8,
    headers_len: usize,
    body: ?[*]const u8,
    body_len: usize,
) c_int {
    const self = client orelse return invalid;
    const raw_headers = readSlice(headers, headers_len) orelse return invalid;
    const raw_body = readSlice(body, body_len) orelse return invalid;
    self.http.respond(status, raw_headers, raw_body) catch {
        self.reset();
        return failed;
    };
    return ok;
}

export fn zevm_light_status_json(client: ?*LightClient, output: ?*?[*]u8, length: ?*usize) c_int {
    const self = client orelse return invalid;
    const out = output orelse return invalid;
    const len = length orelse return invalid;
    out.* = null;
    len.* = 0;
    const request = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"zevm_lightSyncStatus\"}";
    // The light-only reactor has no `zevm_node_rpc`; dispatch through this client's handlers.
    const response = rpc_pipeline.handleJsonRpcBytes(allocator, request, &self.handlers, .{}) catch return failed;
    if (response) |bytes| setOutput(out, len, bytes);
    return ok;
}

fn syncStep(self: *LightClient) !?[]u8 {
    try self.sync();
    return null;
}

fn rpcStep(self: *LightClient, input: []const u8) !?[]u8 {
    const rt = self.node.runtime();
    const light = if (rt.light) |*state| state else return error.NotLightMode;
    const active_endpoint = light.proof_source.active;
    // A batch can rotate endpoints before a later exchange pauses it. Replay
    // starts at the first request, using the batch's original endpoint.
    defer if (self.http.paused()) {
        light.proof_source.active = active_endpoint;
    };
    const handlers = rpc_dispatcher.HandlerRegistry{
        .context = self,
        .on_method_with_context = dispatchWhileRunning,
    };
    return rpc_pipeline.handleJsonRpcBytes(allocator, input, &handlers, .{});
}

fn dispatchWhileRunning(
    ctx: ?*anyopaque,
    scratch: std.mem.Allocator,
    method: []const u8,
    params: ?std.json.Value,
) !std.json.Value {
    const self: *LightClient = @ptrCast(@alignCast(ctx orelse return error.InvalidArgument));
    if (self.http.paused()) return error.TransportUnavailable;
    const dispatch = self.handlers.on_method_with_context orelse return error.InvalidArgument;
    return dispatch(self.handlers.context, scratch, method, params);
}

fn setOutput(out: *?[*]u8, len: *usize, bytes: []u8) void {
    out.* = if (bytes.len == 0) null else bytes.ptr;
    len.* = bytes.len;
}

fn reportError(out: *?[*]u8, len: *usize, err: anyerror) c_int {
    const message = allocator.dupe(u8, @errorName(err)) catch return failed;
    setOutput(out, len, message);
    return failed;
}

fn readSlice(ptr: ?[*]const u8, len: usize) ?[]const u8 {
    if (len == 0) return &.{};
    return if (ptr) |p| p[0..len] else null;
}

fn validEndpointList(raw: []const u8) bool {
    light_endpoints.validate(raw) catch return false;
    return true;
}

fn parseCheckpoint(hex: []const u8) ?[32]u8 {
    if (hex.len != 66 or !std.mem.startsWith(u8, hex, "0x")) return null;
    var checkpoint: [32]u8 = undefined;
    _ = std.fmt.hexToBytes(&checkpoint, hex[2..]) catch return null;
    return checkpoint;
}

test "browser light checkpoint validation" {
    try std.testing.expectEqual(@as([32]u8, @splat(0x5a)), parseCheckpoint("0x" ++ (std.mem.asBytes(&@as([32][2]u8, @splat("5a".*))))).?);
    try std.testing.expect(parseCheckpoint("0x" ++ (std.mem.asBytes(&@as([32][2]u8, @splat("z0".*))))) == null);
}

test "browser light accepts a single URL and up to eight fallback endpoints" {
    try std.testing.expect(validEndpointList("https://beacon.example/prefix"));
    try std.testing.expect(validEndpointList("https://beacon.example/prefix, http://localhost:5052"));
    try std.testing.expect(validEndpointList("https://beacon.example" ++ (std.mem.asBytes(&@as([7][22]u8, @splat(",https://other.example".*))))));
    try std.testing.expect(!validEndpointList("https://beacon.example" ++ (std.mem.asBytes(&@as([8][22]u8, @splat(",https://other.example".*))))));
}

test "browser light rejects credentials and non-HTTP URLs anywhere in an endpoint list" {
    try std.testing.expect(!validEndpointList("https://user:pass@beacon.example/"));
    try std.testing.expect(!validEndpointList("https://beacon.example, http://user@localhost:5052"));
    try std.testing.expect(!validEndpointList("https://beacon.example, ftp://other.example"));
    try std.testing.expect(!validEndpointList("https://beacon.example/#fragment"));
}

test "browser light status JSON dispatches through the client's own handlers" {
    const config = "{\"consensus_rpc_url\":\"https://beacon.example/\",\"execution_rpc_url\":\"https://rpc.example/\"," ++
        "\"checkpoint\":\"0x" ++ (std.mem.asBytes(&@as([32][2]u8, @splat("5a".*)))) ++ "\"}";
    const client = zevm_light_create(config) orelse return error.TestUnexpectedResult;
    defer zevm_light_destroy(client);

    var output: ?[*]u8 = null;
    var length: usize = 0;
    try std.testing.expectEqual(@as(c_int, ok), zevm_light_status_json(client, &output, &length));
    const bytes = (output orelse return error.TestUnexpectedResult)[0..length];
    defer allocator.free(bytes);
    try std.testing.expect(std.mem.find(u8, bytes, "\"status\":\"syncing\"") != null);
    try std.testing.expect(std.mem.find(u8, bytes, "\"lastCheckpoint\":\"0x" ++ (std.mem.asBytes(&@as([32][2]u8, @splat("5a".*)))) ++ "\"") != null);
    try std.testing.expectEqual(@as(c_int, invalid), zevm_light_status_json(client, null, &length));
}
