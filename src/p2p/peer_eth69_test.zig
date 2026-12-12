//! Live eth/69 negotiation tests for `Peer`: real TCP + RLPx on loopback.
//! One test pairs two eth/69 `Peer`s; the other pairs a `Peer` with a scripted
//! eth/68-only remote to prove the fallback.
const std = @import("std");
const entropy = @import("entropy.zig");
const native_net = @import("../platform/native/net.zig");
const native_io = @import("../platform/native/io.zig");
const rlpx = @import("rlpx.zig");
const eth68 = @import("eth68.zig");
const eth69 = @import("eth69.zig");
const enode = @import("enode.zig");
const chain = @import("chain.zig");
const peer_mod = @import("peer.zig");
const snap_messages = @import("snap_messages.zig");
const runtime_mod = @import("../node/runtime.zig");

const t = std.testing;
const node_config = runtime_mod.NodeConfig{ .base_fee = 875_000_000 };
const timeout_ms: u32 = 10_000;

/// Records what the peer's reader thread forwards to its host.
const Recorder = struct {
    mutex: native_io.Mutex = .{},
    announces: u32 = 0,
    hash: [32]u8 = @as([32]u8, @splat(0)),
    number: ?u64 = null,
    snap_replies: u32 = 0,
    snap_code: ?snap_messages.MessageCode = null,

    fn host(self: *Recorder) peer_mod.Host {
        return .{
            .ctx = self,
            .submitRawTransaction = submit,
            .onAnnounce = onAnnounce,
            .onResponse = onResponse,
            .serveSnap = serveSnap,
            .runtimeHeldForReply = notHeld,
        };
    }

    fn submit(_: *anyopaque, _: []const u8) void {}

    fn onAnnounce(ctx: *anyopaque, _: u64, hash: [32]u8, number: ?u64) void {
        const self: *Recorder = @ptrCast(@alignCast(ctx));
        self.mutex.lock();
        defer self.mutex.unlock();
        self.announces += 1;
        self.hash = hash;
        self.number = number;
    }

    fn onResponse(ctx: *anyopaque, _: u64, kind: peer_mod.Response, _: []const u8) void {
        const self: *Recorder = @ptrCast(@alignCast(ctx));
        self.mutex.lock();
        defer self.mutex.unlock();
        switch (kind) {
            .snap => |code| {
                self.snap_replies += 1;
                self.snap_code = code;
            },
            else => {},
        }
    }

    fn serveSnap(_: *anyopaque, _: snap_messages.MessageCode, _: []const u8) anyerror![]u8 {
        return error.SnapNotServed;
    }

    fn notHeld(_: *anyopaque) bool {
        return false;
    }

    fn waitAnnounces(self: *Recorder, want: u32) !void {
        var waited_ms: u64 = 0;
        while (waited_ms < timeout_ms) : (waited_ms += 2) {
            {
                self.mutex.lock();
                defer self.mutex.unlock();
                if (self.announces >= want) return;
            }
            native_io.sleep(2 * std.time.ns_per_ms);
        }
        return error.Timeout;
    }

    fn waitSnapReplies(self: *Recorder, want: u32) !void {
        var waited_ms: u64 = 0;
        while (waited_ms < timeout_ms) : (waited_ms += 2) {
            {
                self.mutex.lock();
                defer self.mutex.unlock();
                if (self.snap_replies >= want) return;
            }
            native_io.sleep(2 * std.time.ns_per_ms);
        }
        return error.Timeout;
    }
};

fn localKey(key: enode.NodeKey) rlpx.LocalKey {
    return .{ .private_key = key.private_key, .public_key = key.public_key };
}

fn listen() !native_net.Server {
    return native_net.Address.initIp4(.{ 127, 0, 0, 1 }, 0).listen(.{ .reuse_address = true });
}

fn acceptConn(server: *native_net.Server, key: enode.NodeKey) !rlpx.Conn {
    const accepted = try server.accept();
    errdefer accepted.stream.close();
    try rlpx.setTimeouts(accepted.stream, timeout_ms);
    var generator = try entropy.init();
    defer entropy.clear(&generator);
    return rlpx.Conn.accept(t.allocator, generator.random(), accepted.stream, localKey(key));
}

fn dialConn(server: *native_net.Server, key: enode.NodeKey, remote: enode.NodeKey) !rlpx.Conn {
    const address = server.listen_address;
    var generator = try entropy.init();
    defer entropy.clear(&generator);
    const conn = try rlpx.Conn.dial(t.allocator, generator.random(), address, localKey(key), remote.public_key);
    try rlpx.setTimeouts(conn.stream, timeout_ms);
    return conn;
}

/// Accepting side running the real `Peer.handshake`.
const PeerAcceptor = struct {
    server: *native_net.Server,
    rt: *runtime_mod.NodeRuntime,
    key: enode.NodeKey,
    host: peer_mod.Host,
    peer: ?*peer_mod.Peer = null,
    failure: ?anyerror = null,

    fn run(self: *PeerAcceptor) void {
        self.peer = self.accept() catch |err| {
            self.failure = err;
            return;
        };
    }

    fn accept(self: *PeerAcceptor) !*peer_mod.Peer {
        var conn = try acceptConn(self.server, self.key);
        errdefer conn.close();
        return peer_mod.Peer.handshake(t.allocator, self.rt, self.host, conn, .{
            .local_public_key = self.key.public_key,
            .listen_port = 0,
            .id = 1,
        });
    }
};

/// Accepting side scripted as a legacy client: eth/68 + snap/1 only.
const LegacyRemote = struct {
    server: *native_net.Server,
    rt: *runtime_mod.NodeRuntime,
    key: enode.NodeKey,
    offered_eth68: bool = false,
    offered_eth69: bool = false,
    status_version: u32 = 0,
    failure: ?anyerror = null,

    fn run(self: *LegacyRemote) void {
        self.script() catch |err| {
            self.failure = err;
        };
    }

    fn script(self: *LegacyRemote) !void {
        var conn = try acceptConn(self.server, self.key);
        defer conn.close();
        const caps = [_]rlpx.p2p.Capability{
            .{ .name = "eth", .version = eth68.protocol_version },
            .{ .name = "snap", .version = snap_messages.protocol_version },
        };
        var hello = try conn.doHello(t.allocator, .{
            .client_id = "legacy/eth68",
            .capabilities = &caps,
            .node_id = self.key.public_key,
        });
        defer hello.deinit(t.allocator);
        for (hello.hello.capabilities) |cap| {
            if (!std.mem.eql(u8, cap.name, "eth")) continue;
            if (cap.version == eth68.protocol_version) self.offered_eth68 = true;
            if (cap.version == eth69.protocol_version) self.offered_eth69 = true;
        }
        const local = blk: {
            self.rt.runtime_mutex.lock();
            defer self.rt.runtime_mutex.unlock();
            break :blk try chain.localStatus(self.rt);
        };
        const status_bytes = try local.encode(t.allocator);
        defer t.allocator.free(status_bytes);
        try conn.writeMsg(t.allocator, peer_mod.ethCode(.status), status_bytes);
        var msg = try conn.readMsg(t.allocator);
        defer msg.deinit(t.allocator);
        if (msg.code != peer_mod.ethCode(.status)) return error.ExpectedStatus;
        self.status_version = (try eth68.Status.decode(msg.data)).version;
        // snap/1 sits right after eth/68's 17 codes: AccountRange is 0x10 + 17 + 1.
        const account_range = 0x10 + eth68.protocol_length + @backingInt(snap_messages.MessageCode.account_range);
        try conn.writeMsg(t.allocator, account_range, &rlpx.p2p.empty_list);
        // Hold the socket open until the test side closes it.
        var closing = conn.readMsg(t.allocator) catch return;
        closing.deinit(t.allocator);
    }
};

fn genesisHash(rt: *runtime_mod.NodeRuntime) ![32]u8 {
    rt.runtime_mutex.lock();
    defer rt.runtime_mutex.unlock();
    return rt.blockchain.getCanonicalHash(0) orelse error.MissingGenesisBlock;
}

test "p2p eth/69: loopback handshake negotiates eth/69 + snap/1 and delivers BlockRangeUpdate" {
    var node_a = try runtime_mod.NodeRuntime.init(t.allocator, node_config);
    defer node_a.deinit();
    var node_b = try runtime_mod.NodeRuntime.init(t.allocator, node_config);
    defer node_b.deinit();
    const key_a = try entropy.generateNodeKey();
    const key_b = try entropy.generateNodeKey();
    var server = try listen();
    defer server.deinit();
    var rec_a = Recorder{};
    var rec_b = Recorder{};

    var acceptor = PeerAcceptor{ .server = &server, .rt = &node_a, .key = key_a, .host = rec_a.host() };
    const thread = try std.Thread.spawn(.{}, PeerAcceptor.run, .{&acceptor});
    var conn = dialConn(&server, key_b, key_a) catch |err| {
        thread.join();
        if (acceptor.peer) |peer| peer.destroy();
        return err;
    };
    const dialed = peer_mod.Peer.handshake(t.allocator, &node_b, rec_b.host(), conn, .{
        .local_public_key = key_b.public_key,
        .listen_port = 0,
        .id = 2,
    });
    thread.join();
    defer if (acceptor.peer) |peer| peer.destroy();
    const peer_b = dialed catch |err| {
        conn.close();
        return err;
    };
    defer peer_b.destroy();
    try t.expectEqual(@as(?anyerror, null), acceptor.failure);
    const peer_a = acceptor.peer.?;

    const genesis = try genesisHash(&node_a);
    for ([_]*peer_mod.Peer{ peer_a, peer_b }) |peer| {
        try t.expectEqual(@as(u32, 69), peer.eth_version);
        try t.expect(peer.snap);
        try t.expectEqual(@as(u64, 0x10 + 18), peer.snap_offset);
        try t.expectEqual(@as(u32, 69), peer.remote_status.version);
        try t.expectEqual(@as(u256, 0), peer.remote_status.total_difficulty);
        try t.expectEqual(genesis, peer.remote_status.best_hash);
        try t.expectEqual(@as(u64, 0), peer.remote_earliest_block);
        try t.expectEqual(@as(u64, 0), peer.remote_latest_block);
    }

    try peer_b.start();
    const head_hash = @as([32]u8, @splat(0xab));
    try peer_a.sendBlockRangeUpdate(3, 42, head_hash);
    try rec_b.waitAnnounces(1);
    // snap/1 AccountRange travels at 0x10 + 18 + 1; the reader is single-threaded,
    // so once it arrives the BlockRangeUpdate before it is fully applied.
    try peer_a.sendSnap(.account_range, &rlpx.p2p.empty_list);
    try rec_b.waitSnapReplies(1);
    try t.expectEqual(snap_messages.MessageCode.account_range, rec_b.snap_code.?);
    try t.expectEqual(@as(u64, 3), peer_b.remote_earliest_block);
    try t.expectEqual(@as(u64, 42), peer_b.remote_latest_block);
    try t.expectEqual(head_hash, peer_b.remote_status.best_hash);
    try t.expectEqual(head_hash, rec_b.hash);
    try t.expectEqual(@as(?u64, 42), rec_b.number);

    // The same head again moves nothing; a NewBlockHashes send becomes a BlockRangeUpdate.
    try peer_a.sendBlockRangeUpdate(3, 42, head_hash);
    const entries = [_]eth68.BlockHashNumber{.{ .hash = @as([32]u8, @splat(0xcd)), .number = 43 }};
    const hashes = try (eth68.NewBlockHashes{ .entries = &entries }).encode(t.allocator);
    defer t.allocator.free(hashes);
    try peer_a.sendEth(.new_block_hashes, hashes);
    try rec_b.waitAnnounces(2);
    try peer_a.sendSnap(.account_range, &rlpx.p2p.empty_list);
    try rec_b.waitSnapReplies(2);
    try t.expectEqual(@as(u32, 2), rec_b.announces);
    try t.expectEqual(@as(?u64, 43), rec_b.number);
    try t.expectEqual(@as(u64, 43), peer_b.remote_latest_block);
    try t.expect(peer_b.isAlive());
}

test "p2p eth/69: an eth/68-only remote falls back to eth/68 with the eth/68 snap offset" {
    var node_a = try runtime_mod.NodeRuntime.init(t.allocator, node_config);
    defer node_a.deinit();
    var node_b = try runtime_mod.NodeRuntime.init(t.allocator, node_config);
    defer node_b.deinit();
    const key_a = try entropy.generateNodeKey();
    const key_b = try entropy.generateNodeKey();
    var server = try listen();
    defer server.deinit();
    var rec_b = Recorder{};

    var remote = LegacyRemote{ .server = &server, .rt = &node_a, .key = key_a };
    const thread = try std.Thread.spawn(.{}, LegacyRemote.run, .{&remote});
    var joined = false;
    defer if (!joined) thread.join();
    var conn = try dialConn(&server, key_b, key_a);
    const peer_b = peer_mod.Peer.handshake(t.allocator, &node_b, rec_b.host(), conn, .{
        .local_public_key = key_b.public_key,
        .listen_port = 0,
        .id = 2,
    }) catch |err| {
        conn.close();
        return err;
    };
    {
        defer peer_b.destroy();
        try t.expectEqual(@as(u32, 68), peer_b.eth_version);
        try t.expect(peer_b.snap);
        try t.expectEqual(@as(u64, 0x10 + 17), peer_b.snap_offset);
        try t.expectEqual(@as(u32, 68), peer_b.remote_status.version);
        try t.expectEqual(try genesisHash(&node_a), peer_b.remote_status.best_hash);
        // BlockRangeUpdate does not exist on eth/68: nothing is written.
        try peer_b.sendBlockRangeUpdate(0, 7, @as([32]u8, @splat(0x11)));
        try peer_b.start();
        try rec_b.waitSnapReplies(1);
        try t.expectEqual(snap_messages.MessageCode.account_range, rec_b.snap_code.?);
        try t.expectEqual(@as(u32, 0), rec_b.announces);
        try t.expect(peer_b.isAlive());
    }
    thread.join();
    joined = true;
    try t.expectEqual(@as(?anyerror, null), remote.failure);
    try t.expect(remote.offered_eth68 and remote.offered_eth69);
    try t.expectEqual(@as(u32, 68), remote.status_version);
}

test "p2p eth/69: a remote without eth/68 or eth/69 fails the handshake" {
    var node_b = try runtime_mod.NodeRuntime.init(t.allocator, node_config);
    defer node_b.deinit();
    const key_a = try entropy.generateNodeKey();
    const key_b = try entropy.generateNodeKey();
    var server = try listen();
    defer server.deinit();
    var rec_b = Recorder{};

    const Old = struct {
        server: *native_net.Server,
        key: enode.NodeKey,
        failure: ?anyerror = null,

        fn run(self: *@This()) void {
            var conn = acceptConn(self.server, self.key) catch |err| {
                self.failure = err;
                return;
            };
            defer conn.close();
            const caps = [_]rlpx.p2p.Capability{.{ .name = "eth", .version = 67 }};
            var hello = conn.doHello(t.allocator, .{
                .client_id = "old/eth67",
                .capabilities = &caps,
                .node_id = self.key.public_key,
            }) catch |err| {
                self.failure = err;
                return;
            };
            hello.deinit(t.allocator);
        }
    };
    var old = Old{ .server = &server, .key = key_a };
    const thread = try std.Thread.spawn(.{}, Old.run, .{&old});
    defer thread.join();
    var conn = try dialConn(&server, key_b, key_a);
    defer conn.close();
    try t.expectError(error.NoMatchingProtocol, peer_mod.Peer.handshake(t.allocator, &node_b, rec_b.host(), conn, .{
        .local_public_key = key_b.public_key,
        .listen_port = 0,
        .id = 2,
    }));
}

test "p2p peer: empty reply echoes the request id" {
    const body_request = eth68.GetBlockBodies{ .request_id = 0x1234, .hashes = &.{@as([32]u8, @splat(7))} };
    const request = try body_request.encode(t.allocator);
    defer t.allocator.free(request);
    const reply = try peer_mod.emptyReply(t.allocator, request);
    defer t.allocator.free(reply);
    var decoded = try eth68.BlockBodies.decode(t.allocator, reply);
    defer decoded.deinit(t.allocator);
    try t.expectEqual(@as(u64, 0x1234), decoded.request_id);
    try t.expectEqual(@as(usize, 0), decoded.items.items.len);
}
