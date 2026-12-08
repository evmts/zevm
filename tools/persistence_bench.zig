//! Persistence policy benchmark: `sync` vs `fixed` vs `adaptive` on the real
//! `FullNodeHost` (`NativeFlatKv` with fsync, `FlatDb`, `PathTrie`, chain
//! store, writer thread) driven the way the Engine API drives it.
//!
//! ```text
//! bench-persistence --dir D --prestate-only            build the shared prestate
//! bench-persistence --dir D --mode M --workload W ...  one run, one JSON line
//! ```
//!
//! Every run opens a private copy of the same prestate, executes the same
//! seeded blocks, and ends with a drain to the same durable height, so the
//! reported wall time never counts unfinished I/O. `fcu` is the time inside
//! `syncFinalityHeads`; `exec` is execution plus block commit.
const std = @import("std");
const primitives = @import("primitives");
const state_manager = @import("state-manager");
const zevm = @import("zevm");

const runtime_full = zevm.node_runtime.runtime_full;
const persist_policy = zevm.flat.persist_policy;

const Workload = enum { overlap, disjoint, mainnet };
const Finality = enum { replay, epoch };

const Args = struct {
    dir: []const u8 = "",
    prestate_only: bool = false,
    mode: persist_policy.Mode = .sync,
    workload: Workload = .mainnet,
    finality: Finality = .replay,
    blocks: u64 = 512,
    txs: u64 = 200,
    tx_counts_path: ?[]const u8 = null,
    accounts: u64 = 400_000,
    contracts: u64 = 2_000,
    slots_per_contract: u64 = 300,
    batch: u32 = 32,
    barrier: bool = true,
    cache_mb: u32 = 512,
    slot_ms: u64 = 0,
    seed: u64 = 1,
    /// Optional per-block trace: `index exec_us fcu_us lag_blocks batches`.
    trace_path: ?[]const u8 = null,
};

fn parseArgs(allocator: std.mem.Allocator) !Args {
    var args = Args{};
    var it = try std.process.argsWithAllocator(allocator);
    _ = it.next();
    while (it.next()) |flag| {
        if (std.mem.eql(u8, flag, "--prestate-only")) {
            args.prestate_only = true;
            continue;
        }
        const value = it.next() orelse return error.MissingArgValue;
        if (std.mem.eql(u8, flag, "--dir")) {
            args.dir = value;
        } else if (std.mem.eql(u8, flag, "--mode")) {
            args.mode = persist_policy.Mode.parse(value) orelse return error.InvalidMode;
        } else if (std.mem.eql(u8, flag, "--workload")) {
            args.workload = std.meta.stringToEnum(Workload, value) orelse return error.InvalidWorkload;
        } else if (std.mem.eql(u8, flag, "--finality")) {
            args.finality = std.meta.stringToEnum(Finality, value) orelse return error.InvalidFinality;
        } else if (std.mem.eql(u8, flag, "--tx-counts")) {
            args.tx_counts_path = value;
        } else if (std.mem.eql(u8, flag, "--trace")) {
            args.trace_path = value;
        } else if (std.mem.eql(u8, flag, "--barrier")) {
            args.barrier = !std.mem.eql(u8, value, "0");
        } else {
            const number = try std.fmt.parseInt(u64, value, 10);
            if (std.mem.eql(u8, flag, "--blocks")) args.blocks = number;
            if (std.mem.eql(u8, flag, "--txs")) args.txs = number;
            if (std.mem.eql(u8, flag, "--accounts")) args.accounts = number;
            if (std.mem.eql(u8, flag, "--contracts")) args.contracts = number;
            if (std.mem.eql(u8, flag, "--slots-per-contract")) args.slots_per_contract = number;
            if (std.mem.eql(u8, flag, "--batch")) args.batch = @intCast(number);
            if (std.mem.eql(u8, flag, "--cache-mb")) args.cache_mb = @intCast(number);
            if (std.mem.eql(u8, flag, "--slot-ms")) args.slot_ms = number;
            if (std.mem.eql(u8, flag, "--seed")) args.seed = number;
        }
    }
    if (args.dir.len == 0) return error.MissingDir;
    return args;
}

fn eoa(index: u64) primitives.Address {
    var addr = primitives.Address.ZERO;
    addr.bytes[0] = 0xe0;
    std.mem.writeInt(u64, addr.bytes[12..20], index, .big);
    return addr;
}

fn contract(index: u64) primitives.Address {
    var addr = primitives.Address.ZERO;
    addr.bytes[0] = 0xc0;
    std.mem.writeInt(u64, addr.bytes[12..20], index, .big);
    return addr;
}

fn blockHash(number: u64) [32]u8 {
    var raw: [16]u8 = "zevm-persist-blk".*;
    std.mem.writeInt(u64, raw[8..16], number, .big);
    var out: [32]u8 = undefined;
    std.crypto.hash.sha3.Keccak256.hash(&raw, &out, .{});
    return out;
}

const Driver = struct {
    allocator: std.mem.Allocator,
    args: Args,
    host: *runtime_full.FullNodeHost,
    sm: state_manager.StateManager,
    rng: std.Random.DefaultPrng,
    body: []u8,
    /// Next never-written account and slot index for unique writes.
    fresh_account: u64,
    fresh_slot: u64,

    fn commit(self: *Driver, number: u64) !void {
        const node = &self.host.node;
        const hash = blockHash(number);
        _ = try node.commitBlock(&self.sm, .{
            .block_number = number,
            .block_hash = hash,
            .parent_hash = node.head_hash,
        }, .{
            .number = number,
            .hash = hash,
            .header_rlp = self.body[0..600],
            .body_rlp = self.body,
            .receipts_bytes = self.body[0 .. self.body.len / 4],
            .canonical = true,
        }, false);
    }

    fn touchAccount(self: *Driver, addr: primitives.Address) !void {
        const balance = try self.sm.getBalance(addr);
        try self.sm.setBalance(addr, balance + 1);
    }

    fn touchSlot(self: *Driver, addr: primitives.Address, slot: u64) !void {
        const value = try self.sm.getStorage(addr, slot);
        try self.sm.setStorage(addr, slot, value + 1);
    }

    /// A hot index: 80% of draws land in the first 2% of `range`.
    fn hot(self: *Driver, range: u64) u64 {
        const random = self.rng.random();
        const head = @max(range / 50, 1);
        return if (random.uintLessThan(u8, 10) < 8) random.uintLessThan(u64, head) else random.uintLessThan(u64, range);
    }

    /// One transaction: sender, recipient and three storage writes.
    fn applyTx(self: *Driver, unique: bool) !void {
        const args = self.args;
        if (unique) {
            try self.touchAccount(eoa(self.fresh_account));
            try self.touchAccount(eoa(self.fresh_account + 1));
            self.fresh_account += 2;
            // Fresh slots in an existing contract: real reads, new trie paths.
            const target = contract(self.fresh_slot % args.contracts);
            for (0..3) |_| {
                try self.touchSlot(target, 1_000_000 + self.fresh_slot);
                self.fresh_slot += 1;
            }
            return;
        }
        const hot_set = self.args.workload == .overlap;
        const account_range = if (hot_set) 256 else args.accounts;
        const contract_range = if (hot_set) 16 else args.contracts;
        const slot_range = if (hot_set) 32 else args.slots_per_contract;
        try self.touchAccount(eoa(self.hot(account_range)));
        try self.touchAccount(eoa(self.hot(account_range)));
        const target = contract(self.hot(contract_range));
        for (0..3) |_| try self.touchSlot(target, self.hot(slot_range));
    }

    fn executeBlock(self: *Driver, number: u64, txs: u64) !void {
        const node = &self.host.node;
        node.attachStateManager(&self.sm, node.head_hash);
        const random = self.rng.random();
        for (0..txs) |_| {
            const unique = switch (self.args.workload) {
                .overlap => false,
                .disjoint => true,
                // Mainnet-shaped: most writes revisit hot state, a third are new.
                .mainnet => random.uintLessThan(u8, 3) == 0,
            };
            try self.applyTx(unique);
        }
        try self.commit(number);
    }
};

fn buildPrestate(allocator: std.mem.Allocator, args: Args) !void {
    const host = try runtime_full.FullNodeHost.open(allocator, args.dir, .{ .cache_mb = args.cache_mb });
    defer host.deinit();
    var sm = try state_manager.StateManager.init(allocator, null);
    defer sm.deinit();
    const node = &host.node;
    const body = "prestate";
    var number: u64 = 0;
    var account: u64 = 0;
    var slot: u64 = 0;
    const total_slots = args.contracts * args.slots_per_contract;
    const chunk: u64 = 20_000;
    while (account < args.accounts or slot < total_slots or number == 0) {
        node.attachStateManager(&sm, node.head_hash);
        const account_end = @min(account + chunk, args.accounts);
        while (account < account_end) : (account += 1) {
            try sm.setBalance(eoa(account), 1_000_000_000 + account);
            try sm.setNonce(eoa(account), 1);
        }
        const slot_end = @min(slot + chunk, total_slots);
        while (slot < slot_end) : (slot += 1) {
            const target = contract(slot / args.slots_per_contract);
            if (slot % args.slots_per_contract == 0) try sm.setNonce(target, 1);
            try sm.setStorage(target, slot % args.slots_per_contract, slot + 1);
        }
        const hash = blockHash(number);
        _ = try node.commitBlock(&sm, .{
            .block_number = number,
            .block_hash = hash,
            .parent_hash = if (number == 0) @as([32]u8, @splat(0)) else node.head_hash,
        }, .{ .number = number, .hash = hash, .header_rlp = body, .body_rlp = body, .receipts_bytes = body }, false);
        try node.flushHead(false);
        number += 1;
    }
    try node.flushHead(true);
    try host.kv.flush();
    std.debug.print("prestate blocks={} accounts={} slots={}\n", .{ number, args.accounts, total_slots });
}

/// Random point reads against the persisted accounts column, timed one by one.
const Reader = struct {
    kv: zevm.platform.kv.KvBackend,
    accounts: u64,
    stop: std.atomic.Value(bool) = .init(false),
    samples: std.ArrayList(u64) = .{},
    failed: bool = false,

    fn run(self: *Reader) void {
        const allocator = std.heap.smp_allocator;
        var prng = std.Random.DefaultPrng.init(0x5eed);
        var out = std.ArrayList(u8){};
        defer out.deinit(allocator);
        while (!self.stop.load(.acquire)) {
            const key = zevm.flat.keys.accountHash(eoa(prng.random().uintLessThan(u64, self.accounts)).bytes);
            var timer = std.time.Timer.start() catch return;
            _ = self.kv.get(.accounts, &key, &out, allocator) catch {
                self.failed = true;
                return;
            };
            self.samples.append(allocator, timer.read()) catch return;
            std.Thread.sleep(200 * std.time.ns_per_us);
        }
    }
};

fn percentile(sorted: []const u64, permille: u64) u64 {
    if (sorted.len == 0) return 0;
    return sorted[@min(sorted.len - 1, sorted.len * permille / 1000)];
}

fn readProcValue(path: []const u8, key: []const u8) u64 {
    var buf: [4096]u8 = undefined;
    const text = std.fs.cwd().readFile(path, &buf) catch return 0;
    var lines = std.mem.tokenizeScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (!std.mem.startsWith(u8, line, key)) continue;
        var parts = std.mem.tokenizeAny(u8, line[key.len..], " \t:");
        return std.fmt.parseInt(u64, parts.next() orelse return 0, 10) catch 0;
    }
    return 0;
}

fn loadTxCounts(allocator: std.mem.Allocator, args: Args) ![]u64 {
    const counts = try allocator.alloc(u64, args.blocks);
    @memset(counts, args.txs);
    const path = args.tx_counts_path orelse return counts;
    const text = try std.fs.cwd().readFileAlloc(allocator, path, 16 * 1024 * 1024);
    var lines = std.mem.tokenizeAny(u8, text, " \n");
    for (counts) |*count| {
        const line = lines.next() orelse break;
        count.* = try std.fmt.parseInt(u64, line, 10);
    }
    return counts;
}

fn finalizedFor(args: Args, number: u64, first: u64) ?u64 {
    return switch (args.finality) {
        .replay => number,
        // Finality moves one epoch at a time and trails the head by two.
        .epoch => blk: {
            const done = number - first + 1;
            if (done % 32 != 0 or done < 96) break :blk null;
            break :blk number - 64;
        },
    };
}

pub fn main() !void {
    const allocator = std.heap.smp_allocator;
    const args = try parseArgs(allocator);
    if (args.prestate_only) return buildPrestate(allocator, args);

    var config = persist_policy.Config{ .mode = args.mode, .fixed_batch_blocks = args.batch, .ack_barrier = args.barrier };
    if (args.finality == .epoch) config.max_lag_blocks = 128;
    const host = try runtime_full.FullNodeHost.open(allocator, args.dir, .{
        .cache_mb = args.cache_mb,
        .persistence_config = config,
    });
    var driver = Driver{
        .allocator = allocator,
        .args = args,
        .host = host,
        .sm = try state_manager.StateManager.init(allocator, null),
        .rng = std.Random.DefaultPrng.init(args.seed),
        .body = try allocator.alloc(u8, 96 * 1024),
        .fresh_account = args.accounts,
        .fresh_slot = 0,
    };
    driver.rng.random().bytes(driver.body);
    const counts = try loadTxCounts(allocator, args);
    const node = &host.node;
    const first = node.head_number + 1;

    var reader = Reader{ .kv = host.kv.backend(), .accounts = args.accounts };
    const reader_thread = try std.Thread.spawn(.{}, Reader.run, .{&reader});
    const io_before = readProcValue("/proc/self/io", "write_bytes");
    var exec_ns = try allocator.alloc(u64, args.blocks);
    var fcu_ns = try allocator.alloc(u64, args.blocks);
    var total = try std.time.Timer.start();
    var last_finalized: ?u64 = null;
    var trace = std.ArrayList(u8){};

    for (0..args.blocks) |index| {
        const number = first + index;
        var timer = try std.time.Timer.start();
        try driver.executeBlock(number, counts[index]);
        exec_ns[index] = timer.lap();
        const fin_number = finalizedFor(args, number, first) orelse last_finalized;
        const fin_hash: ?[32]u8 = if (fin_number) |n| blockHash(n) else null;
        const fin_ptr: ?zevm.chainstore.disk_chain_store.BlockPointer =
            if (fin_number) |n| .{ .number = n, .hash = fin_hash.? } else null;
        timer.reset();
        runtime_full.persist.syncHost(host, fin_ptr, fin_ptr, fin_hash);
        fcu_ns[index] = timer.read();
        last_finalized = fin_number;
        if (args.trace_path != null) {
            const lag = (fin_number orelse 0) -| node.flat.persistedMarker().number;
            try trace.writer(allocator).print("{} {} {} {} {}\n", .{
                index, exec_ns[index] / 1000, fcu_ns[index] / 1000, lag, node.persister.stats().batches,
            });
        }
        if (args.slot_ms > 0) std.Thread.sleep(args.slot_ms * std.time.ns_per_ms);
    }
    const replay_ns = total.read();
    // Drain to the same durable height in every mode before stopping the clock.
    const drain_target = blockHash(last_finalized orelse first);
    try node.persister.drainTo(&node.flat, drain_target);
    const total_ns = total.read();
    const io_after = readProcValue("/proc/self/io", "write_bytes");
    reader.stop.store(true, .release);
    reader_thread.join();
    if (reader.failed) return error.ReaderFailed;
    if (args.trace_path) |path| try std.fs.cwd().writeFile(.{ .sub_path = path, .data = trace.items });

    std.mem.sort(u64, exec_ns, {}, std.sort.asc(u64));
    std.mem.sort(u64, fcu_ns, {}, std.sort.asc(u64));
    std.mem.sort(u64, reader.samples.items, {}, std.sort.asc(u64));
    const stats = node.persister.stats();
    const marker = node.flat.persistedMarker();
    var out_buf: [4096]u8 = undefined;
    var stdout = std.fs.File.stdout().writer(&out_buf);
    const out = &stdout.interface;
    const ms = std.time.ns_per_ms;
    try out.print("{{\"mode\":\"{s}\",\"workload\":\"{s}\",\"finality\":\"{s}\",\"barrier\":{},\"batch\":{},", .{
        @tagName(args.mode), @tagName(args.workload), @tagName(args.finality), args.barrier, args.batch,
    });
    try out.print("\"blocks\":{},\"total_ms\":{},\"replay_ms\":{},\"drain_ms\":{},\"durable_block\":{},", .{
        args.blocks, total_ns / ms, replay_ns / ms, (total_ns - replay_ns) / ms, marker.number,
    });
    try out.print("\"state_root\":\"{x}\",", .{marker.state_root});
    try out.print("\"fcu_us\":{{\"p50\":{},\"p99\":{},\"max\":{}}},", .{
        percentile(fcu_ns, 500) / 1000, percentile(fcu_ns, 990) / 1000, fcu_ns[fcu_ns.len - 1] / 1000,
    });
    try out.print("\"exec_us\":{{\"p50\":{},\"p99\":{},\"max\":{}}},", .{
        percentile(exec_ns, 500) / 1000, percentile(exec_ns, 990) / 1000, exec_ns[exec_ns.len - 1] / 1000,
    });
    const reads = reader.samples.items;
    try out.print("\"reader_us\":{{\"n\":{},\"p50\":{},\"p99\":{},\"max\":{}}},", .{
        reads.len, percentile(reads, 500) / 1000, percentile(reads, 990) / 1000, percentile(reads, 1000) / 1000,
    });
    try out.print("\"disk_write_bytes\":{},\"batch_payload_bytes\":{},\"peak_rss_kb\":{},", .{
        io_after - io_before, stats.payload_bytes, readProcValue("/proc/self/status", "VmHWM"),
    });
    const by = stats.batches_by_reason;
    try out.print("\"batches\":{},\"by_reason\":{{\"size\":{},\"age\":{},\"memory\":{},\"idle\":{},\"backpressure\":{}}},", .{
        stats.batches, by[0], by[1], by[2], by[3], by[4],
    });
    try out.print("\"sync_flushes\":{},\"blocks_flushed\":{},\"failures\":{},\"backpressure_waits\":{},", .{
        stats.sync_flushes, stats.blocks_flushed, stats.failures, stats.backpressure_waits,
    });
    try out.print("\"settle_waits\":{},\"max_lag_blocks\":{},\"max_pending_bytes\":{},\"max_staged_bytes\":{},", .{
        node.flat.settle_waits, stats.max_lag_blocks, stats.max_pending_bytes, stats.max_staged_bytes,
    });
    try out.print("\"input_writes\":{},\"final_ops\":{},\"stage_ms\":{},\"commit_ms\":{},", .{
        stats.input_writes, stats.final_ops, stats.stage_ns / ms, stats.commit_ns / ms,
    });
    const sync_stats = node.flat.sync_flushed;
    try out.print("\"sync_input_writes\":{},\"sync_final_ops\":{},\"sync_payload_bytes\":{},", .{
        sync_stats.input_writes, sync_stats.final_ops, sync_stats.payload_bytes,
    });
    try out.print("\"publish_ns\":{},\"controller_ns\":{},\"controller_calls\":{},\"keys_observed\":{},", .{
        stats.publish_ns, stats.controller_ns, stats.controller_calls, stats.keys_observed,
    });
    try out.print("\"overlap_permille\":{},\"writer_bytes_per_ms\":{},\"writer_us_per_block\":{},", .{
        stats.last_overlap_permille, stats.writer_bytes_per_ms, stats.writer_ns_per_block / 1000,
    });
    try out.print("\"max_batch_blocks\":{}}}\n", .{stats.max_batch_blocks});
    try stdout.interface.flush();
    host.flush_on_close = false;
    host.deinit();
}
