const std = @import("std");
const builtin = @import("builtin");
pub const pmu = @import("pmu.zig");

pub const Config = struct {
    suite: []const u8,
    min_ms: u64 = 40,
    samples: usize = 25,
    min_iters: usize = 1,
    max_iters: usize = 2_000_000,
    filter: ?[]const u8 = null,
    json_out: ?[]const u8 = null,
    quick: bool = false,
};

pub const Metric = struct {
    name: []const u8,
    iters: usize,
    samples: usize,
    min_ns: f64,
    p50_ns: f64,
    mean_ns: f64,
    stddev_ns: f64,
    cv_pct: f64,
    p95_ns: f64,
    p99_ns: f64,
    max_ns: f64,
    ops_per_sec: f64,
    bytes_per_op: ?u64 = null,
    gas_per_op: ?u64 = null,
    samples_ns: []const f64 = &.{},
    pmu_sample: pmu.Sample = .{},
    /// First quartile (linear interpolation, same method as p50/p95/p99).
    p25_ns: f64 = 0,
    /// Third quartile.
    p75_ns: f64 = 0,
    /// Interquartile range `p75_ns - p25_ns`.
    iqr_ns: f64 = 0,
};

/// Order statistics and dispersion of one benchmark's per-iteration samples.
pub const Summary = struct {
    samples: usize,
    min_ns: f64,
    p25_ns: f64,
    p50_ns: f64,
    p75_ns: f64,
    iqr_ns: f64,
    p95_ns: f64,
    p99_ns: f64,
    max_ns: f64,
    mean_ns: f64,
    stddev_ns: f64,
    cv_pct: f64,
    ops_per_sec: f64,
};

/// Sorts `sample_ns` ascending in place and summarizes it. Percentiles use
/// linear interpolation between closest ranks; stddev is Bessel-corrected.
pub fn summarize(sample_ns: []f64) Summary {
    std.debug.assert(sample_ns.len > 0);
    std.mem.sort(f64, sample_ns, {}, comptime std.sort.asc(f64));

    var sum: f64 = 0;
    for (sample_ns) |v| sum += v;
    const n: f64 = @floatFromInt(sample_ns.len);
    const mean = sum / n;

    var sq_diff_sum: f64 = 0;
    for (sample_ns) |v| {
        const d = v - mean;
        sq_diff_sum += d * d;
    }
    const stddev = if (sample_ns.len > 1) @sqrt(sq_diff_sum / (n - 1.0)) else 0.0;
    const p25 = percentile(sample_ns, 0.25);
    const p50 = percentile(sample_ns, 0.50);
    const p75 = percentile(sample_ns, 0.75);
    std.debug.assert(p25 <= p50 and p50 <= p75);
    return .{
        .samples = sample_ns.len,
        .min_ns = sample_ns[0],
        .p25_ns = p25,
        .p50_ns = p50,
        .p75_ns = p75,
        .iqr_ns = p75 - p25,
        .p95_ns = percentile(sample_ns, 0.95),
        .p99_ns = percentile(sample_ns, 0.99),
        .max_ns = sample_ns[sample_ns.len - 1],
        .mean_ns = mean,
        .stddev_ns = stddev,
        .cv_pct = if (mean > 0) (stddev / mean) * 100.0 else 0.0,
        .ops_per_sec = if (p50 > 0) 1_000_000_000.0 / p50 else 0.0,
    };
}

/// One implementation in an interleaved comparison. `run` is the only timed
/// call; `setup` runs before the timer starts and `teardown` after it stops,
/// once per iteration, so cold-state construction never lands in a sample.
pub const TimedSide = struct {
    name: []const u8,
    ctx: *anyopaque,
    run: *const fn (ctx: *anyopaque) anyerror!void,
    setup: ?*const fn (ctx: *anyopaque) anyerror!void = null,
    teardown: ?*const fn (ctx: *anyopaque) void = null,
};

pub const InterleaveOptions = struct {
    /// Untimed rounds over every side before sampling.
    warmup_rounds: usize = 2,
    /// Iterations per sample, identical for every side. Null calibrates from
    /// the fastest side so every side's sample meets the `min_ms` floor.
    iters_per_sample: ?usize = null,
    bytes_per_op: ?u64 = null,
    gas_per_op: ?u64 = null,
};

/// Index range of the metrics `runInterleaved` appended, in `sides` order.
pub const InterleavedResult = struct {
    first_metric: usize,
    count: usize,
};

pub const max_interleaved_sides: usize = 8;

pub fn io() std.Io {
    return std.Io.Threaded.global_single_threaded.io();
}

fn monotonicNanoseconds() u64 {
    return @intCast(@max(0, std.Io.Clock.awake.now(io()).nanoseconds));
}

pub const BenchOptions = struct {
    bytes_per_op: ?u64 = null,
    gas_per_op: ?u64 = null,
    warmup_iters: usize = 3,
    min_iters: ?usize = null,
    max_iters: ?usize = null,
};

pub fn parseArgs(allocator: std.mem.Allocator, process_args: std.process.Args, default_suite: []const u8) !Config {
    var cfg = Config{ .suite = default_suite };
    var args = try process_args.iterateAllocator(allocator);
    defer args.deinit();
    _ = args.next(); // argv[0]

    while (args.next()) |arg| {
        if (std.mem.eql(u8, arg, "--min-ms")) {
            const val = args.next() orelse return error.MissingArgValue;
            cfg.min_ms = try std.fmt.parseInt(u64, val, 10);
        } else if (std.mem.eql(u8, arg, "--samples")) {
            const val = args.next() orelse return error.MissingArgValue;
            cfg.samples = @max(1, try std.fmt.parseInt(usize, val, 10));
        } else if (std.mem.eql(u8, arg, "--filter")) {
            const val = args.next() orelse return error.MissingArgValue;
            cfg.filter = try allocator.dupe(u8, val);
        } else if (std.mem.eql(u8, arg, "--json-out")) {
            const val = args.next() orelse return error.MissingArgValue;
            cfg.json_out = try allocator.dupe(u8, val);
        } else if (std.mem.eql(u8, arg, "--suite")) {
            const val = args.next() orelse return error.MissingArgValue;
            cfg.suite = try allocator.dupe(u8, val);
        } else if (std.mem.eql(u8, arg, "--quick")) {
            cfg.quick = true;
            cfg.min_ms = 10;
            cfg.samples = 5;
        }
    }
    return cfg;
}

pub const Runner = struct {
    allocator: std.mem.Allocator,
    config: Config,
    metrics: std.ArrayList(Metric) = .empty,
    pmu_collector: pmu.Collector,
    /// Extra top-level JSON members (`"key": value, ...`, no trailing comma)
    /// appended after `benchmarks`. Suites use it for parity and environment
    /// blocks; v1 consumers ignore unknown members.
    extra_json: ?[]const u8 = null,

    pub fn init(allocator: std.mem.Allocator, config: Config) Runner {
        return .{
            .allocator = allocator,
            .config = config,
            .pmu_collector = pmu.Collector.init(),
        };
    }

    pub fn deinit(self: *Runner) void {
        for (self.metrics.items) |m| {
            if (m.samples_ns.len > 0) self.allocator.free(m.samples_ns);
        }
        self.metrics.deinit(self.allocator);
        self.pmu_collector.deinit();
    }

    pub fn shouldRun(self: *const Runner, name: []const u8) bool {
        if (self.config.filter) |flt| {
            return std.mem.find(u8, name, flt) != null;
        }
        return true;
    }

    /// Run a benchmark function `fn (ctx: *Ctx) anyerror!void` with warmup and calibrated samples.
    pub fn run(
        self: *Runner,
        name: []const u8,
        ctx: anytype,
        comptime benchFn: anytype,
        opts: BenchOptions,
    ) !void {
        if (!self.shouldRun(name)) return;

        // Warmup
        var w: usize = 0;
        while (w < opts.warmup_iters) : (w += 1) {
            try benchFn(ctx);
        }

        const min_iters = opts.min_iters orelse self.config.min_iters;
        const max_iters = opts.max_iters orelse self.config.max_iters;
        const target_total_ns: u64 = self.config.min_ms * std.time.ns_per_ms;
        const target_sample_ns: u64 = @max(1_000_000, target_total_ns / self.config.samples);

        // Calibrate iterations per sample
        var iters_per_sample: usize = min_iters;
        while (iters_per_sample < max_iters) {
            const start_ns = monotonicNanoseconds();
            var i: usize = 0;
            while (i < iters_per_sample) : (i += 1) {
                try benchFn(ctx);
            }
            const elapsed = (monotonicNanoseconds() -| start_ns);
            if (elapsed >= target_sample_ns) break;
            if (elapsed == 0) {
                iters_per_sample = @min(max_iters, iters_per_sample * 10);
            } else {
                const scale = @max(@as(u64, 2), (target_sample_ns + elapsed - 1) / elapsed);
                const next = iters_per_sample *| @as(usize, @intCast(@min(scale, 16)));
                iters_per_sample = @min(max_iters, @max(iters_per_sample + 1, next));
            }
        }

        const sample_count = self.config.samples;
        const sample_ns = try self.allocator.alloc(f64, sample_count);
        defer self.allocator.free(sample_ns);

        var total_iters: usize = 0;
        var pmu_mid: pmu.Sample = .{};
        for (0..sample_count) |s| {
            const capture_pmu = (s == sample_count / 2);
            if (capture_pmu) self.pmu_collector.start();
            const start_ns = monotonicNanoseconds();
            var i: usize = 0;
            while (i < iters_per_sample) : (i += 1) {
                try benchFn(ctx);
            }
            const elapsed = (monotonicNanoseconds() -| start_ns);
            if (capture_pmu) pmu_mid = self.pmu_collector.stop();
            sample_ns[s] = @as(f64, @floatFromInt(elapsed)) / @as(f64, @floatFromInt(iters_per_sample));
            total_iters += iters_per_sample;
        }

        try self.recordMetric(name, sample_ns, total_iters, opts, pmu_mid);
    }

    /// Run a benchmark with untimed setup and teardown hooks around each iteration.
    /// `setupFn(ctx)` runs before the timer starts; `teardownFn(ctx)` runs after the timer stops.
    pub fn runWithSetup(
        self: *Runner,
        name: []const u8,
        ctx: anytype,
        comptime setupFn: anytype,
        comptime benchFn: anytype,
        comptime teardownFn: anytype,
        opts: BenchOptions,
    ) !void {
        if (!self.shouldRun(name)) return;

        // Warmup
        var w: usize = 0;
        while (w < opts.warmup_iters) : (w += 1) {
            try setupFn(ctx);
            defer teardownFn(ctx);
            try benchFn(ctx);
        }

        const min_iters = opts.min_iters orelse self.config.min_iters;
        const max_iters = opts.max_iters orelse self.config.max_iters;
        const target_total_ns: u64 = self.config.min_ms * std.time.ns_per_ms;
        const target_sample_ns: u64 = @max(1_000_000, target_total_ns / self.config.samples);

        // Calibrate iterations per sample using only the timed benchFn window
        var iters_per_sample: usize = min_iters;
        while (iters_per_sample < max_iters) {
            var elapsed: u64 = 0;
            var i: usize = 0;
            while (i < iters_per_sample) : (i += 1) {
                try setupFn(ctx);
                defer teardownFn(ctx);
                const start_ns = monotonicNanoseconds();
                try benchFn(ctx);
                elapsed += (monotonicNanoseconds() -| start_ns);
            }
            if (elapsed >= target_sample_ns) break;
            if (elapsed == 0) {
                iters_per_sample = @min(max_iters, iters_per_sample * 10);
            } else {
                const scale = @max(@as(u64, 2), (target_sample_ns + elapsed - 1) / elapsed);
                const next = iters_per_sample *| @as(usize, @intCast(@min(scale, 16)));
                iters_per_sample = @min(max_iters, @max(iters_per_sample + 1, next));
            }
        }

        const sample_count = self.config.samples;
        const sample_ns = try self.allocator.alloc(f64, sample_count);
        defer self.allocator.free(sample_ns);

        var total_iters: usize = 0;
        var pmu_mid: pmu.Sample = .{};
        for (0..sample_count) |s| {
            var elapsed: u64 = 0;
            var i: usize = 0;
            const capture_pmu = (s == sample_count / 2);
            while (i < iters_per_sample) : (i += 1) {
                try setupFn(ctx);
                defer teardownFn(ctx);
                if (capture_pmu and i == 0) self.pmu_collector.start();
                const start_ns = monotonicNanoseconds();
                try benchFn(ctx);
                elapsed += (monotonicNanoseconds() -| start_ns);
                if (capture_pmu and i == 0) pmu_mid = self.pmu_collector.stop();
            }
            sample_ns[s] = @as(f64, @floatFromInt(elapsed)) / @as(f64, @floatFromInt(iters_per_sample));
            total_iters += iters_per_sample;
        }

        try self.recordMetric(name, sample_ns, total_iters, opts, pmu_mid);
    }

    fn recordMetric(
        self: *Runner,
        name: []const u8,
        sample_ns: []f64,
        total_iters: usize,
        opts: BenchOptions,
        pmu_sample: pmu.Sample,
    ) !void {
        const raw_copy = try self.allocator.dupe(f64, sample_ns);
        errdefer self.allocator.free(raw_copy);
        const summary = summarize(sample_ns);
        try self.metrics.append(self.allocator, .{
            .name = name,
            .iters = total_iters,
            .samples = summary.samples,
            .min_ns = summary.min_ns,
            .p50_ns = summary.p50_ns,
            .mean_ns = summary.mean_ns,
            .stddev_ns = summary.stddev_ns,
            .cv_pct = summary.cv_pct,
            .p95_ns = summary.p95_ns,
            .p99_ns = summary.p99_ns,
            .max_ns = summary.max_ns,
            .ops_per_sec = summary.ops_per_sec,
            .bytes_per_op = opts.bytes_per_op,
            .gas_per_op = opts.gas_per_op,
            .samples_ns = raw_copy,
            .pmu_sample = pmu_sample,
            .p25_ns = summary.p25_ns,
            .p75_ns = summary.p75_ns,
            .iqr_ns = summary.iqr_ns,
        });
    }

    /// Times every side on identical inputs with INTERLEAVED sampling: each
    /// round takes one sample of every side, and the starting side rotates per
    /// round (A,B then B,A for two sides) so drift and ordering effects hit
    /// all sides equally. Appends one metric per side, named `side.name`.
    pub fn runInterleaved(
        self: *Runner,
        sides: []const TimedSide,
        opts: InterleaveOptions,
    ) !InterleavedResult {
        std.debug.assert(sides.len >= 2 and sides.len <= max_interleaved_sides);
        for (0..opts.warmup_rounds) |_| {
            for (sides) |side| _ = try timeSide(side, 1);
        }
        const iters = opts.iters_per_sample orelse try self.calibrateInterleaved(sides);
        std.debug.assert(iters >= 1);

        const n = self.config.samples;
        const all = try self.allocator.alloc(f64, n * sides.len);
        defer self.allocator.free(all);
        const iters_f: f64 = @floatFromInt(iters);
        for (0..n) |round| {
            for (0..sides.len) |k| {
                const idx = (round + k) % sides.len;
                const elapsed = try timeSide(sides[idx], iters);
                all[idx * n + round] = @as(f64, @floatFromInt(elapsed)) / iters_f;
            }
        }

        const first = self.metrics.items.len;
        for (sides, 0..) |side, idx| {
            try self.recordMetric(side.name, all[idx * n ..][0..n], n * iters, .{
                .bytes_per_op = opts.bytes_per_op,
                .gas_per_op = opts.gas_per_op,
            }, .{});
        }
        return .{ .first_metric = first, .count = sides.len };
    }

    fn calibrateInterleaved(self: *const Runner, sides: []const TimedSide) !usize {
        var fastest: u64 = std.math.maxInt(u64);
        for (sides) |side| fastest = @min(fastest, try timeSide(side, 1));
        const target_total_ns: u64 = self.config.min_ms * std.time.ns_per_ms;
        const target_sample_ns: u64 = @max(1_000_000, target_total_ns / self.config.samples);
        const per_iter = @max(fastest, 1);
        const wanted = (target_sample_ns + per_iter - 1) / per_iter;
        const capped = @min(wanted, @as(u64, @intCast(self.config.max_iters)));
        return @intCast(@max(capped, 1));
    }

    pub fn finish(self: *const Runner) !void {
        // Print human-readable table to stdout
        var out_buf: [16 * 1024]u8 = undefined;
        var stdout_writer = std.Io.File.stdout().writer(io(), &out_buf);
        const w = &stdout_writer.interface;

        try w.print("\n=== Benchmark Suite: {s} ({s}, zig {s}) ===\n", .{
            self.config.suite,
            @tagName(builtin.mode),
            builtin.zig_version_string,
        });
        try w.print("{s:<44} {s:>12} {s:>12} {s:>12} {s:>12} {s:>10}\n", .{
            "Benchmark",
            "p50",
            "mean",
            "p95",
            "ops/s",
            "iters",
        });
        try w.print("{s}\n", .{(&@as([108]u8, @splat("-"[0])))});

        for (self.metrics.items) |m| {
            var p50_buf: [32]u8 = undefined;
            var mean_buf: [32]u8 = undefined;
            var p95_buf: [32]u8 = undefined;
            var ops_buf: [32]u8 = undefined;
            const p50_s = formatDuration(&p50_buf, m.p50_ns);
            const mean_s = formatDuration(&mean_buf, m.mean_ns);
            const p95_s = formatDuration(&p95_buf, m.p95_ns);
            const ops_s = formatOps(&ops_buf, m.ops_per_sec);
            try w.print("{s:<44} {s:>12} {s:>12} {s:>12} {s:>12} {d:>10}", .{
                m.name,
                p50_s,
                mean_s,
                p95_s,
                ops_s,
                m.iters,
            });
            if (m.bytes_per_op) |b| {
                const mb_s = if (m.p50_ns > 0)
                    (@as(f64, @floatFromInt(b)) / (1024.0 * 1024.0)) / (m.p50_ns / 1_000_000_000.0)
                else
                    0.0;
                try w.print("  ({d:.1} MiB/s)", .{mb_s});
            }
            if (m.gas_per_op) |g| {
                const mgas_s = if (m.p50_ns > 0)
                    (@as(f64, @floatFromInt(g)) / 1_000_000.0) / (m.p50_ns / 1_000_000_000.0)
                else
                    0.0;
                try w.print("  ({d:.2} Mgas/s)", .{mgas_s});
            }
            try w.writeAll("\n");
        }
        try w.flush();

        if (self.config.json_out) |json_path| {
            try self.writeJson(json_path);
        }
    }

    pub fn writeJson(self: *const Runner, path: []const u8) !void {
        if (std.fs.path.dirname(path)) |dir| {
            try std.Io.Dir.cwd().createDirPath(io(), dir);
        }
        const file = try std.Io.Dir.cwd().createFile(io(), path, .{ .truncate = true });
        defer file.close(io());

        var buf: [16 * 1024]u8 = undefined;
        var file_writer = file.writer(io(), &buf);
        const w = &file_writer.interface;

        try w.writeAll("{\n  \"schemaVersion\": \"zevm-bench.v1\",\n  \"suite\": ");
        try writeJsonString(w, self.config.suite);
        try w.writeAll(",\n  \"zigVersion\": ");
        try writeJsonString(w, builtin.zig_version_string);
        try w.writeAll(",\n  \"optimize\": ");
        try writeJsonString(w, @tagName(builtin.mode));
        try w.writeAll(",\n  \"arch\": ");
        try writeJsonString(w, @tagName(builtin.cpu.arch));
        try w.writeAll(",\n  \"os\": ");
        try writeJsonString(w, @tagName(builtin.os.tag));
        try w.writeAll(",\n  \"pmuBackend\": ");
        try writeJsonString(w, self.pmu_collector.backend.name());
        try w.writeAll(",\n  \"pmuNote\": ");
        try writeJsonString(w, self.pmu_collector.status_note);
        try w.writeAll(",\n  \"benchmarks\": [\n");

        for (self.metrics.items, 0..) |m, idx| {
            try writeMetricJson(w, m, idx + 1 == self.metrics.items.len);
        }

        try w.writeAll("  ]");
        if (self.extra_json) |extra| {
            try w.writeAll(",\n");
            try w.writeAll(extra);
        }
        try w.writeAll("\n}\n");
        try w.flush();
    }
};

fn writeMetricJson(w: anytype, m: Metric, last: bool) !void {
    try w.writeAll("    {\n      \"name\": ");
    try writeJsonString(w, m.name);
    try w.print(
        \\,
        \\      "iters": {d},
        \\      "samples": {d},
        \\      "min_ns": {d:.2},
        \\      "p50_ns": {d:.2},
        \\      "mean_ns": {d:.2},
        \\      "stddev_ns": {d:.2},
        \\      "cv_pct": {d:.2},
        \\      "p95_ns": {d:.2},
        \\      "p99_ns": {d:.2},
        \\      "max_ns": {d:.2},
        \\      "ops_per_sec": {d:.2},
        \\      "p25_ns": {d:.2},
        \\      "p75_ns": {d:.2},
        \\      "iqr_ns": {d:.2}
    , .{
        m.iters,
        m.samples,
        m.min_ns,
        m.p50_ns,
        m.mean_ns,
        m.stddev_ns,
        m.cv_pct,
        m.p95_ns,
        m.p99_ns,
        m.max_ns,
        m.ops_per_sec,
        m.p25_ns,
        m.p75_ns,
        m.iqr_ns,
    });
    if (m.bytes_per_op) |b| {
        try w.print(",\n      \"bytes_per_op\": {d}", .{b});
    }
    if (m.gas_per_op) |g| {
        try w.print(",\n      \"gas_per_op\": {d}", .{g});
    }
    if (m.samples_ns.len > 0) {
        try w.writeAll(",\n      \"samples_ns\": [");
        for (m.samples_ns, 0..) |sv, si| {
            if (si > 0) try w.writeAll(", ");
            try w.print("{d:.2}", .{sv});
        }
        try w.writeAll("]");
    }
    try w.writeAll(",\n      \"pmu\": {");
    try w.print("\"hw_ticks\": {d}, \"minor_faults\": {d}, \"major_faults\": {d}, \"voluntary_csw\": {d}, \"involuntary_csw\": {d}", .{
        m.pmu_sample.hw_ticks,
        m.pmu_sample.minor_faults,
        m.pmu_sample.major_faults,
        m.pmu_sample.voluntary_csw,
        m.pmu_sample.involuntary_csw,
    });
    if (m.pmu_sample.ipc()) |v| try w.print(", \"ipc\": {d:.4}", .{v});
    if (m.pmu_sample.branchMissRatePct()) |v| try w.print(", \"branch_miss_rate_pct\": {d:.4}", .{v});
    if (m.pmu_sample.l1dMissRatePct()) |v| try w.print(", \"l1d_miss_rate_pct\": {d:.4}", .{v});
    if (m.pmu_sample.llcMissRatePct()) |v| try w.print(", \"llc_miss_rate_pct\": {d:.4}", .{v});
    try w.writeAll("}");
    try w.writeAll(if (last) "\n    }\n" else "\n    },\n");
}

pub fn writeJsonString(w: anytype, s: []const u8) !void {
    try w.writeByte('"');
    for (s) |c| {
        switch (c) {
            '"' => try w.writeAll("\\\""),
            '\\' => try w.writeAll("\\\\"),
            '\n' => try w.writeAll("\\n"),
            '\r' => try w.writeAll("\\r"),
            '\t' => try w.writeAll("\\t"),
            0x08 => try w.writeAll("\\b"),
            0x0c => try w.writeAll("\\f"),
            else => if (c < 0x20) {
                try w.print("\\u{x:0>4}", .{c});
            } else {
                try w.writeByte(c);
            },
        }
    }
    try w.writeByte('"');
}

/// Sum of `iters` timed `run` calls, each bracketed by untimed setup/teardown.
fn timeSide(side: TimedSide, iters: usize) !u64 {
    var elapsed: u64 = 0;
    for (0..iters) |_| {
        if (side.setup) |setup| try setup(side.ctx);
        defer if (side.teardown) |teardown| teardown(side.ctx);
        const start_ns = monotonicNanoseconds();
        try side.run(side.ctx);
        elapsed += (monotonicNanoseconds() -| start_ns);
    }
    return elapsed;
}

fn percentile(sorted: []const f64, q: f64) f64 {
    if (sorted.len == 0) return 0;
    if (sorted.len == 1) return sorted[0];
    const pos = q * @as(f64, @floatFromInt(sorted.len - 1));
    const lo: usize = @intFromFloat(@floor(pos));
    const hi: usize = @min(sorted.len - 1, lo + 1);
    const frac = pos - @as(f64, @floatFromInt(lo));
    return sorted[lo] * (1.0 - frac) + sorted[hi] * frac;
}

pub fn formatDuration(buf: []u8, ns: f64) []const u8 {
    if (ns >= 1_000_000_000.0) {
        return std.fmt.bufPrint(buf, "{d:.3} s", .{ns / 1_000_000_000.0}) catch "?";
    } else if (ns >= 1_000_000.0) {
        return std.fmt.bufPrint(buf, "{d:.3} ms", .{ns / 1_000_000.0}) catch "?";
    } else if (ns >= 1_000.0) {
        return std.fmt.bufPrint(buf, "{d:.2} us", .{ns / 1_000.0}) catch "?";
    } else {
        return std.fmt.bufPrint(buf, "{d:.1} ns", .{ns}) catch "?";
    }
}

fn formatOps(buf: []u8, ops: f64) []const u8 {
    if (ops >= 1_000_000.0) {
        return std.fmt.bufPrint(buf, "{d:.2}M/s", .{ops / 1_000_000.0}) catch "?";
    } else if (ops >= 1_000.0) {
        return std.fmt.bufPrint(buf, "{d:.2}K/s", .{ops / 1_000.0}) catch "?";
    } else {
        return std.fmt.bufPrint(buf, "{d:.1}/s", .{ops}) catch "?";
    }
}

test "summarize reports quartiles, IQR, and dispersion" {
    var samples = [_]f64{ 50, 10, 40, 20, 30 };
    const s = summarize(&samples);
    try std.testing.expectEqual(@as(usize, 5), s.samples);
    try std.testing.expectEqual(@as(f64, 10), s.min_ns);
    try std.testing.expectEqual(@as(f64, 20), s.p25_ns);
    try std.testing.expectEqual(@as(f64, 30), s.p50_ns);
    try std.testing.expectEqual(@as(f64, 40), s.p75_ns);
    try std.testing.expectEqual(@as(f64, 20), s.iqr_ns);
    try std.testing.expectEqual(@as(f64, 50), s.max_ns);
    try std.testing.expectEqual(@as(f64, 30), s.mean_ns);
    try std.testing.expect(s.stddev_ns > 15.81 and s.stddev_ns < 15.82);
}

test "summarize of constant samples has zero IQR and stddev" {
    var samples = [_]f64{ 7, 7, 7, 7 };
    const s = summarize(&samples);
    try std.testing.expectEqual(@as(f64, 0), s.iqr_ns);
    try std.testing.expectEqual(@as(f64, 0), s.stddev_ns);
    try std.testing.expectEqual(@as(f64, 0), s.cv_pct);
}

test "runInterleaved alternates the starting side every round" {
    const Probe = struct {
        id: u8,
        log: *std.ArrayListUnmanaged(u8),
        setups: usize = 0,
        teardowns: usize = 0,

        fn run(ctx: *anyopaque) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            try self.log.append(std.testing.allocator, self.id);
        }
        fn setup(ctx: *anyopaque) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.setups += 1;
        }
        fn teardown(ctx: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.teardowns += 1;
        }
    };
    var log: std.ArrayListUnmanaged(u8) = .empty;
    defer log.deinit(std.testing.allocator);
    var a = Probe{ .id = 'A', .log = &log };
    var b = Probe{ .id = 'B', .log = &log };
    var runner = Runner.init(std.testing.allocator, .{ .suite = "t", .samples = 4 });
    defer runner.deinit();
    const sides = [_]TimedSide{
        .{ .name = "a", .ctx = &a, .run = Probe.run, .setup = Probe.setup, .teardown = Probe.teardown },
        .{ .name = "b", .ctx = &b, .run = Probe.run, .setup = Probe.setup, .teardown = Probe.teardown },
    };
    const res = try runner.runInterleaved(&sides, .{ .warmup_rounds = 0, .iters_per_sample = 1 });
    try std.testing.expectEqualStrings("ABBAABBA", log.items);
    try std.testing.expectEqual(@as(usize, 2), res.count);
    try std.testing.expectEqual(@as(usize, 4), a.setups);
    try std.testing.expectEqual(a.setups, a.teardowns);
    try std.testing.expectEqualStrings("b", runner.metrics.items[res.first_metric + 1].name);
    try std.testing.expectEqual(@as(usize, 4), runner.metrics.items[0].samples);
}
