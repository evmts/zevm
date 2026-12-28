//! snap client tests against an in-memory serving peer. Requests and replies
//! go through the real codecs and `snap_reply`, so the client sees exactly
//! the bytes a zevm peer would send. The remote serves only its current
//! state root (like a node that keeps one head snapshot), which forces
//! re-pivoting and healing whenever its state changes mid-sync.
const std = @import("std");
const snap_sync = @import("snap_sync.zig");
const snap_fetch = @import("snap_fetch.zig");
const snap_store = @import("snap_store.zig");
const snap_reply = @import("snap_reply.zig");
const snap_messages = @import("snap_messages.zig");
const snap_account = @import("snap_account.zig");
const snap_trie = @import("snap_trie.zig");
const eth68_rlp = @import("eth68_rlp.zig");

const t = std.testing;

const Tamper = enum { none, account_balance, drop_slot, wrong_code, wrong_node };

const Remote = struct {
    store: snap_store.Store = .{},
    number: u64 = 100,
    prng: std.Random.DefaultPrng = std.Random.DefaultPrng.init(0x736e6170),
    requests: u64 = 0,
    /// Mutate the state when `requests` reaches each of these counts.
    mutate_at: []const u64 = &.{},
    mutations: u64 = 0,
    tamper: Tamper = .none,

    fn deinit(self: *Remote) void {
        self.store.deinit(t.allocator);
    }

    fn randomHash(self: *Remote) [32]u8 {
        var hash: [32]u8 = undefined;
        self.prng.random().bytes(&hash);
        return hash;
    }

    /// (Re)writes an account leaf with the storage root of its current slots.
    fn setAccount(self: *Remote, hash: [32]u8, nonce: u64, balance: u256, code_hash: [32]u8) !void {
        const full = try snap_account.encodeFull(t.allocator, .{
            .nonce = nonce,
            .balance = balance,
            .storage_root = try self.store.storageRoot(t.allocator, hash),
            .code_hash = code_hash,
        });
        defer t.allocator.free(full);
        try self.store.accounts.put(t.allocator, hash, full);
    }

    fn setSlot(self: *Remote, account_hash: [32]u8, slot: [32]u8, value: u64) !void {
        var buf: std.ArrayList(u8) = .empty;
        defer buf.deinit(t.allocator);
        try eth68_rlp.appendUint(&buf, t.allocator, value);
        try (try self.store.storageOf(t.allocator, account_hash)).put(t.allocator, slot, buf.items);
    }

    fn randomCode(self: *Remote) ![32]u8 {
        var code: [48]u8 = undefined;
        self.prng.random().bytes(&code);
        return self.store.putCode(t.allocator, code[0 .. 8 + self.prng.random().uintLessThan(usize, 40)]);
    }

    /// 300 accounts: every 6th is a contract with code, every 7th has storage
    /// (two of them large enough to span several replies).
    fn populate(self: *Remote, accounts: usize) !void {
        for (0..accounts) |index| {
            const hash = self.randomHash();
            if (index % 7 == 0) {
                const slots: usize = if (index % 70 == 0) 400 else 1 + index % 9;
                for (0..slots) |_| try self.setSlot(hash, self.randomHash(), @as(u64, self.prng.random().int(u32)) + 1);
            }
            const code_hash = if (index % 6 == 0) try self.randomCode() else snap_account.empty_code_hash;
            try self.setAccount(hash, index, @as(u256, index) * 1_000_000_007 + 1, code_hash);
        }
    }

    /// A block's worth of state churn: balance updates, new and deleted
    /// accounts, storage writes, clears and brand-new contracts.
    fn mutate(self: *Remote) !void {
        const random = self.prng.random();
        self.number += 1;
        self.mutations += 1;
        for (0..12) |_| {
            const leaf = self.store.accounts.slice()[random.uintLessThan(usize, self.store.accounts.slice().len)];
            const account = try snap_account.decodeFull(leaf.value);
            try self.setAccount(leaf.key, account.nonce + 1, account.balance + 7, account.code_hash);
        }
        for (0..5) |_| {
            const index = random.uintLessThan(usize, self.store.accounts.slice().len);
            const hash = self.store.accounts.slice()[index].key;
            self.store.dropStorage(t.allocator, hash);
            self.store.accounts.removeSpan(t.allocator, .{ .start = index, .end = index + 1 });
        }
        for (0..6) |round| {
            const hash = self.randomHash();
            if (round % 2 == 0) {
                for (0..5) |_| try self.setSlot(hash, self.randomHash(), random.int(u32) | 1);
            }
            const code_hash = if (round % 3 == 0) try self.randomCode() else snap_account.empty_code_hash;
            try self.setAccount(hash, 1, @as(u256, random.int(u64)) + 1, code_hash);
        }
        // Rewrite, extend and shrink existing storage tries.
        var touched: usize = 0;
        for (self.store.accounts.slice()) |leaf| {
            if (touched == 8) break;
            const leaves = self.store.storage.getPtr(leaf.key) orelse continue;
            if (leaves.slice().len == 0) continue;
            touched += 1;
            const first = leaves.slice()[0].key;
            if (leaves.slice().len > 2) leaves.removeSpan(t.allocator, .{ .start = 1, .end = 2 });
            try self.setSlot(leaf.key, first, random.int(u32) | 1);
            try self.setSlot(leaf.key, self.randomHash(), 99);
            const account = try snap_account.decodeFull(leaf.value);
            try self.setAccount(leaf.key, account.nonce, account.balance, account.code_hash);
        }
    }

    fn root(self: *Remote) ![32]u8 {
        return self.store.stateRoot(t.allocator);
    }

    /// Counts a request and applies the state change scheduled for it, if any.
    fn tick(self: *Remote) !void {
        self.requests += 1;
        for (self.mutate_at) |at| {
            if (at == self.requests) try self.mutate();
        }
    }

    /// The store when `wanted` is the current root, else null ("unavailable").
    fn serving(self: *Remote, wanted: [32]u8) !?*const snap_store.Store {
        try self.tick();
        return if (std.mem.eql(u8, &(try self.root()), &wanted)) &self.store else null;
    }

    fn pivot(ctx: *anyopaque, _: std.mem.Allocator, _: ?snap_fetch.Pivot) anyerror!?snap_fetch.Pivot {
        const self: *Remote = @ptrCast(@alignCast(ctx));
        var hash = @as([32]u8, @splat(0));
        std.mem.writeInt(u64, hash[24..32], self.number, .big);
        return .{ .number = self.number, .hash = hash, .state_root = try self.root() };
    }

    fn accountRange(
        ctx: *anyopaque,
        allocator: std.mem.Allocator,
        state_root: [32]u8,
        origin: [32]u8,
        response_bytes: u64,
    ) anyerror!?snap_messages.AccountRange {
        const self: *Remote = @ptrCast(@alignCast(ctx));
        const req = snap_messages.GetAccountRange{
            .request_id = self.requests,
            .root = state_root,
            .origin = origin,
            .limit = @as([32]u8, @splat(0xff)),
            .response_bytes = response_bytes,
        };
        const wire = try req.encode(allocator);
        defer allocator.free(wire);
        const bytes = try snap_reply.accountRange(
            allocator,
            try self.serving(state_root),
            try snap_messages.GetAccountRange.decode(wire),
        );
        defer allocator.free(bytes);
        var reply = try snap_messages.AccountRange.decode(allocator, bytes);
        if (self.tamper != .account_balance or reply.accounts.len == 0) return reply;
        // Re-encode with one balance changed: the range proof must reject it.
        defer reply.deinit(allocator);
        const entries = try allocator.dupe(snap_messages.AccountEntry, reply.accounts);
        defer allocator.free(entries);
        var account = try snap_account.decodeSlim(entries[0].body);
        account.balance += 1;
        const forged = try snap_account.encodeSlim(allocator, account);
        defer allocator.free(forged);
        entries[0].body = forged;
        const tampered = snap_messages.AccountRange{ .request_id = 1, .accounts = entries, .proof = reply.proof };
        const tampered_bytes = try tampered.encode(allocator);
        defer allocator.free(tampered_bytes);
        return try snap_messages.AccountRange.decode(allocator, tampered_bytes);
    }

    fn storageRanges(
        ctx: *anyopaque,
        allocator: std.mem.Allocator,
        state_root: [32]u8,
        accounts: []const [32]u8,
        origin: ?[32]u8,
        response_bytes: u64,
    ) anyerror!?snap_messages.StorageRanges {
        const self: *Remote = @ptrCast(@alignCast(ctx));
        const req = snap_messages.GetStorageRanges{
            .request_id = self.requests,
            .root = state_root,
            .accounts = accounts,
            .origin = origin,
            .limit = null,
            .response_bytes = response_bytes,
        };
        const bytes = try snap_reply.storageRanges(allocator, try self.serving(state_root), req);
        defer allocator.free(bytes);
        var reply = try snap_messages.StorageRanges.decode(allocator, bytes);
        if (self.tamper != .drop_slot or reply.slots.len == 0 or reply.slots[0].len < 2) return reply;
        defer reply.deinit(allocator);
        const lists = try allocator.dupe([]const snap_messages.SlotEntry, reply.slots);
        defer allocator.free(lists);
        lists[0] = lists[0][1..];
        const tampered = snap_messages.StorageRanges{ .request_id = 1, .slots = lists, .proof = reply.proof };
        const tampered_bytes = try tampered.encode(allocator);
        defer allocator.free(tampered_bytes);
        return try snap_messages.StorageRanges.decode(allocator, tampered_bytes);
    }

    fn byteCodes(
        ctx: *anyopaque,
        allocator: std.mem.Allocator,
        hashes: []const [32]u8,
        response_bytes: u64,
    ) anyerror!?snap_messages.ByteCodes {
        const self: *Remote = @ptrCast(@alignCast(ctx));
        try self.tick();
        if (self.tamper == .wrong_code) {
            const forged = snap_messages.ByteCodes{ .request_id = 1, .items = &.{"not the code"} };
            const forged_bytes = try forged.encode(allocator);
            defer allocator.free(forged_bytes);
            return try snap_messages.ByteCodes.decode(allocator, forged_bytes);
        }
        const req = snap_messages.GetByteCodes{ .request_id = 1, .hashes = hashes, .response_bytes = response_bytes };
        const stores = [_]*const snap_store.Store{&self.store};
        const bytes = try snap_reply.byteCodes(allocator, &stores, req);
        defer allocator.free(bytes);
        return try snap_messages.ByteCodes.decode(allocator, bytes);
    }

    fn trieNodes(
        ctx: *anyopaque,
        allocator: std.mem.Allocator,
        state_root: [32]u8,
        paths: []const []const []const u8,
        response_bytes: u64,
    ) anyerror!?snap_messages.TrieNodes {
        const self: *Remote = @ptrCast(@alignCast(ctx));
        const req = snap_messages.GetTrieNodes{
            .request_id = 1,
            .root = state_root,
            .paths = paths,
            .response_bytes = response_bytes,
        };
        const wire = try req.encode(allocator);
        defer allocator.free(wire);
        var decoded = try snap_messages.GetTrieNodes.decode(allocator, wire);
        defer decoded.deinit(allocator);
        const bytes = try snap_reply.trieNodes(allocator, try self.serving(state_root), decoded);
        defer allocator.free(bytes);
        if (self.tamper == .wrong_node) {
            const forged = snap_messages.TrieNodes{ .request_id = 1, .items = &.{"\xc2\x20\x01"} };
            const forged_bytes = try forged.encode(allocator);
            defer allocator.free(forged_bytes);
            return try snap_messages.TrieNodes.decode(allocator, forged_bytes);
        }
        return try snap_messages.TrieNodes.decode(allocator, bytes);
    }

    fn fetcher(self: *Remote) snap_fetch.Fetcher {
        return .{
            .ctx = self,
            .pivot = pivot,
            .accountRange = accountRange,
            .storageRanges = storageRanges,
            .byteCodes = byteCodes,
            .trieNodes = trieNodes,
        };
    }
};

/// The synced store must be the remote state, leaf for leaf.
fn expectSameState(remote: *const snap_store.Store, local: *const snap_store.Store) !void {
    try t.expectEqual(remote.accounts.slice().len, local.accounts.slice().len);
    for (remote.accounts.slice(), local.accounts.slice()) |want, got| {
        try t.expectEqual(want.key, got.key);
        try t.expectEqualSlices(u8, want.value, got.value);
        const account = try snap_account.decodeFull(want.value);
        try t.expectEqual(account.storage_root, try local.storageRoot(t.allocator, want.key));
        if (!std.mem.eql(u8, &account.code_hash, &snap_account.empty_code_hash)) {
            try t.expectEqualSlices(u8, remote.codes.get(account.code_hash).?, local.codes.get(account.code_hash).?);
        }
    }
    var storage_it = local.storage.iterator();
    while (storage_it.next()) |entry| {
        if (entry.value_ptr.slice().len == 0) continue;
        const want = remote.storage.getPtr(entry.key_ptr.*).?;
        try t.expectEqual(want.slice().len, entry.value_ptr.slice().len);
    }
}

const small_replies = snap_sync.Options{ .response_bytes = 1_500, .storage_batch = 4, .code_batch = 8 };

test "p2p snap sync: full state sync verifies against the pivot state root" {
    var remote = Remote{};
    defer remote.deinit();
    try remote.populate(300);
    var syncer = try snap_sync.Syncer.init(t.allocator, remote.fetcher(), small_replies);
    defer syncer.deinit();
    const pivot = try syncer.run();

    try t.expectEqual(@as(u64, 100), pivot.number);
    try t.expectEqual(try remote.root(), pivot.state_root);
    try t.expectEqual(pivot.state_root, try syncer.store.stateRoot(t.allocator));
    try expectSameState(&remote.store, &syncer.store);
    // Small replies force many proven ranges, including multi-reply storage tries.
    try t.expect(syncer.stats.account_ranges >= 8);
    try t.expect(syncer.stats.storage_ranges >= 12);
    try t.expect(syncer.stats.code_requests >= 6);
    try t.expectEqual(@as(u64, 1), syncer.stats.pivots);
    try t.expectEqual(@as(u64, 0), syncer.stats.heal.requests);
}

test "p2p snap sync: the pivot moves mid-sync and healing repairs stale ranges" {
    var remote = Remote{ .mutate_at = &.{ 5, 14, 30, 55 } };
    defer remote.deinit();
    try remote.populate(300);
    const first_root = try remote.root();
    var syncer = try snap_sync.Syncer.init(t.allocator, remote.fetcher(), small_replies);
    defer syncer.deinit();
    const pivot = try syncer.run();

    try t.expectEqual(@as(u64, 4), remote.mutations);
    try t.expectEqual(@as(u64, 104), pivot.number);
    try t.expect(!std.mem.eql(u8, &first_root, &pivot.state_root));
    try t.expectEqual(try remote.root(), pivot.state_root);
    try t.expectEqual(pivot.state_root, try syncer.store.stateRoot(t.allocator));
    try expectSameState(&remote.store, &syncer.store);
    try t.expectEqual(@as(u64, 5), syncer.stats.pivots);
    try t.expect(syncer.stats.heal.requests > 0);
    try t.expect(syncer.stats.heal.nodes > 0);
}

test "p2p snap sync: an interrupted sync resumes from its progress file" {
    var remote = Remote{};
    defer remote.deinit();
    try remote.populate(300);
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(t.io, ".", t.allocator);
    defer t.allocator.free(dir);
    const path = try std.Io.Dir.path.join(t.allocator, &.{ dir, "snap-progress.rlp" });
    defer t.allocator.free(path);

    var options = small_replies;
    options.progress_path = path;
    options.request_budget = 15;
    var interrupted_ranges: u64 = 0;
    {
        var first = try snap_sync.Syncer.init(t.allocator, remote.fetcher(), options);
        defer first.deinit();
        try t.expect(!first.stats.resumed);
        try t.expectError(error.Interrupted, first.run());
        interrupted_ranges = first.stats.account_ranges;
        try t.expect(interrupted_ranges >= 8);
    }
    try tmp.dir.access(t.io, "snap-progress.rlp", .{});

    // The remote moved on while the node was down.
    try remote.mutate();
    options.request_budget = null;
    var second = try snap_sync.Syncer.init(t.allocator, remote.fetcher(), options);
    defer second.deinit();
    try t.expect(second.stats.resumed);
    try t.expect(second.store.accounts.slice().len > 100);
    const pivot = try second.run();
    try t.expectEqual(try remote.root(), pivot.state_root);
    try expectSameState(&remote.store, &second.store);
    // Already-downloaded account ranges were not fetched again.
    var fresh = try snap_sync.Syncer.init(t.allocator, remote.fetcher(), small_replies);
    defer fresh.deinit();
    _ = try fresh.run();
    try t.expect(second.stats.account_ranges < fresh.stats.account_ranges);
    try t.expectError(error.FileNotFound, tmp.dir.access(t.io, "snap-progress.rlp", .{}));
}

test "p2p snap sync: forged replies are rejected" {
    const cases = [_]struct { tamper: Tamper, want: anyerror, mutate_at: []const u64 = &.{} }{
        .{ .tamper = .account_balance, .want = error.BadAccountRange },
        .{ .tamper = .drop_slot, .want = error.BadStorageRange },
        .{ .tamper = .wrong_code, .want = error.BadByteCodes },
        .{ .tamper = .wrong_node, .want = error.BadTrieNode, .mutate_at = &.{6} },
    };
    for (cases) |case| {
        var remote = Remote{ .tamper = case.tamper, .mutate_at = case.mutate_at };
        defer remote.deinit();
        try remote.populate(120);
        var syncer = try snap_sync.Syncer.init(t.allocator, remote.fetcher(), small_replies);
        defer syncer.deinit();
        try t.expectError(case.want, syncer.run());
    }
}
