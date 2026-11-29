//! Deterministic simulated-network tests for the download scheduler: several
//! peers with different behaviours, jittered (out-of-order) delivery, a
//! simulated clock, and a local chain store that only accepts a block whose
//! parent it already has.
const std = @import("std");
const sync_scheduler = @import("sync_scheduler.zig");
const sync_header = @import("sync_header.zig");
const sync_peers = @import("sync_peers.zig");

const t = std.testing;

/// A remote chain: `headers[n]` is block n. The body of a block is its hash.
const Model = struct {
    headers: std.ArrayListUnmanaged([]u8) = .empty,
    hashes: std.ArrayListUnmanaged([32]u8) = .empty,

    fn deinit(self: *Model) void {
        for (self.headers.items) |raw| t.allocator.free(raw);
        self.headers.deinit(t.allocator);
        self.hashes.deinit(t.allocator);
    }

    /// Shares blocks `[0, fork_at]` with `parent`, then grows to `len` blocks with `salt`.
    fn build(parent: ?*const Model, fork_at: u64, len: u64, salt: u64) !Model {
        var model = Model{};
        errdefer model.deinit();
        var number: u64 = 0;
        while (number < len) : (number += 1) {
            const shared = parent != null and number <= fork_at;
            const parent_hash = if (number == 0) [_]u8{0} ** 32 else model.hashes.items[number - 1];
            const raw = if (shared)
                try t.allocator.dupe(u8, parent.?.headers.items[number])
            else
                try sync_header.fakeHeader(t.allocator, parent_hash, number, salt);
            errdefer t.allocator.free(raw);
            try model.headers.append(t.allocator, raw);
            try model.hashes.append(t.allocator, (try sync_header.parse(raw)).hash);
        }
        return model;
    }

    fn head(self: *const Model) u64 {
        return self.headers.items.len - 1;
    }

    fn numberOf(self: *const Model, hash: [32]u8) ?u64 {
        for (self.hashes.items, 0..) |candidate, number| {
            if (std.mem.eql(u8, &candidate, &hash)) return number;
        }
        return null;
    }
};

/// The local node: imports a block only when its parent is known.
const Local = struct {
    known: std.AutoHashMapUnmanaged([32]u8, sync_header.Info) = .empty,
    canonical: std.ArrayListUnmanaged([32]u8) = .empty,
    imported: std.ArrayListUnmanaged(u64) = .empty,
    reject_number: ?u64 = null,

    fn deinit(self: *Local) void {
        self.known.deinit(t.allocator);
        self.canonical.deinit(t.allocator);
        self.imported.deinit(t.allocator);
    }

    fn seed(self: *Local, model: *const Model) !void {
        for (model.headers.items) |raw| try t.expect(try self.import(raw));
        self.imported.clearRetainingCapacity();
    }

    fn import(self: *Local, raw: []const u8) !bool {
        const info = try sync_header.parse(raw);
        if (self.reject_number == info.number) return false;
        if (info.number > 0 and !self.known.contains(info.parent_hash)) return false;
        try self.known.put(t.allocator, info.hash, info);
        try self.imported.append(t.allocator, info.number);
        if (info.number < self.canonical.items.len) return true; // side block below the head
        try self.canonical.resize(t.allocator, info.number + 1);
        var cursor = info;
        while (true) {
            self.canonical.items[cursor.number] = cursor.hash;
            if (cursor.number == 0) break;
            cursor = self.known.get(cursor.parent_hash).?;
            if (std.mem.eql(u8, &self.canonical.items[cursor.number], &cursor.hash)) break;
        }
        return true;
    }

    fn headNumber(ctx: *anyopaque) u64 {
        const self: *Local = @ptrCast(@alignCast(ctx));
        return self.canonical.items.len - 1;
    }

    fn canonicalHash(ctx: *anyopaque, number: u64) ?[32]u8 {
        const self: *Local = @ptrCast(@alignCast(ctx));
        return if (number < self.canonical.items.len) self.canonical.items[number] else null;
    }

    fn bodyMatches(_: *anyopaque, header: []const u8, body: []const u8) bool {
        const info = sync_header.parse(header) catch return false;
        return std.mem.eql(u8, &info.hash, body);
    }

    fn chain(self: *Local) sync_scheduler.Chain {
        return .{ .ctx = self, .headNumber = headNumber, .canonicalHash = canonicalHash, .bodyMatches = bodyMatches };
    }
};

const Behavior = enum { honest, silent, unlinked_headers, wrong_bodies };

const SimPeer = struct {
    id: sync_peers.PeerId,
    model: *const Model,
    behavior: Behavior = .honest,
    chunks_served: u32 = 0,
    bodies_served: u32 = 0,
    dropped: bool = false,
};

const Flight = struct {
    deliver_at: i64,
    peer: sync_peers.PeerId,
    request_id: u64,
    is_bodies: bool,
    items: [][]u8,
};

const Range = struct { first: u64, last: u64, issued_at: i64 };

const Sim = struct {
    sched: sync_scheduler.Scheduler,
    local: *Local,
    peers: std.ArrayListUnmanaged(SimPeer) = .empty,
    flights: std.ArrayListUnmanaged(Flight) = .empty,
    header_ranges: std.ArrayListUnmanaged(Range) = .empty,
    prng: std.Random.DefaultPrng = std.Random.DefaultPrng.init(0x73796e63),
    now: i64 = 0,

    fn init(local: *Local, config: sync_scheduler.Config) Sim {
        return .{ .sched = sync_scheduler.Scheduler.init(t.allocator, config, local.chain()), .local = local };
    }

    fn deinit(self: *Sim) void {
        for (self.flights.items) |flight| freeItems(flight.items);
        self.flights.deinit(t.allocator);
        self.header_ranges.deinit(t.allocator);
        self.peers.deinit(t.allocator);
        self.sched.deinit();
    }

    fn freeItems(items: [][]u8) void {
        for (items) |item| t.allocator.free(item);
        t.allocator.free(items);
    }

    fn addPeer(self: *Sim, model: *const Model, behavior: Behavior) !void {
        const id: sync_peers.PeerId = self.peers.items.len + 1;
        try self.peers.append(t.allocator, .{ .id = id, .model = model, .behavior = behavior });
        try self.sched.addPeer(id);
        // Like a fresh connection: only the head hash is known (from Status).
        self.sched.announce(id, model.hashes.items[model.head()], null);
    }

    fn peer(self: *Sim, id: sync_peers.PeerId) *SimPeer {
        return &self.peers.items[id - 1];
    }

    /// Header ranges handed to two peers at once would be duplicate work.
    fn claimRange(self: *Sim, first: u64, amount: u64) !void {
        const last = first + amount - 1;
        for (self.header_ranges.items) |range| {
            if (self.now - range.issued_at >= self.sched.config.request_timeout_ms) continue;
            try t.expect(last < range.first or first > range.last);
        }
        try self.header_ranges.append(t.allocator, .{ .first = first, .last = last, .issued_at = self.now });
    }

    fn releaseRange(self: *Sim, first: u64) void {
        for (self.header_ranges.items, 0..) |range, index| {
            if (range.first != first) continue;
            _ = self.header_ranges.swapRemove(index);
            return;
        }
    }

    fn headersFor(self: *Sim, sim_peer: *SimPeer, origin: sync_scheduler.Origin, amount: u64) ![][]u8 {
        const model = sim_peer.model;
        const start = switch (origin) {
            .number => |n| n,
            .hash => |h| model.numberOf(h) orelse return t.allocator.alloc([]u8, 0),
        };
        if (amount > 1) {
            try self.claimRange(start, amount);
            sim_peer.chunks_served += 1;
        }
        var items = std.ArrayListUnmanaged([]u8).empty;
        errdefer freeItems(items.items);
        var number = start;
        while (number < start + amount and number <= model.head()) : (number += 1) {
            const lie = sim_peer.behavior == .unlinked_headers and amount > 1 and number == start + 1;
            const raw = if (lie)
                try sync_header.fakeHeader(t.allocator, [_]u8{0xee} ** 32, number, 99)
            else
                try t.allocator.dupe(u8, model.headers.items[number]);
            errdefer t.allocator.free(raw);
            try items.append(t.allocator, raw);
        }
        return items.toOwnedSlice(t.allocator);
    }

    fn bodiesFor(self: *Sim, sim_peer: *SimPeer, first: usize, count: usize) ![][]u8 {
        const hashes = try self.sched.bodyHashes(t.allocator, first, count);
        defer t.allocator.free(hashes);
        const items = try t.allocator.alloc([]u8, count);
        @memset(items, &.{});
        errdefer freeItems(items);
        for (hashes, items) |hash, *item| {
            const fill: [32]u8 = if (sim_peer.behavior == .wrong_bodies) [_]u8{0} ** 32 else hash;
            item.* = try t.allocator.dupe(u8, &fill);
        }
        sim_peer.bodies_served += 1;
        return items;
    }

    fn execute(self: *Sim, actions: []const sync_scheduler.Action) !void {
        for (actions) |action| switch (action) {
            .drop_peer => |id| {
                self.peer(id).dropped = true;
                self.sched.removePeer(id, self.now);
            },
            .get_headers => |req| {
                const sim_peer = self.peer(req.peer);
                if (sim_peer.behavior == .silent) continue;
                try self.launch(req.peer, req.request_id, false, try self.headersFor(sim_peer, req.origin, req.amount));
            },
            .get_bodies => |req| {
                const sim_peer = self.peer(req.peer);
                if (sim_peer.behavior == .silent) continue;
                try self.launch(req.peer, req.request_id, true, try self.bodiesFor(sim_peer, req.first, req.count));
            },
        };
    }

    fn launch(self: *Sim, id: sync_peers.PeerId, request_id: u64, is_bodies: bool, items: [][]u8) !void {
        errdefer freeItems(items);
        try self.flights.append(t.allocator, .{
            .deliver_at = self.now + 5 + self.prng.random().intRangeAtMost(i64, 0, 60),
            .peer = id,
            .request_id = request_id,
            .is_bodies = is_bodies,
            .items = items,
        });
    }

    fn deliverDue(self: *Sim, actions: *std.ArrayListUnmanaged(sync_scheduler.Action)) !void {
        var index: usize = 0;
        while (index < self.flights.items.len) {
            if (self.flights.items[index].deliver_at > self.now) {
                index += 1;
                continue;
            }
            const flight = self.flights.swapRemove(index);
            defer freeItems(flight.items);
            if (self.peer(flight.peer).dropped) continue;
            if (flight.is_bodies) {
                try self.sched.onBodies(flight.peer, flight.request_id, flight.items, self.now, actions);
            } else {
                if (flight.items.len > 1) self.releaseRange((try sync_header.parse(flight.items[0])).number);
                try self.sched.onHeaders(flight.peer, flight.request_id, flight.items, self.now, actions);
            }
        }
    }

    /// One 10 ms tick: assign, deliver, import.
    fn step(self: *Sim) !void {
        var actions = std.ArrayListUnmanaged(sync_scheduler.Action).empty;
        defer actions.deinit(t.allocator);
        try self.sched.poll(self.now, &actions);
        try self.deliverDue(&actions);
        while (self.sched.nextImport()) |item| {
            const ok = try self.local.import(item.header);
            try self.sched.completeImport(ok, self.now, &actions);
        }
        try self.execute(actions.items);
        self.now += 10;
    }

    fn runUntilHead(self: *Sim, head: u64, max_ms: i64) !void {
        while (self.now < max_ms) {
            try self.step();
            if (Local.headNumber(self.local) >= head and !self.sched.isSyncing()) return;
        }
        return error.SimTimeout;
    }
};

fn expectCanonical(local: *const Local, model: *const Model) !void {
    try t.expectEqual(model.headers.items.len, local.canonical.items.len);
    for (model.hashes.items, local.canonical.items) |want, got| try t.expectEqual(want, got);
}

fn expectAscending(numbers: []const u64) !void {
    for (numbers[1..], numbers[0 .. numbers.len - 1]) |current, previous| try t.expectEqual(previous + 1, current);
}

test "p2p sync scheduler: three peers share disjoint ranges and import in order" {
    var remote = try Model.build(null, 0, 1001, 1);
    defer remote.deinit();
    var genesis = try Model.build(&remote, 0, 1, 1);
    defer genesis.deinit();
    var local = Local{};
    defer local.deinit();
    try local.seed(&genesis);
    var sim = Sim.init(&local, .{ .header_batch = 64, .body_batch = 32 });
    defer sim.deinit();
    for (0..3) |_| try sim.addPeer(&remote, .honest);

    try sim.runUntilHead(1000, 60_000);
    try expectCanonical(&local, &remote);
    try t.expectEqual(@as(usize, 1000), local.imported.items.len);
    try t.expectEqual(@as(u64, 1), local.imported.items[0]);
    try expectAscending(local.imported.items);
    try t.expectEqual(@as(u64, 1), sim.sched.sessions_completed);
    var chunks: u32 = 0;
    for (sim.peers.items) |sim_peer| {
        try t.expect(sim_peer.chunks_served >= 2 and sim_peer.bodies_served >= 2);
        try t.expect(!sim_peer.dropped);
        chunks += sim_peer.chunks_served;
    }
    // 1000 blocks in 64-header chunks: no chunk was fetched twice.
    try t.expectEqual(@as(u32, 16), chunks);
}

test "p2p sync scheduler: faulty peers are banned and their work is reassigned" {
    var remote = try Model.build(null, 0, 601, 1);
    defer remote.deinit();
    var genesis = try Model.build(&remote, 0, 1, 1);
    defer genesis.deinit();
    var local = Local{};
    defer local.deinit();
    try local.seed(&genesis);
    var sim = Sim.init(&local, .{ .header_batch = 50, .body_batch = 25, .request_timeout_ms = 300 });
    defer sim.deinit();
    try sim.addPeer(&remote, .silent);
    try sim.addPeer(&remote, .unlinked_headers);
    try sim.addPeer(&remote, .wrong_bodies);
    try sim.addPeer(&remote, .honest);
    // The silent peer never answers its head probe, so it is never a target;
    // give it a head so it is handed (and times out on) real work.
    sim.sched.announce(1, remote.hashes.items[600], 600);

    try sim.runUntilHead(600, 120_000);
    try expectCanonical(&local, &remote);
    try expectAscending(local.imported.items);
    try t.expect(sim.peer(1).dropped);
    try t.expect(sim.peer(2).dropped);
    try t.expect(sim.peer(3).dropped);
    try t.expect(!sim.peer(4).dropped);
    try t.expect(sim.sched.table.get(4).?.score > 0);
}

test "p2p sync scheduler: reorg onto a longer fork from the common ancestor" {
    var remote = try Model.build(null, 0, 91, 1);
    defer remote.deinit();
    var ours = try Model.build(&remote, 30, 51, 2); // shares 0..30, own 31..50
    defer ours.deinit();
    var local = Local{};
    defer local.deinit();
    try local.seed(&ours);
    try t.expect(!std.mem.eql(u8, &local.canonical.items[31], &remote.hashes.items[31]));
    var sim = Sim.init(&local, .{ .header_batch = 16, .body_batch = 8 });
    defer sim.deinit();
    try sim.addPeer(&remote, .honest);
    try sim.addPeer(&remote, .honest);

    try sim.runUntilHead(90, 60_000);
    try expectCanonical(&local, &remote);
    // Exactly the fork's blocks were imported, starting right above the ancestor.
    try t.expectEqual(@as(usize, 60), local.imported.items.len);
    try t.expectEqual(@as(u64, 31), local.imported.items[0]);
    try expectAscending(local.imported.items);
}

test "p2p sync scheduler: long chains sync in bounded sessions" {
    var remote = try Model.build(null, 0, 451, 1);
    defer remote.deinit();
    var genesis = try Model.build(&remote, 0, 1, 1);
    defer genesis.deinit();
    var local = Local{};
    defer local.deinit();
    try local.seed(&genesis);
    var sim = Sim.init(&local, .{ .header_batch = 32, .body_batch = 16, .max_session_blocks = 100 });
    defer sim.deinit();
    try sim.addPeer(&remote, .honest);
    try sim.addPeer(&remote, .honest);

    try sim.runUntilHead(450, 120_000);
    try expectCanonical(&local, &remote);
    try expectAscending(local.imported.items);
    try t.expectEqual(@as(u64, 5), sim.sched.sessions_completed);
}

test "p2p sync scheduler: a rejected block bans the peer that vouched for the chain" {
    var remote = try Model.build(null, 0, 41, 1);
    defer remote.deinit();
    var genesis = try Model.build(&remote, 0, 1, 1);
    defer genesis.deinit();
    var local = Local{ .reject_number = 20 };
    defer local.deinit();
    try local.seed(&genesis);
    var sim = Sim.init(&local, .{ .header_batch = 16, .body_batch = 8 });
    defer sim.deinit();
    try sim.addPeer(&remote, .honest);

    try t.expectError(error.SimTimeout, sim.runUntilHead(40, 5_000));
    try t.expectEqual(@as(u64, 19), Local.headNumber(&local));
    try t.expect(sim.peer(1).dropped);
    try t.expectEqual(@as(u64, 1), sim.sched.sessions_aborted);
    try t.expect(!sim.sched.isSyncing());
}

test "p2p sync scheduler: a peer leaving mid-sync does not stall the download" {
    var remote = try Model.build(null, 0, 401, 1);
    defer remote.deinit();
    var genesis = try Model.build(&remote, 0, 1, 1);
    defer genesis.deinit();
    var local = Local{};
    defer local.deinit();
    try local.seed(&genesis);
    var sim = Sim.init(&local, .{ .header_batch = 20, .body_batch = 10 });
    defer sim.deinit();
    for (0..3) |_| try sim.addPeer(&remote, .honest);
    while (Local.headNumber(&local) < 50) try sim.step();
    for ([_]sync_peers.PeerId{ 1, 2 }) |id| {
        sim.peer(id).dropped = true;
        sim.sched.removePeer(id, sim.now);
    }
    try sim.runUntilHead(400, 120_000);
    try expectCanonical(&local, &remote);
    try expectAscending(local.imported.items);
}
