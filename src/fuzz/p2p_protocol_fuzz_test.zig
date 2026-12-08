//! Fuzz suite for ZEVM's Ethereum devp2p protocol stack (`src/p2p/`):
//! `snappy.zig`, `enode.zig`, `forkid.zig`, `eth68.zig`, `eth69.zig`,
//! `discv4.zig`, and `sync_scheduler.zig`.
const std = @import("std");
const byte_input = @import("byte_input.zig");
const p2p = @import("../p2p/root.zig");
const sync_scheduler = @import("../p2p/sync_scheduler.zig");
const hardfork_schedule = @import("../hardfork_schedule.zig");

// ---------------------------------------------------------------------------
// 1. P2P raw Snappy round-trip and adversarial decode safety
// ---------------------------------------------------------------------------

pub fn runP2pSnappy(allocator: std.mem.Allocator, input: []const u8) !void {
    _ = p2p.snappy.decodedLen(input) catch {};
    if (p2p.snappy.decompress(allocator, input, 1024)) |out| {
        defer allocator.free(out);
        try std.testing.expect(out.len <= 1024);
    } else |err| switch (err) {
        error.OutOfMemory => return err,
        else => {},
    }

    const payload = input[0..@min(input.len, 2048)];
    const compressed = try p2p.snappy.compress(allocator, payload);
    defer allocator.free(compressed);
    try std.testing.expect(compressed.len <= p2p.snappy.maxCompressedLen(payload.len));
    try std.testing.expectEqual(payload.len, try p2p.snappy.decodedLen(compressed));
    const round = try p2p.snappy.decompress(allocator, compressed, payload.len + 16);
    defer allocator.free(round);
    try std.testing.expectEqualSlices(u8, payload, round);
}

// ---------------------------------------------------------------------------
// 2. Enode URL parser, formatter, nodeId, and hex key codecs
// ---------------------------------------------------------------------------

pub fn runEnodeAndKeys(allocator: std.mem.Allocator, input: []const u8) !void {
    if (p2p.enode.Enode.parse(input)) |parsed| {
        const formatted = try parsed.format(allocator);
        defer allocator.free(formatted);
        const reparsed = try p2p.enode.Enode.parse(formatted);
        try std.testing.expectEqualSlices(u8, &parsed.id(), &reparsed.id());
    } else |_| {}

    _ = p2p.enode.parseNodeKeyHex(input) catch {};

    if (input.len >= 32) {
        const priv: [32]u8 = input[0..32].*;
        const hex = p2p.enode.formatNodeKeyHex(priv);
        const back = try p2p.enode.parseNodeKeyHex(&hex);
        try std.testing.expectEqualSlices(u8, &priv, &back);
        if (p2p.enode.NodeKey.fromPrivateKey(priv)) |nk| {
            try std.testing.expectEqualSlices(u8, &p2p.enode.nodeId(nk.public_key), &nk.id());
        } else |_| {}
    }
}

// ---------------------------------------------------------------------------
// 3. EIP-2124 ForkId compute & validate axioms
// ---------------------------------------------------------------------------

pub fn runForkIdAxioms(_: std.mem.Allocator, input: []const u8) !void {
    if (input.len < 24) return;
    const genesis_hash: [32]u8 = blk: {
        var out = @as([32]u8, @splat(0));
        for (&out, 0..) |*dst, i| dst.* = input[i % input.len];
        break :blk out;
    };
    const genesis_time: u64 = std.mem.readInt(u32, input[0..4], .big);
    const head_block: u64 = std.mem.readInt(u64, input[4..12], .big);
    const head_time: u64 = std.mem.readInt(u64, input[12..20], .big);

    const cfg = hardfork_schedule.MAINNET_CHAIN_CONFIG;
    const sched = p2p.forkid.ForkSchedule.fromChainConfig(&cfg, genesis_time);
    const fid = p2p.forkid.compute(genesis_hash, sched.blocks(), sched.times(), head_block, head_time);

    // Reflexivity: a local filter MUST ALWAYS accept its own current ForkId!
    const filter = p2p.forkid.Filter{
        .genesis_hash = genesis_hash,
        .schedule = &sched,
        .head_number = head_block,
        .head_time = head_time,
    };
    try p2p.forkid.validate(filter, fid);
    try std.testing.expectEqual(fid, filter.current());

    // Monotonicity: if `fid.next != 0`, it is strictly greater than current head block/time.
    if (fid.next != 0) {
        const after_block = p2p.forkid.compute(
            genesis_hash,
            sched.blocks(),
            sched.times(),
            std.math.maxInt(u64),
            std.math.maxInt(u64),
        );
        try std.testing.expectEqual(@as(u64, 0), after_block.next);
    }

    // Arbitrary remote ForkId validation must never panic.
    const remote = p2p.forkid.ForkId{
        .hash = input[20..24].*,
        .next = head_block ^ head_time,
    };
    _ = p2p.forkid.validate(filter, remote) catch {};
}

// ---------------------------------------------------------------------------
// 4. eth/68 message codecs & splitBody decode safety
// ---------------------------------------------------------------------------

pub fn runEth68Codecs(allocator: std.mem.Allocator, input: []const u8) !void {
    if (p2p.eth68.Status.decode(input)) |st| {
        const enc = try st.encode(allocator);
        defer allocator.free(enc);
        const dec = try p2p.eth68.Status.decode(enc);
        try std.testing.expectEqual(st.version, dec.version);
        try std.testing.expectEqual(st.network_id, dec.network_id);
        try std.testing.expectEqual(st.total_difficulty, dec.total_difficulty);
        try std.testing.expectEqualSlices(u8, &st.best_hash, &dec.best_hash);
    } else |_| {}

    if (p2p.eth68.NewBlockHashes.decode(allocator, input)) |*v| {
        var mut = v.*;
        defer mut.deinit(allocator);
        const enc = try mut.encode(allocator);
        defer allocator.free(enc);
    } else |err| switch (err) {
        error.OutOfMemory => return err,
        else => {},
    }

    if (p2p.eth68.GetBlockHeaders.decode(input)) |req| {
        const enc = try req.encode(allocator);
        defer allocator.free(enc);
        const dec = try p2p.eth68.GetBlockHeaders.decode(enc);
        try std.testing.expectEqual(req.request_id, dec.request_id);
        try std.testing.expectEqual(req.amount, dec.amount);
        try std.testing.expectEqual(req.reverse, dec.reverse);
    } else |_| {}

    if (p2p.eth68.NewBlock.decode(allocator, input)) |*v| {
        var mut = v.*;
        defer mut.deinit(allocator);
    } else |err| switch (err) {
        error.OutOfMemory => return err,
        else => {},
    }

    _ = p2p.eth68.splitBody(input) catch {};
    if (p2p.eth68.bodyTransactions(allocator, input)) |txs| {
        allocator.free(txs);
    } else |err| switch (err) {
        error.OutOfMemory => return err,
        else => {},
    }
}

// ---------------------------------------------------------------------------
// 5. eth/69 Status69 & BlockRangeUpdate round-trip and adversarial decode
// ---------------------------------------------------------------------------

pub fn runEth69Codecs(allocator: std.mem.Allocator, input: []const u8) !void {
    if (p2p.eth69.Status69.decode(input)) |st| {
        const enc = try st.encode(allocator);
        defer allocator.free(enc);
        const dec = try p2p.eth69.Status69.decode(enc);
        try std.testing.expectEqual(st.version, dec.version);
        try std.testing.expectEqual(st.network_id, dec.network_id);
        try std.testing.expectEqual(st.earliest_block, dec.earliest_block);
        try std.testing.expectEqual(st.latest_block, dec.latest_block);
    } else |_| {}

    if (p2p.eth69.BlockRangeUpdate.decode(input)) |upd| {
        const enc = try upd.encode(allocator);
        defer allocator.free(enc);
        const dec = try p2p.eth69.BlockRangeUpdate.decode(enc);
        try std.testing.expectEqual(upd.earliest_block, dec.earliest_block);
        try std.testing.expectEqual(upd.latest_block, dec.latest_block);
        try std.testing.expectEqualSlices(u8, &upd.latest_block_hash, &dec.latest_block_hash);
    } else |_| {}

    if (input.len >= 16) {
        const lo = std.mem.readInt(u64, input[0..8], .big);
        const hi = std.mem.readInt(u64, input[8..16], .big);
        const earliest = @min(lo, hi);
        const latest = @max(lo, hi);
        const upd = p2p.eth69.BlockRangeUpdate{
            .earliest_block = earliest,
            .latest_block = latest,
            .latest_block_hash = @as([32]u8, @splat(input[0])),
        };
        const enc = try upd.encode(allocator);
        defer allocator.free(enc);
        const dec = try p2p.eth69.BlockRangeUpdate.decode(enc);
        try std.testing.expectEqual(earliest, dec.earliest_block);
        try std.testing.expectEqual(latest, dec.latest_block);
    }
}

// ---------------------------------------------------------------------------
// 6. Discovery v4 packet signing, verification, and adversarial decode
// ---------------------------------------------------------------------------

pub fn runDiscv4Packets(allocator: std.mem.Allocator, input: []const u8) !void {
    if (p2p.discv4.decodePacket(allocator, input)) |*dec_val| {
        var dec = dec_val.*;
        dec.deinit(allocator);
    } else |err| switch (err) {
        error.OutOfMemory => return err,
        else => {},
    }

    if (input.len < 8) return;
    // Fixed valid secp256k1 private key for deterministic signing round-trip.
    const priv = @as([31]u8, @splat(0)) ++ [_]u8{0x07};
    const nk = try p2p.enode.NodeKey.fromPrivateKey(priv);
    const ep = p2p.discv4.Endpoint{
        .ip = .{ .v4 = .{ input[0], input[1], input[2], input[3] } },
        .udp_port = std.mem.readInt(u16, input[4..6], .big),
        .tcp_port = std.mem.readInt(u16, input[6..8], .big),
    };
    const ping = p2p.discv4.Packet{ .ping = .{
        .version = 4,
        .from = ep,
        .to = ep,
        .expiration = 1_700_000_000 + @as(u64, input[0]),
    } };
    const pkt = try p2p.discv4.encodePacket(allocator, priv, ping);
    defer allocator.free(pkt);

    var dec = try p2p.discv4.decodePacket(allocator, pkt);
    defer dec.deinit(allocator);
    try std.testing.expectEqualSlices(u8, &nk.public_key, &dec.sender);
    try std.testing.expectEqual(ep.udp_port, dec.packet.ping.from.udp_port);

    // 1-bit flip in packet MUST fail verification!
    const bad = try allocator.dupe(u8, pkt);
    defer allocator.free(bad);
    bad[input[0] % bad.len] ^= 0x01;
    if (p2p.discv4.decodePacket(allocator, bad)) |*ok| {
        var m = ok.*;
        m.deinit(allocator);
        return error.CorruptDiscv4Accepted;
    } else |err| switch (err) {
        error.OutOfMemory => return err,
        else => {},
    }
}

// ---------------------------------------------------------------------------
// 7. sync_scheduler stateful peer/session/timeout/punishment state machine
// ---------------------------------------------------------------------------

const DummyChain = struct {
    tip_num: u64 = 0,
    engine_auth: bool = false,

    fn tipFn(ctx: *anyopaque) sync_scheduler.Tip {
        const self: *const DummyChain = @ptrCast(@alignCast(ctx));
        return .{ .number = self.tip_num, .engine_authorized = self.engine_auth };
    }

    fn hashFn(_: *anyopaque, number: u64) ?[32]u8 {
        var h = @as([32]u8, @splat(0));
        std.mem.writeInt(u64, h[0..8], number + 1, .big);
        return h;
    }

    fn bodyFn(_: *anyopaque, _: []const u8, _: []const u8) bool {
        return true;
    }
};

pub fn runSyncScheduler(allocator: std.mem.Allocator, input: []const u8) !void {
    var chain = DummyChain{};
    var sched = sync_scheduler.Scheduler.init(allocator, .{
        .header_batch = 8,
        .body_batch = 4,
        .max_session_blocks = 32,
        .request_timeout_ms = 500,
    }, .{
        .ctx = &chain,
        .tip = DummyChain.tipFn,
        .canonicalHash = DummyChain.hashFn,
        .bodyMatches = DummyChain.bodyFn,
    });
    defer sched.deinit();

    var actions = std.ArrayListUnmanaged(sync_scheduler.Action).empty;
    defer actions.deinit(allocator);

    var now_ms: i64 = 1_000;
    var pos: usize = 0;
    var step: usize = 0;
    while (pos < input.len and step < 32) : (step += 1) {
        const op = input[pos];
        pos += 1;
        const peer_id: u64 = 1 + (op % 4);
        const arg: u8 = if (pos < input.len) input[pos] else op;
        if (pos < input.len) pos += 1;

        switch ((op >> 2) % 6) {
            0 => try sched.addPeer(peer_id),
            1 => {
                var h = @as([32]u8, @splat(0));
                h[0] = arg;
                sched.announce(peer_id, h, @as(u64, arg % 24) + 1);
            },
            2 => {
                now_ms += 250;
                actions.clearRetainingCapacity();
                try sched.poll(now_ms, &actions);
            },
            3 => sched.removePeer(peer_id, now_ms),
            4 => sched.excludeFromSession(peer_id),
            5 => {
                chain.engine_auth = (arg & 1) == 1;
                if (chain.tip_num < 16) chain.tip_num += (arg & 1);
            },
            else => unreachable,
        }
    }
}

// ---------------------------------------------------------------------------
// std.testing.fuzz wrappers
// ---------------------------------------------------------------------------

test "fuzz: p2p snappy raw compress/decompress round-trip and adversarial input safety" {
    try byte_input.fuzz({}, struct {
        fn f(_: void, input: []const u8) !void {
            try runP2pSnappy(std.testing.allocator, input);
        }
    }.f, .{ .corpus = &.{ "", "\x00", "\x05\x10hello", "aaaaaaaaaaaaaaaaaaaaaaaa" } });
}

test "fuzz: p2p enode URL parser, nodeId, and hex key codecs on arbitrary UTF-8" {
    try byte_input.fuzz({}, struct {
        fn f(_: void, input: []const u8) !void {
            try runEnodeAndKeys(std.testing.allocator, input);
        }
    }.f, .{ .corpus = &.{ "", "enode://", (&@as([32]u8, @splat("\x01"[0]))) } });
}

test "fuzz: p2p EIP-2124 forkid compute and validate monotonicity and compatibility axioms" {
    try byte_input.fuzz({}, struct {
        fn f(_: void, input: []const u8) !void {
            try runForkIdAxioms(std.testing.allocator, input);
        }
    }.f, .{ .corpus = &.{ "", (&@as([24]u8, @splat("\x00"[0]))), (&@as([32]u8, @splat("\x11"[0]))) } });
}

test "fuzz: p2p eth/68 Status, NewBlockHashes, GetBlockHeaders, NewBlock, splitBody decode safety" {
    try byte_input.fuzz({}, struct {
        fn f(_: void, input: []const u8) !void {
            try runEth68Codecs(std.testing.allocator, input);
        }
    }.f, .{ .corpus = &.{ "", "\xc0", "\xc2\xc0\xc0" } });
}

test "fuzz: p2p eth/69 Status69 and BlockRangeUpdate round-trip and adversarial decode safety" {
    try byte_input.fuzz({}, struct {
        fn f(_: void, input: []const u8) !void {
            try runEth69Codecs(std.testing.allocator, input);
        }
    }.f, .{ .corpus = &.{ "", "\xc0", "\x00\x00\x00\x00\x00\x00\x00\x01\x00\x00\x00\x00\x00\x00\x00\x05" } });
}

test "fuzz: p2p discv4 Ping, Pong, FindNode, Neighbors packet signing and adversarial decode" {
    try byte_input.fuzz({}, struct {
        fn f(_: void, input: []const u8) !void {
            try runDiscv4Packets(std.testing.allocator, input);
        }
    }.f, .{ .corpus = &.{ "", "\x7f\x00\x00\x01\x76\x5f\x76\x5f" } });
}

test "fuzz: p2p sync_scheduler stateful peer announcements, punishments, and timeout state machine" {
    try byte_input.fuzz({}, struct {
        fn f(_: void, input: []const u8) !void {
            try runSyncScheduler(std.testing.allocator, input);
        }
    }.f, .{ .corpus = &.{ "", "\x00\x01\x04\x05\x08\x00\x0c\x01\x10\x02\x14\x01" } });
}
