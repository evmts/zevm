//! Parity suite reports. Everything except timing values is deterministic
//! for a given seed, build, and machine: no timestamps, paths, or VCS data.
const std = @import("std");
const builtin = @import("builtin");
const harness = @import("harness");
const gate_mod = @import("gate.zig");

pub const target_triple = @tagName(builtin.cpu.arch) ++ "-" ++ @tagName(builtin.os.tag) ++ "-" ++ @tagName(builtin.abi);

pub const Environment = struct {
    cpu_model: []const u8,
    cores: usize,
    seed: u64,
    samples: usize,
    warmup_rounds: usize,
    evm_chains: []const u8,
    evm_blocks: usize,
    evm_transactions: usize,
    evm_receipts_succeeded: usize,
    evm_receipts_failed: usize,
    evm_logs: usize,
    state_root_rounds: usize,
    state_root_genesis_accounts: usize,
    kv_ops: usize,
    inject_mismatch: bool,
};

/// `model name` from /proc/cpuinfo on Linux; "unknown" elsewhere.
pub fn cpuModel(allocator: std.mem.Allocator) []const u8 {
    if (builtin.os.tag != .linux) return "unknown";
    const text = std.Io.Dir.cwd().readFileAlloc(harness.io(), "/proc/cpuinfo", allocator, .limited(1 << 20)) catch return "unknown";
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (!std.mem.startsWith(u8, line, "model name")) continue;
        const colon = std.mem.findScalar(u8, line, ':') orelse continue;
        return std.mem.trim(u8, line[colon + 1 ..], " \t");
    }
    return "unknown";
}

/// One interleaved timing group: `count` metrics starting at `first_metric`,
/// the first of which is the reference for ratios.
pub const TimingGroup = struct {
    group: []const u8,
    phase: []const u8,
    description: []const u8,
    first_metric: usize,
    count: usize,
};

pub const SelfCheck = struct {
    gate: *const gate_mod.Gate,

    pub fn passed(self: SelfCheck) bool {
        for (self.gate.pairs.items) |p| {
            if (p.mismatches == 0) return false;
        }
        return self.gate.pairs.items.len > 0;
    }
};

pub const Report = struct {
    env: Environment,
    self_check: SelfCheck,
    gate: *const gate_mod.Gate,
    groups: []const TimingGroup,
    metrics: []const harness.Metric,

    pub fn passed(self: *const Report) bool {
        return self.self_check.passed() and self.gate.unexpectedMismatches() == 0;
    }

    pub fn verdict(self: *const Report) []const u8 {
        if (!self.self_check.passed()) return "fail (self-check: gate did not detect an injected mismatch)";
        if (self.gate.unexpectedMismatches() > 0) return "fail";
        for (self.gate.pairs.items) |p| {
            if (p.known > 0) return "pass with known divergences";
        }
        return "pass";
    }
};

fn writeEnvJson(w: *std.Io.Writer, env: Environment) !void {
    try w.writeAll("  \"environment\": {\n    \"zig\": ");
    try harness.writeJsonString(w, builtin.zig_version_string);
    try w.writeAll(",\n    \"optimize\": ");
    try harness.writeJsonString(w, @tagName(builtin.mode));
    try w.writeAll(",\n    \"target\": ");
    try harness.writeJsonString(w, target_triple);
    try w.writeAll(",\n    \"cpu\": ");
    try harness.writeJsonString(w, env.cpu_model);
    try w.print(",\n    \"cores\": {d},\n    \"seed\": {d},\n    \"samples\": {d},\n    \"warmupRounds\": {d}", .{
        env.cores, env.seed, env.samples, env.warmup_rounds,
    });
    try w.writeAll(",\n    \"allocator\": \"std.heap.smp_allocator\",\n    \"evmChains\": ");
    try harness.writeJsonString(w, env.evm_chains);
    try w.print(",\n    \"evmBlocks\": {d},\n    \"evmTransactions\": {d}", .{ env.evm_blocks, env.evm_transactions });
    try w.print(",\n    \"evmReceiptsSucceeded\": {d},\n    \"evmReceiptsFailed\": {d}", .{
        env.evm_receipts_succeeded, env.evm_receipts_failed,
    });
    try w.print(",\n    \"evmLogs\": {d},\n    \"stateRootRounds\": {d},\n    \"stateRootGenesisAccounts\": {d}", .{
        env.evm_logs, env.state_root_rounds, env.state_root_genesis_accounts,
    });
    try w.print(",\n    \"kvOps\": {d},\n    \"injectMismatch\": {s}\n  }}", .{
        env.kv_ops,
        boolStr(env.inject_mismatch),
    });
}

fn writePairJson(w: *std.Io.Writer, p: gate_mod.PairVerdict, last: bool) !void {
    try w.writeAll("      {\"pair\": ");
    try harness.writeJsonString(w, p.pair);
    try w.writeAll(", \"left\": ");
    try harness.writeJsonString(w, p.left);
    try w.writeAll(", \"right\": ");
    try harness.writeJsonString(w, p.right);
    try w.print(", \"comparisons\": {d}, \"mismatches\": {d}, \"knownDivergences\": {d}}}{s}\n", .{
        p.comparisons, p.mismatches, p.known, if (last) "" else ",",
    });
}

fn writeDiffJson(w: *std.Io.Writer, m: gate_mod.Mismatch, last: bool) !void {
    try w.writeAll("      {\"pair\": ");
    try harness.writeJsonString(w, m.pair);
    try w.writeAll(", \"workload\": ");
    try harness.writeJsonString(w, m.workload);
    try w.print(", \"index\": {d}, \"field\": ", .{m.index});
    try harness.writeJsonString(w, m.field);
    try w.print(", \"firstDiffByte\": {d}, \"known\": {s}, \"left\": ", .{ m.first_diff, boolStr(m.known) });
    try harness.writeJsonString(w, m.left_hex);
    try w.writeAll(", \"right\": ");
    try harness.writeJsonString(w, m.right_hex);
    try w.print("}}{s}\n", .{if (last) "" else ","});
}

fn writeParityJson(w: *std.Io.Writer, r: *const Report) !void {
    try w.writeAll("  \"parity\": {\n    \"verdict\": ");
    try harness.writeJsonString(w, r.verdict());
    try w.print(",\n    \"tolerance\": 0,\n    \"comparisons\": {d},\n    \"mismatches\": {d},\n", .{
        r.gate.totalComparisons(), r.gate.unexpectedMismatches(),
    });
    const passed = boolStr(r.self_check.passed());
    try w.print("    \"selfCheck\": {{\n      \"passed\": {s},\n      \"pairs\": [\n", .{passed});
    const sc = r.self_check.gate.pairs.items;
    for (sc, 0..) |p, i| {
        try w.writeAll("        {\"pair\": ");
        try harness.writeJsonString(w, p.pair);
        try w.print(", \"comparisons\": {d}, \"injectedMismatchesDetected\": {d}}}{s}\n", .{
            p.comparisons, p.mismatches, if (i + 1 == sc.len) "" else ",",
        });
    }
    try w.writeAll("      ]\n    },\n    \"pairs\": [\n");
    for (r.gate.pairs.items, 0..) |p, i| try writePairJson(w, p, i + 1 == r.gate.pairs.items.len);
    try w.writeAll("    ],\n    \"diffs\": [\n");
    for (r.gate.mismatches.items, 0..) |m, i| try writeDiffJson(w, m, i + 1 == r.gate.mismatches.items.len);
    try w.writeAll("    ]\n  }");
}

fn writeTimingJson(w: *std.Io.Writer, r: *const Report) !void {
    try w.writeAll("  \"timing\": [\n");
    for (r.groups, 0..) |g, gi| {
        const ref = r.metrics[g.first_metric];
        try w.writeAll("    {\"group\": ");
        try harness.writeJsonString(w, g.group);
        try w.writeAll(", \"phase\": ");
        try harness.writeJsonString(w, g.phase);
        try w.writeAll(", \"interleaved\": true, \"reference\": ");
        try harness.writeJsonString(w, ref.name);
        try w.writeAll(", \"sides\": [");
        for (r.metrics[g.first_metric..][0..g.count], 0..) |m, i| {
            if (i > 0) try w.writeAll(", ");
            try w.writeAll("{\"name\": ");
            try harness.writeJsonString(w, m.name);
            try w.print(", \"p50_ns\": {d:.2}, \"iqr_ns\": {d:.2}, \"ratio_of_medians\": {d:.4}}}", .{
                m.p50_ns, m.iqr_ns, ratio(m, ref),
            });
        }
        try w.print("]}}{s}\n", .{if (gi + 1 == r.groups.len) "" else ","});
    }
    try w.writeAll("  ]");
}

fn boolStr(b: bool) []const u8 {
    return if (b) "true" else "false";
}

fn ratio(m: harness.Metric, ref: harness.Metric) f64 {
    return if (ref.p50_ns > 0) m.p50_ns / ref.p50_ns else 0;
}

/// Top-level JSON members appended after the v1 `benchmarks` array.
pub fn extraJson(allocator: std.mem.Allocator, r: *const Report) ![]u8 {
    var aw: std.Io.Writer.Allocating = .init(allocator);
    errdefer aw.deinit();
    const w = &aw.writer;
    try writeEnvJson(w, r.env);
    try w.writeAll(",\n");
    try writeParityJson(w, r);
    try w.writeAll(",\n");
    try writeTimingJson(w, r);
    return aw.toOwnedSlice();
}

fn writeEnvMd(w: *std.Io.Writer, env: Environment) !void {
    try w.writeAll("## Environment\n\n| Field | Value |\n| --- | --- |\n");
    try w.print("| Zig | {s} |\n| Optimize | {s} |\n| Target | {s} |\n", .{
        builtin.zig_version_string, @tagName(builtin.mode), target_triple,
    });
    try w.print("| CPU | {s} |\n| Cores | {d} |\n| Seed | {d} |\n", .{ env.cpu_model, env.cores, env.seed });
    try w.print("| Samples per implementation | {d} |\n| Warmup rounds | {d} |\n", .{ env.samples, env.warmup_rounds });
    try w.writeAll("| Allocator (all implementations) | std.heap.smp_allocator |\n");
    try w.print("| EVM workload | {s}: {d} blocks, {d} txs ({d} succeeded, {d} failed), {d} logs |\n", .{
        env.evm_chains,
        env.evm_blocks,
        env.evm_transactions,
        env.evm_receipts_succeeded,
        env.evm_receipts_failed,
        env.evm_logs,
    });
    try w.print("| State-root workload | {d} genesis accounts, {d} rounds |\n| KV workload | {d} ops |\n", .{
        env.state_root_genesis_accounts, env.state_root_rounds, env.kv_ops,
    });
    try w.print("| Injected mismatch (`--inject-mismatch`) | {s} |\n\n", .{boolStr(env.inject_mismatch)});
}

fn writeParityMd(w: *std.Io.Writer, r: *const Report) !void {
    try w.print("## Parity verdict: {s} (tolerance 0)\n\n", .{r.verdict()});
    try w.writeAll("| Pair | Left | Right | Comparisons | Mismatches | Known divergences | Verdict |\n");
    try w.writeAll("| --- | --- | --- | ---: | ---: | ---: | --- |\n");
    for (r.gate.pairs.items) |p| {
        const v = if (p.mismatches > 0) "FAIL" else if (p.known > 0) "KNOWN DIVERGENCE" else "pass";
        try w.print("| {s} | {s} | {s} | {d} | {d} | {d} | {s} |\n", .{
            p.pair, p.left, p.right, p.comparisons, p.mismatches, p.known, v,
        });
    }
    try w.print("\n### Fail-closed self-check: {s}\n\n", .{if (r.self_check.passed()) "pass" else "FAIL"});
    try w.writeAll("Each pair re-ran with one side perturbed (+1 wei genesis balance, +1 wei account balance, ");
    try w.writeAll("or one extra LSM key); the gate must report at least one mismatch per pair.\n\n");
    try w.writeAll("| Pair | Comparisons | Injected mismatches detected |\n| --- | ---: | ---: |\n");
    for (r.self_check.gate.pairs.items) |p| {
        try w.print("| {s} | {d} | {d} |\n", .{ p.pair, p.comparisons, p.mismatches });
    }
    if (r.gate.mismatches.items.len == 0) return;
    try w.writeAll("\n### Mismatches\n\n| Pair | Workload | Index | Field | First diff byte | Left | Right |\n");
    try w.writeAll("| --- | --- | ---: | --- | ---: | --- | --- |\n");
    for (r.gate.mismatches.items) |m| {
        try w.print("| {s} | {s} | {d} | {s} | {d} | `{s}` | `{s}` |\n", .{
            m.pair, m.workload, m.index, m.field, m.first_diff, m.left_hex, m.right_hex,
        });
    }
}

fn writeTimingMd(w: *std.Io.Writer, r: *const Report) !void {
    if (r.groups.len == 0) {
        try w.writeAll("\n## Timing\n\nNot run: timing is reported only when every parity pair passes.\n");
        return;
    }
    try w.writeAll("\n## Timing (interleaved, rotating start; setup excluded from samples)\n");
    for (r.groups) |g| {
        const ref = r.metrics[g.first_metric];
        try w.print("\n### {s} / {s}\n\n{s} Reference for ratios: `{s}`.\n\n", .{
            g.group,
            g.phase,
            g.description,
            ref.name,
        });
        try w.writeAll("| Implementation | Samples | Iters/sample | Min | Median | p95 | p99 | IQR | Mean ");
        try w.writeAll("| Stddev | CV% | ops/s | Ratio of medians |\n");
        try w.writeAll("| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |\n");
        for (r.metrics[g.first_metric..][0..g.count]) |m| try writeMetricRow(w, m, ref);
    }
}

fn writeMetricRow(w: *std.Io.Writer, m: harness.Metric, ref: harness.Metric) !void {
    var bufs: [7][32]u8 = undefined;
    try w.print("| {s} | {d} | {d} | {s} | {s} | {s} | {s} | {s} | {s} | {s} | {d:.1} | {d:.1} | {d:.3} |\n", .{
        m.name,
        m.samples,
        m.iters / @max(m.samples, 1),
        harness.formatDuration(&bufs[0], m.min_ns),
        harness.formatDuration(&bufs[1], m.p50_ns),
        harness.formatDuration(&bufs[2], m.p95_ns),
        harness.formatDuration(&bufs[3], m.p99_ns),
        harness.formatDuration(&bufs[4], m.iqr_ns),
        harness.formatDuration(&bufs[5], m.mean_ns),
        harness.formatDuration(&bufs[6], m.stddev_ns),
        m.cv_pct,
        m.ops_per_sec,
        ratio(m, ref),
    });
}

pub fn markdown(allocator: std.mem.Allocator, r: *const Report) ![]u8 {
    var aw: std.Io.Writer.Allocating = .init(allocator);
    errdefer aw.deinit();
    const w = &aw.writer;
    try w.writeAll("# ZEVM differential parity benchmark (`zig build bench-parity`)\n\n");
    try writeEnvMd(w, r.env);
    try writeParityMd(w, r);
    try writeTimingMd(w, r);
    return aw.toOwnedSlice();
}

pub fn writeFile(path: []const u8, bytes: []const u8) !void {
    if (std.fs.path.dirname(path)) |dir| try std.Io.Dir.cwd().createDirPath(harness.io(), dir);
    try std.Io.Dir.cwd().writeFile(harness.io(), .{ .sub_path = path, .data = bytes });
}
