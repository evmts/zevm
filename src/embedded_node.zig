//! Embedded trusted dev node ABI (`zevm_node_*`) for the Node-API addon and
//! the browser reactor.
//!
//! `zevm_node_rpc` runs one JSON-RPC request synchronously. Forked nodes on
//! wasm32 have no blocking network, so `zevm_node_begin` / `zevm_node_step` /
//! `zevm_node_respond` run a request as a step machine: a step that needs an
//! uncached upstream read returns `pending` with an HTTP descriptor, the host
//! fetches it and calls `zevm_node_respond`, and the next step re-runs the
//! request. The fork backend keeps every parsed answer, so each re-run gets
//! further. A batch runs one element at a time, so an element that already
//! finished never re-runs while a later one waits on a fetch. Elements that
//! may mutate snapshot state first run as probes inside a snapshot that is
//! always rolled back, then run once for real. Without a probe slot they fail
//! instead of running unprotected.
const std = @import("std");
const builtin = @import("builtin");
const browser_http = @import("browser_http.zig");
const embedded_node_plan = @import("embedded_node_plan.zig");
const hardfork_schedule = @import("hardfork_schedule.zig");
const node_runtime = @import("node/runtime.zig");
const platform = @import("platform/root.zig");
const post_quantum = @import("post_quantum.zig");
const rpc_dispatcher = @import("rpc/dispatcher.zig");
const rpc_parse = @import("rpc/parse.zig");
const rpc_wiring = @import("rpc/dispatch_wiring.zig");
const rpc_pipeline = @import("rpc/pipeline.zig");

const ZEVM_OK = 0;
const ZEVM_ERR_INVALID_ARG = 1;
const ZEVM_PENDING = 2;
const ZEVM_ERR_INTERNAL = 7;

const allocator = std.heap.c_allocator;

/// `config_json` for `zevm_node_create`. Unknown fields are rejected.
pub const Config = struct {
    chain_id: u64 = node_runtime.DEFAULT_CHAIN_ID,
    /// Fork name such as `"osaka"`, `"amsterdam"`, `"bogota"`, or `"hegota"`.
    /// Activates every fork through it at genesis.
    hardfork: ?[]const u8 = null,
    /// Overrides the hardfork's EIP-8141 capability flag (on for Bogotá /
    /// Hegotá), reported by `zevm_nodeInfo`. Frame transactions still fail
    /// to decode with the flag on (`transaction_encoding.zig`).
    enable_eip8141: ?bool = null,
    /// Overrides the hardfork's PQ precompile default (always off).
    enable_pq_precompiles: ?bool = null,
    fork_url: ?[]const u8 = null,
    fork_block_number: ?u64 = null,
    fork_block_hash: ?[]const u8 = null,
    fork_cache_dir: ?[]const u8 = null,
    /// Persistent full-node data directory (native only; rejected on WASM).
    datadir: ?[]const u8 = null,
    /// Disk storage engine: `"flat_lsm"` or `"legacy_disk"` (native only).
    storage_engine: ?[]const u8 = null,
    /// Bounded RAM cache budget in MiB for `flat_lsm` (native only).
    cache_mb: ?u32 = null,
    /// Blocks of historical state retained behind persisted head.
    history_retention: ?u64 = null,
    /// Optional directory of pre-Merge `.era1` archives (native only).
    era1_dir: ?[]const u8 = null,
    /// Optional genesis JSON path (native only).
    genesis_alloc_path: ?[]const u8 = null,
    /// Enable `engine_*` Consensus Layer RPC methods on this embedded node.
    allow_engine_methods: bool = false,
};

pub const Resolved = struct {
    hardfork_config: ?hardfork_schedule.ChainConfig,
    post_quantum: post_quantum.PostQuantumConfig,
};

/// Resolves the hardfork schedule and post-quantum flags. Null for an
/// unknown hardfork name or a zero chain ID.
pub fn resolveConfig(config: Config) ?Resolved {
    if (config.chain_id == 0) return null;
    var resolved = Resolved{ .hardfork_config = null, .post_quantum = .{} };
    if (config.hardfork) |name| {
        // `Hardfork.fromString` also parses comparisons such as ">=Cancun".
        if (name.len == 0 or name[0] == '<' or name[0] == '>') return null;
        const fork = post_quantum.resolveForkName(name) orelse return null;
        resolved.hardfork_config = hardfork_schedule.chainConfigForHardfork(fork.hardfork);
        resolved.post_quantum = fork.post_quantum;
    }
    if (config.enable_eip8141) |enabled| resolved.post_quantum.enable_eip8141 = enabled;
    if (config.enable_pq_precompiles) |enabled| resolved.post_quantum.enable_pq_precompiles = enabled;
    return resolved;
}

/// Where fork reads go. `replay` yields each uncached read to the host
/// through the step ABI; `native` blocks on the platform HTTP client.
pub const Transport = enum { native, replay };

const default_transport: Transport = if (builtin.cpu.arch.isWasm()) .replay else .native;

/// Owns the runtime the ABI hands out. `zevm_node_*` callers hold
/// `&runtime`; `fromRuntime` recovers the container.
pub const EmbeddedNode = struct {
    runtime: node_runtime.NodeRuntime,
    http: browser_http.Replay = .{ .keyed = true },
    handlers: rpc_dispatcher.HandlerRegistry = .{},
    operation: ?Operation = null,
    allow_engine_methods: bool = false,

    /// One `zevm_node_begin` request: a single item, or each batch element
    /// as its own item. Items run in order and each finishes exactly once.
    const Operation = struct {
        plan: embedded_node_plan.Plan,
        next: usize = 0,
        /// The current item's probe settled; the next attempt is the real run.
        probed: bool = false,
        responses: std.ArrayList([]u8) = .empty,

        fn deinit(self: *Operation) void {
            for (self.responses.items) |bytes| allocator.free(bytes);
            self.responses.deinit(allocator);
            self.plan.deinit();
        }
    };

    fn fromRuntime(runtime: *node_runtime.NodeRuntime) *EmbeddedNode {
        return @fieldParentPtr("runtime", runtime);
    }

    fn endOperation(self: *EmbeddedNode) void {
        if (self.operation) |*op| op.deinit();
        self.operation = null;
        self.http.reset();
    }
};

/// `std.json` parses a `[]const u8` field from a byte array as well as a
/// string, so string fields are checked on the generic value first.
fn stringFieldsAreStrings(config_json: []const u8) bool {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const value = std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), config_json, .{}) catch return false;
    if (value != .object) return false;
    for ([_][]const u8{
        "hardfork",
        "fork_url",
        "fork_block_hash",
        "fork_cache_dir",
        "datadir",
        "storage_engine",
        "era1_dir",
        "genesis_alloc_path",
    }) |name| {
        const field = value.object.get(name) orelse continue;
        if (field != .string and field != .null) return false;
    }
    return true;
}

fn parseStorageEngine(name: ?[]const u8, has_era1: bool) ?node_runtime.StorageEngine {
    const raw = name orelse return if (has_era1) .flat_lsm else .legacy_disk;
    if (std.mem.eql(u8, raw, "flat_lsm")) return .flat_lsm;
    if (std.mem.eql(u8, raw, "legacy_disk")) return .legacy_disk;
    return null;
}

pub fn createNode(config_json: []const u8, transport: Transport) ?*EmbeddedNode {
    if (!stringFieldsAreStrings(config_json)) return null;
    const parsed = std.json.parseFromSlice(Config, allocator, config_json, .{}) catch return null;
    defer parsed.deinit();
    const config = parsed.value;
    const resolved = resolveConfig(config) orelse return null;
    const block_hash = if (config.fork_block_hash) |text| rpc_parse.parseHash32String(text) catch return null else null;
    if (comptime builtin.cpu.arch.isWasm()) {
        if (config.datadir != null or config.storage_engine != null or
            config.era1_dir != null or config.genesis_alloc_path != null) return null;
    }
    const engine = if (comptime !builtin.cpu.arch.isWasm())
        (parseStorageEngine(config.storage_engine, config.era1_dir != null) orelse return null)
    else {};

    const node = allocator.create(EmbeddedNode) catch return null;
    node.* = .{ .runtime = undefined, .allow_engine_methods = config.allow_engine_methods };
    var services = platform.native.defaultServices();
    if (transport == .replay) services.http = node.http.transport();
    var rt_cfg = node_runtime.NodeConfig{
        .chain_id = config.chain_id,
        .hardfork_config = resolved.hardfork_config,
        .post_quantum = resolved.post_quantum,
        .fork_url = config.fork_url,
        .fork_block_number = config.fork_block_number,
        .fork_block_hash = block_hash,
        // SDK clients share fork options across hosts. Wasm has no disk cache.
        .fork_cache_dir = if (comptime builtin.cpu.arch.isWasm()) null else config.fork_cache_dir,
        .datadir = config.datadir,
        .genesis_alloc_path = config.genesis_alloc_path,
        .platform = services,
    };
    if (config.history_retention) |ret| rt_cfg.history_retention = ret;
    if (comptime !builtin.cpu.arch.isWasm()) {
        rt_cfg.storage_engine = engine;
        if (config.cache_mb) |mb| rt_cfg.cache_mb = mb;
        rt_cfg.era1_dir = config.era1_dir;
    }
    node.runtime = node_runtime.NodeRuntime.init(allocator, rt_cfg) catch {
        allocator.destroy(node);
        return null;
    };
    rpc_wiring.install(&node.handlers, &node.runtime);
    return node;
}

pub fn destroyNode(node: *EmbeddedNode) void {
    node.endOperation();
    node.runtime.deinit();
    allocator.destroy(node);
}

pub export fn zevm_node_create(config_json: ?[*:0]const u8) ?*node_runtime.NodeRuntime {
    const raw_json = if (config_json) |json| std.mem.span(json) else "{}";
    const node = createNode(raw_json, default_transport) orelse return null;
    return &node.runtime;
}

pub export fn zevm_node_destroy(node: ?*node_runtime.NodeRuntime) void {
    const runtime = node orelse return;
    destroyNode(EmbeddedNode.fromRuntime(runtime));
}

pub export fn zevm_node_rpc(
    node: ?*node_runtime.NodeRuntime,
    request: ?[*]const u8,
    request_len: usize,
    response: ?*?[*]u8,
    response_len: ?*usize,
) c_int {
    const runtime = node orelse return ZEVM_ERR_INVALID_ARG;
    const input = request orelse return ZEVM_ERR_INVALID_ARG;
    const output = response orelse return ZEVM_ERR_INVALID_ARG;
    const length = response_len orelse return ZEVM_ERR_INVALID_ARG;
    output.* = null;
    length.* = 0;
    const self = EmbeddedNode.fromRuntime(runtime);
    // A step operation owns the replay transcript until it finishes.
    if (self.operation != null) return ZEVM_ERR_INVALID_ARG;
    // Without a host to fetch for it, an uncached fork read fails this request.
    defer self.http.reset();
    const result = rpc_pipeline.handleJsonRpcBytes(
        allocator,
        input[0..request_len],
        &self.handlers,
        .{ .allow_engine_methods = self.allow_engine_methods },
    ) catch return ZEVM_ERR_INTERNAL;
    if (result) |bytes| {
        output.* = bytes.ptr;
        length.* = bytes.len;
    }
    return ZEVM_OK;
}

/// Starts a step operation for one JSON-RPC request or batch, replacing any
/// unfinished one.
pub export fn zevm_node_begin(node: ?*node_runtime.NodeRuntime, request: ?[*]const u8, request_len: usize) c_int {
    const runtime = node orelse return ZEVM_ERR_INVALID_ARG;
    const raw = readSlice(request, request_len) orelse return ZEVM_ERR_INVALID_ARG;
    const self = EmbeddedNode.fromRuntime(runtime);
    self.endOperation();
    // An unclassified request could run twice without rollback; refuse it.
    self.operation = .{ .plan = embedded_node_plan.planRequest(allocator, raw) catch return ZEVM_ERR_INTERNAL };
    return ZEVM_OK;
}

/// Runs the operation until it finishes (`ZEVM_OK`, output is the response or
/// null for a notification), needs an upstream fetch (`ZEVM_PENDING`, output
/// is a JSON HTTP request descriptor), or fails (`ZEVM_ERR_INTERNAL`, output
/// is the error name). Output bytes are freed with `zevm_node_free_response`.
pub export fn zevm_node_step(node: ?*node_runtime.NodeRuntime, output: ?*?[*]u8, length: ?*usize) c_int {
    const runtime = node orelse return ZEVM_ERR_INVALID_ARG;
    const out = output orelse return ZEVM_ERR_INVALID_ARG;
    const len = length orelse return ZEVM_ERR_INVALID_ARG;
    out.* = null;
    len.* = 0;
    const self = EmbeddedNode.fromRuntime(runtime);
    if (self.operation == null) return ZEVM_ERR_INVALID_ARG;
    if (self.http.pending != null) return ZEVM_ERR_INVALID_ARG;
    const op = &self.operation.?;
    while (op.next < op.plan.items.len) {
        const item = op.plan.items[op.next];
        const response = switch (stepItem(self, op, item)) {
            .pending => return yieldPending(self, out, len),
            .done => |bytes| bytes,
            .failed => |err| failed: {
                if (!op.plan.batch) {
                    self.endOperation();
                    return reportError(out, len, err);
                }
                break :failed itemError(item, err) catch {
                    self.endOperation();
                    return ZEVM_ERR_INTERNAL;
                };
            },
        };
        if (response) |bytes| op.responses.append(allocator, bytes) catch {
            allocator.free(bytes);
            self.endOperation();
            return ZEVM_ERR_INTERNAL;
        };
        op.next += 1;
        op.probed = false;
        self.http.reset();
    }
    defer self.endOperation();
    const combined = combineResponses(op.*) catch return ZEVM_ERR_INTERNAL;
    if (combined) |bytes| setOutput(out, len, bytes);
    return ZEVM_OK;
}

const ItemStep = union(enum) { pending, done: ?[]u8, failed: anyerror };

/// Advances one item. A read re-runs after each fetch; a probed item runs for
/// real only once its probe needed no fetch, and never re-runs after that.
fn stepItem(self: *EmbeddedNode, op: *EmbeddedNode.Operation, item: embedded_node_plan.Item) ItemStep {
    if (self.runtime.fork_header_status == .pending) {
        self.runtime.hydrateForkHeader();
        if (self.http.pending != null) {
            self.runtime.fork_header_status = .pending;
            return .pending;
        }
        if (self.http.fault) |fault| return .{ .failed = fault };
    }
    // Dispatch a failed strict lookup directly to obtain its JSON-RPC error.
    // There is no verified root for a rollback probe in that case.
    const strict_failed = self.runtime.fork_header_status == .failed and
        self.runtime.fork_config != null and self.runtime.fork_config.?.block_hash != null;
    if (item.probe and !op.probed and self.runtime.fork_backend != null and !strict_failed) {
        const settled = probeStep(self, item.request) catch |err| return .{ .failed = err };
        if (!settled) return .pending;
        op.probed = true;
    }
    const response = runRequest(self, item.request) catch |err| {
        if (self.http.pending != null) return pausedRun(op);
        return .{ .failed = err };
    };
    if (self.http.pending != null) {
        if (response) |bytes| allocator.free(bytes);
        return pausedRun(op);
    }
    if (self.http.fault) |fault| {
        if (response) |bytes| allocator.free(bytes);
        return .{ .failed = fault };
    }
    return .{ .done = response };
}

fn pausedRun(op: *const EmbeddedNode.Operation) ItemStep {
    // The real run may already have changed state; it must not run again.
    return if (op.probed) .{ .failed = error.ProbeDiverged } else .pending;
}

fn itemError(item: embedded_node_plan.Item, err: anyerror) !?[]u8 {
    if (item.notification) return null;
    return try std.fmt.allocPrint(
        allocator,
        "{{\"jsonrpc\":\"2.0\",\"id\":{s},\"error\":{{\"code\":-32603,\"message\":\"{s}\"}}}}",
        .{ item.id_json, @errorName(err) },
    );
}

/// The single response, or the batch array; null when nothing answers.
fn combineResponses(op: EmbeddedNode.Operation) !?[]u8 {
    const parts = op.responses.items;
    if (parts.len == 0) return null;
    if (!op.plan.batch) {
        std.debug.assert(parts.len == 1);
        return try allocator.dupe(u8, parts[0]);
    }
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.append(allocator, '[');
    for (parts, 0..) |part, i| {
        if (i > 0) try out.append(allocator, ',');
        try out.appendSlice(allocator, part);
    }
    try out.append(allocator, ']');
    return try out.toOwnedSlice(allocator);
}

/// Delivers the host's answer to the pending HTTP request. `status` is the
/// HTTP status, or -2 timeout, -1 response too large, 0 network failure.
pub export fn zevm_node_respond(
    node: ?*node_runtime.NodeRuntime,
    status: i32,
    headers: ?[*]const u8,
    headers_len: usize,
    body: ?[*]const u8,
    body_len: usize,
) c_int {
    const runtime = node orelse return ZEVM_ERR_INVALID_ARG;
    const raw_headers = readSlice(headers, headers_len) orelse return ZEVM_ERR_INVALID_ARG;
    const raw_body = readSlice(body, body_len) orelse return ZEVM_ERR_INVALID_ARG;
    const self = EmbeddedNode.fromRuntime(runtime);
    if (self.operation == null) return ZEVM_ERR_INVALID_ARG;
    self.http.respond(status, raw_headers, raw_body) catch {
        self.endOperation();
        return ZEVM_ERR_INTERNAL;
    };
    return ZEVM_OK;
}

pub export fn zevm_node_free_response(response: ?[*]u8, response_len: usize) void {
    if (response) |bytes| allocator.free(bytes[0..response_len]);
}

/// Runs the request inside a snapshot and always rolls it back. True when
/// the probe needed no upstream fetch, so the real run can follow. Fails
/// with `error.TooManySnapshots` rather than evict a caller snapshot.
fn probeStep(self: *EmbeddedNode, input: []const u8) !bool {
    const probe = try self.runtime.takeProbeSnapshot();
    const response = runRequest(self, input) catch null;
    if (response) |bytes| allocator.free(bytes);
    try self.runtime.rollbackProbeSnapshot(probe);
    if (self.http.fault) |fault| return fault;
    return self.http.pending == null;
}

fn runRequest(self: *EmbeddedNode, input: []const u8) !?[]u8 {
    const handlers = rpc_dispatcher.HandlerRegistry{
        .context = self,
        .on_method_with_context = dispatchWhileRunning,
        .on_raw_result = if (self.handlers.on_raw_result != null) rawWhileRunning else null,
        .subscriptions = self.handlers.subscriptions,
        .mode_name = modeName,
    };
    return rpc_pipeline.handleJsonRpcBytes(
        allocator,
        input,
        &handlers,
        .{ .allow_engine_methods = self.allow_engine_methods },
    );
}

/// Once a request pauses on a fetch, later reads in it fail fast; it re-runs
/// after the host answers.
fn dispatchWhileRunning(
    ctx: ?*anyopaque,
    scratch: std.mem.Allocator,
    method: []const u8,
    params: ?std.json.Value,
) !std.json.Value {
    const self: *EmbeddedNode = @ptrCast(@alignCast(ctx orelse return error.InvalidArgument));
    if (self.http.paused()) return error.TransportUnavailable;
    const dispatch = self.handlers.on_method_with_context orelse return error.InvalidArgument;
    return dispatch(self.handlers.context, scratch, method, params);
}

fn rawWhileRunning(
    ctx: ?*anyopaque,
    scratch: std.mem.Allocator,
    method: []const u8,
    params: ?std.json.Value,
) !?[]u8 {
    const self: *EmbeddedNode = @ptrCast(@alignCast(ctx orelse return error.InvalidArgument));
    if (self.http.paused()) return error.TransportUnavailable;
    const raw = self.handlers.on_raw_result orelse return null;
    return raw(self.handlers.context, scratch, method, params);
}

fn modeName(ctx: ?*anyopaque) []const u8 {
    const self: *EmbeddedNode = @ptrCast(@alignCast(ctx.?));
    const name = self.handlers.mode_name orelse return "trusted";
    return name(self.handlers.context);
}

fn yieldPending(self: *EmbeddedNode, out: *?[*]u8, len: *usize) c_int {
    const request = self.http.pending.?;
    std.debug.assert(self.http.fault == null);
    const descriptor = allocator.dupe(u8, request.json) catch {
        self.endOperation();
        return ZEVM_ERR_INTERNAL;
    };
    setOutput(out, len, descriptor);
    return ZEVM_PENDING;
}

fn setOutput(out: *?[*]u8, len: *usize, bytes: []u8) void {
    out.* = if (bytes.len == 0) null else bytes.ptr;
    len.* = bytes.len;
}

fn reportError(out: *?[*]u8, len: *usize, err: anyerror) c_int {
    const message = allocator.dupe(u8, @errorName(err)) catch return ZEVM_ERR_INTERNAL;
    setOutput(out, len, message);
    return ZEVM_ERR_INTERNAL;
}

fn readSlice(ptr: ?[*]const u8, len: usize) ?[]const u8 {
    if (len == 0) return &.{};
    return if (ptr) |p| p[0..len] else null;
}

test {
    _ = @import("embedded_node_test.zig");
    _ = @import("embedded_node_plan.zig");
}
