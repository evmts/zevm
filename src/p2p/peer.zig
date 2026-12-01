//! One connected devp2p peer speaking `eth/68` over RLPx.
//!
//! `Peer.handshake` runs Hello + Status synchronously on the dialing or
//! accepting thread. After that a dedicated reader thread owns all inbound
//! traffic: it answers requests from the runtime, submits gossiped
//! transactions, and drives a small sync state machine:
//!
//! ```text
//! learn remote head --GetBlockHeaders(hash, 1)--> number N
//! N > local head    --GetBlockHeaders(local+1, k)--> headers
//! headers           --GetBlockBodies(hashes)--> bodies --> import --> repeat
//! ```
//!
//! Writes come from the reader thread and the service's announce loop, so
//! they are serialized by `write_mutex`.
const std = @import("std");
const rlpx = @import("rlpx.zig");
const eth68 = @import("eth68.zig");
const chain = @import("chain.zig");
const eth68_rlp = @import("eth68_rlp.zig");
const runtime_mod = @import("../node/runtime.zig");
const log = @import("../log.zig");

pub const client_id = "zevm/v0/zig";
pub const max_headers_per_request: u64 = 128;
const base_protocol_length: u64 = 0x10;

/// Callbacks into the owning service (kept as a narrow seam for testing).
pub const Host = struct {
    ctx: *anyopaque,
    submitRawTransaction: *const fn (ctx: *anyopaque, raw: []const u8) void,
};

pub const Peer = struct {
    allocator: std.mem.Allocator,
    rt: *runtime_mod.NodeRuntime,
    host: Host,
    conn: rlpx.Conn,
    remote_status: eth68.Status,
    write_mutex: std.Thread.Mutex = .{},
    thread: ?std.Thread = null,
    alive: std.atomic.Value(bool) = std.atomic.Value(bool).init(true),
    /// Hashes this peer already knows (sent by or announced to it). Guarded by `write_mutex`.
    known_txs: std.AutoHashMapUnmanaged([32]u8, void) = .empty,
    announced_head: u64 = 0,
    // Sync state: touched only by the reader thread.
    next_request_id: u64 = 1,
    head_request: ?u64 = null,
    range_request: ?u64 = null,
    bodies_request: ?u64 = null,
    pending_headers: ?eth68.BlockHeaders = null,
    remote_head_number: u64 = 0,

    /// Hello + eth/68 Status exchange. Takes ownership of `conn` on success.
    pub fn handshake(
        allocator: std.mem.Allocator,
        rt: *runtime_mod.NodeRuntime,
        host: Host,
        conn_in: rlpx.Conn,
        local_public_key: [64]u8,
        listen_port: u16,
    ) !*Peer {
        var conn = conn_in;
        const caps = [_]rlpx.p2p.Capability{.{ .name = "eth", .version = eth68.protocol_version }};
        var remote_hello = try conn.doHello(allocator, .{
            .client_id = client_id,
            .capabilities = &caps,
            .listen_port = listen_port,
            .node_id = local_public_key,
        });
        defer remote_hello.deinit(allocator);
        if (!std.mem.eql(u8, &remote_hello.hello.node_id, &conn.remote_public_key)) return error.NodeIdMismatch;
        if (!hasEth68(remote_hello.hello.capabilities)) return error.NoMatchingProtocol;

        const local = blk: {
            rt.runtime_mutex.lock();
            defer rt.runtime_mutex.unlock();
            break :blk try chain.localStatus(rt);
        };
        const status_bytes = try local.encode(allocator);
        defer allocator.free(status_bytes);
        try conn.writeMsg(allocator, ethCode(.status), status_bytes);
        const remote = try readStatus(allocator, &conn);
        {
            rt.runtime_mutex.lock();
            defer rt.runtime_mutex.unlock();
            try chain.validateStatus(rt, remote);
        }
        const peer = try allocator.create(Peer);
        peer.* = .{ .allocator = allocator, .rt = rt, .host = host, .conn = conn, .remote_status = remote };
        return peer;
    }

    pub fn start(self: *Peer) !void {
        self.thread = try std.Thread.spawn(.{}, readLoop, .{self});
    }

    /// Unblocks the reader, joins it, and frees the peer.
    pub fn destroy(self: *Peer) void {
        self.alive.store(false, .seq_cst);
        std.posix.shutdown(self.conn.stream.handle, .both) catch |err| {
            log.debug(.p2p, "peer_shutdown_failed error={s}", .{@errorName(err)});
        };
        if (self.thread) |thread| thread.join();
        self.conn.close();
        if (self.pending_headers) |*headers| headers.deinit(self.allocator);
        self.known_txs.deinit(self.allocator);
        self.allocator.destroy(self);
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
        try self.send(ethCode(code), data);
    }

    fn readLoop(self: *Peer) void {
        self.requestHead(self.remote_status.best_hash) catch |err| return self.fail(err);
        while (self.isAlive()) {
            var msg = self.conn.readMsg(self.allocator) catch |err| return self.fail(err);
            defer msg.deinit(self.allocator);
            self.handle(msg.code, msg.data) catch |err| return self.fail(err);
        }
    }

    fn fail(self: *Peer, err: anyerror) void {
        if (self.isAlive()) log.info(.p2p, "peer_disconnected reason={s}", .{@errorName(err)});
        self.alive.store(false, .seq_cst);
        self.rt.p2p_syncing.store(false, .seq_cst);
    }

    fn handle(self: *Peer, code: u64, data: []const u8) !void {
        switch (code) {
            rlpx.p2p.ping_code => return self.send(rlpx.p2p.pong_code, &rlpx.p2p.empty_list),
            rlpx.p2p.pong_code => return,
            rlpx.p2p.disconnect_code => return error.RemoteDisconnected,
            else => {},
        }
        if (code < base_protocol_length or code >= base_protocol_length + eth68.protocol_length) return;
        const eth_code = std.meta.intToEnum(eth68.MessageCode, code - base_protocol_length) catch return;
        try self.handleEth(eth_code, data);
    }

    fn handleEth(self: *Peer, code: eth68.MessageCode, data: []const u8) !void {
        switch (code) {
            .status => return error.UnexpectedStatus,
            .get_block_headers => try self.serve(.block_headers, data, serveHeaders),
            .get_block_bodies => try self.serve(.block_bodies, data, serveBodies),
            .get_receipts => try self.serve(.receipts, data, serveReceipts),
            .get_pooled_transactions => try self.serve(.pooled_transactions, data, servePooled),
            .block_headers => try self.onHeaders(data),
            .block_bodies => try self.onBodies(data),
            .new_block_hashes => try self.onNewBlockHashes(data),
            .new_block => try self.onNewBlock(data),
            .transactions => try self.onTransactions(data),
            .pooled_transactions => try self.onPooled(data),
            .new_pooled_transaction_hashes => try self.onPooledHashes(data),
            .receipts => {},
        }
    }

    const ServeFn = *const fn (std.mem.Allocator, *runtime_mod.NodeRuntime, []const u8) anyerror![]u8;

    fn serve(self: *Peer, reply: eth68.MessageCode, data: []const u8, serve_fn: ServeFn) !void {
        const response = blk: {
            self.rt.runtime_mutex.lock();
            defer self.rt.runtime_mutex.unlock();
            break :blk try serve_fn(self.allocator, self.rt, data);
        };
        defer self.allocator.free(response);
        try self.sendEth(reply, response);
    }

    // ---- sync ----

    fn takeRequestId(self: *Peer) u64 {
        const id = self.next_request_id;
        self.next_request_id += 1;
        return id;
    }

    fn requestHead(self: *Peer, hash: [32]u8) !void {
        if (self.range_request != null or self.bodies_request != null) return;
        const id = self.takeRequestId();
        self.head_request = id;
        const req = eth68.GetBlockHeaders{
            .request_id = id,
            .origin = .{ .hash = hash },
            .amount = 1,
            .skip = 0,
            .reverse = false,
        };
        const bytes = try req.encode(self.allocator);
        defer self.allocator.free(bytes);
        try self.sendEth(.get_block_headers, bytes);
    }

    fn localHead(self: *Peer) u64 {
        self.rt.runtime_mutex.lock();
        defer self.rt.runtime_mutex.unlock();
        return self.rt.head_block_number;
    }

    fn requestRange(self: *Peer) !void {
        const local = self.localHead();
        if (self.remote_head_number <= local) {
            self.rt.p2p_syncing.store(false, .seq_cst);
            return;
        }
        self.rt.p2p_syncing.store(true, .seq_cst);
        const advertised = std.math.cast(u32, self.remote_head_number) orelse std.math.maxInt(u32);
        _ = self.rt.p2p_highest_block.fetchMax(advertised, .seq_cst);
        const id = self.takeRequestId();
        self.range_request = id;
        const amount = @min(self.remote_head_number - local, max_headers_per_request);
        const req = eth68.GetBlockHeaders{
            .request_id = id,
            .origin = .{ .number = local + 1 },
            .amount = amount,
            .skip = 0,
            .reverse = false,
        };
        const bytes = try req.encode(self.allocator);
        defer self.allocator.free(bytes);
        try self.sendEth(.get_block_headers, bytes);
    }

    fn onHeaders(self: *Peer, data: []const u8) !void {
        var headers = try eth68.BlockHeaders.decode(self.allocator, data);
        var keep = false;
        defer if (!keep) headers.deinit(self.allocator);
        if (self.head_request != null and headers.request_id == self.head_request.?) {
            self.head_request = null;
            if (headers.items.items.len != 1) return;
            const number = try chain.headNumberOfHeader(headers.items.items[0]);
            self.remote_head_number = @max(self.remote_head_number, number);
            return self.requestRange();
        }
        if (self.range_request == null or headers.request_id != self.range_request.?) return;
        self.range_request = null;
        if (headers.items.items.len == 0) return;
        if (headers.items.items.len > max_headers_per_request) return error.TooManyHeaders;
        const hashes = try self.allocator.alloc([32]u8, headers.items.items.len);
        defer self.allocator.free(hashes);
        for (headers.items.items, hashes) |raw, *hash| hash.* = chain.hashOfHeader(raw);
        const id = self.takeRequestId();
        self.bodies_request = id;
        self.pending_headers = headers;
        keep = true;
        const req = eth68.GetBlockBodies{ .request_id = id, .hashes = hashes };
        const bytes = try req.encode(self.allocator);
        defer self.allocator.free(bytes);
        try self.sendEth(.get_block_bodies, bytes);
    }

    fn onBodies(self: *Peer, data: []const u8) !void {
        var bodies = try eth68.BlockBodies.decode(self.allocator, data);
        defer bodies.deinit(self.allocator);
        if (self.bodies_request == null or bodies.request_id != self.bodies_request.?) return;
        self.bodies_request = null;
        var headers = self.pending_headers orelse return;
        self.pending_headers = null;
        defer headers.deinit(self.allocator);
        const count = @min(headers.items.items.len, bodies.items.items.len);
        for (headers.items.items[0..count], bodies.items.items[0..count]) |header, body| {
            const block_rlp = try chain.assembleBlock(self.allocator, header, body);
            defer self.allocator.free(block_rlp);
            self.rt.runtime_mutex.lock();
            defer self.rt.runtime_mutex.unlock();
            const head = try chain.importBlock(self.allocator, self.rt, block_rlp);
            log.info(.p2p, "p2p_block_imported number={}", .{head});
        }
        try self.requestRange();
    }

    fn onNewBlockHashes(self: *Peer, data: []const u8) !void {
        var msg = try eth68.NewBlockHashes.decode(self.allocator, data);
        defer msg.deinit(self.allocator);
        for (msg.entries) |entry| {
            if (entry.number > self.remote_head_number) self.remote_head_number = entry.number;
        }
        if (self.range_request == null and self.bodies_request == null and self.head_request == null) {
            try self.requestRange();
        }
    }

    fn onNewBlock(self: *Peer, data: []const u8) !void {
        var msg = try eth68.NewBlock.decode(self.allocator, data);
        defer msg.deinit(self.allocator);
        var iter = try eth68_rlp.openMessage(msg.block);
        const header = (try iter.need()).raw(msg.block);
        try self.requestHead(chain.hashOfHeader(header));
    }

    // ---- transactions ----

    const max_known_txs: usize = 10_000;
    const max_pooled_hashes_per_message: usize = 4096;
    const max_get_pooled_txs: usize = 256;

    fn rememberTx(self: *Peer, raw: []const u8) void {
        var hash: [32]u8 = undefined;
        std.crypto.hash.sha3.Keccak256.hash(raw, &hash, .{});
        self.write_mutex.lock();
        defer self.write_mutex.unlock();
        if (self.known_txs.count() >= max_known_txs) {
            self.known_txs.clearRetainingCapacity();
        }
        self.known_txs.put(self.allocator, hash, {}) catch |err| {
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
            self.rt.runtime_mutex.lock();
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
    return base_protocol_length + @intFromEnum(code);
}

fn hasEth68(caps: []const rlpx.p2p.Capability) bool {
    for (caps) |cap| {
        if (std.mem.eql(u8, cap.name, "eth") and cap.version == eth68.protocol_version) return true;
    }
    return false;
}

fn readStatus(allocator: std.mem.Allocator, conn: *rlpx.Conn) !eth68.Status {
    var msg = try conn.readMsg(allocator);
    defer msg.deinit(allocator);
    if (msg.code == rlpx.p2p.disconnect_code) return error.RemoteDisconnected;
    if (msg.code != ethCode(.status)) return error.ExpectedStatus;
    return eth68.Status.decode(msg.data);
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
