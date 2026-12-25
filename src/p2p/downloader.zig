//! Block downloader: one coordinator thread drives `sync_scheduler.Scheduler`
//! against the live peer set and imports the ordered result into the runtime.
//!
//! Reader threads only append to `inbox` (short critical section). The
//! coordinator thread owns the scheduler: it drains the inbox, sends the
//! scheduled requests through `Net`, and imports ready blocks under
//! `rt.runtime_mutex` through the Engine import path.
//!
//! This is a follow-mode loop: it runs until `destroy`, and a session that no
//! connected peer can serve ends as `unavailable` (see `sync_scheduler.zig`)
//! so the loop is free to follow whoever connects next. The local canonical
//! tip is the authority: by default peers only extend it, and once the Engine
//! API has issued a forkchoice the downloader does not move the head at all.
//! Import failures of our own (memory, storage) pause following; they are
//! never charged to a peer.
const std = @import("std");
const portable_atomic = @import("../portable_atomic.zig");
const eth68 = @import("eth68.zig");
const chain = @import("chain.zig");
const sync_scheduler = @import("sync_scheduler.zig");
const sync_peers = @import("sync_peers.zig");
const runtime_mod = @import("../node/runtime.zig");
const log = @import("../log.zig");

/// Outbound seam to the peer set (the service in production).
pub const Net = struct {
    ctx: *anyopaque,
    /// Sends an eth message to a peer; false when the peer is gone.
    sendEth: *const fn (ctx: *anyopaque, peer: sync_peers.PeerId, code: eth68.MessageCode, data: []const u8) bool,
    /// Disconnects and bans a peer whose data failed verification.
    drop: *const fn (ctx: *anyopaque, peer: sync_peers.PeerId) void,
    /// Disconnects an unresponsive peer without banning it.
    disconnect: *const fn (ctx: *anyopaque, peer: sync_peers.PeerId) void,
};

pub const ResponseKind = enum { headers, bodies };

const Event = union(enum) {
    add: sync_peers.PeerId,
    remove: sync_peers.PeerId,
    announce: struct { peer: sync_peers.PeerId, hash: [32]u8, number: ?u64 },
    response: struct { peer: sync_peers.PeerId, kind: ResponseKind, data: []u8 },
};

pub const Head = struct { peer: sync_peers.PeerId, hash: [32]u8, number: u64 };

/// Pause between rounds with nothing to do: short while a session runs, long otherwise.
const syncing_sleep_ns: u64 = 2 * std.time.ns_per_ms;
const idle_sleep_ns: u64 = 20 * std.time.ns_per_ms;
const max_imports_per_round: usize = 32;

pub const Downloader = struct {
    allocator: std.mem.Allocator,
    rt: *runtime_mod.NodeRuntime,
    net: Net,
    sched: sync_scheduler.Scheduler,
    inbox_mutex: std.Thread.Mutex = .{},
    inbox: std.ArrayListUnmanaged(Event) = .empty,
    /// Best known peer head, published for other threads.
    best_mutex: std.Thread.Mutex = .{},
    best: ?Head = null,
    stop_requested: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    blocks_imported: portable_atomic.Value(u64) = portable_atomic.Value(u64).init(0),
    reorgs: portable_atomic.Value(u64) = portable_atomic.Value(u64).init(0),
    /// Peers that currently hold a positive score (delivered verified data).
    rewarded_peers: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    /// Sessions that ended because no connected peer could serve them.
    sessions_unavailable: portable_atomic.Value(u64) = portable_atomic.Value(u64).init(0),
    /// Sessions that ended because the peer is on another branch.
    sessions_diverged: portable_atomic.Value(u64) = portable_atomic.Value(u64).init(0),
    /// Imports that failed for local reasons (memory, state backend).
    local_failures: portable_atomic.Value(u64) = portable_atomic.Value(u64).init(0),
    /// Blocks imported whose datadir write failed.
    persist_failures: portable_atomic.Value(u64) = portable_atomic.Value(u64).init(0),
    /// Peers banned for data that failed verification.
    peers_banned: portable_atomic.Value(u64) = portable_atomic.Value(u64).init(0),
    thread: ?std.Thread = null,

    pub fn create(
        allocator: std.mem.Allocator,
        rt: *runtime_mod.NodeRuntime,
        net: Net,
        config: sync_scheduler.Config,
    ) !*Downloader {
        const self = try allocator.create(Downloader);
        errdefer allocator.destroy(self);
        self.* = .{ .allocator = allocator, .rt = rt, .net = net, .sched = undefined };
        self.sched = sync_scheduler.Scheduler.init(allocator, config, .{
            .ctx = self,
            .tip = localTip,
            .canonicalHash = localCanonicalHash,
            .bodyMatches = bodyMatches,
        });
        errdefer self.sched.deinit();
        self.thread = try std.Thread.spawn(.{}, loop, .{self});
        return self;
    }

    pub fn destroy(self: *Downloader) void {
        self.stop_requested.store(true, .seq_cst);
        if (self.thread) |thread| thread.join();
        for (self.inbox.items) |event| self.freeEvent(event);
        self.inbox.deinit(self.allocator);
        self.sched.deinit();
        self.rt.p2p_syncing.store(false, .seq_cst);
        self.allocator.destroy(self);
    }

    fn freeEvent(self: *Downloader, event: Event) void {
        switch (event) {
            .response => |response| self.allocator.free(response.data),
            else => {},
        }
    }

    fn push(self: *Downloader, event: Event) void {
        self.inbox_mutex.lock();
        defer self.inbox_mutex.unlock();
        self.inbox.append(self.allocator, event) catch |err| {
            self.freeEvent(event);
            log.debug(.p2p, "downloader_event_dropped error={s}", .{@errorName(err)});
        };
    }

    pub fn addPeer(self: *Downloader, peer: sync_peers.PeerId, best_hash: [32]u8) void {
        self.push(.{ .add = peer });
        self.push(.{ .announce = .{ .peer = peer, .hash = best_hash, .number = null } });
    }

    pub fn removePeer(self: *Downloader, peer: sync_peers.PeerId) void {
        self.push(.{ .remove = peer });
    }

    pub fn announce(self: *Downloader, peer: sync_peers.PeerId, hash: [32]u8, number: ?u64) void {
        self.push(.{ .announce = .{ .peer = peer, .hash = hash, .number = number } });
    }

    /// Hands a `BlockHeaders` / `BlockBodies` message to the coordinator.
    pub fn deliver(self: *Downloader, peer: sync_peers.PeerId, kind: ResponseKind, data: []const u8) void {
        const copy = self.allocator.dupe(u8, data) catch return;
        self.push(.{ .response = .{ .peer = peer, .kind = kind, .data = copy } });
    }

    pub fn bestHead(self: *Downloader) ?Head {
        self.best_mutex.lock();
        defer self.best_mutex.unlock();
        return self.best;
    }

    // ---- coordinator thread ----

    fn loop(self: *Downloader) void {
        var actions = std.ArrayListUnmanaged(sync_scheduler.Action).empty;
        defer actions.deinit(self.allocator);
        while (!self.stop_requested.load(.seq_cst)) {
            actions.clearRetainingCapacity();
            const now = std.time.milliTimestamp();
            const busy = self.round(now, &actions) catch |err| blk: {
                log.warn(.p2p, "downloader_round_failed error={s}", .{@errorName(err)});
                break :blk false;
            };
            self.execute(actions.items);
            self.publish();
            if (!busy) std.Thread.sleep(if (self.sched.isSyncing()) syncing_sleep_ns else idle_sleep_ns);
        }
    }

    fn round(self: *Downloader, now: i64, actions: *std.ArrayListUnmanaged(sync_scheduler.Action)) !bool {
        const drained = try self.drain(now, actions);
        try self.sched.poll(now, actions);
        const imported = try self.importReady(now, actions);
        return drained or imported or actions.items.len > 0;
    }

    fn drain(self: *Downloader, now: i64, actions: *std.ArrayListUnmanaged(sync_scheduler.Action)) !bool {
        var events = blk: {
            self.inbox_mutex.lock();
            defer self.inbox_mutex.unlock();
            const taken = self.inbox;
            self.inbox = .empty;
            break :blk taken;
        };
        defer events.deinit(self.allocator);
        defer for (events.items) |event| self.freeEvent(event);
        for (events.items) |event| switch (event) {
            .add => |peer| try self.sched.addPeer(peer),
            .remove => |peer| self.sched.removePeer(peer, now),
            .announce => |a| self.sched.announce(a.peer, a.hash, a.number),
            .response => |r| self.onResponse(r.peer, r.kind, r.data, now, actions) catch |err| {
                log.debug(.p2p, "downloader_bad_response error={s}", .{@errorName(err)});
                try actions.append(self.allocator, .{ .drop_peer = r.peer });
            },
        };
        return events.items.len > 0;
    }

    fn onResponse(
        self: *Downloader,
        peer: sync_peers.PeerId,
        kind: ResponseKind,
        data: []const u8,
        now: i64,
        actions: *std.ArrayListUnmanaged(sync_scheduler.Action),
    ) !void {
        switch (kind) {
            .headers => {
                var msg = try eth68.BlockHeaders.decode(self.allocator, data);
                defer msg.deinit(self.allocator);
                try self.sched.onHeaders(peer, msg.request_id, msg.items.items, now, actions);
            },
            .bodies => {
                var msg = try eth68.BlockBodies.decode(self.allocator, data);
                defer msg.deinit(self.allocator);
                try self.sched.onBodies(peer, msg.request_id, msg.items.items, now, actions);
            },
        }
    }

    fn execute(self: *Downloader, actions: []const sync_scheduler.Action) void {
        for (actions) |action| switch (action) {
            .drop_peer => |peer| {
                log.info(.p2p, "sync_peer_banned peer={}", .{peer});
                _ = self.peers_banned.fetchAdd(1, .seq_cst);
                self.net.drop(self.net.ctx, peer);
            },
            .disconnect_peer => |peer| {
                log.info(.p2p, "sync_peer_unresponsive peer={}", .{peer});
                self.net.disconnect(self.net.ctx, peer);
            },
            .get_headers => |req| self.sendHeaders(req.peer, req.request_id, req.origin, req.amount) catch |err| {
                log.debug(.p2p, "sync_request_failed error={s}", .{@errorName(err)});
            },
            .get_bodies => |req| self.sendBodies(req.peer, req.request_id, req.first, req.count) catch |err| {
                log.debug(.p2p, "sync_request_failed error={s}", .{@errorName(err)});
            },
        };
    }

    fn sendHeaders(
        self: *Downloader,
        peer: sync_peers.PeerId,
        request_id: u64,
        origin: sync_scheduler.Origin,
        amount: u64,
    ) !void {
        const req = eth68.GetBlockHeaders{
            .request_id = request_id,
            .origin = switch (origin) {
                .hash => |hash| .{ .hash = hash },
                .number => |number| .{ .number = number },
            },
            .amount = amount,
            .skip = 0,
            .reverse = false,
        };
        const bytes = try req.encode(self.allocator);
        defer self.allocator.free(bytes);
        _ = self.net.sendEth(self.net.ctx, peer, .get_block_headers, bytes);
    }

    fn sendBodies(self: *Downloader, peer: sync_peers.PeerId, request_id: u64, first: usize, count: usize) !void {
        const hashes = try self.sched.bodyHashes(self.allocator, first, count);
        defer self.allocator.free(hashes);
        const bytes = try (eth68.GetBlockBodies{ .request_id = request_id, .hashes = hashes }).encode(self.allocator);
        defer self.allocator.free(bytes);
        _ = self.net.sendEth(self.net.ctx, peer, .get_block_bodies, bytes);
    }

    fn publish(self: *Downloader) void {
        const syncing = self.sched.isSyncing();
        if (self.sched.config.follow) self.rt.p2p_syncing.store(syncing, .seq_cst);
        self.sessions_unavailable.store(self.sched.sessions_unavailable, .seq_cst);
        self.sessions_diverged.store(self.sched.sessions_diverged, .seq_cst);
        const highest = self.sched.table.highestHead();
        _ = self.rt.p2p_highest_block.fetchMax(std.math.cast(u32, highest) orelse std.math.maxInt(u32), .seq_cst);
        var best: ?Head = null;
        var rewarded: u32 = 0;
        for (self.sched.table.peers.values()) |peer| rewarded += @intFromBool(peer.score > 0);
        self.rewarded_peers.store(rewarded, .seq_cst);
        for (self.sched.table.peers.values()) |peer| {
            const number = peer.head_number orelse continue;
            const hash = peer.head_hash orelse continue;
            if (best == null or number > best.?.number) best = .{ .peer = peer.id, .hash = hash, .number = number };
        }
        self.best_mutex.lock();
        defer self.best_mutex.unlock();
        self.best = best;
    }

    fn importReady(self: *Downloader, now: i64, actions: *std.ArrayListUnmanaged(sync_scheduler.Action)) !bool {
        var count: usize = 0;
        while (count < max_imports_per_round and !self.stop_requested.load(.seq_cst)) : (count += 1) {
            const item = self.sched.nextImport() orelse break;
            const result = self.importOne(item);
            try self.sched.completeImport(result, now, actions);
            if (result != .imported) break;
        }
        return count > 0;
    }

    /// Imports one block and sorts the outcome: the block is bad (the peer's
    /// chain), or the node itself failed (never the peer's fault).
    fn importOne(self: *Downloader, item: sync_scheduler.ImportItem) sync_scheduler.ImportResult {
        const block_rlp = chain.assembleBlock(self.allocator, item.header, item.body) catch |err| {
            return if (err == error.OutOfMemory) self.localFailure(item.number, err) else .invalid;
        };
        defer self.allocator.free(block_rlp);
        const allow_reorg = self.sched.config.fork_policy == .longest_chain;
        self.rt.runtime_mutex.lock();
        defer self.rt.runtime_mutex.unlock();
        const result = chain.importSyncedBlock(self.allocator, self.rt, block_rlp, allow_reorg) catch |err| {
            return self.localFailure(item.number, err);
        };
        const imported = switch (result) {
            .invalid => {
                log.warn(.p2p, "p2p_block_rejected number={}", .{item.number});
                return .invalid;
            },
            .imported => |done| done,
        };
        _ = self.blocks_imported.fetchAdd(1, .seq_cst);
        if (imported.outcome == .reorged) _ = self.reorgs.fetchAdd(1, .seq_cst);
        if (!imported.persisted) _ = self.persist_failures.fetchAdd(1, .seq_cst);
        log.info(.p2p, "p2p_block_imported number={} outcome={s}", .{ item.number, @tagName(imported.outcome) });
        return .imported;
    }

    fn localFailure(self: *Downloader, number: u64, err: anyerror) sync_scheduler.ImportResult {
        _ = self.local_failures.fetchAdd(1, .seq_cst);
        log.warn(.p2p, "p2p_import_local_failure number={} error={s}", .{ number, @errorName(err) });
        return .local_failure;
    }

    // ---- scheduler chain callbacks (coordinator thread) ----

    fn localTip(ctx: *anyopaque) sync_scheduler.Tip {
        const self: *Downloader = @ptrCast(@alignCast(ctx));
        self.rt.runtime_mutex.lock();
        defer self.rt.runtime_mutex.unlock();
        return .{
            .number = self.rt.head_block_number,
            .engine_authorized = self.rt.engine_forkchoice_seen,
            .finalized = self.rt.engineFinalizedBlockNumber() orelse 0,
        };
    }

    fn localCanonicalHash(ctx: *anyopaque, number: u64) ?[32]u8 {
        const self: *Downloader = @ptrCast(@alignCast(ctx));
        self.rt.runtime_mutex.lock();
        defer self.rt.runtime_mutex.unlock();
        if (number > self.rt.head_block_number) return null;
        return self.rt.blockchain.getCanonicalHash(number);
    }

    fn bodyMatches(ctx: *anyopaque, header: []const u8, body: []const u8) bool {
        const self: *Downloader = @ptrCast(@alignCast(ctx));
        return chain.bodyMatchesHeader(self.allocator, header, body) catch false;
    }
};
