//! snap/1 serving from a real `.flat_lsm` `NodeRuntime`: every reply is read
//! from the on-disk `FlatDb` columns, verified against the persisted state
//! root, and produced without a `snap_state.build` RAM snapshot.
const std = @import("std");
const native_io = @import("../platform/native/io.zig");
const primitives = @import("primitives");
const snap_flat_serve = @import("snap_flat_serve.zig");
const snap_serve = @import("snap_serve.zig");
const snap_messages = @import("snap_messages.zig");
const snap_account = @import("snap_account.zig");
const snap_trie = @import("snap_trie.zig");
const runtime_mod = @import("../node/runtime.zig");
const runtime_full = @import("../node/runtime_full.zig");
const evm_backend = @import("../evm_backend.zig");
const flat_keys = @import("../flat/keys.zig");

const t = std.testing;
const zero_hash = @as([32]u8, @splat(0x00));
const max_hash = @as([32]u8, @splat(0xff));
const plain_accounts: u64 = 60;
const whale_slots: u64 = 48;
const whale = primitives.Address{ .bytes = @as([20]u8, @splat(0xcc)) };
const minnow = primitives.Address{ .bytes = @as([20]u8, @splat(0xdd)) };
const whale_code = "\x60\x2a\x60\x01\x55\x00";
const minnow_code = "\x60\x01\x60\x00\x55\x00\xfe";

const Fixture = struct {
    tmp: std.testing.TmpDir,
    datadir: [:0]u8,
    rt: runtime_mod.NodeRuntime,
    server: snap_serve.Server,
    busy: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    root: [32]u8,

    /// A `.flat_lsm` node with one committed and flushed block of state.
    fn create() !*Fixture {
        if (comptime !snap_flat_serve.enabled) return error.SkipZigTest;
        const self = try t.allocator.create(Fixture);
        errdefer t.allocator.destroy(self);
        self.tmp = t.tmpDir(.{});
        errdefer self.tmp.cleanup();
        self.datadir = try self.tmp.dir.realPathFileAlloc(std.testing.io, ".", t.allocator);
        errdefer t.allocator.free(self.datadir);
        self.rt = try runtime_mod.NodeRuntime.init(t.allocator, .{
            .datadir = self.datadir,
            .storage_engine = .flat_lsm,
            .cache_mb = 16,
            .evm_backend = evm_backend.default_backend,
        });
        errdefer self.rt.deinit();
        self.server = snap_serve.Server.init(t.allocator);
        self.busy = std.atomic.Value(bool).init(false);
        self.root = try seed(&self.rt);
        return self;
    }

    fn destroy(self: *Fixture) void {
        self.server.deinit();
        self.rt.deinit();
        t.allocator.free(self.datadir);
        self.tmp.cleanup();
        t.allocator.destroy(self);
    }

    fn ask(self: *Fixture, code: snap_messages.MessageCode, request: []u8) ![]u8 {
        defer t.allocator.free(request);
        return self.server.handle(&self.rt, code, request, &self.busy);
    }

    /// The whole point: no reply may have built a RAM snapshot of world state.
    fn expectNoSnapshot(self: *Fixture, requests: u64) !void {
        try t.expectEqual(@as(u64, 0), self.server.snapshots_built);
        try t.expectEqual(@as(usize, 0), self.server.snapshots.items.len);
        try t.expectEqual(requests, self.server.requests_served.load(.seq_cst));
    }

    fn storageRootOf(self: *Fixture, address: primitives.Address) ![32]u8 {
        const flat = &self.rt.full.?.node.flat;
        return (try flat.getAccount(flat.persistedMarker().hash, address.bytes)).?.storage_root;
    }
};

fn seed(rt: *runtime_mod.NodeRuntime) ![32]u8 {
    var index: u64 = 0;
    while (index < plain_accounts) : (index += 1) {
        var raw = @as([20]u8, @splat(0));
        std.mem.writeInt(u64, raw[12..20], 1000 + index, .big);
        try rt.state.setBalance(.{ .bytes = raw }, (1000 + index) * 100);
    }
    try rt.state.setCode(whale, whale_code);
    try rt.state.setNonce(whale, 1);
    var slot: u64 = 0;
    while (slot < whale_slots) : (slot += 1) try rt.state.setStorage(whale, slot, 7 + slot * 31);
    try rt.state.setCode(minnow, minnow_code);
    try rt.state.setNonce(minnow, 1);
    try rt.state.setStorage(minnow, 3, 0x1234);
    const block_hash = @as([32]u8, @splat(0x01));
    const root = try runtime_full.commitBlock(rt, .{
        .block_number = 1,
        .block_hash = block_hash,
        .parent_hash = rt.full.?.node.head_hash,
    }, .{
        .number = 1,
        .hash = block_hash,
        .header_rlp = "hdr",
        .body_rlp = "body",
        .receipts_bytes = "rcpt",
    }, true);
    try rt.full.?.node.flushHead(true);
    try t.expectEqualSlices(u8, &root, &rt.full.?.node.flat.persistedMarker().state_root);
    return root;
}

const Verified = struct { count: usize, more: bool, first: [32]u8 = zero_hash, last: [32]u8 = zero_hash };

/// Decodes an `AccountRange` reply and checks its range proof against `root`.
fn verifyAccounts(reply: []const u8, root: [32]u8, origin: [32]u8) !Verified {
    var arena_state = std.heap.ArenaAllocator.init(t.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const range = try snap_messages.AccountRange.decode(arena, reply);
    const leaves = try arena.alloc(snap_trie.Leaf, range.accounts.len);
    for (range.accounts, leaves) |entry, *leaf| {
        const full = try snap_account.encodeFull(arena, try snap_account.decodeSlim(entry.body));
        leaf.* = .{ .key = entry.hash, .value = full };
    }
    const result = try snap_trie.verifyRange(arena, root, origin, leaves, range.proof);
    var verified = Verified{ .count = leaves.len, .more = result.more };
    if (leaves.len > 0) {
        verified.first = leaves[0].key;
        verified.last = leaves[leaves.len - 1].key;
    }
    return verified;
}

fn accountRequest(root: [32]u8, origin: [32]u8, limit: [32]u8, bytes: u64) ![]u8 {
    const req = snap_messages.GetAccountRange{
        .request_id = 9,
        .root = root,
        .origin = origin,
        .limit = limit,
        .response_bytes = bytes,
    };
    return req.encode(t.allocator);
}

test "snap_flat_serve: GetAccountRange is proven against the persisted root with no snapshot" {
    const fx = try Fixture.create();
    defer fx.destroy();

    const all_reply = try fx.ask(.get_account_range, try accountRequest(fx.root, zero_hash, max_hash, 1 << 30));
    defer t.allocator.free(all_reply);
    const all = try verifyAccounts(all_reply, fx.root, zero_hash);
    try t.expect(all.count >= plain_accounts + 2);
    try t.expect(!all.more);

    // A small byte budget returns a proven prefix and reports more to come.
    const head_reply = try fx.ask(.get_account_range, try accountRequest(fx.root, zero_hash, max_hash, 400));
    defer t.allocator.free(head_reply);
    const head = try verifyAccounts(head_reply, fx.root, zero_hash);
    try t.expect(head.count > 0 and head.count < all.count);
    try t.expect(head.more);
    try t.expectEqual(all.first, head.first);

    // Resuming past the prefix with a limit: the first key at or past the limit ends the range.
    var origin = head.last;
    origin[31] +%= 1;
    const limit = [_]u8{0xc0} ++ @as([31]u8, @splat(0x00));
    const tail_reply = try fx.ask(.get_account_range, try accountRequest(fx.root, origin, limit, 1 << 30));
    defer t.allocator.free(tail_reply);
    const tail = try verifyAccounts(tail_reply, fx.root, origin);
    try t.expect(tail.count > 0 and tail.count < all.count);
    try t.expect(std.mem.order(u8, &tail.first, &origin) != .lt);
    try t.expect(std.mem.order(u8, &tail.last, &limit) != .lt);

    // A root that is not the persisted one is "state not available".
    const stale_reply = try fx.ask(.get_account_range, try accountRequest(max_hash, zero_hash, max_hash, 1 << 30));
    defer t.allocator.free(stale_reply);
    var stale = try snap_messages.AccountRange.decode(t.allocator, stale_reply);
    defer stale.deinit(t.allocator);
    try t.expectEqual(@as(usize, 0), stale.accounts.len + stale.proof.len);
    try fx.expectNoSnapshot(4);
}

fn storageRequest(root: [32]u8, accounts: []const [32]u8, origin: ?[32]u8, bytes: u64) ![]u8 {
    const req = snap_messages.GetStorageRanges{
        .request_id = 11,
        .root = root,
        .accounts = accounts,
        .origin = origin,
        .limit = if (origin != null) max_hash else null,
        .response_bytes = bytes,
    };
    return req.encode(t.allocator);
}

fn slotLeaves(arena: std.mem.Allocator, slots: []const snap_messages.SlotEntry) ![]snap_trie.Leaf {
    const leaves = try arena.alloc(snap_trie.Leaf, slots.len);
    for (slots, leaves) |slot, *leaf| leaf.* = .{ .key = slot.hash, .value = slot.data };
    return leaves;
}

test "snap_flat_serve: GetStorageRanges returns complete and proven partial slot ranges" {
    const fx = try Fixture.create();
    defer fx.destroy();
    var arena_state = std.heap.ArenaAllocator.init(t.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const whale_hash = flat_keys.accountHash(whale.bytes);
    const minnow_hash = flat_keys.accountHash(minnow.bytes);
    const whale_root = try fx.storageRootOf(whale);

    // Two complete storage tries need no proof: each rebuilds to its storage root.
    const both = [_][32]u8{ whale_hash, minnow_hash };
    const full_reply = try fx.ask(.get_storage_ranges, try storageRequest(fx.root, &both, null, 1 << 30));
    defer t.allocator.free(full_reply);
    const full = try snap_messages.StorageRanges.decode(arena, full_reply);
    try t.expectEqual(@as(usize, 2), full.slots.len);
    try t.expectEqual(@as(usize, 0), full.proof.len);
    try t.expectEqual(@as(usize, whale_slots), full.slots[0].len);
    try t.expectEqual(whale_root, try snap_trie.root(arena, try slotLeaves(arena, full.slots[0])));
    try t.expectEqual(try fx.storageRootOf(minnow), try snap_trie.root(arena, try slotLeaves(arena, full.slots[1])));
    try t.expectEqual(flat_keys.slotHash(3), full.slots[1][0].hash);
    try t.expectEqualSlices(u8, &.{ 0x82, 0x12, 0x34 }, full.slots[1][0].data);

    // A small budget cuts the first account short: one proven list, more to come.
    const part_reply = try fx.ask(.get_storage_ranges, try storageRequest(fx.root, &both, null, 300));
    defer t.allocator.free(part_reply);
    const part = try snap_messages.StorageRanges.decode(arena, part_reply);
    try t.expectEqual(@as(usize, 1), part.slots.len);
    try t.expect(part.slots[0].len > 0 and part.slots[0].len < whale_slots);
    const part_leaves = try slotLeaves(arena, part.slots[0]);
    try t.expect((try snap_trie.verifyRange(arena, whale_root, zero_hash, part_leaves, part.proof)).more);

    // Resuming from the cut delivers the remaining slots, proven to the end.
    var origin = part_leaves[part_leaves.len - 1].key;
    origin[31] +%= 1;
    const rest_reply = try fx.ask(.get_storage_ranges, try storageRequest(fx.root, &.{whale_hash}, origin, 1 << 30));
    defer t.allocator.free(rest_reply);
    const rest = try snap_messages.StorageRanges.decode(arena, rest_reply);
    try t.expectEqual(whale_slots, part.slots[0].len + rest.slots[0].len);
    const rest_leaves = try slotLeaves(arena, rest.slots[0]);
    try t.expect(!(try snap_trie.verifyRange(arena, whale_root, origin, rest_leaves, rest.proof)).more);

    // Unknown account and stale root both yield no slot lists.
    const unknown_reply = try fx.ask(.get_storage_ranges, try storageRequest(fx.root, &.{max_hash}, null, 1 << 30));
    defer t.allocator.free(unknown_reply);
    try t.expectEqual(@as(usize, 0), (try snap_messages.StorageRanges.decode(arena, unknown_reply)).slots.len);
    const stale_reply = try fx.ask(.get_storage_ranges, try storageRequest(max_hash, &.{whale_hash}, null, 1 << 30));
    defer t.allocator.free(stale_reply);
    try t.expectEqual(@as(usize, 0), (try snap_messages.StorageRanges.decode(arena, stale_reply)).slots.len);
    try fx.expectNoSnapshot(5);
}

/// Holds the runtime lock on its own thread until released.
const LockHolder = struct {
    rt: *runtime_mod.NodeRuntime,
    locked: native_io.ResetEvent = .{},
    release: native_io.ResetEvent = .{},

    fn run(self: *LockHolder) void {
        self.rt.runtime_mutex.lock();
        defer self.rt.runtime_mutex.unlock();
        self.locked.set();
        self.release.wait();
    }
};

test "snap_flat_serve: GetByteCodes reads code by hash and skips unknown hashes" {
    const fx = try Fixture.create();
    defer fx.destroy();
    const hashes = [_][32]u8{ snap_trie.hashOf(whale_code), max_hash, snap_trie.hashOf(minnow_code) };
    const req = snap_messages.GetByteCodes{ .request_id = 13, .hashes = &hashes, .response_bytes = 1 << 30 };
    const reply = try fx.ask(.get_byte_codes, try req.encode(t.allocator));
    defer t.allocator.free(reply);
    var codes = try snap_messages.ByteCodes.decode(t.allocator, reply);
    defer codes.deinit(t.allocator);
    try t.expectEqual(@as(u64, 13), codes.request_id);
    try t.expectEqual(@as(usize, 2), codes.items.len);
    try t.expectEqualSlices(u8, whale_code, codes.items[0]);
    try t.expectEqualSlices(u8, minnow_code, codes.items[1]);

    // While the runtime lock is held for a peer reply the server answers "unavailable".
    // The runtime mutex is recursive, so another thread has to hold it.
    var holder = LockHolder{ .rt = &fx.rt };
    const thread = try std.Thread.spawn(.{}, LockHolder.run, .{&holder});
    holder.locked.wait();
    fx.busy.store(true, .seq_cst);
    const busy_reply = fx.ask(.get_byte_codes, try req.encode(t.allocator));
    fx.busy.store(false, .seq_cst);
    holder.release.set();
    thread.join();
    const busy_bytes = try busy_reply;
    defer t.allocator.free(busy_bytes);
    var none = try snap_messages.ByteCodes.decode(t.allocator, busy_bytes);
    defer none.deinit(t.allocator);
    try t.expectEqual(@as(usize, 0), none.items.len);
    try fx.expectNoSnapshot(2);
}

test "snap_flat_serve: GetTrieNodes returns account and storage trie nodes by path" {
    const fx = try Fixture.create();
    defer fx.destroy();
    const whale_hash = flat_keys.accountHash(whale.bytes);
    const root_path = [_]u8{0x00};
    const missing_path = [_]u8{ 0x00, 0x12, 0x34, 0x56, 0x78 };
    const account_set = [_][]const u8{&root_path};
    const storage_set = [_][]const u8{ &whale_hash, &root_path, &missing_path };
    const path_sets = [_][]const []const u8{ &account_set, &storage_set };
    const req = snap_messages.GetTrieNodes{
        .request_id = 17,
        .root = fx.root,
        .paths = &path_sets,
        .response_bytes = 1 << 30,
    };
    const reply = try fx.ask(.get_trie_nodes, try req.encode(t.allocator));
    defer t.allocator.free(reply);
    var nodes = try snap_messages.TrieNodes.decode(t.allocator, reply);
    defer nodes.deinit(t.allocator);
    try t.expectEqual(@as(usize, 3), nodes.items.len);
    try t.expectEqual(fx.root, snap_trie.hashOf(nodes.items[0]));
    try t.expectEqual(try fx.storageRootOf(whale), snap_trie.hashOf(nodes.items[1]));
    try t.expectEqual(@as(usize, 0), nodes.items[2].len);

    // Every hashed child of the account root node is itself retrievable by its path.
    var nibble_buf: [64]u8 = undefined;
    const root_node = try snap_trie.decodeNode(nodes.items[0], &nibble_buf);
    try t.expect(root_node == .branch);
    var checked: usize = 0;
    for (root_node.branch, 0..) |child, nibble| {
        if (child != .hash) continue;
        const child_path = [_]u8{0x10 | @as(u8, @intCast(nibble))};
        const child_set = [_][]const u8{&child_path};
        const child_req = snap_messages.GetTrieNodes{
            .request_id = 18,
            .root = fx.root,
            .paths = &.{&child_set},
            .response_bytes = 1 << 30,
        };
        const child_reply = try fx.ask(.get_trie_nodes, try child_req.encode(t.allocator));
        defer t.allocator.free(child_reply);
        var child_nodes = try snap_messages.TrieNodes.decode(t.allocator, child_reply);
        defer child_nodes.deinit(t.allocator);
        try t.expectEqual(child.hash, snap_trie.hashOf(child_nodes.items[0]));
        checked += 1;
    }
    try t.expect(checked >= 8);

    var stale_req = req;
    stale_req.root = max_hash;
    const stale_reply = try fx.ask(.get_trie_nodes, try stale_req.encode(t.allocator));
    defer t.allocator.free(stale_reply);
    var stale = try snap_messages.TrieNodes.decode(t.allocator, stale_reply);
    defer stale.deinit(t.allocator);
    try t.expectEqual(@as(usize, 0), stale.items.len);
    try fx.expectNoSnapshot(checked + 2);
}
