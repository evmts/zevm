//! Runs real `zevm` processes against one `--datadir` and checks that only the
//! first one starts, for every pair of storage engines, and that the first one
//! keeps every block it acknowledged.
//!
//! usage: datadir_lock_smoke <path-to-zevm>
const std = @import("std");
const builtin = @import("builtin");

const start_timeout_ns = 60 * std.time.ns_per_s;
const max_startup_log_bytes = 1024 * 1024;

/// Process services shared by every node this tool starts.
const Context = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    environ_map: *const std.process.Environ.Map,
};

const Engine = enum { legacy_disk, flat_lsm };

const Options = struct {
    zevm: []const u8,
    datadir: []const u8,
    engine: Engine,
    port: u16 = 0,
};

const Node = struct {
    child: std.process.Child,
    io: std.Io,
    log: std.Io.File.MultiReader,
    log_buffer: std.Io.File.MultiReader.Buffer(1),
    /// Null when the process exited before its RPC listener opened.
    port: ?u16,
    owns_child: bool,

    /// Starts `zevm` and waits until it listens or exits. Port 0 lets the
    /// system choose. `self` must not move afterwards.
    fn start(self: *Node, context: Context, options: Options) !void {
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
        var environment = try context.environ_map.clone(context.gpa);
        defer environment.deinit();
        // The record that carries the bound port is logged at info level.
        try environment.put("ZEVM_LOG_LEVEL", "info");
        self.io = context.io;
        self.child = try std.process.spawn(context.io, .{
            .argv = &argv,
            .environ_map = &environment,
            .stdin = .ignore,
            .stdout = .ignore,
            .stderr = .pipe,
        });
        self.log.init(context.gpa, context.io, self.log_buffer.toStreams(), &.{self.child.stderr.?});
        self.port = null;
        self.owns_child = true;
        errdefer self.stop(.abrupt) catch |err| logCleanupFailure(err);
        self.port = try self.awaitListener();
    }

    fn awaitListener(self: *Node) !?u16 {
        const marker = "listener bound address=127.0.0.1:";
        const deadline = std.Io.Clock.Timestamp.fromNow(self.io, .{
            .raw = .fromNanoseconds(start_timeout_ns),
            .clock = .awake,
        });
        while (true) {
            const text = self.output();
            if (std.mem.find(u8, text, marker)) |found| {
                const digits = text[found + marker.len ..];
                if (std.mem.indexOfNone(u8, digits, "0123456789")) |end| {
                    return try std.fmt.parseInt(u16, digits[0..end], 10);
                }
            }
            if (text.len > max_startup_log_bytes) return error.StartupLogTooLong;
            self.log.fill(64, .{ .deadline = deadline }) catch |err| switch (err) {
                error.EndOfStream => return null,
                error.Timeout => return error.StartupTimedOut,
                else => return err,
            };
        }
    }

    fn output(self: *Node) []const u8 {
        return self.log.reader(0).buffered();
    }

    const Stop = enum { graceful, abrupt };

    /// `abrupt` is SIGKILL. Windows has no SIGTERM, so both terminate there.
    fn stop(self: *Node, how: Stop) !void {
        if (!self.owns_child) return;
        self.owns_child = false;
        defer self.log.deinit();
        if (builtin.os.tag == .windows) return self.child.kill(self.io);
        // Name the signal here: the test depends on which one the node gets.
        try std.posix.kill(self.child.id.?, if (how == .abrupt) .KILL else .TERM);
        _ = try self.child.wait(self.io);
    }

    /// Reaps a process that exited by itself.
    fn exitCode(self: *Node) !u32 {
        self.owns_child = false;
        defer self.log.deinit();
        return switch (try self.child.wait(self.io)) {
            .exited => |code| code,
            else => error.TerminatedAbnormally,
        };
    }
};

/// Returns the JSON-RPC `result` when it is a quantity, else 0.
fn call(context: Context, port: u16, comptime method: []const u8) !u64 {
    var client = std.http.Client{ .allocator = context.gpa, .io = context.io };
    defer client.deinit();
    var url_buffer: [32]u8 = undefined;
    var body = std.Io.Writer.Allocating.init(context.gpa);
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
    const parsed = try std.json.parseFromSlice(Response, context.gpa, body.written(), .{ .ignore_unknown_fields = true });
    defer parsed.deinit();
    const result = parsed.value.result orelse return error.RpcFailed;
    if (result != .string) return 0;
    return std.fmt.parseInt(u64, result.string, 0);
}

fn expectHead(context: Context, node: *const Node, expected: u64) !void {
    const head = try call(context, node.port orelse return error.OwnerDidNotStart, "eth_blockNumber");
    if (head == expected) return;
    std.debug.print("head is {d}, expected {d}\n", .{ head, expected });
    return error.AcknowledgedBlockLost;
}

/// Starts a second node on the owner's datadir and port, which is what running
/// the same command twice does, and requires it to exit with a named error.
fn expectRefused(context: Context, options: Options) !void {
    var second: Node = undefined;
    try second.start(context, options);
    if (second.port != null) {
        try second.stop(.abrupt);
        return error.SecondOwnerAdmitted;
    }
    const named = std.mem.find(u8, second.output(), "error=DataDirLocked") != null and
        std.mem.find(u8, second.output(), "datadir_locked path=") != null;
    if (!named) std.debug.print("{s}\n", .{second.output()});
    const code = try second.exitCode();
    if (code != 1) return error.UnexpectedExitCode;
    if (!named) return error.MissingDataDirLockedRecord;
}

fn checkPair(context: Context, options: Options, second: Engine) !void {
    {
        var owner: Node = undefined;
        try owner.start(context, options);
        errdefer owner.stop(.abrupt) catch |err| logCleanupFailure(err);
        const port = owner.port orelse return error.OwnerDidNotStart;
        for (0..2) |_| _ = try call(context, port, "evm_mine");
        try expectRefused(context, .{
            .zevm = options.zevm,
            .datadir = options.datadir,
            .engine = second,
            .port = port,
        });
        _ = try call(context, port, "evm_mine");
        try expectHead(context, &owner, 3);
        // `flat_lsm` writes its newest state on a graceful stop only.
        try owner.stop(if (options.engine == .flat_lsm) .graceful else .abrupt);
    }
    // The stopped owner's lock is gone, even after SIGKILL.
    var restarted: Node = undefined;
    try restarted.start(context, options);
    errdefer restarted.stop(.abrupt) catch |err| logCleanupFailure(err);
    if (restarted.port == null) return error.OwnerDidNotRestart;
    if (options.engine == .legacy_disk or builtin.os.tag != .windows) try expectHead(context, &restarted, 3);
    try restarted.stop(.graceful);
}

fn logCleanupFailure(err: anyerror) void {
    std.debug.print("cleanup failed: {s}\n", .{@errorName(err)});
}

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const context: Context = .{ .gpa = gpa, .io = init.io, .environ_map = init.environ_map };
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len != 2) {
        std.debug.print("usage: datadir_lock_smoke <path-to-zevm>\n", .{});
        std.process.exit(2);
    }

    var root_buffer: [64]u8 = undefined;
    var nonce: u64 = undefined;
    init.io.random(std.mem.asBytes(&nonce));
    const root = try std.fmt.bufPrint(&root_buffer, ".zig-cache/tmp/datadir-lock-{x}", .{nonce});
    const cwd = std.Io.Dir.cwd();
    try cwd.createDirPath(init.io, root);
    defer cwd.deleteTree(init.io, root) catch |err| logCleanupFailure(err);

    var failures: usize = 0;
    for (std.enums.values(Engine)) |first| {
        for (std.enums.values(Engine)) |second| {
            const names = .{ @tagName(first), @tagName(second) };
            const datadir = try std.fmt.allocPrint(gpa, "{s}/{s}-{s}", .{root} ++ names);
            defer gpa.free(datadir);
            if (checkPair(context, .{ .zevm = args[1], .datadir = datadir, .engine = first }, second)) {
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
