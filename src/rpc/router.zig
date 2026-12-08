//! Pluggable, platform-agnostic JSON-RPC module router.
//!
//! Replaces monolithic method switching with composable `RpcModule` plugins
//! (e.g. `eth`, `net`, `web3`, `engine`, `zevm`, `debug`, or custom user
//! namespaces) and an explicit per-request `RpcContext` carrying structured
//! error details without thread-local storage.
const std = @import("std");
const platform = @import("../platform/root.zig");
const dispatcher = @import("dispatcher.zig");

/// Structured JSON-RPC error metadata attached to a single request context
/// instead of process/thread-local side channels.
pub const RpcErrorDetail = struct {
    code: i32,
    message: []const u8,
    data: ?[]const u8 = null,
};

/// Per-request execution context passed into every `RpcModule.dispatch`.
pub const RpcContext = struct {
    platform: platform.PlatformServices = platform.PlatformServices.freestanding(),
    error_detail: ?RpcErrorDetail = null,

    pub fn setError(self: *RpcContext, code: i32, message: []const u8, data: ?[]const u8) void {
        self.error_detail = .{
            .code = code,
            .message = message,
            .data = data,
        };
    }

    pub fn takeError(self: *RpcContext) ?RpcErrorDetail {
        const detail = self.error_detail;
        self.error_detail = null;
        return detail;
    }
};

/// Fat-pointer VTable for a pluggable JSON-RPC namespace or middleware module.
pub const RpcModule = struct {
    ptr: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        name: *const fn (ptr: *anyopaque) []const u8,
        supports: *const fn (ptr: *anyopaque, method_name: []const u8) bool,
        dispatch: *const fn (
            ptr: *anyopaque,
            ctx: *RpcContext,
            allocator: std.mem.Allocator,
            method_name: []const u8,
            params: ?std.json.Value,
        ) anyerror!std.json.Value,
    };

    pub fn name(self: RpcModule) []const u8 {
        return self.vtable.name(self.ptr);
    }

    pub fn supports(self: RpcModule, method_name: []const u8) bool {
        return self.vtable.supports(self.ptr, method_name);
    }

    pub fn dispatch(
        self: RpcModule,
        ctx: *RpcContext,
        allocator: std.mem.Allocator,
        method_name: []const u8,
        params: ?std.json.Value,
    ) anyerror!std.json.Value {
        return self.vtable.dispatch(self.ptr, ctx, allocator, method_name, params);
    }
};

/// Composable router dispatching JSON-RPC methods across registered `RpcModule`
/// plugins in priority order.
pub const RpcRouter = struct {
    allocator: std.mem.Allocator,
    platform: platform.PlatformServices = platform.PlatformServices.freestanding(),
    mode_label: []const u8 = "trusted",
    modules: std.ArrayListUnmanaged(RpcModule) = .empty,

    pub fn init(allocator: std.mem.Allocator, services: platform.PlatformServices) RpcRouter {
        return .{
            .allocator = allocator,
            .platform = services,
        };
    }

    pub fn deinit(self: *RpcRouter) void {
        self.modules.deinit(self.allocator);
        self.* = undefined;
    }

    pub fn register(self: *RpcRouter, module: RpcModule) !void {
        try self.modules.append(self.allocator, module);
    }

    pub fn supportsMethod(self: *const RpcRouter, method_name: []const u8) bool {
        for (self.modules.items) |module| {
            if (module.supports(method_name)) return true;
        }
        return false;
    }

    pub fn dispatch(
        self: *const RpcRouter,
        ctx: *RpcContext,
        allocator: std.mem.Allocator,
        method_name: []const u8,
        params: ?std.json.Value,
    ) anyerror!std.json.Value {
        for (self.modules.items) |module| {
            if (module.supports(method_name)) {
                return module.dispatch(ctx, allocator, method_name, params);
            }
        }
        return error.MethodNotFound;
    }

    /// Returns a JSON object mapping each registered module name to `"1.0"`
    /// (suitable for `rpc_modules`).
    pub fn modulesJsonValue(self: *const RpcRouter, allocator: std.mem.Allocator) !std.json.Value {
        var map: std.json.ObjectMap = .empty;
        errdefer {
            var it = map.iterator();
            while (it.next()) |entry| {
                allocator.free(entry.key_ptr.*);
                allocator.free(entry.value_ptr.*.string);
            }
            map.deinit(allocator);
        }
        for (self.modules.items) |module| {
            const key = try allocator.dupe(u8, module.name());
            errdefer allocator.free(key);
            const val = try allocator.dupe(u8, "1.0");
            errdefer allocator.free(val);
            try map.put(allocator, key, .{ .string = val });
        }
        return .{ .object = map };
    }

    /// Adapts this router into `dispatcher.HandlerRegistry` so it plugs into
    /// `rpc/server.zig`, `rpc/pipeline.zig`, and `embedded_node.zig`.
    pub fn handlerRegistry(self: *const RpcRouter) dispatcher.HandlerRegistry {
        return .{
            .context = @ptrCast(@constCast(self)),
            .on_method_with_context = dispatchAdapter,
            .mode_name = modeNameAdapter,
        };
    }

    fn dispatchAdapter(
        context: ?*anyopaque,
        allocator: std.mem.Allocator,
        method_name: []const u8,
        params: ?std.json.Value,
    ) anyerror!std.json.Value {
        const self: *const RpcRouter = @ptrCast(@alignCast(context orelse return error.MethodNotFound));
        var ctx = RpcContext{ .platform = self.platform };
        return self.dispatch(&ctx, allocator, method_name, params);
    }

    fn modeNameAdapter(context: ?*anyopaque) []const u8 {
        const self: *const RpcRouter = @ptrCast(@alignCast(context orelse return "unknown"));
        return self.mode_label;
    }
};

test "RpcRouter dispatches across pluggable RpcModules with per-request RpcContext" {
    const PingModule = struct {
        hits: usize = 0,

        const vtable = RpcModule.VTable{
            .name = nameFn,
            .supports = supportsFn,
            .dispatch = dispatchFn,
        };

        fn module(self: *@This()) RpcModule {
            return .{ .ptr = @ptrCast(self), .vtable = &vtable };
        }

        fn nameFn(_: *anyopaque) []const u8 {
            return "ping";
        }

        fn supportsFn(_: *anyopaque, method_name: []const u8) bool {
            return std.mem.eql(u8, method_name, "ping_echo") or std.mem.eql(u8, method_name, "ping_fail");
        }

        fn dispatchFn(
            ptr: *anyopaque,
            ctx: *RpcContext,
            allocator: std.mem.Allocator,
            method_name: []const u8,
            _: ?std.json.Value,
        ) anyerror!std.json.Value {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            self.hits += 1;
            if (std.mem.eql(u8, method_name, "ping_fail")) {
                ctx.setError(-32099, "custom module error", "0xdead");
                return error.SimulationRpcError;
            }
            return .{ .string = try allocator.dupe(u8, "pong") };
        }
    };

    var ping = PingModule{};
    var router = RpcRouter.init(std.testing.allocator, platform.PlatformServices.freestanding());
    defer router.deinit();
    try router.register(ping.module());

    try std.testing.expect(router.supportsMethod("ping_echo"));
    try std.testing.expect(!router.supportsMethod("unknown_method"));

    var ctx = RpcContext{ .platform = router.platform };
    const result = try router.dispatch(&ctx, std.testing.allocator, "ping_echo", null);
    defer std.testing.allocator.free(result.string);
    try std.testing.expectEqualStrings("pong", result.string);
    try std.testing.expectEqual(@as(usize, 1), ping.hits);

    try std.testing.expectError(
        error.SimulationRpcError,
        router.dispatch(&ctx, std.testing.allocator, "ping_fail", null),
    );
    const detail = ctx.takeError().?;
    try std.testing.expectEqual(@as(i32, -32099), detail.code);
    try std.testing.expectEqualStrings("custom module error", detail.message);
    try std.testing.expectEqualStrings("0xdead", detail.data.?);
    try std.testing.expectEqual(@as(?RpcErrorDetail, null), ctx.takeError());
}
