//! Pluggable EVM backend seam.
//!
//! `tx_processor` owns transaction validity, fee settlement, and receipts. A
//! backend owns only the execution of one top-level message against a host.
//! Native 64-bit builds default to `evmts/guillotine` (when enabled at build
//! time) and automatically route 32-bit/WASM targets, opcode-level inspector
//! tracing, or forks Guillotine does not implement (pre-London and Amsterdam)
//! through `guillotine-mini`. A custom EVM plugs in by supplying an
//! `ExternalRunner`; `tx_processor` callers do not change.
const std = @import("std");
const builtin = @import("builtin");
const primitives = @import("primitives");
const guillotine_mini = @import("guillotine_mini");
const telemetry = @import("telemetry.zig");
const zevm_build_options = @import("zevm_build_options");

/// Guillotine requires `-Denable-guillotine=true` (or `-Devm-backend=guillotine`)
/// and a 64-bit native target (`usize >= 64` bits); otherwise `.guillotine`
/// transparently falls back to `guillotine_mini` without pulling Guillotine's
/// comptime specializations or the optional sibling `../guillotine` checkout.
pub const guillotine_supported = zevm_build_options.enable_guillotine and !builtin.target.cpu.arch.isWasm() and @sizeOf(usize) >= 8;
pub const guillotine_backend = if (guillotine_supported) @import("guillotine_backend.zig") else struct {};

pub const BackendKind = enum { guillotine_mini, guillotine, external };

/// Where execution actually ended, including transaction-processor shortcuts.
pub const Evaluator = enum { guillotine_mini, guillotine, external, transfer, precompile_override };

/// No borrowed diagnostic strings cross the lifetime of an EVM arena.
pub const ExecutionFailure = enum { revert, out_of_gas, invalid_opcode, other_halt };

/// The reference EVM type: guillotine-mini with the stock configuration.
/// guillotine-mini preserves CALLVALUE across DELEGATECALL natively, so no
/// opcode override is installed.
pub const GuillotineMiniEvm = guillotine_mini.Evm(.{});

/// Lazily-initialized reusable `GuillotineMiniEvm` that keeps the frame stack,
/// arenas, and compiled bytecode cache hot across transactions in a block or RPC calls.
pub const ReusableEvm = struct {
    evm: GuillotineMiniEvm = undefined,
    initialized: bool = false,
    /// Optional long-lived allocator bound to this reusable EVM. When set,
    /// lazy initialization uses it instead of the per-call allocator so a
    /// transient arena passed to one transaction is never pinned across calls.
    allocator: ?std.mem.Allocator = null,

    pub fn init(allocator: std.mem.Allocator) ReusableEvm {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *ReusableEvm) void {
        if (self.initialized) {
            self.evm.deinit();
            self.initialized = false;
        }
    }
};

pub const ExecuteError = error{
    OutOfMemory,
    EvmInitError,
    UnsupportedChainInspector,
};

/// One top-level message. All slices are borrowed for the duration of
/// `execute`; the backend must not retain them.
pub const ExecutionRequest = struct {
    host: guillotine_mini.HostInterface,
    hardfork: guillotine_mini.Hardfork,
    block_context: guillotine_mini.BlockContext,
    /// Transaction origin and caller of the top-level frame.
    caller: primitives.Address,
    /// Call target, or `null` for contract creation.
    to: ?primitives.Address,
    value: u256,
    /// Calldata for calls, init code for creations.
    input: []const u8,
    /// Execution gas: the gas limit minus intrinsic gas. From Amsterdam this is
    /// the regular part only; see `state_gas`.
    gas: u64,
    /// EIP-8037 state gas reservoir. Zero before Amsterdam.
    state_gas: u64 = 0,
    /// Effective gas price reported by GASPRICE.
    gas_price: u256,
    /// Deployed code of `to`. Ignored for creations.
    code: []const u8 = &.{},
    access_list: ?primitives.AccessList.AccessList = null,
    /// Addresses warm at the start of execution besides `access_list`, at no
    /// intrinsic gas cost: the EIP-7702 authorities recovered from the
    /// authorization list. A backend must add them to `accessed_addresses`.
    warm_addresses: []const primitives.Address = &.{},
    blob_versioned_hashes: ?[]const [32]u8 = null,
    precompile_overrides: []const guillotine_mini.PrecompileOverride = &.{},
    /// Optional per-transaction execution inspector (e.g. `CallTracer`,
    /// `MuxInspector`, `AccessListInspector`).
    inspector: ?guillotine_mini.Inspector = null,
    /// Observes Mini only if normal dispatch selected it. Never forces a
    /// backend change for a request that can tolerate absent inspection.
    passive_inspector: ?guillotine_mini.Inspector = null,
    /// Optional long-lived EVM instance reused across transactions to keep
    /// arenas, frames, and compiled bytecode cache warm.
    reusable_evm: ?*ReusableEvm = null,
    /// When false, the caller does not inspect `ExecutionResult.output`, so
    /// the backend may return an empty slice and avoid copying return data.
    capture_output: bool = true,
    /// When true and `reusable_evm` is set, the returned `output` and `logs`
    /// borrow directly from the reusable EVM's transaction arena (valid until
    /// the next call on that `ReusableEvm` or its `deinit`), avoiding a
    /// redundant heap copy.
    borrow_reusable_result: bool = false,
    pending_coinbase_tip: ?*u256 = null,
    coinbase_touched: ?*bool = null,
    dirty_slot_cb_ctx: ?*anyopaque = null,
    dirty_slot_cb: ?*const fn (?*anyopaque, [20]u8, u256) void = null,
};

/// Backend-neutral execution outcome. `output` and `logs` are owned by the
/// allocator passed to `execute` when `owned` is true; release them with `deinit`.
pub const ExecutionResult = struct {
    success: bool,
    failure: ?ExecutionFailure = null,
    evaluator: Evaluator = .external,
    gas_left: u64,
    /// Unspent part of `ExecutionRequest.state_gas`.
    state_gas_left: u64 = 0,
    output: []const u8,
    refund_counter: u64 = 0,
    logs: []const guillotine_mini.Log = &.{},
    created_address: ?primitives.Address = null,
    owned: bool = true,
    accessed_coinbase: bool = true,
    caller_modified: bool = true,

    pub const Fields = struct {
        success: bool,
        failure: ?ExecutionFailure = null,
        evaluator: Evaluator = .external,
        gas_left: u64,
        state_gas_left: u64 = 0,
        output: []const u8 = &.{},
        refund_counter: u64 = 0,
        logs: []const guillotine_mini.Log = &.{},
        created_address: ?primitives.Address = null,
        accessed_coinbase: bool = true,
        caller_modified: bool = true,
    };

    /// Deep-copies `fields.output` and `fields.logs` into `allocator`.
    pub fn initOwned(allocator: std.mem.Allocator, fields: Fields) error{OutOfMemory}!ExecutionResult {
        const output: []const u8 = if (fields.output.len > 0) try allocator.dupe(u8, fields.output) else &.{};
        errdefer if (output.len > 0) allocator.free(output);
        const logs = try cloneLogs(allocator, fields.logs);
        return .{
            .success = fields.success,
            .failure = fields.failure,
            .evaluator = fields.evaluator,
            .gas_left = fields.gas_left,
            .state_gas_left = fields.state_gas_left,
            .output = output,
            .refund_counter = fields.refund_counter,
            .logs = logs,
            .created_address = fields.created_address,
            .owned = true,
            .accessed_coinbase = fields.accessed_coinbase,
            .caller_modified = fields.caller_modified,
        };
    }

    pub fn deinit(self: *ExecutionResult, allocator: std.mem.Allocator) void {
        if (self.owned) {
            if (self.output.len > 0) allocator.free(self.output);
            for (self.logs) |log| {
                if (log.topics.len > 0) allocator.free(log.topics);
                if (log.data.len > 0) allocator.free(log.data);
            }
            if (self.logs.len > 0) allocator.free(self.logs);
        }
        self.* = undefined;
    }
};

/// Vtable for an alternative EVM. `execute` must return a result created with
/// `ExecutionResult.initOwned` (or equivalently owned by `allocator`), apply
/// state changes through `request.host`, and report allocation failure as
/// `error.OutOfMemory` rather than as a failed execution.
pub const ExternalRunner = struct {
    context: ?*anyopaque = null,
    execute: *const fn (
        context: ?*anyopaque,
        allocator: std.mem.Allocator,
        request: ExecutionRequest,
    ) ExecuteError!ExecutionResult,
};

pub const Backend = union(BackendKind) {
    guillotine_mini,
    guillotine,
    external: ExternalRunner,

    pub fn execute(
        self: Backend,
        allocator: std.mem.Allocator,
        request: ExecutionRequest,
    ) ExecuteError!ExecutionResult {
        return switch (self) {
            .guillotine_mini => executeGuillotineMini(allocator, request),
            .guillotine => if (comptime guillotine_supported)
                if (request.inspector != null)
                    executeGuillotineMini(allocator, request)
                else
                    guillotine_backend.execute(allocator, request)
            else
                executeGuillotineMini(allocator, request),
            .external => |runner| runner.execute(runner.context, allocator, request),
        };
    }
};

pub const default_backend: Backend = if (zevm_build_options.default_use_guillotine)
    .guillotine
else
    .guillotine_mini;

/// Select a built-in backend at runtime by kind (`guillotine_mini` or `guillotine`).
pub fn fromKind(kind: BackendKind) Backend {
    return switch (kind) {
        .guillotine_mini => .guillotine_mini,
        .guillotine => .guillotine,
        .external => default_backend,
    };
}

fn cloneLogs(
    allocator: std.mem.Allocator,
    logs: []const guillotine_mini.Log,
) error{OutOfMemory}![]const guillotine_mini.Log {
    if (logs.len == 0) return &.{};
    const out = try allocator.alloc(guillotine_mini.Log, logs.len);
    var initialized: usize = 0;
    errdefer {
        for (out[0..initialized]) |log| {
            if (log.topics.len > 0) allocator.free(log.topics);
            if (log.data.len > 0) allocator.free(log.data);
        }
        allocator.free(out);
    }

    for (logs, 0..) |log, i| {
        const topics: []const u256 = if (log.topics.len > 0) try allocator.dupe(u256, log.topics) else &.{};
        errdefer if (topics.len > 0) allocator.free(topics);
        const data: []const u8 = if (log.data.len > 0) try allocator.dupe(u8, log.data) else &.{};
        out[i] = .{ .address = log.address, .topics = topics, .data = data };
        initialized += 1;
    }
    return out;
}

fn initError(err: anyerror) ExecuteError {
    return if (err == error.OutOfMemory) error.OutOfMemory else error.EvmInitError;
}

fn executeGuillotineMini(
    allocator: std.mem.Allocator,
    request: ExecutionRequest,
) ExecuteError!ExecutionResult {
    // guillotine-mini pre-warms from one access list, so `warm_addresses`
    // join it as entries without storage keys. Declared before the EVM so the
    // merged list outlives it. Uses a small stack buffer for the common case.
    var warm_buf: [16]primitives.AccessList.AccessListEntry = undefined;
    var heap_access_list: ?[]primitives.AccessList.AccessListEntry = null;
    defer if (heap_access_list) |entries| allocator.free(entries);
    const effective_access_list: ?primitives.AccessList.AccessList = if (request.warm_addresses.len > 0) blk: {
        const listed: primitives.AccessList.AccessList = request.access_list orelse &.{};
        const total_len = listed.len + request.warm_addresses.len;
        const entries: []primitives.AccessList.AccessListEntry = if (total_len <= warm_buf.len)
            warm_buf[0..total_len]
        else heap_blk: {
            const allocated = try allocator.alloc(primitives.AccessList.AccessListEntry, total_len);
            heap_access_list = allocated;
            break :heap_blk allocated;
        };
        @memcpy(entries[0..listed.len], listed);
        for (entries[listed.len..], request.warm_addresses) |*entry, address| {
            entry.* = .{ .address = address, .storage_keys = &.{} };
        }
        break :blk entries;
    } else request.access_list;

    const prof = telemetry.currentBlockProfile();
    const t_evm_start = if (prof != null) telemetry.nowNs() else 0;

    var local_evm: GuillotineMiniEvm = undefined;
    const evm: *GuillotineMiniEvm = if (request.reusable_evm) |slot| blk: {
        if (!slot.initialized) {
            slot.evm.init(
                slot.allocator orelse allocator,
                request.host,
                request.hardfork,
                request.block_context,
                request.caller,
                request.gas_price,
                null,
            ) catch |err| return initError(err);
            slot.initialized = true;
            if (prof) |p| p.evm_instances_created += 1;
        } else {
            if (prof) |p| p.evm_instances_reused += 1;
        }
        slot.evm.reconfigureForTx(
            request.host,
            request.hardfork,
            request.block_context,
            request.caller,
            request.gas_price,
            request.precompile_overrides,
        );
        break :blk &slot.evm;
    } else blk: {
        if (prof) |p| p.evm_instances_created += 1;
        local_evm.init(
            allocator,
            request.host,
            request.hardfork,
            request.block_context,
            request.caller,
            request.gas_price,
            null,
        ) catch |err| return initError(err);
        local_evm.precompile_overrides = request.precompile_overrides;
        break :blk &local_evm;
    };
    defer if (request.reusable_evm == null) local_evm.deinit();
    const prev_inspector = evm.inspector;
    evm.inspector = request.inspector orelse request.passive_inspector;
    defer evm.inspector = prev_inspector;
    if (request.blob_versioned_hashes) |hashes| {
        evm.setBlobVersionedHashes(hashes);
    }

    // guillotine-mini reads the top-level frame's code from the pending
    // bytecode: deployed code for calls, init code for creations.
    evm.setBytecode(if (request.to != null) request.code else request.input);
    evm.setAccessList(effective_access_list);
    evm.setStateGasReservoir(request.state_gas);

    const call_params: GuillotineMiniEvm.CallParams = if (request.to) |to|
        .{ .call = .{
            .caller = request.caller,
            .to = to,
            .value = request.value,
            .input = request.input,
            .gas = request.gas,
        } }
    else
        .{ .create = .{
            .caller = request.caller,
            .value = request.value,
            .init_code = request.input,
            .gas = request.gas,
        } };

    const result = evm.call(call_params);
    if (prof) |p| p.evm_exec_ns +|= telemetry.elapsedNs(t_evm_start);

    // guillotine-mini reports host-side allocation failure as a failed call
    // tagged with the error name. That is a node fault, not an EVM outcome.
    const failure = if (result.success) null else try miniFailure(result.error_info);

    const result_output: []const u8 = if (request.capture_output) result.output else &.{};
    if (request.borrow_reusable_result and request.reusable_evm != null) {
        return .{
            .success = result.success,
            .failure = failure,
            .evaluator = .guillotine_mini,
            .gas_left = result.gas_left,
            .state_gas_left = evm.getStateGasReservoir(),
            .output = result_output,
            .refund_counter = result.refund_counter,
            .logs = result.logs,
            .created_address = result.created_address,
            .owned = false,
        };
    }

    return ExecutionResult.initOwned(allocator, .{
        .success = result.success,
        .failure = failure,
        .evaluator = .guillotine_mini,
        .gas_left = result.gas_left,
        .state_gas_left = evm.getStateGasReservoir(),
        .output = result_output,
        .refund_counter = result.refund_counter,
        .logs = result.logs,
        .created_address = result.created_address,
    });
}

/// Mini's top-level call returns an untagged failure for REVERT and an
/// error name for exceptional halts. This also applies to exact-budget reverts.
fn miniFailure(info: ?[]const u8) ExecuteError!ExecutionFailure {
    const name = info orelse return .revert;
    if (std.mem.eql(u8, name, @errorName(error.OutOfMemory)) or
        std.mem.eql(u8, name, @errorName(error.AllocationError))) return error.OutOfMemory;
    if (std.mem.eql(u8, name, @errorName(error.OutOfGas)) or
        std.mem.eql(u8, name, @errorName(error.CodeStoreOutOfGas))) return .out_of_gas;
    if (std.mem.eql(u8, name, @errorName(error.RevertExecution))) return .revert;
    if (std.mem.eql(u8, name, @errorName(error.InvalidOpcode))) return .invalid_opcode;
    return .other_halt;
}

test "simulation keeps named Mini failures distinct from exceptional and host errors" {
    try std.testing.expectEqual(ExecutionFailure.revert, try miniFailure(null));
    try std.testing.expectEqual(ExecutionFailure.revert, try miniFailure("RevertExecution"));
    try std.testing.expectEqual(ExecutionFailure.out_of_gas, try miniFailure("CodeStoreOutOfGas"));
    try std.testing.expectEqual(ExecutionFailure.invalid_opcode, try miniFailure("InvalidOpcode"));
    try std.testing.expectEqual(ExecutionFailure.other_halt, try miniFailure("StackUnderflow"));
    try std.testing.expectError(error.OutOfMemory, miniFailure("AllocationError"));
    try std.testing.expectError(error.OutOfMemory, miniFailure("OutOfMemory"));
}

test {
    _ = @import("evm_backend_test.zig");
}

test "default backend matches build option" {
    const expected: BackendKind = if (zevm_build_options.default_use_guillotine) .guillotine else .guillotine_mini;
    try std.testing.expectEqual(expected, std.meta.activeTag(default_backend));
}

test "external runner receives the request and its context" {
    const Probe = struct {
        calls: usize = 0,
        gas_seen: u64 = 0,

        fn execute(
            context: ?*anyopaque,
            allocator: std.mem.Allocator,
            request: ExecutionRequest,
        ) ExecuteError!ExecutionResult {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            self.calls += 1;
            self.gas_seen = request.gas;
            const topics = [_]u256{7};
            const logs = [_]guillotine_mini.Log{.{
                .address = request.caller,
                .topics = &topics,
                .data = request.input,
            }};
            return ExecutionResult.initOwned(allocator, .{
                .success = true,
                .gas_left = request.gas / 2,
                .output = request.input,
                .logs = &logs,
            });
        }
    };

    var probe = Probe{};
    const backend = Backend{ .external = .{ .context = &probe, .execute = Probe.execute } };
    try std.testing.expectEqual(BackendKind.external, std.meta.activeTag(backend));

    var result = try backend.execute(std.testing.allocator, .{
        .host = undefined,
        .hardfork = .CANCUN,
        .block_context = undefined,
        .caller = primitives.Address.fromU256(1),
        .to = primitives.Address.fromU256(2),
        .value = 0,
        .input = &[_]u8{ 0xaa, 0xbb },
        .gas = 1000,
        .gas_price = 0,
    });
    defer result.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(usize, 1), probe.calls);
    try std.testing.expectEqual(@as(u64, 1000), probe.gas_seen);
    try std.testing.expectEqual(@as(u64, 500), result.gas_left);
    try std.testing.expectEqualSlices(u8, &[_]u8{ 0xaa, 0xbb }, result.output);
    try std.testing.expectEqual(@as(usize, 1), result.logs.len);
    try std.testing.expectEqual(@as(u256, 7), result.logs[0].topics[0]);
}

test "ExecutionResult.initOwned frees partial copies on allocation failure" {
    const topics = [_]u256{ 1, 2 };
    const logs = [_]guillotine_mini.Log{
        .{ .address = primitives.Address.fromU256(1), .topics = &topics, .data = &[_]u8{0x01} },
        .{ .address = primitives.Address.fromU256(2), .topics = &topics, .data = &[_]u8{0x02} },
    };
    try std.testing.checkAllAllocationFailures(std.testing.allocator, struct {
        fn run(allocator: std.mem.Allocator, src_logs: []const guillotine_mini.Log) !void {
            var result = try ExecutionResult.initOwned(allocator, .{
                .success = true,
                .gas_left = 0,
                .output = &[_]u8{0xff},
                .logs = src_logs,
            });
            result.deinit(allocator);
        }
    }.run, .{@as([]const guillotine_mini.Log, &logs)});
}
