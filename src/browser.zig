//! Combined browser reactor: trusted dev node (`zevm_node_*`), blob KZG, and
//! the light client (`zevm_light_*`). `browser_light_entry.zig` is the
//! light-only reactor.
const std = @import("std");
const builtin = @import("builtin");

pub const std_options: std.Options = .{ .logFn = @import("browser_alloc.zig").discardLog };
pub const std_options_debug_threaded_io: ?*std.Io.Threaded = null;
pub const std_options_debug_io = @import("platform/native/io.zig").handle();

comptime {
    _ = @import("browser_alloc.zig");
    _ = @import("embedded_node.zig");
    _ = @import("browser_light.zig");
    if (builtin.cpu.arch.isWasm()) _ = @import("browser_bls_precompiles.zig");
}
