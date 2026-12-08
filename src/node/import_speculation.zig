//! Connects `speculation` to block import on the disk-backed full node.
//!
//! `materializeImportedBlock` calls `begin` once the block's transactions are
//! decoded and their senders recovered, asks `accept` for each transaction in
//! order, and calls `end` when the transaction loop is over. A null from
//! `begin` or `accept` means "execute serially", which is always correct.
const std = @import("std");
const primitives = @import("primitives");
const state_manager = @import("state-manager");
const guillotine_mini = @import("guillotine_mini");
const evm_backend = @import("../evm_backend.zig");
const executor_mod = @import("../platform/executor.zig");
const flat_concurrent_reader = @import("../flat/concurrent_reader.zig");
const flat_db = @import("../flat/flat_db.zig");
const host_adapter = @import("../host_adapter.zig");
const log = @import("../log.zig");
const speculation = @import("../speculation/root.zig");
const tx_encoding = @import("../transaction_encoding.zig");
const imported_tx_options = @import("imported_tx_options.zig");
const sender_recovery = @import("sender_recovery.zig");

/// Environment variable that turns the feature on for a full node (`1`).
pub const env_var = "ZEVM_SPECULATIVE_EXECUTION";

/// Where a block's speculation runs. Supplied only for the `flat_lsm` import
/// state, whose parent is readable through `flat` at `parent_hash`.
pub const Target = struct {
    options: speculation.Options,
    exec: executor_mod.Executor,
    flat: *flat_db.FlatDb,
    parent_hash: [32]u8,
    totals: *speculation.Totals,
    /// Optional predictor input, for example storage-lookahead plans.
    hints: ?speculation.Hints = null,
};

/// The block as the ordered loop is about to execute it.
pub const BlockInputs = struct {
    block_ctx: guillotine_mini.BlockContext,
    hardfork: guillotine_mini.Hardfork,
    backend: evm_backend.Backend,
    pq_precompiles: bool,
    /// Decoded envelopes, one per transaction of the block.
    decoded: []const sender_recovery.Input,
    senders: []const primitives.Address,
    /// False when a signature failed to recover; `senders` is then incomplete.
    senders_recovered: bool,
    transactions: []const primitives.BlockBody.TransactionData,
    /// Whether the block collects EIP-161 touches.
    track_touched: bool,
    /// The ordered state. Only inspected, never read through.
    ordered: *state_manager.StateManager,
};

pub fn accessListEntries(
    allocator: std.mem.Allocator,
    access_list: []const primitives.Transaction.AccessListItem,
) ![]primitives.AccessList.AccessListEntry {
    const entries = try allocator.alloc(primitives.AccessList.AccessListEntry, access_list.len);
    for (entries, access_list) |*entry, item| {
        entry.* = .{ .address = item.address, .storage_keys = item.storage_keys };
    }
    return entries;
}

/// Why a block runs without speculation. Logged at debug level.
const Ineligible = enum {
    disabled,
    undecoded_transactions,
    unrecovered_sender,
    impersonated_sender,
    receipts_carry_state_roots,
    external_backend,
    state_without_backend,
    no_candidates,
    executor_declined,
};

/// One block's speculation, owned by the ordered thread.
pub const BlockSpeculation = struct {
    allocator: std.mem.Allocator,
    /// Candidate inputs, facts and worker state; freed in `end`.
    arena: std.heap.ArenaAllocator,
    target: Target,
    runner: speculation.worker.TxRunner,
    views: []speculation.flat_view.FlatViewBackend,
    session: *speculation.Session,
    hardfork: guillotine_mini.Hardfork,
    beneficiary: primitives.Address,

    /// Starts speculative runs for the block, or returns null when the block
    /// must run serially. Never fails the import: an allocation failure here
    /// also returns null.
    pub fn begin(allocator: std.mem.Allocator, target: Target, in: BlockInputs) ?*BlockSpeculation {
        const reason = eligibility(target, in) orelse {
            return start(allocator, target, in) catch |err| {
                const number = in.block_ctx.block_number;
                log.debug(.rpc, "speculation_skipped block_number={} error={s}", .{ number, @errorName(err) });
                return null;
            };
        };
        if (reason != .disabled) {
            const number = in.block_ctx.block_number;
            log.debug(.rpc, "speculation_ineligible block_number={} reason={s}", .{ number, @tagName(reason) });
        }
        return null;
    }

    fn eligibility(target: Target, in: BlockInputs) ?Ineligible {
        if (target.options.workerCount(target.exec.parallelism()) == 0) return .disabled;
        // A decode or recovery failure makes the block invalid; the ordered loop reports it.
        if (in.decoded.len != in.transactions.len or in.senders.len != in.transactions.len) {
            return .undecoded_transactions;
        }
        if (!in.senders_recovered) return .unrecovered_sender;
        for (in.decoded) |input| if (!input.recover) return .impersonated_sender;
        if (in.hardfork.isBefore(.BYZANTIUM)) return .receipts_carry_state_roots;
        if (in.backend == .external) return .external_backend;
        if (!in.ordered.hasBackend() or in.ordered.journaled_state.fork_backend != null) return .state_without_backend;
        return null;
    }

    fn start(allocator: std.mem.Allocator, target: Target, in: BlockInputs) !?*BlockSpeculation {
        const self = try allocator.create(BlockSpeculation);
        errdefer allocator.destroy(self);
        var arena = std.heap.ArenaAllocator.init(allocator);
        errdefer arena.deinit();
        const scratch = arena.allocator();

        const candidates = try selectCandidates(scratch, target, in);
        if (candidates.len == 0) {
            arena.deinit();
            allocator.destroy(self);
            return null;
        }
        const inputs = try scratch.alloc(speculation.worker.TxInput, candidates.len);
        for (inputs, candidates) |*input, tx_index| input.* = try txInput(scratch, in, tx_index);

        const worker_count = target.options.workerCount(target.exec.parallelism());
        const views = try scratch.alloc(speculation.flat_view.FlatViewBackend, worker_count);
        const workers = try scratch.alloc(speculation.worker.WorkerState, worker_count);
        const reader = try flat_concurrent_reader.ConcurrentReader.init(target.flat, target.parent_hash);
        for (views, workers) |*view, *state| {
            view.* = speculation.flat_view.FlatViewBackend.init(allocator, reader);
            state.* = .{ .parent = view.backend(), .evm = evm_backend.ReusableEvm.init(allocator) };
        }
        self.* = .{
            .allocator = allocator,
            .arena = arena,
            .target = target,
            .runner = .{
                .allocator = allocator,
                .inputs = inputs,
                .workers = workers,
                .block_ctx = in.block_ctx,
                .track_touched = in.track_touched,
            },
            .views = views,
            .session = undefined,
            .hardfork = in.hardfork,
            .beneficiary = in.block_ctx.block_coinbase,
        };
        errdefer self.releaseWorkers();
        self.session = try speculation.Session.start(
            allocator,
            target.exec,
            target.options,
            candidates,
            self.runner.runner(),
        ) orelse {
            self.releaseWorkers();
            self.arena.deinit();
            allocator.destroy(self);
            return null;
        };
        return self;
    }

    /// The receipt of an accepted speculative run for `tx_index`, already
    /// installed in `ordered`, or null when the caller must execute the
    /// transaction. Call once per transaction, in block order.
    pub fn accept(
        self: *BlockSpeculation,
        tx_index: usize,
        ordered: *state_manager.StateManager,
        adapter: *host_adapter.HostAdapter,
        block: struct {
            tx_gas_limit: u64,
            remaining_gas: u64,
            remaining_blob_gas: ?u64,
            touched: ?*std.AutoHashMap(primitives.Address, void),
        },
    ) ?primitives.Receipt.Receipt {
        const index = std.math.cast(u32, tx_index) orelse return null;
        const run = self.session.take(index) orelse return null;
        return speculation.commit.tryAccept(run, ordered, adapter, .{
            .hardfork = self.hardfork,
            .beneficiary = self.beneficiary,
            .tx_gas_limit = block.tx_gas_limit,
            .remaining_block_gas = block.remaining_gas,
            .remaining_block_blob_gas = block.remaining_blob_gas,
            .touched = block.touched,
        }, &self.session.stats);
    }

    /// Stops the workers, records the block's statistics and frees everything.
    pub fn end(self: *BlockSpeculation) void {
        const stats = self.session.finish();
        self.target.totals.add(stats);
        log.debug(
            .rpc,
            "speculation_block block_number={} candidates={} accepted={} discarded={} not_started={} unused={}" ++
                " wait_ns={} wall_ns={}",
            .{
                self.runner.block_ctx.block_number, stats.candidates, stats.accepted, stats.discarded(),
                stats.not_started,                  stats.unused,     stats.wait_ns,  stats.wall_ns,
            },
        );
        self.releaseWorkers();
        const allocator = self.allocator;
        self.arena.deinit();
        allocator.destroy(self);
    }

    fn releaseWorkers(self: *BlockSpeculation) void {
        for (self.runner.workers) |*state| state.evm.deinit();
        for (self.views) |*view| view.deinit();
    }
};

fn selectCandidates(scratch: std.mem.Allocator, target: Target, in: BlockInputs) ![]u32 {
    const facts = try scratch.alloc(speculation.policy.TxFacts, in.decoded.len);
    for (facts, in.decoded, in.senders) |*fact, input, sender| {
        const tx = tx_encoding.envelopeToLegacyLikeTx(input.decoded);
        fact.* = .{
            .sender = sender,
            .to = tx.to,
            .gas_limit = tx.gas_limit,
            .supported = tx.to != null and switch (input.decoded) {
                .legacy, .eip2930, .eip1559 => true,
                .eip4844, .eip7702 => false,
            },
        };
    }
    return speculation.policy.select(scratch, facts, in.block_ctx.block_coinbase, target.options, target.hints);
}

fn txInput(scratch: std.mem.Allocator, in: BlockInputs, tx_index: u32) !speculation.worker.TxInput {
    const decoded = in.decoded[tx_index].decoded;
    return .{
        .caller = in.senders[tx_index],
        .tx = tx_encoding.envelopeToLegacyLikeTx(decoded),
        .options = imported_tx_options.build(decoded, .{
            .block_ctx = in.block_ctx,
            .hardfork = in.hardfork,
            .backend = in.backend,
            .pq_precompiles = in.pq_precompiles,
            .access_list = try accessListEntries(scratch, tx_encoding.envelopeAccessList(decoded)),
            .blob_versioned_hashes = try tx_encoding.envelopeBlobVersionedHashBytes(scratch, decoded),
            .tx_hash = tx_encoding.transactionHash(in.transactions[tx_index].raw),
        }),
    };
}
