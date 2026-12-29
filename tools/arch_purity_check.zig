//! Architecture purity gate verifying that platform-agnostic core modules
//! never import OS/POSIX/socket/thread/filesystem/clock primitives directly
//! and that core runtime modules do not scatter `builtin.os.tag == .wasi` or
//! `builtin.target.cpu.arch == .wasm32` feature-disabling branches.
//!
//! It also keeps direct 64-bit atomics out of `src/`. They do not compile on
//! 32-bit targets such as `x86-windows` (the `win32-ia32` npm addon), and Zig
//! only reports that for code the 32-bit build reaches. `src/portable_atomic.zig`
//! is the one place allowed to use them.
const std = @import("std");

const pure_modules = [_][]const u8{
    "src/platform/clock.zig",
    "src/platform/http.zig",
    "src/platform/scheduler.zig",
    "src/platform/store.zig",
    "src/platform/kv.zig",
    "src/platform/executor.zig",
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

/// Pure OS-free full-node subsystems checked recursively when present.
const pure_dirs = [_][]const u8{
    "src/flat",
    "src/pathtrie",
    "src/chainstore",
    "src/prewarm",
    "src/era",
    "src/snapsync",
    "src/fullnode",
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

const portable_atomic_dir = "src";
const portable_atomic_module = "src/portable_atomic.zig";

const forbidden_wide_atomics = [_][]const u8{
    "std.atomic.Value(u64)",
    "std.atomic.Value(i64)",
    "@atomicLoad(u64",
    "@atomicLoad(i64",
    "@atomicStore(u64",
    "@atomicStore(i64",
    "@atomicRmw(u64",
    "@atomicRmw(i64",
    "@cmpxchgStrong(u64",
    "@cmpxchgStrong(i64",
    "@cmpxchgWeak(u64",
    "@cmpxchgWeak(i64",
};

pub fn main() !void {
    var gpa = std.heap.GeneralPurposeAllocator(.{}){};
    defer _ = gpa.deinit();
    const allocator = gpa.allocator();

    var violations: usize = 0;

    for (pure_modules) |path| {
        violations += try checkFile(allocator, path, &forbidden_in_pure);
    }
    for (pure_dirs) |dir_path| {
        violations += try checkDir(allocator, dir_path, &forbidden_in_pure, null);
    }
    violations += try checkDir(allocator, portable_atomic_dir, &forbidden_wide_atomics, portable_atomic_module);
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

fn checkDir(
    allocator: std.mem.Allocator,
    dir_path: []const u8,
    forbidden: []const []const u8,
    exempt_path: ?[]const u8,
) !usize {
    var dir = std.fs.cwd().openDir(dir_path, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return 0,
        else => return err,
    };
    defer dir.close();

    var walker = try dir.walk(allocator);
    defer walker.deinit();
    var violations: usize = 0;
    while (try walker.next()) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.path, ".zig")) continue;
        // Not `path.join`: Windows would join with `\` and never match `exempt_path`.
        const full = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ dir_path, entry.path });
        defer allocator.free(full);
        if (exempt_path) |exempt| {
            if (std.mem.eql(u8, full, exempt)) continue;
        }
        violations += try checkFile(allocator, full, forbidden);
    }
    return violations;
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
