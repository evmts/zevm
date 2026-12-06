//! State-root engine parity: every engine in `root_engines.zig` consumes the
//! same seeded op stream and must produce the reference root after every
//! round, plus identical per-account storage roots where exposed.
const std = @import("std");
const primitives = @import("primitives");
const harness = @import("harness");
const gate_mod = @import("gate.zig");
const model_mod = @import("root_model.zig");
const engines_mod = @import("root_engines.zig");

pub const reference: engines_mod.Kind = .sm_rebuild;
pub const compared = [_]engines_mod.Kind{ .sm_caches, .incremental_trie, .pathtrie, .fullnode_memkv, .fullnode_lsm };
pub const all = [_]engines_mod.Kind{reference} ++ compared;

pub fn pairName(kind: engines_mod.Kind) []const u8 {
    return switch (kind) {
        .sm_rebuild => "state-root/sm_rebuild",
        .sm_caches => "state-root/sm_caches",
        .incremental_trie => "state-root/incremental_trie",
        .pathtrie => "state-root/pathtrie",
        .fullnode_memkv => "state-root/fullnode_memkv",
        .fullnode_lsm => "state-root/fullnode_lsm",
    };
}

/// A balance bump on the first genesis account, applied only to the compared
/// engines by the fail-closed self-check.
fn perturbation(genesis: model_mod.Round) [1]model_mod.Op {
    var acc = genesis[0].account;
    acc.balance += 1;
    acc.code = null;
    return .{.{ .account = acc }};
}

pub const ParityOptions = struct {
    rounds: usize = 7,
    inject: bool = false,
};

pub fn runParity(
    allocator: std.mem.Allocator,
    gate: *gate_mod.Gate,
    stream: *model_mod.Stream,
    options: ParityOptions,
) !void {
    var engines: [all.len]engines_mod.Engine = undefined;
    var created: usize = 0;
    defer for (engines[0..created]) |e| e.destroy();
    for (all, 0..) |kind, i| {
        engines[i] = try engines_mod.Engine.create(allocator, kind);
        created += 1;
    }
    var ids: [compared.len]gate_mod.PairId = undefined;
    for (compared, 0..) |kind, i| ids[i] = try gate.addPair(pairName(kind), @tagName(reference), @tagName(kind));

    for (0..options.rounds) |r| {
        const ops = try stream.round(r);
        for (engines) |e| try e.apply(ops);
        if (options.inject and r == 0) {
            const bump = perturbation(ops);
            for (engines[1..]) |e| try e.apply(&bump);
        }
        var label_buf: [32]u8 = undefined;
        const label = try std.fmt.bufPrint(&label_buf, "round[{d}]", .{r});
        const ref_root = try engines[0].root();
        for (engines[1..], ids) |e, id| {
            const root = try e.root();
            try gate.expectBytes(id, label, r, "state_root", &ref_root, &root);
        }
        try compareStorageRoots(gate, &engines, &ids, label, r, ops);
    }
}

fn compareStorageRoots(
    gate: *gate_mod.Gate,
    engines: *const [all.len]engines_mod.Engine,
    ids: *const [compared.len]gate_mod.PairId,
    round_label: []const u8,
    r: usize,
    ops: model_mod.Round,
) !void {
    var seen = std.AutoHashMap(primitives.Address, void).init(gate.arena);
    defer seen.deinit();
    for (ops) |op| {
        const address = switch (op) {
            .account => |a| a.address,
            .slot => |s| s.address,
            .delete => |a| a,
        };
        if ((try seen.getOrPut(address)).found_existing) continue;
        const ref = (try engines[0].storageRoot(address)).?;
        var label_buf: [96]u8 = undefined;
        const label = try std.fmt.bufPrint(&label_buf, "{s}/0x{x}", .{ round_label, address.bytes[0..] });
        for (engines[1..], ids) |e, id| {
            const other = try e.storageRoot(address) orelse continue;
            try gate.expectBytes(id, label, r, "storage_root", &ref, &other);
        }
    }
}

/// Interleaved timing context for one engine.
pub const TimedRoot = struct {
    allocator: std.mem.Allocator,
    kind: engines_mod.Kind,
    stream: *model_mod.Stream,
    engine: ?engines_mod.Engine = null,
    next_round: usize = 1,
    last_root: [32]u8 = undefined,

    /// Cold: new engine, genesis applied in setup; the sample is the first
    /// root over the whole genesis set.
    pub fn coldSide(self: *TimedRoot, name: []const u8) harness.TimedSide {
        return .{ .name = name, .ctx = self, .run = run, .setup = coldSetup, .teardown = coldTeardown };
    }

    /// Warm: persistent engine; setup applies the next update round, the
    /// sample is the incremental root after it.
    pub fn warmSide(self: *TimedRoot, name: []const u8) harness.TimedSide {
        return .{ .name = name, .ctx = self, .run = run, .setup = warmSetup };
    }

    pub fn openWarm(self: *TimedRoot) !void {
        const e = try engines_mod.Engine.create(self.allocator, self.kind);
        errdefer e.destroy();
        try e.apply(try self.stream.round(0));
        self.last_root = try e.root();
        self.engine = e;
        self.next_round = 1;
    }

    pub fn close(self: *TimedRoot) void {
        if (self.engine) |e| e.destroy();
        self.engine = null;
    }

    fn run(ctx: *anyopaque) anyerror!void {
        const self: *TimedRoot = @ptrCast(@alignCast(ctx));
        self.last_root = try self.engine.?.root();
    }

    fn coldSetup(ctx: *anyopaque) anyerror!void {
        const self: *TimedRoot = @ptrCast(@alignCast(ctx));
        const e = try engines_mod.Engine.create(self.allocator, self.kind);
        errdefer e.destroy();
        try e.apply(try self.stream.round(0));
        self.engine = e;
    }

    fn coldTeardown(ctx: *anyopaque) void {
        const self: *TimedRoot = @ptrCast(@alignCast(ctx));
        self.close();
    }

    fn warmSetup(ctx: *anyopaque) anyerror!void {
        const self: *TimedRoot = @ptrCast(@alignCast(ctx));
        try self.engine.?.apply(try self.stream.round(self.next_round));
        self.next_round += 1;
    }
};
