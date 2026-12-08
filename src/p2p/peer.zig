//! One connected devp2p peer speaking `eth/69` or `eth/68` (the highest both
//! sides advertise), plus `snap/1` when both sides advertise it, over RLPx.
//!
//! `Peer.handshake` runs Hello + Status synchronously on the dialing or
//! accepting thread. After that a dedicated reader thread owns all inbound
//! traffic: it answers requests from the runtime, submits gossiped
//! transactions, and forwards everything sync-related to the `Host`:
//!
//! ```text
//! BlockHeaders / BlockBodies / snap replies --> Host.onResponse
//! NewBlockHashes / NewBlock (eth/68)        --> Host.onAnnounce
//! BlockRangeUpdate (eth/69)                 --> Host.onAnnounce
//! snap requests                             --> Host.serveSnap
//! ```
//!
//! The peer itself keeps no sync state; the downloader coordinates all peers.
//! Writes come from several threads, so they are serialized by `write_mutex`.
const std = @import("std");
const native_net = @import("../platform/native/net.zig");
const native_io = @import("../platform/native/io.zig");
const rlpx = @import("rlpx.zig");
const eth68 = @import("eth68.zig");
const eth69 = @import("eth69.zig");
const chain = @import("chain.zig");
const eth68_rlp = @import("eth68_rlp.zig");
const snap_messages = @import("snap_messages.zig");
const known_txs_mod = @import("known_txs.zig");
const runtime_mod = @import("../node/runtime.zig");
const log = @import("../log.zig");

pub const client_id = "zevm/v0/zig";
const base_protocol_length: u64 = 0x10;

/// First snap/1 message ID: snap follows the negotiated eth version ("eth" < "snap").
pub fn snapOffset(eth_version: u32) u64 {
    const eth_length = if (eth_version >= eth69.protocol_version) eth69.protocol_length else eth68.protocol_length;
    return base_protocol_length + eth_length;
}

pub const Response = union(enum) {
    headers,
    bodies,
    snap: snap_messages.MessageCode,
};

/// Callbacks into the owning service (kept as a narrow seam for testing).
pub const Host = struct {
    ctx: *anyopaque,
    submitRawTransaction: *const fn (ctx: *anyopaque, raw: []const u8) void,
    /// A peer advertised a head; `number` is null when only the hash is known.
    onAnnounce: *const fn (ctx: *anyopaque, peer: u64, hash: [32]u8, number: ?u64) void,
    /// A reply to one of our requests arrived (payload still encoded).
    onResponse: *const fn (ctx: *anyopaque, peer: u64, kind: Response, data: []const u8) void,
    /// Answers a snap request; returns the encoded reply the caller frees.
    serveSnap: *const fn (ctx: *anyopaque, code: snap_messages.MessageCode, data: []const u8) anyerror![]u8,
    /// True while another thread holds the runtime lock *and* waits for a
    /// peer reply (engine ancestor backfill). Readers must not block on the
    /// runtime lock then, or the reply could never be read.
    runtimeHeldForReply: *const fn (ctx: *anyopaque) bool,
};

pub const HandshakeOptions = struct {
    local_public_key: [64]u8,
    listen_port: u16,
    id: u64,
    snap: bool = true,
};

pub const Peer = struct {
    allocator: std.mem.Allocator,
    rt: *runtime_mod.NodeRuntime,
    host: Host,
    conn: rlpx.Conn,
    id: u64,
    remote_status: eth68.Status,
    /// Negotiated eth version (68 or 69) and the snap/1 message-ID base that follows it.
    eth_version: u32,
    snap_offset: u64,
    /// Block range the remote serves (eth/69 Status, then BlockRangeUpdate); zero on eth/68.
    remote_earliest_block: u64 = 0,
    remote_latest_block: u64 = 0,
    /// True when both sides advertised snap/1.
    snap: bool,
    client_id_buf: [64]u8 = @as([64]u8, @splat(0)),
    client_id_len: u8 = 0,
    write_mutex: native_io.Mutex = .{},
    thread: ?std.Thread = null,
    alive: std.atomic.Value(bool) = std.atomic.Value(bool).init(true),
    /// Senders that hold this peer outside the service's peer lock; `destroy` waits for them.
    pins: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    /// Hashes this peer already knows (sent by or announced to it). Guarded by `write_mutex`.
    known_txs: known_txs_mod.KnownTxs = .{},
    /// Hash of the last head announced to this peer.
    announced_head: [32]u8 = @as([32]u8, @splat(0)),
    next_request_id: u64 = 1,

    /// Hello + eth Status exchange. Takes ownership of `conn` on success.
    pub fn handshake(
        allocator: std.mem.Allocator,
        rt: *runtime_mod.NodeRuntime,
        host: Host,
        conn_in: rlpx.Conn,
        options: HandshakeOptions,
    ) !*Peer {
        var conn = conn_in;
        const caps = [_]rlpx.p2p.Capability{
            .{ .name = "eth", .version = eth68.protocol_version },
            .{ .name = "eth", .version = eth69.protocol_version },
            .{ .name = "snap", .version = snap_messages.protocol_version },
        };
        var remote_hello = try conn.doHello(allocator, .{
            .client_id = client_id,
            .capabilities = caps[0..if (options.snap) 3 else 2],
            .listen_port = options.listen_port,
            .node_id = options.local_public_key,
        });
        defer remote_hello.deinit(allocator);
        if (!std.mem.eql(u8, &remote_hello.hello.node_id, &conn.remote_public_key)) return error.NodeIdMismatch;
        const remote_caps = remote_hello.hello.capabilities;
        const eth_version = try negotiateEth(remote_caps);
        const snap = options.snap and hasCapability(remote_caps, "snap", snap_messages.protocol_version);

        const remote = try exchangeStatus(allocator, rt, &conn, eth_version);
        const peer = try allocator.create(Peer);
        var cid_buf = @as([64]u8, @splat(0));
        const cid_len: usize = @min(remote_hello.hello.client_id.len, cid_buf.len);
        for (remote_hello.hello.client_id[0..cid_len], 0..) |ch, idx| {
            cid_buf[idx] = if (ch >= 0x20 and ch <= 0x7e and ch != ' ' and ch != '"') ch else '_';
        }
        peer.* = .{
            .allocator = allocator,
            .rt = rt,
            .host = host,
            .conn = conn,
            .id = options.id,
            .remote_status = remote.status,
            .eth_version = eth_version,
            .snap_offset = snapOffset(eth_version),
            .remote_earliest_block = remote.earliest,
            .remote_latest_block = remote.latest,
            .snap = snap,
            .client_id_buf = cid_buf,
            .client_id_len = @intCast(cid_len),
        };
        return peer;
    }

    pub fn clientId(self: *const Peer) []const u8 {
        return self.client_id_buf[0..self.client_id_len];
    }

    pub fn start(self: *Peer) !void {
        self.thread = try std.Thread.spawn(.{}, readLoop, .{self});
    }

    /// Marks the peer dead and unblocks its reader; the service reaps it.
    pub fn kick(self: *Peer) void {
        self.alive.store(false, .seq_cst);
        native_net.shutdown(self.conn.stream.handle, .both) catch |err| {
            log.debug(.p2p, "peer_shutdown_failed error={s}", .{@errorName(err)});
        };
    }

    /// Unblocks the reader, joins it, and frees the peer.
    pub fn destroy(self: *Peer) void {
        self.kick();
        if (self.thread) |thread| thread.join();
        // The socket is shut down, so a pinned sender fails fast and unpins.
        while (self.pins.load(.seq_cst) != 0) native_io.sleep(100 * std.time.ns_per_us);
        self.conn.close();
        self.known_txs.deinit(self.allocator);
        self.allocator.destroy(self);
    }

    pub fn pin(self: *Peer) void {
        _ = self.pins.fetchAdd(1, .seq_cst);
    }

    pub fn unpin(self: *Peer) void {
        const before = self.pins.fetchSub(1, .seq_cst);
        std.debug.assert(before > 0);
    }

    pub fn isAlive(self: *const Peer) bool {
        return self.alive.load(.seq_cst);
    }

    pub fn send(self: *Peer, code: u64, data: []const u8) !void {
        self.write_mutex.lock();
        defer self.write_mutex.unlock();
        try self.conn.writeMsg(self.allocator, code, data);
    }

    pub fn sendEth(self: *Peer, code: eth68.MessageCode, data: []const u8) !void {
        // eth/69 removed NewBlockHashes and NewBlock; the head travels as a BlockRangeUpdate.
        if (self.eth_version >= eth69.protocol_version and code == .new_block) return;
        if (self.eth_version >= eth69.protocol_version and code == .new_block_hashes) return self.sendHeadAsRange(data);
        try self.send(ethCode(code), data);
    }

    fn sendHeadAsRange(self: *Peer, new_block_hashes: []const u8) !void {
        var msg = try eth68.NewBlockHashes.decode(self.allocator, new_block_hashes);
        defer msg.deinit(self.allocator);
        if (msg.entries.len == 0) return;
        const head = msg.entries[msg.entries.len - 1];
        try self.sendBlockRangeUpdate(0, head.number, head.hash);
    }

    /// Announces the block range we serve (eth/69 `BlockRangeUpdate`); a no-op on eth/68.
    pub fn sendBlockRangeUpdate(self: *Peer, earliest: u64, latest: u64, latest_hash: [32]u8) !void {
        if (self.eth_version < eth69.protocol_version) return;
        const upd = eth69.BlockRangeUpdate{
            .earliest_block = earliest,
            .latest_block = latest,
            .latest_block_hash = latest_hash,
        };
        const bytes = try upd.encode(self.allocator);
        defer self.allocator.free(bytes);
        try self.send(base_protocol_length + eth69.block_range_update_code, bytes);
    }

    fn onBlockRangeUpdate(self: *Peer, data: []const u8) !void {
        const upd = try eth69.BlockRangeUpdate.decode(data);
        const moved = !std.mem.eql(u8, &upd.latest_block_hash, &self.remote_status.best_hash);
        self.remote_earliest_block = upd.earliest_block;
        self.remote_latest_block = upd.latest_block;
        self.remote_status.best_hash = upd.latest_block_hash;
        if (moved) self.host.onAnnounce(self.host.ctx, self.id, upd.latest_block_hash, upd.latest_block);
    }

    pub fn sendSnap(self: *Peer, code: snap_messages.MessageCode, data: []const u8) !void {
        if (!self.snap) return error.NoSnapCapability;
        try self.send(self.snap_offset + @backingInt(code), data);
    }

    fn readLoop(self: *Peer) void {
        while (self.isAlive()) {
            var msg = self.conn.readMsg(self.allocator) catch |err| return self.fail(err);
            defer msg.deinit(self.allocator);
            self.handle(msg.code, msg.data) catch |err| return self.fail(err);
        }
    }

    fn fail(self: *Peer, err: anyerror) void {
        if (self.isAlive()) {
            log.info(.p2p, "peer_disconnected id={} snap={} client={s} reason={s}", .{
                self.id,
                self.snap,
                self.clientId(),
                @errorName(err),
            });
        }
        self.alive.store(false, .seq_cst);
    }

    fn handle(self: *Peer, code: u64, data: []const u8) !void {
        switch (code) {
            rlpx.p2p.ping_code => return self.send(rlpx.p2p.pong_code, &rlpx.p2p.empty_list),
            rlpx.p2p.pong_code => return,
            rlpx.p2p.disconnect_code => {
                const reason_code: u8 = if (rlpx.p2p.decodeDisconnect(data)) |r| @backingInt(r) else |_| 0xff;
                log.info(.p2p, "peer_remote_disconnect id={} snap={} client={s} code={}", .{
                    self.id,
                    self.snap,
                    self.clientId(),
                    reason_code,
                });
                return error.RemoteDisconnected;
            },
            else => {},
        }
        if (code < base_protocol_length) return;
        if (code < self.snap_offset) {
            if (code - base_protocol_length == eth69.block_range_update_code) return self.onBlockRangeUpdate(data);
            const eth_code = std.enums.fromInt(eth68.MessageCode, code - base_protocol_length) orelse return;
            return self.handleEth(eth_code, data);
        }
        if (!self.snap or code >= self.snap_offset + snap_messages.protocol_length) return;
        const snap_code = std.enums.fromInt(snap_messages.MessageCode, code - self.snap_offset) orelse return;
        try self.handleSnap(snap_code, data);
    }

    fn handleEth(self: *Peer, code: eth68.MessageCode, data: []const u8) !void {
        switch (code) {
            .status => return error.UnexpectedStatus,
            .get_block_headers => try self.serve(.block_headers, data, serveHeaders),
            .get_block_bodies => try self.serve(.block_bodies, data, serveBodies),
            .get_receipts => {
                const bloomless = self.eth_version >= eth69.protocol_version; // EIP-7642
                try self.serve(.receipts, data, if (bloomless) chain.serveReceipts69Raw else serveReceipts);
            },
            .get_pooled_transactions => try self.serve(.pooled_transactions, data, servePooled),
            .block_headers => self.host.onResponse(self.host.ctx, self.id, .headers, data),
            .block_bodies => self.host.onResponse(self.host.ctx, self.id, .bodies, data),
            .new_block_hashes => try self.onNewBlockHashes(data),
            .new_block => try self.onNewBlock(data),
            .transactions => try self.onTransactions(data),
            .pooled_transactions => try self.onPooled(data),
            .new_pooled_transaction_hashes => try self.onPooledHashes(data),
            .receipts => {},
        }
    }

    fn handleSnap(self: *Peer, code: snap_messages.MessageCode, data: []const u8) !void {
        const reply_code: snap_messages.MessageCode = switch (code) {
            .get_account_range => .account_range,
            .get_storage_ranges => .storage_ranges,
            .get_byte_codes => .byte_codes,
            .get_trie_nodes => .trie_nodes,
            else => return self.host.onResponse(self.host.ctx, self.id, .{ .snap = code }, data),
        };
        const response = try self.host.serveSnap(self.host.ctx, code, data);
        defer self.allocator.free(response);
        try self.sendSnap(reply_code, response);
    }

    /// Takes the runtime lock unless its holder is itself waiting on a peer
    /// reply; returns false in that case so the reader stays responsive.
    pub fn lockRuntime(self: *Peer) bool {
        while (!self.rt.runtime_mutex.tryLock()) {
            if (self.host.runtimeHeldForReply(self.host.ctx)) return false;
            if (!self.isAlive()) return false;
            native_io.sleep(100 * std.time.ns_per_us);
        }
        return true;
    }

    const ServeFn = *const fn (std.mem.Allocator, *runtime_mod.NodeRuntime, []const u8) anyerror![]u8;

    fn serve(self: *Peer, reply: eth68.MessageCode, data: []const u8, serve_fn: ServeFn) !void {
        const response = blk: {
            if (!self.lockRuntime()) break :blk try emptyReply(self.allocator, data);
            defer self.rt.runtime_mutex.unlock();
            break :blk try serve_fn(self.allocator, self.rt, data);
        };
        defer self.allocator.free(response);
        try self.sendEth(reply, response);
    }

    fn takeRequestId(self: *Peer) u64 {
        const id = self.next_request_id;
        self.next_request_id += 1;
        return id;
    }

    fn onNewBlockHashes(self: *Peer, data: []const u8) !void {
        var msg = try eth68.NewBlockHashes.decode(self.allocator, data);
        defer msg.deinit(self.allocator);
        for (msg.entries) |entry| self.host.onAnnounce(self.host.ctx, self.id, entry.hash, entry.number);
    }

    fn onNewBlock(self: *Peer, data: []const u8) !void {
        var msg = try eth68.NewBlock.decode(self.allocator, data);
        defer msg.deinit(self.allocator);
        var iter = try eth68_rlp.openMessage(msg.block);
        const header = (try iter.need()).raw(msg.block);
        const number = try chain.headNumberOfHeader(header);
        self.host.onAnnounce(self.host.ctx, self.id, chain.hashOfHeader(header), number);
    }

    // ---- transactions ----

    const max_pooled_hashes_per_message: usize = 4096;
    const max_get_pooled_txs: usize = 256;

    fn rememberTx(self: *Peer, raw: []const u8) void {
        var hash: [32]u8 = undefined;
        std.crypto.hash.sha3.Keccak256.hash(raw, &hash, .{});
        self.write_mutex.lock();
        defer self.write_mutex.unlock();
        _ = self.known_txs.insertIfNew(self.allocator, hash) catch |err| {
            log.debug(.p2p, "peer_known_tx_insert_failed error={s}", .{@errorName(err)});
        };
    }

    fn submitAll(self: *Peer, txs: []const []const u8) void {
        for (txs) |raw| {
            self.rememberTx(raw);
            self.host.submitRawTransaction(self.host.ctx, raw);
        }
    }

    fn onTransactions(self: *Peer, data: []const u8) !void {
        var msg = try eth68.Transactions.decode(self.allocator, data);
        defer msg.deinit(self.allocator);
        self.submitAll(msg.txs.items);
    }

    fn onPooled(self: *Peer, data: []const u8) !void {
        var msg = try eth68.PooledTransactions.decode(self.allocator, data);
        defer msg.deinit(self.allocator);
        self.submitAll(msg.items.items);
    }

    fn onPooledHashes(self: *Peer, data: []const u8) !void {
        var msg = try eth68.NewPooledTransactionHashes.decode(self.allocator, data);
        defer msg.deinit(self.allocator);
        var wanted = std.ArrayListUnmanaged([32]u8).empty;
        defer wanted.deinit(self.allocator);
        {
            if (!self.lockRuntime()) return;
            defer self.rt.runtime_mutex.unlock();
            const cap = @min(msg.hashes.len, max_pooled_hashes_per_message);
            for (msg.hashes[0..cap]) |hash| {
                if (wanted.items.len >= max_get_pooled_txs) break;
                if (!poolHas(self.rt, hash)) try wanted.append(self.allocator, hash);
            }
        }
        if (wanted.items.len == 0) return;
        const req = eth68.GetPooledTransactions{ .request_id = self.takeRequestId(), .hashes = wanted.items };
        const bytes = try req.encode(self.allocator);
        defer self.allocator.free(bytes);
        try self.sendEth(.get_pooled_transactions, bytes);
    }
};

pub fn poolHas(rt: *runtime_mod.NodeRuntime, hash: [32]u8) bool {
    for (rt.pool.items()) |tx| {
        if (std.mem.eql(u8, &tx.hash, &hash)) return true;
    }
    return false;
}

pub fn ethCode(code: eth68.MessageCode) u64 {
    return base_protocol_length + @backingInt(code);
}

fn hasCapability(caps: []const rlpx.p2p.Capability, name: []const u8, version: u32) bool {
    for (caps) |cap| {
        if (std.mem.eql(u8, cap.name, name) and cap.version == version) return true;
    }
    return false;
}

/// `[request_id, []]`: the empty form of every eth/68 reply.
pub fn emptyReply(allocator: std.mem.Allocator, request: []const u8) ![]u8 {
    var iter = try eth68_rlp.openMessage(request);
    const request_id = try eth68_rlp.decodeUint(u64, request, try iter.need());
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try eth68_rlp.appendUint(&out, allocator, request_id);
    try out.append(allocator, 0xc0);
    try eth68_rlp.endList(&out, allocator, 0);
    return out.toOwnedSlice(allocator);
}

/// Highest eth version both sides speak.
fn negotiateEth(remote_caps: []const rlpx.p2p.Capability) !u32 {
    if (hasCapability(remote_caps, "eth", eth69.protocol_version)) return eth69.protocol_version;
    if (hasCapability(remote_caps, "eth", eth68.protocol_version)) return eth68.protocol_version;
    return error.NoMatchingProtocol;
}

const RemoteHead = struct { status: eth68.Status, earliest: u64 = 0, latest: u64 = 0 };

/// Sends our Status and validates the remote's, both in the format of eth version `v`.
fn exchangeStatus(allocator: std.mem.Allocator, rt: *runtime_mod.NodeRuntime, conn: *rlpx.Conn, v: u32) !RemoteHead {
    const local, const head = blk: {
        rt.runtime_mutex.lock();
        defer rt.runtime_mutex.unlock();
        break :blk .{ try chain.localStatus(rt), rt.head_block_number };
    };
    const local69 = eth69.Status69{
        .network_id = local.network_id,
        .genesis_hash = local.genesis_hash,
        .fork_id = local.fork_id,
        .earliest_block = 0,
        .latest_block = head,
        .latest_block_hash = local.best_hash,
    };
    const eth68_only = v < eth69.protocol_version;
    const status_bytes = if (eth68_only) try local.encode(allocator) else try local69.encode(allocator);
    defer allocator.free(status_bytes);
    try conn.writeMsg(allocator, ethCode(.status), status_bytes);
    var remote = try readStatus(allocator, conn, v);
    {
        rt.runtime_mutex.lock();
        defer rt.runtime_mutex.unlock();
        try chain.validateStatus(rt, remote.status);
    }
    remote.status.version = v;
    return remote;
}

/// An eth/69 Status maps onto `eth68.Status` with version 68 so `chain.validateStatus` checks the rest.
/// Tolerates interleaved Ping/Pong control frames during handshake.
fn readStatus(allocator: std.mem.Allocator, conn: *rlpx.Conn, eth_version: u32) !RemoteHead {
    var attempts: usize = 0;
    while (attempts < 4) : (attempts += 1) {
        var msg = try conn.readMsg(allocator);
        defer msg.deinit(allocator);
        if (msg.code == rlpx.p2p.ping_code) {
            try conn.writeMsg(allocator, rlpx.p2p.pong_code, &rlpx.p2p.empty_list);
            continue;
        }
        if (msg.code == rlpx.p2p.pong_code) continue;
        if (msg.code == rlpx.p2p.disconnect_code) {
            const reason: u8 = if (msg.data.len >= 2) msg.data[1] else if (msg.data.len == 1) msg.data[0] else 0xff;
            log.debug(.p2p, "peer_disconnect_during_status reason={}", .{reason});
            return error.RemoteDisconnected;
        }
        if (msg.code != ethCode(.status)) return error.ExpectedStatus;
        if (eth_version < eth69.protocol_version) return .{ .status = try eth68.Status.decode(msg.data) };
        const s69 = try eth69.Status69.decode(msg.data);
        if (s69.version != eth69.protocol_version) return error.ProtocolVersionMismatch;
        return .{
            .status = .{
                .network_id = s69.network_id,
                .total_difficulty = 0,
                .best_hash = s69.latest_block_hash,
                .genesis_hash = s69.genesis_hash,
                .fork_id = s69.fork_id,
            },
            .earliest = s69.earliest_block,
            .latest = s69.latest_block,
        };
    }
    return error.ExpectedStatus;
}

fn serveHeaders(allocator: std.mem.Allocator, rt: *runtime_mod.NodeRuntime, data: []const u8) anyerror![]u8 {
    return chain.serveHeaders(allocator, rt, try eth68.GetBlockHeaders.decode(data));
}

fn serveBodies(allocator: std.mem.Allocator, rt: *runtime_mod.NodeRuntime, data: []const u8) anyerror![]u8 {
    var req = try eth68.GetBlockBodies.decode(allocator, data);
    defer req.deinit(allocator);
    return chain.serveBodies(allocator, rt, req);
}

fn serveReceipts(allocator: std.mem.Allocator, rt: *runtime_mod.NodeRuntime, data: []const u8) anyerror![]u8 {
    var req = try eth68.GetReceipts.decode(allocator, data);
    defer req.deinit(allocator);
    return chain.serveReceipts(allocator, rt, req);
}

fn servePooled(allocator: std.mem.Allocator, rt: *runtime_mod.NodeRuntime, data: []const u8) anyerror![]u8 {
    var req = try eth68.GetPooledTransactions.decode(allocator, data);
    defer req.deinit(allocator);
    return chain.servePooled(allocator, rt, req);
}
