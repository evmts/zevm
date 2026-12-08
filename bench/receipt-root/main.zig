//! Receipts-root strategies compared on the same receipts.
//!
//! ```text
//! mode         threads  what runs where
//! baseline     1        whole-block `computeReceiptsRoot` after the last transaction
//! incremental  1        `ReceiptRootStream` inline: hash during each `accept`
//! overlapped   2        `ReceiptRootStream` + `Worker`: hash on the worker during execution
//! eob-2/eob-4  2 / 4    after the last transaction, encode and hash leaves on N threads
//! ```
//!
//! `exec` is the time the executor thread spends on receipt work: the part
//! that sits on the path to VALID. `cpu` is process CPU time for the same
//! work across all threads. `--pace-ns-per-gas` makes the executor busy-wait
//! `gas_used * N` ns before each receipt, a stand-in for transaction
//! execution; that wait is excluded from both figures.
//!
//! Invocations:
//!
//! ```text
//! bench-receipt-root [harness flags]            suite metrics for `smthrs bench`
//! bench-receipt-root --compare [--rounds N]     every mode on synthetic blocks
//! bench-receipt-root --mainnet <jsonl>          every mode on real receipts
//! bench-receipt-root --engine                   time to VALID per strategy
//! ```
//!
//! Every mode must reproduce the expected root (the block header's for
//! mainnet input, the baseline's for synthetic input) or the run aborts.

const std = @import("std");
const primitives = @import("primitives");
const zevm = @import("zevm");
const harness = @import("harness");

const allocator = std.heap.smp_allocator;

const Mode = enum { baseline, incremental, overlapped, eob2, eob4 };
const modes = [_]Mode{ .baseline, .incremental, .overlapped, .eob2, .eob4 };

const Block = struct {
    label: []const u8,
    receipts: []primitives.Receipt.Receipt,
    expected_root: ?[32]u8 = null,
    expected_bloom: ?[256]u8 = null,
    encoded_bytes: usize = 0,
};

const Sample = struct { exec_ns: u64, cpu_ns: u64 };

const Bench = struct {
    worker: zevm.receipt_root_stream.Worker = .{},
    pool2: std.Thread.Pool = undefined,
    pool4: std.Thread.Pool = undefined,
    pace_ns_per_gas: u64 = 0,
};

fn cpuNs() u64 {
    const usage = std.posix.getrusage(std.posix.rusage.SELF);
    const user = @as(u64, @intCast(usage.utime.sec)) * std.time.ns_per_s + @as(u64, @intCast(usage.utime.usec)) * 1000;
    const system = @as(u64, @intCast(usage.stime.sec)) * std.time.ns_per_s + @as(u64, @intCast(usage.stime.usec)) * 1000;
    return user + system;
}

/// Busy-waits like a transaction of `gas` would occupy the executor.
fn pace(bench: *const Bench, timer: *std.time.Timer, gas: u256, paced_ns: *u64) void {
    if (bench.pace_ns_per_gas == 0) return;
    const wait = @as(u64, @intCast(gas)) * bench.pace_ns_per_gas;
    const start = timer.read();
    while (timer.read() - start < wait) std.atomic.spinLoopHint();
    paced_ns.* += wait;
}

const EobTask = struct {
    receipts: []const primitives.Receipt.Receipt,
    refs: []zevm.ordered_trie.NodeRef,
    first: usize,
    last: usize,
    failed: bool = false,

    fn run(self: *EobTask) void {
        var scratch: std.ArrayList(u8) = .empty;
        defer scratch.deinit(allocator);
        var encoded: std.ArrayList(u8) = .empty;
        defer encoded.deinit(allocator);
        const count = self.receipts.len;
        for (self.first..self.last) |position| {
            const index = zevm.ordered_trie.indexAtKeyPosition(position, count);
            const receipt = &self.receipts[index];
            const layout = zevm.block_builder.receiptEnvelopeLayout(receipt) catch {
                self.failed = true;
                return;
            };
            encoded.resize(allocator, layout.total_len) catch {
                self.failed = true;
                return;
            };
            zevm.block_builder.writeReceiptEnvelope(encoded.items, receipt, layout);
            scratch.resize(allocator, zevm.ordered_trie.leafRlpBound(layout.total_len)) catch {
                self.failed = true;
                return;
            };
            var key_buf: [9]u8 = undefined;
            const key = zevm.ordered_trie.indexKey(&key_buf, index);
            const start = zevm.ordered_trie.indexLeafStartNibble(position, count);
            self.refs[position] = zevm.ordered_trie.leafRef(key, start, encoded.items, scratch.items);
        }
    }
};

/// End-of-block parallel root: leaves hash on `threads` threads, then one
/// thread assembles the branches.
fn eobRoot(pool: *std.Thread.Pool, threads: usize, receipts: []const primitives.Receipt.Receipt) ![32]u8 {
    if (receipts.len < 2) return zevm.block_builder.computeReceiptsRoot(allocator, receipts);
    const refs = try allocator.alloc(zevm.ordered_trie.NodeRef, receipts.len);
    defer allocator.free(refs);
    var tasks: [8]EobTask = undefined;
    const chunk = (receipts.len + threads - 1) / threads;
    var wait_group: std.Thread.WaitGroup = .{};
    for (0..threads) |i| {
        tasks[i] = .{
            .receipts = receipts,
            .refs = refs,
            .first = @min(i * chunk, receipts.len),
            .last = @min((i + 1) * chunk, receipts.len),
        };
        if (i > 0) pool.spawnWg(&wait_group, EobTask.run, .{&tasks[i]});
    }
    tasks[0].run();
    wait_group.wait();
    for (tasks[0..threads]) |task| if (task.failed) return error.EobTaskFailed;

    var builder = zevm.ordered_trie.OrderedTrieBuilder{};
    defer builder.deinit(allocator);
    for (0..receipts.len) |position| {
        var key_buf: [9]u8 = undefined;
        const key = zevm.ordered_trie.indexKey(&key_buf, zevm.ordered_trie.indexAtKeyPosition(position, receipts.len));
        const start = zevm.ordered_trie.indexLeafStartNibble(position, receipts.len);
        try builder.addHashedLeaf(allocator, key, start, refs[position]);
    }
    return builder.finish(allocator);
}

fn runMode(bench: *Bench, mode: Mode, block: *const Block, root_out: *[32]u8, bloom_out: *[256]u8) !Sample {
    var timer = try std.time.Timer.start();
    var paced_ns: u64 = 0;
    var exec_ns: u64 = 0;
    const cpu_start = cpuNs();
    const wall_start = timer.read();
    switch (mode) {
        .baseline, .eob2, .eob4 => {
            for (block.receipts) |*receipt| pace(bench, &timer, receipt.gas_used, &paced_ns);
            const start = timer.read();
            root_out.* = switch (mode) {
                .baseline => try zevm.block_builder.computeReceiptsRoot(allocator, block.receipts),
                .eob2 => try eobRoot(&bench.pool2, 2, block.receipts),
                else => try eobRoot(&bench.pool4, 4, block.receipts),
            };
            bloom_out.* = zevm.block_builder.aggregateLogsBloom(block.receipts);
            exec_ns = timer.read() - start;
        },
        .incremental, .overlapped => {
            var start = timer.read();
            var stream = zevm.receipt_root_stream.ReceiptRootStream.init(allocator);
            if (mode == .overlapped and !stream.attachWorker(&bench.worker, .{})) return error.WorkerUnavailable;
            exec_ns += timer.read() - start;
            for (block.receipts, 0..) |*receipt, i| {
                pace(bench, &timer, receipt.gas_used, &paced_ns);
                start = timer.read();
                try stream.accept(i, receipt);
                exec_ns += timer.read() - start;
            }
            start = timer.read();
            stream.seal();
            const result = try stream.finish();
            stream.deinit();
            exec_ns += timer.read() - start;
            root_out.* = result.receipts_root;
            bloom_out.* = result.logs_bloom;
        },
    }
    // The pacing loop burns one core for exactly its wall time.
    const paced_wall = (timer.read() - wall_start) -| exec_ns;
    return .{ .exec_ns = exec_ns, .cpu_ns = (cpuNs() - cpu_start) -| paced_wall };
}

fn hexNibble(c: u8) !u8 {
    return switch (c) {
        '0'...'9' => c - '0',
        'a'...'f' => c - 'a' + 10,
        'A'...'F' => c - 'A' + 10,
        else => error.InvalidHex,
    };
}

fn hexBytes(a: std.mem.Allocator, text: []const u8) ![]u8 {
    if (text.len < 2 or text[0] != '0' or text[1] != 'x' or text.len % 2 != 0) return error.InvalidHex;
    const out = try a.alloc(u8, (text.len - 2) / 2);
    for (out, 0..) |*byte, i| byte.* = (try hexNibble(text[2 + i * 2]) << 4) | try hexNibble(text[3 + i * 2]);
    return out;
}

fn hexFixed(comptime n: usize, text: []const u8) ![n]u8 {
    if (text.len != 2 + n * 2) return error.InvalidHex;
    var out: [n]u8 = undefined;
    for (&out, 0..) |*byte, i| byte.* = (try hexNibble(text[2 + i * 2]) << 4) | try hexNibble(text[3 + i * 2]);
    return out;
}

fn hexUint(text: []const u8) !u256 {
    if (text.len < 3 or text[0] != '0' or text[1] != 'x') return error.InvalidHex;
    return std.fmt.parseInt(u256, text[2..], 16);
}

fn str(object: std.json.ObjectMap, name: []const u8) ![]const u8 {
    const value = object.get(name) orelse return error.MissingField;
    return if (value == .string) value.string else error.MissingField;
}

/// One block per line, as `fetch_mainnet_receipts.mjs` writes them: the
/// header's `receiptsRoot` and `logsBloom` plus `eth_getBlockReceipts`.
fn loadMainnetBlocks(a: std.mem.Allocator, path: []const u8) ![]Block {
    const text = try std.fs.cwd().readFileAlloc(a, path, 1 << 31);
    var blocks: std.ArrayList(Block) = .empty;
    var lines = std.mem.tokenizeScalar(u8, text, '\n');
    while (lines.next()) |line| {
        const parsed = try std.json.parseFromSliceLeaky(std.json.Value, a, line, .{});
        const block_object = parsed.object;
        const items = block_object.get("receipts").?.array.items;
        const receipts = try a.alloc(primitives.Receipt.Receipt, items.len);
        var previous_gas: u256 = 0;
        for (items, receipts, 0..) |item, *receipt, i| {
            const object = item.object;
            const log_items = object.get("logs").?.array.items;
            const logs = try a.alloc(primitives.EventLog.EventLog, log_items.len);
            for (log_items, logs) |log_item, *event_log| {
                const topic_items = log_item.object.get("topics").?.array.items;
                const topics = try a.alloc([32]u8, topic_items.len);
                for (topic_items, topics) |topic, *out| out.* = try hexFixed(32, topic.string);
                event_log.* = .{
                    .address = .{ .bytes = try hexFixed(20, try str(log_item.object, "address")) },
                    .topics = topics,
                    .data = try hexBytes(a, try str(log_item.object, "data")),
                    .block_number = null,
                    .transaction_hash = null,
                    .transaction_index = null,
                    .log_index = null,
                    .removed = false,
                };
            }
            const cumulative = try hexUint(try str(object, "cumulativeGasUsed"));
            const type_number = try hexUint(try str(object, "type"));
            receipt.* = .{
                .transaction_hash = [_]u8{0} ** 32,
                .transaction_index = @intCast(i),
                .block_hash = [_]u8{0} ** 32,
                .block_number = 0,
                .sender = .{ .bytes = [_]u8{0} ** 20 },
                .to = null,
                .cumulative_gas_used = cumulative,
                .gas_used = cumulative - previous_gas,
                .contract_address = null,
                .logs = logs,
                .logs_bloom = try hexFixed(256, try str(object, "logsBloom")),
                .status = .{ .success = (try hexUint(try str(object, "status"))) == 1, .gas_used = cumulative - previous_gas },
                .root = null,
                .effective_gas_price = 0,
                .type = switch (@as(u8, @intCast(type_number))) {
                    0 => .legacy,
                    1 => .eip2930,
                    2 => .eip1559,
                    3 => .eip4844,
                    4 => .eip7702,
                    else => return error.UnsupportedReceiptType,
                },
                .blob_gas_used = null,
                .blob_gas_price = null,
            };
            previous_gas = cumulative;
        }
        try blocks.append(a, .{
            .label = try std.fmt.allocPrint(a, "mainnet {s}", .{try str(block_object, "number")}),
            .receipts = receipts,
            .expected_root = try hexFixed(32, try str(block_object, "receiptsRoot")),
            .expected_bloom = try hexFixed(256, try str(block_object, "logsBloom")),
        });
    }
    return blocks.toOwnedSlice(a);
}

/// Mainnet-shaped receipts: 30% without logs, 60% with one to three ERC-20
/// sized logs, 10% with five to twenty.
fn syntheticBlock(a: std.mem.Allocator, count: usize) !Block {
    var prng = std.Random.DefaultPrng.init(0x9e3779b97f4a7c15 ^ count);
    const random = prng.random();
    const receipts = try a.alloc(primitives.Receipt.Receipt, count);
    var cumulative: u256 = 0;
    for (receipts, 0..) |*receipt, i| {
        const shape = random.uintLessThan(u8, 10);
        const log_count: usize = if (shape < 3) 0 else if (shape < 9) random.intRangeAtMost(usize, 1, 3) else random.intRangeAtMost(usize, 5, 20);
        const logs = try a.alloc(primitives.EventLog.EventLog, log_count);
        var bloom = [_]u8{0} ** 256;
        for (logs) |*event_log| {
            const topics = try a.alloc([32]u8, 3);
            for (topics) |*topic| random.bytes(topic);
            const data = try a.alloc(u8, 32 * random.intRangeAtMost(usize, 1, 3));
            random.bytes(data);
            var address: primitives.Address = undefined;
            random.bytes(&address.bytes);
            event_log.* = .{
                .address = address,
                .topics = topics,
                .data = data,
                .block_number = null,
                .transaction_hash = null,
                .transaction_index = null,
                .log_index = null,
                .removed = false,
            };
            for (0..9) |_| bloom[random.uintLessThan(usize, 256)] |= @as(u8, 1) << random.int(u3);
        }
        const gas: u256 = 21_000 + log_count * 40_000;
        cumulative += gas;
        receipt.* = .{
            .transaction_hash = [_]u8{0} ** 32,
            .transaction_index = @intCast(i),
            .block_hash = [_]u8{0} ** 32,
            .block_number = 0,
            .sender = .{ .bytes = [_]u8{0} ** 20 },
            .to = null,
            .cumulative_gas_used = cumulative,
            .gas_used = gas,
            .contract_address = null,
            .logs = logs,
            .logs_bloom = bloom,
            .status = .{ .success = true, .gas_used = gas },
            .root = null,
            .effective_gas_price = 0,
            .type = if (i % 4 == 0) .legacy else .eip1559,
            .blob_gas_used = null,
            .blob_gas_price = null,
        };
    }
    return .{ .label = try std.fmt.allocPrint(a, "synthetic {d}", .{count}), .receipts = receipts };
}

// Runtime code: LOG3(0, 64, CALLVALUE, CALLVALUE, CALLVALUE); STOP.
const LOG_RUNTIME = [_]u8{ 0x34, 0x34, 0x34, 0x60, 0x40, 0x60, 0x00, 0xa3, 0x00 };
// Init code: return LOG_RUNTIME (at offset 12).
const LOG_INITCODE = [_]u8{ 0x60, 0x09, 0x60, 0x0c, 0x60, 0x00, 0x39, 0x60, 0x09, 0x60, 0x00, 0xf3 } ++ LOG_RUNTIME;

const dev_accounts = zevm.genesis.DEV_ACCOUNTS;

/// Queues `count` signed transactions across the dev accounts. With a
/// contract, two of three emit a LOG3 and the third transfers.
fn queueEngineBlock(
    rt: *zevm.node_runtime.NodeRuntime,
    nonces: *[dev_accounts.len]u64,
    count: usize,
    contract: ?primitives.Address,
) !void {
    for (dev_accounts, nonces) |account, nonce| try rt.pool.setNonce(account.address, nonce);
    for (0..count) |i| {
        const account = dev_accounts[i % dev_accounts.len];
        const nonce = &nonces[i % dev_accounts.len];
        const unsigned = primitives.Transaction.LegacyTransaction{
            .nonce = nonce.*,
            .gas_price = zevm.node_runtime.DEFAULT_GAS_PRICE,
            .gas_limit = if (contract == null) 200_000 else 40_000,
            .to = if (contract == null) null else if (i % 3 != 2) contract else dev_accounts[4].address,
            .value = i + 1,
            .data = if (contract == null) &LOG_INITCODE else &.{},
            .v = 0,
            .r = [_]u8{0} ** 32,
            .s = [_]u8{0} ** 32,
        };
        nonce.* += 1;
        const signed = try zevm.transaction_encoding.signLegacyTransaction(allocator, unsigned, account.private_key, rt.chain_id);
        const raw = try zevm.transaction_encoding.encodeLegacyTransactionEnvelope(allocator, signed);
        defer allocator.free(raw);
        try rt.pool.add(allocator, .{
            .sender = account.address,
            .nonce = signed.nonce,
            .gas_limit = signed.gas_limit,
            .max_fee_per_gas = signed.gas_price,
            .max_priority_fee_per_gas = signed.gas_price,
            .hash = zevm.transaction_encoding.transactionHash(raw),
            .to = signed.to,
            .value = signed.value,
            .input = signed.data,
            .raw = &.{},
            .v = signed.v,
            .r = signed.r,
            .s = signed.s,
        });
    }
}

/// Time to VALID through `NodeRuntime.importEnginePayloadBlock`, the native
/// Engine API newPayload path, on a dev chain mined in-process. Each round
/// imports the same chain into a fresh node per strategy.
fn engineBench(a: std.mem.Allocator, rounds: usize) !void {
    const NodeRuntime = zevm.node_runtime.NodeRuntime;
    const sizes = [_]usize{ 16, 64, 200, 600 };
    const blocks_per_size = 8;
    const strategies = [_]zevm.receipt_root_stream.Strategy{ .whole_block, .inline_stream, .overlapped };

    // Per-payload info logs would be timed with the import.
    zevm.log.init(.err);
    var setup_timer = try std.time.Timer.start();
    var src = try NodeRuntime.init(allocator, null);
    defer src.deinit();
    const genesis_block = (try src.blockchain.getBlockByNumber(0)).?;
    src.base_fee = try zevm.block_builder.expectedBaseFeePerGas(&genesis_block.header);
    var nonces = [_]u64{0} ** dev_accounts.len;
    try queueEngineBlock(&src, &nonces, 1, null);
    try src.mineBlocks(1, 0);
    const creation = (try src.blockchain.getBlockByNumber(1)).?;
    const creation_hash = zevm.transaction_encoding.transactionHash(creation.body.transactions[0].raw);
    const contract = src.receipt_index.getByTxHash(creation_hash).?.contract_address.?;
    var gas_per_size = [_]u64{0} ** sizes.len;
    for (sizes, 0..) |size, size_index| {
        for (0..blocks_per_size) |_| {
            try queueEngineBlock(&src, &nonces, size, contract);
            try src.mineBlocks(1, 0);
            const mined = (try src.blockchain.getBlockByNumber(src.head_block_number)).?;
            if (mined.body.transactions.len != size) return error.UnexpectedBlockSize;
            gas_per_size[size_index] += mined.header.gas_used;
        }
    }
    const chain_len = src.head_block_number;
    std.debug.print("engine import: dev chain, {d} blocks, sizes {any} x {d}; rounds={d}\n", .{ chain_len, sizes, blocks_per_size, rounds });
    std.debug.print("setup (sign, mine; not timed below): {d:.1} ms\n", .{@as(f64, @floatFromInt(setup_timer.read())) / 1e6});

    // samples[strategy][size][round]
    const wall = try a.alloc([sizes.len][]u64, strategies.len);
    const cpu = try a.alloc([sizes.len][]u64, strategies.len);
    for (wall, cpu) |*wall_row, *cpu_row| for (0..sizes.len) |size_index| {
        wall_row[size_index] = try a.alloc(u64, rounds);
        cpu_row[size_index] = try a.alloc(u64, rounds);
        @memset(wall_row[size_index], 0);
        @memset(cpu_row[size_index], 0);
    };
    var valid_count: usize = 0;
    for (0..rounds + 1) |round| {
        for (strategies, 0..) |strategy, strategy_index| {
            var dst = try NodeRuntime.init(allocator, null);
            defer dst.deinit();
            dst.receipt_root_strategy = strategy;
            var timer = try std.time.Timer.start();
            for (1..chain_len + 1) |number| {
                const block = (try src.blockchain.getBlockByNumber(number)).?;
                const cpu_start = cpuNs();
                const start = timer.read();
                const imported = try dst.importEnginePayloadBlock(block, null);
                const elapsed = timer.read() - start;
                const cpu_elapsed = cpuNs() - cpu_start;
                if (imported.status != .valid) return error.PayloadNotValid;
                if ((try dst.setEngineCanonicalHead(block.hash)).status != .valid) return error.ForkchoiceNotValid;
                valid_count += 1;
                // Round 0 warms caches and is discarded. Block 1 is setup.
                if (round == 0 or number == 1) continue;
                const size_index = (number - 2) / blocks_per_size;
                wall[strategy_index][size_index][round - 1] += elapsed;
                cpu[strategy_index][size_index][round - 1] += cpu_elapsed;
            }
            if (dst.head_block_number != chain_len) return error.HeadMismatch;
        }
    }
    std.debug.print("every newPayload returned VALID ({d} imports); header receipts roots verified by strict validation\n\n", .{valid_count});
    std.debug.print("{s:>9} {s:>10} | {s:<14} {s:>14} {s:>9} {s:>9} {s:>12} {s:>10} {s:>12}\n", .{
        "txs/block", "gas/block", "strategy", "newPayload ms", "min ms", "max ms", "ms/block", "MGas/s", "cpu ms",
    });
    for (sizes, 0..) |size, size_index| {
        for (strategies, 0..) |strategy, strategy_index| {
            const wall_ns = median(wall[strategy_index][size_index]);
            const cpu_ns = median(cpu[strategy_index][size_index]);
            const seconds = @as(f64, @floatFromInt(wall_ns)) / 1e9;
            // `median` sorted the samples.
            const sorted = wall[strategy_index][size_index];
            std.debug.print("{d:>9} {d:>10} | {s:<14} {d:>14.3} {d:>9.3} {d:>9.3} {d:>12.3} {d:>10.1} {d:>12.3}\n", .{
                size,
                gas_per_size[size_index] / blocks_per_size,
                @tagName(strategy),
                seconds * 1e3,
                @as(f64, @floatFromInt(sorted[0])) / 1e6,
                @as(f64, @floatFromInt(sorted[sorted.len - 1])) / 1e6,
                seconds * 1e3 / blocks_per_size,
                @as(f64, @floatFromInt(gas_per_size[size_index])) / 1e6 / seconds,
                @as(f64, @floatFromInt(cpu_ns)) / 1e6,
            });
        }
    }
}

/// The three production strategies on one 200-receipt block, in the
/// harness format `tools/bench_report.mjs` reads.
fn suiteMetrics(a: std.mem.Allocator) !void {
    const cfg = try harness.parseArgs(allocator, "receipt-root");
    var runner = harness.Runner.init(allocator, cfg);
    defer runner.deinit();
    const block = try syntheticBlock(a, 200);
    var worker = zevm.receipt_root_stream.Worker{};
    defer worker.deinit();
    try worker.start();
    const Ctx = struct {
        receipts: []const primitives.Receipt.Receipt,
        worker: *zevm.receipt_root_stream.Worker,

        fn stream(c: *@This(), overlapped: bool) !void {
            var receipts_stream = zevm.receipt_root_stream.ReceiptRootStream.init(allocator);
            defer receipts_stream.deinit();
            if (overlapped and !receipts_stream.attachWorker(c.worker, .{})) return error.WorkerUnavailable;
            for (c.receipts, 0..) |*receipt, i| try receipts_stream.accept(i, receipt);
            receipts_stream.seal();
            const result = try receipts_stream.finish();
            std.mem.doNotOptimizeAway(&result);
        }
    };
    var ctx = Ctx{ .receipts = block.receipts, .worker = &worker };
    try runner.run("receipt_root/whole_block_200", &ctx, struct {
        fn f(c: *Ctx) !void {
            const root = try zevm.block_builder.computeReceiptsRoot(allocator, c.receipts);
            std.mem.doNotOptimizeAway(&root);
        }
    }.f, .{});
    try runner.run("receipt_root/inline_stream_200", &ctx, struct {
        fn f(c: *Ctx) !void {
            try c.stream(false);
        }
    }.f, .{});
    try runner.run("receipt_root/worker_stream_200", &ctx, struct {
        fn f(c: *Ctx) !void {
            try c.stream(true);
        }
    }.f, .{});
    try runner.finish();
}

fn median(values: []u64) u64 {
    std.mem.sort(u64, values, {}, std.sort.asc(u64));
    return values[values.len / 2];
}

pub fn main() !void {
    var arena_state = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    const a = arena_state.allocator();
    var bench = Bench{};
    var rounds: usize = 30;
    var mainnet_path: ?[]const u8 = null;
    var json_out: ?[]const u8 = null;
    var per_block = false;
    var engine = false;
    var compare = false;
    var args = try std.process.argsWithAllocator(a);
    _ = args.next();
    while (args.next()) |arg| {
        if (std.mem.eql(u8, arg, "--mainnet")) mainnet_path = args.next().?;
        if (std.mem.eql(u8, arg, "--rounds")) rounds = try std.fmt.parseInt(usize, args.next().?, 10);
        if (std.mem.eql(u8, arg, "--pace-ns-per-gas")) bench.pace_ns_per_gas = try std.fmt.parseInt(u64, args.next().?, 10);
        if (std.mem.eql(u8, arg, "--json-out")) json_out = args.next().?;
        if (std.mem.eql(u8, arg, "--per-block")) per_block = true;
        if (std.mem.eql(u8, arg, "--engine")) engine = true;
        if (std.mem.eql(u8, arg, "--compare")) compare = true;
    }
    if (engine) return engineBench(a, rounds);
    if (!compare and mainnet_path == null) return suiteMetrics(a);

    var setup_timer = try std.time.Timer.start();
    const blocks = if (mainnet_path) |path| try loadMainnetBlocks(a, path) else synthetic: {
        const counts = [_]usize{ 1, 4, 8, 16, 32, 64, 127, 128, 129, 200, 400, 1000, 2000 };
        const list = try a.alloc(Block, counts.len);
        for (counts, list) |count, *block| block.* = try syntheticBlock(a, count);
        break :synthetic list;
    };
    var total_receipts: usize = 0;
    var total_bytes: usize = 0;
    for (blocks) |*block| {
        for (block.receipts) |*receipt| {
            block.encoded_bytes += (try zevm.block_builder.receiptEnvelopeLayout(receipt)).total_len;
        }
        total_receipts += block.receipts.len;
        total_bytes += block.encoded_bytes;
    }
    try bench.worker.start();
    defer bench.worker.deinit();
    try bench.pool2.init(.{ .allocator = allocator, .n_jobs = 1 });
    defer bench.pool2.deinit();
    try bench.pool4.init(.{ .allocator = allocator, .n_jobs = 3 });
    defer bench.pool4.deinit();
    const setup_ns = setup_timer.read();

    std.debug.print("input: {s}; blocks={d} receipts={d} encoded_bytes={d}; rounds={d}; pace={d} ns/gas\n", .{
        if (mainnet_path != null) "mainnet receipts" else "synthetic receipts", blocks.len, total_receipts, total_bytes, rounds, bench.pace_ns_per_gas,
    });
    std.debug.print("setup (load, parse, start threads; not timed below): {d:.1} ms\n", .{@as(f64, @floatFromInt(setup_ns)) / 1e6});

    // medians[mode][block]
    const exec_medians = try a.alloc([modes.len]u64, blocks.len);
    const cpu_medians = try a.alloc([modes.len]u64, blocks.len);
    const exec_samples = try a.alloc(u64, rounds);
    const cpu_samples = try a.alloc(u64, rounds);
    var verified: usize = 0;
    for (blocks, 0..) |*block, block_index| {
        var reference_root: [32]u8 = undefined;
        var reference_bloom: [256]u8 = undefined;
        for (modes, 0..) |mode, mode_index| {
            for (0..rounds + 2) |round| {
                var root: [32]u8 = undefined;
                var bloom: [256]u8 = undefined;
                const sample = try runMode(&bench, mode, block, &root, &bloom);
                if (mode == .baseline and round == 0) {
                    reference_root = block.expected_root orelse root;
                    reference_bloom = block.expected_bloom orelse bloom;
                }
                if (!std.mem.eql(u8, &root, &reference_root) or !std.mem.eql(u8, &bloom, &reference_bloom)) {
                    std.debug.print("MISMATCH {s} mode={s}\n", .{ block.label, @tagName(mode) });
                    return error.RootMismatch;
                }
                verified += 1;
                // Two warm-up rounds per mode are discarded.
                if (round >= 2) {
                    exec_samples[round - 2] = sample.exec_ns;
                    cpu_samples[round - 2] = sample.cpu_ns;
                }
            }
            exec_medians[block_index][mode_index] = median(exec_samples);
            cpu_medians[block_index][mode_index] = median(cpu_samples);
        }
    }
    std.debug.print("verified {d} roots and blooms against {s}\n\n", .{ verified, if (mainnet_path != null) "block headers" else "the baseline" });

    if (per_block or mainnet_path == null) {
        std.debug.print("{s:<16} {s:>8} {s:>9} |", .{ "block", "receipts", "bytes" });
        for (modes) |mode| std.debug.print(" {s:>11} exec/cpu us |", .{@tagName(mode)});
        std.debug.print("\n", .{});
        for (blocks, 0..) |block, block_index| {
            std.debug.print("{s:<16} {d:>8} {d:>9} |", .{ block.label, block.receipts.len, block.encoded_bytes });
            for (0..modes.len) |mode_index| {
                std.debug.print(" {d:>11.1} / {d:>9.1} |", .{
                    @as(f64, @floatFromInt(exec_medians[block_index][mode_index])) / 1e3,
                    @as(f64, @floatFromInt(cpu_medians[block_index][mode_index])) / 1e3,
                });
            }
            std.debug.print("\n", .{});
        }
        std.debug.print("\n", .{});
    }

    var json: std.ArrayList(u8) = .empty;
    try json.print(a, "{{\"input\":\"{s}\",\"blocks\":{d},\"receipts\":{d},\"encoded_bytes\":{d},\"rounds\":{d},\"pace_ns_per_gas\":{d},\"setup_ns\":{d},\"modes\":[", .{
        if (mainnet_path != null) "mainnet" else "synthetic", blocks.len, total_receipts, total_bytes, rounds, bench.pace_ns_per_gas, setup_ns,
    });
    std.debug.print("totals over {d} blocks (sum of per-block medians)\n", .{blocks.len});
    std.debug.print("{s:<12} {s:>12} {s:>12} {s:>14} {s:>12} {s:>14}\n", .{ "mode", "exec ms", "cpu ms", "receipts/s", "MB/s", "cpu ns/receipt" });
    for (modes, 0..) |mode, mode_index| {
        var exec_total: u64 = 0;
        var cpu_total: u64 = 0;
        for (0..blocks.len) |block_index| {
            exec_total += exec_medians[block_index][mode_index];
            cpu_total += cpu_medians[block_index][mode_index];
        }
        const exec_s = @as(f64, @floatFromInt(exec_total)) / 1e9;
        std.debug.print("{s:<12} {d:>12.3} {d:>12.3} {d:>14.0} {d:>12.1} {d:>14.0}\n", .{
            @tagName(mode),
            exec_s * 1e3,
            @as(f64, @floatFromInt(cpu_total)) / 1e6,
            @as(f64, @floatFromInt(total_receipts)) / exec_s,
            @as(f64, @floatFromInt(total_bytes)) / 1e6 / exec_s,
            @as(f64, @floatFromInt(cpu_total)) / @as(f64, @floatFromInt(@max(total_receipts, 1))),
        });
        try json.print(a, "{s}{{\"mode\":\"{s}\",\"exec_ns\":{d},\"cpu_ns\":{d}}}", .{
            if (mode_index == 0) "" else ",", @tagName(mode), exec_total, cpu_total,
        });
    }
    try json.appendSlice(a, "]}\n");
    if (json_out) |path| try std.fs.cwd().writeFile(.{ .sub_path = path, .data = json.items });
}
