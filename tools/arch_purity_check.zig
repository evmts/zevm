//! Architecture purity gate verifying that platform-agnostic core modules
//! never import OS/POSIX/socket/thread/filesystem/clock primitives directly
//! and that core runtime modules do not scatter `builtin.os.tag == .wasi` or
//! `builtin.target.cpu.arch == .wasm32` feature-disabling branches.
const std = @import("std");

const pure_modules = [_][]const u8{
    "src/platform/clock.zig",
    "src/platform/http.zig",
    "src/platform/scheduler.zig",
    "src/platform/store.zig",
    "src/platform/crypto.zig",
    "src/platform/entropy.zig",
    "src/platform/observability.zig",
    "src/platform/services.zig",
    "src/database/state_store.zig",
    "src/node/config.zig",
    "src/node/node.zig",
    "src/rpc/router.zig",
    "src/rpc/pipeline.zig",
};

const forbidden_in_pure = [_][]const u8{
    "std.fs",
    "std.net",
    "std.http",
    "std.Thread",
    "std.time",
    "std.posix",
    "std.process",
    "std.crypto.random",
    "std.heap.c_allocator",
    "std.heap.page_allocator",
    "@cImport",
    ".os.tag == .wasi",
    ".cpu.arch == .wasm32",
};

const no_target_gate_modules = [_][]const u8{
    "src/node/runtime.zig",
    "src/rpc/dispatch_wiring.zig",
    "src/consensus_verifier.zig",
    "src/beacon_api.zig",
    "src/light_proof.zig",
    "src/consensus_sync.zig",
};

const forbidden_target_gates = [_][]const u8{
    ".os.tag == .wasi",
    ".cpu.arch == .wasm32",
};

const no_direct_os_io_modules = [_][]const u8{
    "src/node/runtime.zig",
    "src/consensus_sync.zig",
    "src/light_proof.zig",
};

const forbidden_direct_os_io = [_][]const u8{
    "std.Thread.spawn",
    "std.Thread.sleep",
    "std.http.Client",
    "std.time.timestamp",
};

pub fn main() !void {
    var gpa = std.heap.GeneralPurposeAllocator(.{}){};
    defer _ = gpa.deinit();
    const allocator = gpa.allocator();

    var violations: usize = 0;

    for (pure_modules) |path| {
        violations += try checkFile(allocator, path, &forbidden_in_pure);
    }
    for (no_target_gate_modules) |path| {
        violations += try checkFile(allocator, path, &forbidden_target_gates);
    }
    for (no_direct_os_io_modules) |path| {
        violations += try checkFile(allocator, path, &forbidden_direct_os_io);
    }

    if (violations > 0) {
        std.debug.print("arch-purity-check failed with {} violation(s)\n", .{violations});
        std.process.exit(1);
    }
}

fn checkFile(
    allocator: std.mem.Allocator,
    path: []const u8,
    forbidden: []const []const u8,
) !usize {
    const content = try std.fs.cwd().readFileAlloc(allocator, path, 4 * 1024 * 1024);
    defer allocator.free(content);

    var violations: usize = 0;
    var lines = std.mem.splitScalar(u8, content, '\n');
    var line_no: usize = 1;
    while (lines.next()) |line| : (line_no += 1) {
        const trimmed = std.mem.trimLeft(u8, line, " \t");
        if (std.mem.startsWith(u8, trimmed, "//")) continue;
        for (forbidden) |needle| {
            if (std.mem.indexOf(u8, trimmed, needle) != null) {
                std.debug.print("PURITY VIOLATION {s}:{}: forbidden '{s}'\n", .{ path, line_no, needle });
                violations += 1;
            }
        }
    }
    return violations;
}
