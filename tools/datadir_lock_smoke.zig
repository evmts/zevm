//! Runs real `zevm` processes against one `--datadir` and checks that only the
//! first one starts, for every pair of storage engines, and that the first one
//! keeps every block it acknowledged.
//!
//! usage: datadir_lock_smoke <path-to-zevm>
const std = @import("std");
const builtin = @import("builtin");

const start_timeout_ns = 60 * std.time.ns_per_s;
const max_startup_log_bytes = 1024 * 1024;
const Stream = enum { stderr };

const Engine = enum { legacy_disk, flat_lsm };

const Options = struct {
    zevm: []const u8,
    datadir: []const u8,
    engine: Engine,
    port: u16 = 0,
};

const Node = struct {
    child: std.process.Child,
    log: std.Io.Poller(Stream),
    /// Null when the process exited before its RPC listener opened.
    port: ?u16,
    owns_child: bool,

    /// Starts `zevm` and waits until it listens or exits. Port 0 lets the
    /// system choose. `self` must not move afterwards.
    fn start(self: *Node, gpa: std.mem.Allocator, options: Options) !void {
        var port_text: [5]u8 = undefined;
        const argv = [_][]const u8{
            options.zevm,
            "--port",
            try std.fmt.bufPrint(&port_text, "{d}", .{options.port}),
            "--storage-engine",
            @tagName(options.engine),
            "--datadir",
            options.datadir,
        };
        var environment = try std.process.getEnvMap(gpa);
        defer environment.deinit();
        // The record that carries the bound port is logged at info level.
        try environment.put("ZEVM_LOG_LEVEL", "info");
        self.child = std.process.Child.init(&argv, gpa);
        self.child.stdin_behavior = .Ignore;
        self.child.stdout_behavior = .Ignore;
        self.child.stderr_behavior = .Pipe;
        self.child.env_map = &environment;
        try self.child.spawn();
        self.log = std.Io.poll(gpa, Stream, .{ .stderr = self.child.stderr.? });
        self.port = null;
        self.owns_child = true;
        errdefer self.stop(.abrupt) catch |err| logCleanupFailure(err);
        self.port = try self.awaitListener();
    }

    fn awaitListener(self: *Node) !?u16 {
        const marker = "listener bound address=127.0.0.1:";
        var timer = try std.time.Timer.start();
        while (true) {
            const text = self.output();
            if (std.mem.indexOf(u8, text, marker)) |found| {
                const digits = text[found + marker.len ..];
                if (std.mem.indexOfNone(u8, digits, "0123456789")) |end| {
                    return try std.fmt.parseInt(u16, digits[0..end], 10);
                }
            }
            if (text.len > max_startup_log_bytes) return error.StartupLogTooLong;
            const elapsed = timer.read();
            if (elapsed >= start_timeout_ns) return error.StartupTimedOut;
            if (!try self.log.pollTimeout(start_timeout_ns - elapsed)) return null;
        }
    }

    fn output(self: *Node) []const u8 {
        return self.log.reader(.stderr).buffered();
    }

    const Stop = enum { graceful, abrupt };

    /// `abrupt` is SIGKILL. Windows has no SIGTERM, so both terminate there.
    fn stop(self: *Node, how: Stop) !void {
        if (!self.owns_child) return;
        self.owns_child = false;
        defer self.log.deinit();
        if (builtin.os.tag != .windows and how == .abrupt) {
            std.posix.kill(self.child.id, std.posix.SIG.KILL) catch |err| switch (err) {
                error.ProcessNotFound => {},
                else => {
                    _ = self.child.kill() catch |cleanup| logCleanupFailure(cleanup);
                    return err;
                },
            };
        }
        if (builtin.os.tag != .windows and how == .abrupt) {
            _ = try self.child.wait();
        } else {
            _ = try self.child.kill();
        }
    }

    /// Reaps a process that exited by itself.
    fn exitCode(self: *Node) !u32 {
        self.owns_child = false;
        defer self.log.deinit();
        return switch (try self.child.wait()) {
            .Exited => |code| code,
            else => error.TerminatedAbnormally,
        };
    }
};

/// Returns the JSON-RPC `result` when it is a quantity, else 0.
fn call(gpa: std.mem.Allocator, port: u16, comptime method: []const u8) !u64 {
    var client = std.http.Client{ .allocator = gpa };
    defer client.deinit();
    var url_buffer: [32]u8 = undefined;
    var body = std.Io.Writer.Allocating.init(gpa);
    defer body.deinit();
    const answer = try client.fetch(.{
        .location = .{ .url = try std.fmt.bufPrint(&url_buffer, "http://127.0.0.1:{d}/", .{port}) },
        .method = .POST,
        .payload = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"" ++ method ++ "\",\"params\":[]}",
        .headers = .{ .content_type = .{ .override = "application/json" } },
        .keep_alive = false,
        .response_writer = &body.writer,
    });
    if (answer.status != .ok) return error.UnexpectedHttpStatus;
    const Response = struct { result: ?std.json.Value = null };
    const parsed = try std.json.parseFromSlice(Response, gpa, body.written(), .{ .ignore_unknown_fields = true });
    defer parsed.deinit();
    const result = parsed.value.result orelse return error.RpcFailed;
    if (result != .string) return 0;
    return std.fmt.parseInt(u64, result.string, 0);
}

fn expectHead(gpa: std.mem.Allocator, node: *const Node, expected: u64) !void {
    const head = try call(gpa, node.port orelse return error.OwnerDidNotStart, "eth_blockNumber");
    if (head == expected) return;
    std.debug.print("head is {d}, expected {d}\n", .{ head, expected });
    return error.AcknowledgedBlockLost;
}

/// Starts a second node on the owner's datadir and port, which is what running
/// the same command twice does, and requires it to exit with a named error.
fn expectRefused(gpa: std.mem.Allocator, options: Options) !void {
    var second: Node = undefined;
    try second.start(gpa, options);
    if (second.port != null) {
        try second.stop(.abrupt);
        return error.SecondOwnerAdmitted;
    }
    const named = std.mem.indexOf(u8, second.output(), "error=DataDirLocked") != null and
        std.mem.indexOf(u8, second.output(), "datadir_locked path=") != null;
    if (!named) std.debug.print("{s}\n", .{second.output()});
    const code = try second.exitCode();
    if (code != 1) return error.UnexpectedExitCode;
    if (!named) return error.MissingDataDirLockedRecord;
}

fn checkPair(gpa: std.mem.Allocator, options: Options, second: Engine) !void {
    {
        var owner: Node = undefined;
        try owner.start(gpa, options);
        errdefer owner.stop(.abrupt) catch |err| logCleanupFailure(err);
        const port = owner.port orelse return error.OwnerDidNotStart;
        for (0..2) |_| _ = try call(gpa, port, "evm_mine");
        try expectRefused(gpa, .{
            .zevm = options.zevm,
            .datadir = options.datadir,
            .engine = second,
            .port = port,
        });
        _ = try call(gpa, port, "evm_mine");
        try expectHead(gpa, &owner, 3);
        // `flat_lsm` writes its newest state on a graceful stop only.
        try owner.stop(if (options.engine == .flat_lsm) .graceful else .abrupt);
    }
    // The stopped owner's lock is gone, even after SIGKILL.
    var restarted: Node = undefined;
    try restarted.start(gpa, options);
    errdefer restarted.stop(.abrupt) catch |err| logCleanupFailure(err);
    if (restarted.port == null) return error.OwnerDidNotRestart;
    if (options.engine == .legacy_disk or builtin.os.tag != .windows) try expectHead(gpa, &restarted, 3);
    try restarted.stop(.graceful);
}

fn logCleanupFailure(err: anyerror) void {
    std.debug.print("cleanup failed: {s}\n", .{@errorName(err)});
}

pub fn main() !void {
    var debug_allocator = std.heap.DebugAllocator(.{}){};
    defer _ = debug_allocator.deinit();
    const gpa = debug_allocator.allocator();
    const args = try std.process.argsAlloc(gpa);
    defer std.process.argsFree(gpa, args);
    if (args.len != 2) {
        std.debug.print("usage: datadir_lock_smoke <path-to-zevm>\n", .{});
        std.process.exit(2);
    }

    var root_buffer: [64]u8 = undefined;
    const root = try std.fmt.bufPrint(&root_buffer, ".zig-cache/tmp/datadir-lock-{x}", .{std.crypto.random.int(u64)});
    try std.fs.cwd().makePath(root);
    defer std.fs.cwd().deleteTree(root) catch |err| logCleanupFailure(err);

    var failures: usize = 0;
    for (std.enums.values(Engine)) |first| {
        for (std.enums.values(Engine)) |second| {
            const names = .{ @tagName(first), @tagName(second) };
            const datadir = try std.fmt.allocPrint(gpa, "{s}/{s}-{s}", .{root} ++ names);
            defer gpa.free(datadir);
            if (checkPair(gpa, .{ .zevm = args[1], .datadir = datadir, .engine = first }, second)) {
                std.debug.print("datadir-lock-smoke: owner={s} second={s} ok\n", names);
            } else |err| {
                failures += 1;
                std.debug.print("datadir-lock-smoke: owner={s} second={s} FAILED {s}\n", names ++ .{@errorName(err)});
            }
        }
    }
    // Exiting here skips the cleanup and keeps the datadirs for inspection.
    if (failures > 0) std.process.exit(1);
}
