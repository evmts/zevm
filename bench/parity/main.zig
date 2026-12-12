//! `zig build bench-parity`: zero-tolerance differential parity gate, then
//! interleaved cold/warm timing of every compared pair.
//!
//! Order of operations:
//! 1. Build seeded workloads (EVM blocks, state-root op rounds, KV script).
//! 2. Fail-closed self-check: re-run every pair with one side perturbed; each
//!    pair must report at least one mismatch, or the run is void (exit 1).
//! 3. Parity gate: every pair byte-for-byte. Any unexpected mismatch prints a
//!    diff, writes the reports without timing, and exits 1.
//! 4. Interleaved timing (cold and warm), then re-verification that the warm
//!    (reused) state still reproduces the reference results.
//!
//! Flags (besides the shared harness flags `--samples`, `--min-ms`,
//! `--json-out`, `--quick`): `--md-out <path>`, `--seed <u64>`,
//! `--inject-mismatch` (perturb the real run; must exit 1).
const std = @import("std");
const harness = @import("harness");
const zevm = @import("zevm");
const gate_mod = @import("gate.zig");
const evm_workload = @import("evm_workload.zig");
const evm_parity = @import("evm_parity.zig");
const root_model = @import("root_model.zig");
const root_parity = @import("root_parity.zig");
const kv_parity = @import("kv_parity.zig");
const report = @import("report.zig");

const ParityArgs = struct {
    md_out: ?[]const u8 = null,
    seed: u64 = 0x5eed_2026,
    inject_mismatch: bool = false,
};

fn parseParityArgs(allocator: std.mem.Allocator, process_args: std.process.Args) !ParityArgs {
    var out = ParityArgs{};
    var args = try process_args.iterateAllocator(allocator);
    defer args.deinit();
    _ = args.next();
    while (args.next()) |arg| {
        if (std.mem.eql(u8, arg, "--md-out")) {
            out.md_out = try allocator.dupe(u8, args.next() orelse return error.MissingArgValue);
        } else if (std.mem.eql(u8, arg, "--seed")) {
            out.seed = try std.fmt.parseInt(u64, args.next() orelse return error.MissingArgValue, 0);
        } else if (std.mem.eql(u8, arg, "--inject-mismatch")) {
            out.inject_mismatch = true;
        }
    }
    return out;
}

const Workloads = struct {
    evm: evm_workload.Workload,
    roots: root_model.Stream,
    kv: kv_parity.Script,
    state_root_rounds: usize,

    fn init(allocator: std.mem.Allocator, seed: u64, quick: bool) !Workloads {
        var evm = try evm_workload.generate(allocator, .{ .seed = seed, .blocks_per_chain = if (quick) 2 else 4 });
        errdefer evm.deinit();
        var roots = try root_model.Stream.init(allocator, .{ .seed = seed });
        errdefer roots.deinit();
        return .{
            .evm = evm,
            .roots = roots,
            .kv = try kv_parity.generate(allocator, seed),
            .state_root_rounds = if (quick) 4 else 7,
        };
    }

    fn deinit(self: *Workloads) void {
        self.evm.deinit();
        self.roots.deinit();
        self.kv.deinit();
    }
};

/// Fresh reference results that the warm re-verification compares against.
const EvmReference = struct {
    mini: evm_parity.ChainResults,
    guillotine: evm_parity.ChainResults,

    fn deinit(self: *EvmReference, allocator: std.mem.Allocator) void {
        self.mini.deinit(allocator);
        self.guillotine.deinit(allocator);
    }
};

fn evmPair(
    allocator: std.mem.Allocator,
    gate: *gate_mod.Gate,
    w: *const evm_workload.Workload,
    pair: []const u8,
    left: evm_parity.Engine.Kind,
    right: evm_parity.Engine.Kind,
    extra_wei: u256,
) !EvmReference {
    const id = try gate.addPair(pair, @tagName(left), @tagName(right));
    var a = try evm_parity.runFresh(allocator, w, left, 0);
    errdefer a.deinit(allocator);
    var b = try evm_parity.runFresh(allocator, w, right, extra_wei);
    errdefer b.deinit(allocator);
    try evm_parity.compare(gate, id, w, &a, &b);
    return .{ .guillotine = a, .mini = b };
}

/// Runs every parity pair once. `inject` perturbs the right-hand side of each
/// pair. Returns the explicit-instance reference results.
fn runAllParity(
    allocator: std.mem.Allocator,
    gate: *gate_mod.Gate,
    wl: *Workloads,
    seed: u64,
    inject: bool,
) !EvmReference {
    const extra: u256 = if (inject) 1 else 0;
    var production = try evmPair(
        allocator,
        gate,
        &wl.evm,
        "evm/production-backends",
        .production_guillotine,
        .production_mini,
        extra,
    );
    production.deinit(allocator);
    const explicit = try evmPair(
        allocator,
        gate,
        &wl.evm,
        "evm/explicit-instances",
        .explicit_guillotine,
        .explicit_mini,
        extra,
    );
    try root_parity.runParity(allocator, gate, &wl.roots, .{ .rounds = wl.state_root_rounds, .inject = inject });
    try kv_parity.runParity(allocator, gate, &wl.kv, seed, inject);
    return explicit;
}

const Timing = struct {
    allocator: std.mem.Allocator,
    runner: *harness.Runner,
    groups: std.ArrayListUnmanaged(report.TimingGroup) = .empty,

    fn add(
        self: *Timing,
        group: []const u8,
        phase: []const u8,
        description: []const u8,
        sides: []const harness.TimedSide,
        opts: harness.InterleaveOptions,
    ) !void {
        std.debug.print("timing {s}/{s} ({d} sides, interleaved)...\n", .{ group, phase, sides.len });
        const res = try self.runner.runInterleaved(sides, opts);
        try self.groups.append(self.allocator, .{
            .group = group,
            .phase = phase,
            .description = description,
            .first_metric = res.first_metric,
            .count = res.count,
        });
    }
};

fn timeEvm(
    allocator: std.mem.Allocator,
    t: *Timing,
    gate: *gate_mod.Gate,
    wl: *Workloads,
    reference: *const EvmReference,
) !void {
    var g = evm_parity.TimedEvm{ .allocator = allocator, .workload = &wl.evm, .kind = .explicit_guillotine };
    var m = evm_parity.TimedEvm{ .allocator = allocator, .workload = &wl.evm, .kind = .explicit_mini };
    const gas = reference.mini.blocks;
    var total_gas: u64 = 0;
    for (gas) |b| total_gas += b.total_gas_used;
    const cold = [_]harness.TimedSide{ g.coldSide("evm/cold/guillotine"), m.coldSide("evm/cold/guillotine_mini") };
    try t.add("evm", "cold", "Fresh StateManager (genesis) and fresh EVM instances per sample; one sample executes " ++
        "every block of every chain.", &cold, .{ .warmup_rounds = 1, .iters_per_sample = 1, .gas_per_op = total_gas });

    try g.openWarm();
    defer g.closeWarm();
    try m.openWarm();
    defer m.closeWarm();
    const warm = [_]harness.TimedSide{ g.warmSide("evm/warm/guillotine"), m.warmSide("evm/warm/guillotine_mini") };
    try t.add("evm", "warm", "One persistent StateManager and EVM instance per implementation; each sample runs " ++
        "inside a checkpoint reverted after the timer stops.", &warm, .{
        .warmup_rounds = 2,
        .iters_per_sample = 1,
        .gas_per_op = total_gas,
    });

    const sides = [_]*evm_parity.TimedEvm{ &g, &m };
    const refs = [_]*const evm_parity.ChainResults{ &reference.guillotine, &reference.mini };
    const pairs = [_][]const u8{ "evm/warm-reuse:guillotine", "evm/warm-reuse:guillotine_mini" };
    for (sides, refs, pairs) |side, ref, pair| {
        const id = try gate.addPair(pair, "fresh run", "after warm sampling");
        const blocks = try allocator.alloc(zevm.block_builder.BlockResult, ref.blocks.len);
        var again = evm_parity.ChainResults{ .blocks = blocks };
        defer again.deinit(allocator);
        try side.verifyRun(&again);
        try evm_parity.compare(gate, id, &wl.evm, ref, &again);
    }
}

fn timeRoots(allocator: std.mem.Allocator, t: *Timing, gate: *gate_mod.Gate, wl: *Workloads) !void {
    var ctxs: [root_parity.all.len]root_parity.TimedRoot = undefined;
    var sides: [root_parity.all.len]harness.TimedSide = undefined;
    for (root_parity.all, 0..) |kind, i| {
        ctxs[i] = .{ .allocator = allocator, .kind = kind, .stream = &wl.roots };
        const name = try std.fmt.allocPrint(gate.arena, "state-root/cold/{s}", .{@tagName(kind)});
        sides[i] = ctxs[i].coldSide(name);
    }
    try t.add("state-root", "cold", "New engine per sample with the genesis set applied in setup; the sample is the " ++
        "first root over all genesis accounts and storage.", &sides, .{ .warmup_rounds = 1, .iters_per_sample = 1 });

    for (&ctxs, 0..) |*c, i| {
        try c.openWarm();
        const name = try std.fmt.allocPrint(gate.arena, "state-root/warm/{s}", .{@tagName(c.kind)});
        sides[i] = c.warmSide(name);
    }
    defer for (&ctxs) |*c| c.close();
    try t.add("state-root", "warm", "Persistent engine; setup applies the next seeded update round, the sample " ++
        "is the incremental root after it.", &sides, .{ .warmup_rounds = 2, .iters_per_sample = 1 });

    for (ctxs[1..]) |*c| {
        const pair = try std.fmt.allocPrint(gate.arena, "state-root/post-timing:{s}", .{@tagName(c.kind)});
        const id = try gate.addPair(pair, "sm_rebuild (after warm rounds)", "engine (after warm rounds)");
        try gate.expectInt(id, "post-timing", 0, "rounds_applied", ctxs[0].next_round, c.next_round);
        try gate.expectBytes(id, "post-timing", c.next_round, "state_root", &ctxs[0].last_root, &c.last_root);
    }
}

fn timeKv(allocator: std.mem.Allocator, t: *Timing, wl: *Workloads) !void {
    var mem = kv_parity.TimedKv{ .allocator = allocator, .script = &wl.kv, .use_lsm = false };
    var lsm = kv_parity.TimedKv{ .allocator = allocator, .script = &wl.kv, .use_lsm = true };
    const load = [_]harness.TimedSide{ mem.loadSide("kv/load/memkv"), lsm.loadSide("kv/load/native_lsm") };
    try t.add("kv", "cold", "Fresh empty store per sample; the sample applies phase 0 of the seeded script " ++
        "(non-durable writes and range deletes).", &load, .{ .warmup_rounds = 1, .iters_per_sample = 1 });

    try mem.open();
    defer mem.close();
    try lsm.open();
    defer lsm.close();
    try kv_parity.applyPhase(mem.backend(), wl.kv.phases[0]);
    try kv_parity.applyPhase(lsm.backend(), wl.kv.phases[0]);
    const gets = [_]harness.TimedSide{ mem.getSide("kv/point_get/memkv"), lsm.getSide("kv/point_get/native_lsm") };
    try t.add("kv", "warm point get", "Store populated with phase 0; one op is one point get on `storage` over a " ++
        "fixed key walk (hits and misses).", &gets, .{});
    const scans = [_]harness.TimedSide{ mem.scanSide("kv/scan/memkv"), lsm.scanSide("kv/scan/native_lsm") };
    const scan_doc = "Store populated with phase 0; one op is a full ordered scan of `storage`.";
    try t.add("kv", "warm scan", scan_doc, &scans, .{});
}

fn environment(
    arena: std.mem.Allocator,
    wl: *const Workloads,
    reference: *const EvmReference,
    cfg: harness.Config,
    args: ParityArgs,
) report.Environment {
    const counts = evm_parity.countStatuses(&reference.mini);
    return .{
        .cpu_model = report.cpuModel(arena),
        .cores = std.Thread.getCpuCount() catch 0,
        .seed = args.seed,
        .samples = cfg.samples,
        .warmup_rounds = 2,
        .evm_chains = "prague+osaka",
        .evm_blocks = evm_parity.blockCount(&wl.evm),
        .evm_transactions = wl.evm.tx_count,
        .evm_receipts_succeeded = counts.success,
        .evm_receipts_failed = counts.failed,
        .evm_logs = counts.logs,
        .state_root_rounds = wl.state_root_rounds,
        .state_root_genesis_accounts = wl.roots.options.genesis_accounts,
        .kv_ops = wl.kv.opCount(0) + wl.kv.opCount(1) + wl.kv.opCount(2),
        .inject_mismatch = args.inject_mismatch,
    };
}

fn printVerdict(gate: *const gate_mod.Gate, title: []const u8) void {
    std.debug.print("\n{s}\n", .{title});
    for (gate.pairs.items) |p| {
        std.debug.print("  {s:<40} comparisons={d:>8} mismatches={d} known={d}\n", .{
            p.pair, p.comparisons, p.mismatches, p.known,
        });
    }
}

pub fn main(init: std.process.Init.Minimal) !void {
    const allocator = std.heap.smp_allocator;
    const cfg = try harness.parseArgs(allocator, init.args, "parity");
    const args = try parseParityArgs(allocator, init.args);
    var runner = harness.Runner.init(allocator, cfg);
    defer runner.deinit();
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    if (!zevm.evm_backend.guillotine_supported) {
        std.debug.print("bench-parity: the Guillotine backend is not compiled in; nothing to compare\n", .{});
        std.process.exit(1);
    }

    var wl = try Workloads.init(allocator, args.seed, cfg.quick);
    defer wl.deinit();

    // Fail-closed self-check.
    var self_gate = gate_mod.Gate.init(arena);
    self_gate.print = false;
    var self_ref = try runAllParity(allocator, &self_gate, &wl, args.seed, true);
    self_ref.deinit(allocator);
    printVerdict(&self_gate, "fail-closed self-check (one side perturbed; every pair must report mismatches):");

    var gate = gate_mod.Gate.init(arena);
    var reference = try runAllParity(allocator, &gate, &wl, args.seed, args.inject_mismatch);
    defer reference.deinit(allocator);
    printVerdict(&gate, "parity gate (tolerance 0):");

    var timing = Timing{ .allocator = arena, .runner = &runner };
    const self_ok = (report.SelfCheck{ .gate = &self_gate }).passed();
    if (self_ok and gate.unexpectedMismatches() == 0) {
        try timeEvm(allocator, &timing, &gate, &wl, &reference);
        try timeRoots(allocator, &timing, &gate, &wl);
        try timeKv(allocator, &timing, &wl);
        printVerdict(&gate, "parity gate after post-timing re-verification:");
    }

    const parity_ok = self_ok and gate.unexpectedMismatches() == 0;
    const rep = report.Report{
        .env = environment(arena, &wl, &reference, cfg, args),
        .self_check = .{ .gate = &self_gate },
        .gate = &gate,
        // A failed gate voids every timing sample.
        .groups = if (parity_ok) timing.groups.items else &.{},
        .metrics = if (parity_ok) runner.metrics.items else &.{},
    };
    if (!parity_ok) runner.metrics.clearRetainingCapacity();

    const md = try report.markdown(arena, &rep);
    std.debug.print("\n{s}\n", .{md});
    if (args.md_out) |path| try report.writeFile(path, md);
    if (cfg.json_out) |path| {
        runner.extra_json = try report.extraJson(arena, &rep);
        try runner.writeJson(path);
    }
    if (!parity_ok) {
        std.debug.print("bench-parity: PARITY FAILED ({s}); timing withheld\n", .{rep.verdict()});
        std.process.exit(1);
    }
}
