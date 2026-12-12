//! Light-only browser reactor. Built with the `light_only_wasm` build option,
//! which comptime-removes trusted mode (Engine API, mining, block builder,
//! txpool, debug tracers, eth_simulateV1, fork client, and blob KZG).
const std = @import("std");
const builtin = @import("builtin");

pub const std_options: std.Options = .{ .logFn = @import("browser_alloc.zig").discardLog };
pub const std_options_debug_threaded_io: ?*std.Io.Threaded = null;
pub const std_options_debug_io = @import("platform/native/io.zig").handle();

comptime {
    _ = @import("browser_alloc.zig");
    _ = @import("browser_light.zig");
    if (builtin.cpu.arch.isWasm()) _ = @import("browser_bls_precompiles.zig");
}

/// Releases a buffer returned by `zevm_light_step` or `zevm_light_status_json`.
/// Same contract as the combined reactor's `zevm_node_free_response`.
export fn zevm_node_free_response(response: ?[*]u8, response_len: usize) void {
    if (response) |bytes| std.heap.c_allocator.free(bytes[0..response_len]);
}
