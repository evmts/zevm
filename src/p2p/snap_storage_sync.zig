//! Parallel contract storage & bytecode downloader for `snap/1` streaming sync.
const std = @import("std");
const native_io = @import("../platform/native/io.zig");
const kv_mod = @import("../platform/kv.zig");
const flat_keys = @import("../flat/keys.zig");
const flat_codec = @import("../flat/codec.zig");
const node_codec = @import("../pathtrie/node_codec.zig");
const snap_trie = @import("snap_trie.zig");
const snap_tasks = @import("snap_tasks.zig");
const stream_client = @import("snap_stream_client.zig");

const zero_hash = @as([32]u8, @splat(0));
const max_hash = @as([32]u8, @splat(0xff));

const ContractTask = struct { account_hash: [32]u8, storage_root: [32]u8 };
const StorageContinuation = struct { task: ContractTask, next_slot: [32]u8 };

pub fn downloadStorageAndCode(syncer: anytype) !void {
    syncer.setPhase(.storage_and_code);
    if (try syncer.host.node.snap_sink.isStorageComplete()) return;
    if (syncer.options.parallel_workers <= 1) {
        try downloadStorageShard(syncer, null, zero_hash, max_hash);
        try syncer.host.node.snap_sink.markStorageComplete(true);
        return;
    }
    const SyncerPtr = @TypeOf(syncer);
    const Worker = struct {
        fn run(s: SyncerPtr, shard_id: u8, out_err: *?anyerror) void {
            var start_k = zero_hash;
            start_k[0] = shard_id << 4;
            var limit_k = max_hash;
            limit_k[0] = (shard_id << 4) | 0x0f;
            downloadStorageShard(s, shard_id, start_k, limit_k) catch |err| {
                out_err.* = err;
            };
        }
    };
    var errs = @as([16]?anyerror, @splat(null));
    var threads = @as([16]?std.Thread, @splat(null));
    for (0..16) |i| {
        const sid: u8 = @intCast(i);
        threads[i] = std.Thread.spawn(.{}, Worker.run, .{ syncer, sid, &errs[i] }) catch null;
        if (threads[i] == null) Worker.run(syncer, sid, &errs[i]);
    }
    for (threads) |mt| {
        if (mt) |t| t.join();
    }
    for (errs) |maybe_err| {
        if (maybe_err) |e| return e;
    }
    try syncer.host.node.snap_sink.markStorageComplete(true);
}

fn downloadStorageShard(syncer: anytype, shard_id: ?u8, start_key: [32]u8, limit_key: [32]u8) !void {
    var scan_start = start_key;
    if (shard_id) |sid| {
        if (try syncer.host.node.snap_sink.loadStorageShardCursor(sid)) |cur| {
            if (cur.done) return;
            scan_start = cur.next_origin;
        }
    }
    var has_more = true;
    var code_scratch: std.ArrayList(u8) = .empty;
    defer code_scratch.deinit(syncer.allocator);
    var storage_tasks = std.ArrayList(ContractTask).empty;
    defer storage_tasks.deinit(syncer.allocator);
    var code_hashes = std.ArrayList([32]u8).empty;
    defer code_hashes.deinit(syncer.allocator);

    while (has_more and !syncer.isStopped()) {
        syncer.maybeAdvanceStalePivot();
        storage_tasks.clearRetainingCapacity();
        code_hashes.clearRetainingCapacity();
        const last_seen = try collectScanWindow(
            syncer,
            scan_start,
            limit_key,
            &code_scratch,
            &code_hashes,
            &storage_tasks,
            &has_more,
        );
        if (code_hashes.items.len > 0) try fetchCodeList(syncer, code_hashes.items);
        if (storage_tasks.items.len > 0) try fetchStorageTasks(syncer, storage_tasks.items);
        syncer.syncTelemetry();
        syncer.maybeLogProgress("storage_and_code");
        const next_opt: ?[32]u8 = if (!has_more)
            null
        else if (last_seen) |prev| blk: {
            const nxt = snap_tasks.successor(prev) orelse break :blk null;
            break :blk if (std.mem.order(u8, &nxt, &limit_key) == .gt) null else nxt;
        } else null;
        if (shard_id) |sid| {
            try syncer.host.node.snap_sink.writeStorageShardCursor(sid, .{
                .next_origin = next_opt orelse limit_key,
                .done = next_opt == null,
            });
        }
        if (next_opt) |nxt| scan_start = nxt else break;
    }
    if (syncer.isStopped()) return error.Interrupted;
}

fn collectScanWindow(
    syncer: anytype,
    scan_start: [32]u8,
    limit_key: [32]u8,
    code_scratch: *std.ArrayList(u8),
    code_hashes: *std.ArrayList([32]u8),
    storage_tasks: *std.ArrayList(ContractTask),
    has_more: *bool,
) !?[32]u8 {
    const it = try syncer.host.node.kv.iterate(syncer.allocator, .accounts, &scan_start);
    defer it.deinit();
    var last_seen: ?[32]u8 = null;
    var scanned: usize = 0;
    while (scanned < syncer.options.scan_window) : (scanned += 1) {
        if (storage_tasks.items.len >= 128 or code_hashes.items.len >= 128) break;
        const entry = (try it.next()) orelse {
            has_more.* = false;
            break;
        };
        if (entry.key.len != 32) continue;
        const ah = entry.key[0..32].*;
        if (std.mem.order(u8, &ah, &limit_key) == .gt) {
            has_more.* = false;
            break;
        }
        last_seen = ah;
        const acct = flat_codec.decodeAccount(entry.value) catch continue;
        if (!std.mem.eql(u8, &acct.code_hash, &flat_codec.empty_code_hash)) {
            if (!try syncer.host.node.kv.get(.code, &acct.code_hash, code_scratch, syncer.allocator)) {
                try stream_client.appendUniqueHash(syncer.allocator, code_hashes, acct.code_hash);
            }
        }
        if (!std.mem.eql(u8, &acct.storage_root, &node_codec.empty_trie_root)) {
            try storage_tasks.append(syncer.allocator, .{ .account_hash = ah, .storage_root = acct.storage_root });
        }
    }
    return last_seen;
}

fn fetchCodeList(syncer: anytype, hashes: []const [32]u8) !void {
    var pos: usize = 0;
    while (pos < hashes.len and !syncer.isStopped()) {
        const end = @min(pos + syncer.options.code_batch, hashes.len);
        var reply = (try stream_client.SnapPeerClient.byteCodes(
            &syncer.client,
            syncer.allocator,
            hashes[pos..end],
            syncer.options.response_bytes,
        )) orelse {
            native_io.sleep(250 * std.time.ns_per_ms);
            continue;
        };
        defer reply.deinit(syncer.allocator);
        if (reply.items.len > 0) {
            try syncer.host.node.snap_sink.writeBytecodes(reply.items, false);
            _ = syncer.bytecodes_synced.fetchAdd(reply.items.len, .monotonic);
        }
        pos = end;
    }
}

fn fetchStorageTasks(syncer: anytype, tasks: []const ContractTask) !void {
    var pos: usize = 0;
    var empty_streak: u32 = 0;
    while (pos < tasks.len and !syncer.isStopped()) {
        const p = syncer.currentPivot();
        const end = @min(pos + syncer.options.storage_batch, tasks.len);
        const slice = tasks[pos..end];
        var ah_buf: [32][32]u8 = undefined;
        const count = @min(slice.len, ah_buf.len);
        for (slice[0..count], 0..) |t, i| ah_buf[i] = t.account_hash;

        var res = (try syncer.client.storageRangesWithPeer(
            syncer.allocator,
            p.state_root,
            ah_buf[0..count],
            null,
            syncer.options.response_bytes,
        )) orelse {
            native_io.sleep(250 * std.time.ns_per_ms);
            continue;
        };
        defer res.ranges.deinit(syncer.allocator);

        if (res.ranges.slots.len == 0) {
            empty_streak += 1;
            if (empty_streak >= 2) {
                try syncer.repivotIfUnchanged(p.state_root);
                empty_streak = 0;
            }
            continue;
        }
        empty_streak = 0;
        const applied = try applyStorageReply(syncer, p.state_root, slice[0..count], null, res);
        if (applied.continuation) |cont| try drainSingleContractStorage(syncer, cont.task, cont.next_slot);
        pos += @max(applied.consumed, 1);
    }
}

fn refreshContractAccount(
    syncer: anytype,
    arena: std.mem.Allocator,
    state_root: [32]u8,
    account_hash: [32]u8,
) !?[32]u8 {
    const slim_rlp = (try syncer.client.fetchSingleAccount(arena, state_root, account_hash)) orelse return null;
    const acct = flat_codec.decodeAccount(slim_rlp) catch return null;
    try syncer.host.node.kv.write(&.{.{ .column = .accounts, .key = &account_hash, .value = slim_rlp }}, false);
    return acct.storage_root;
}

fn applyStorageReply(
    syncer: anytype,
    state_root: [32]u8,
    tasks: []const ContractTask,
    origin: ?[32]u8,
    res: stream_client.StorageRangesReply,
) !struct { consumed: usize, continuation: ?StorageContinuation } {
    var arena_state = std.heap.ArenaAllocator.init(syncer.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const slot_lists = res.ranges.slots;
    const n = @min(tasks.len, slot_lists.len);
    var cont: ?StorageContinuation = null;
    var all_ops = std.ArrayList(kv_mod.Op).empty;
    var total_slots_written: usize = 0;
    for (0..n) |i| {
        var task = tasks[i];
        const entries = slot_lists[i];
        const list_origin = if (i == 0) origin orelse zero_hash else zero_hash;
        const list_proof: []const []const u8 = if (i + 1 == n) res.ranges.proof else &.{};

        const leaves = try arena.alloc(snap_trie.Leaf, entries.len);
        const key_bufs = try arena.alloc([64]u8, entries.len);
        const val_bufs = try arena.alloc([32]u8, entries.len);
        const val_slices = try arena.alloc([]const u8, entries.len);
        for (entries, leaves, key_bufs, val_bufs, val_slices) |e, *lf, *kb, *vb, *vs| {
            lf.* = .{ .key = e.hash, .value = e.data };
            const scalar = stream_client.decodeSlotRlpScalar(e.data) catch {
                if (syncer.repivots.load(.monotonic) == 0) syncer.client.dropPeer(res.peer);
                if (all_ops.items.len > 0) {
                    try syncer.host.node.kv.write(all_ops.items, false);
                    _ = syncer.storage_slots_synced.fetchAdd(total_slots_written, .monotonic);
                }
                return .{ .consumed = i + 1, .continuation = null };
            };
            kb.* = flat_keys.storageKey(task.account_hash, e.hash);
            vs.* = flat_codec.encodeSlotValue(vb, scalar);
        }
        const verified = snap_trie.verifyRange(arena, task.storage_root, list_origin, leaves, list_proof) catch |err| blk: {
            if (err == error.OutOfMemory) return err;
            // `.accounts` may be from an earlier pivot (across repivots or restarts).
            // Always verify against the current `state_root`'s live account before
            // penalizing a peer; only drop the peer if its reply fails even for the
            // freshly verified storage root at `state_root`.
            const fresh_root = (try refreshContractAccount(syncer, arena, state_root, task.account_hash)) orelse continue;
            if (std.mem.eql(u8, &fresh_root, &task.storage_root)) {
                syncer.client.dropPeer(res.peer);
                continue;
            }
            task.storage_root = fresh_root;
            break :blk snap_trie.verifyRange(arena, fresh_root, list_origin, leaves, list_proof) catch |err2| {
                if (err2 == error.OutOfMemory) return err2;
                syncer.client.dropPeer(res.peer);
                continue;
            };
        };
        if (entries.len > 0) {
            try all_ops.ensureUnusedCapacity(arena, entries.len);
            for (key_bufs, val_slices) |*kb, vs| {
                all_ops.appendAssumeCapacity(.{
                    .column = .storage,
                    .key = kb,
                    .value = if (vs.len > 0) vs else null,
                });
            }
            total_slots_written += entries.len;
        }
        if (verified.more and entries.len > 0) {
            if (snap_tasks.successor(entries[entries.len - 1].hash)) |next_slot| {
                cont = .{ .task = task, .next_slot = next_slot };
            }
        }
    }
    if (all_ops.items.len > 0) {
        try syncer.host.node.kv.write(all_ops.items, false);
        _ = syncer.storage_slots_synced.fetchAdd(total_slots_written, .monotonic);
    }
    return .{ .consumed = n, .continuation = cont };
}

fn drainSingleContractStorage(syncer: anytype, initial_task: ContractTask, start_slot: [32]u8) !void {
    var task = initial_task;
    var origin = start_slot;
    var empty_streak: u32 = 0;
    while (!syncer.isStopped()) {
        syncer.maybeAdvanceStalePivot();
        const p = syncer.currentPivot();
        var res = (try syncer.client.storageRangesWithPeer(
            syncer.allocator,
            p.state_root,
            &.{task.account_hash},
            origin,
            syncer.options.response_bytes,
        )) orelse {
            native_io.sleep(250 * std.time.ns_per_ms);
            continue;
        };
        defer res.ranges.deinit(syncer.allocator);
        if (res.ranges.slots.len == 0) {
            empty_streak += 1;
            if (empty_streak >= 2) {
                try syncer.repivotIfUnchanged(p.state_root);
                empty_streak = 0;
            }
            continue;
        }
        empty_streak = 0;
        const applied = try applyStorageReply(syncer, p.state_root, &.{task}, origin, res);
        syncer.syncTelemetry();
        syncer.maybeLogProgress("storage_and_code");
        if (applied.continuation) |next| {
            task = next.task;
            origin = next.next_slot;
        } else return;
    }
    return error.Interrupted;
}

test "history: snap slot values preserve the inner RLP scalar at every byte width" {
    const messages = @import("snap_messages.zig");
    const t = std.testing;
    var prng = std.Random.DefaultPrng.init(0x36366e0);
    for (0..1024) |i| {
        const width = i % 32 + 1;
        var scalar: [32]u8 = undefined;
        prng.random().bytes(&scalar);
        scalar[0] |= 1;
        const short = width == 1 and scalar[0] < 128;
        // Hand-construct the two prefixes, independently of the RLP writer.
        var expected: [34]u8 = undefined;
        expected[0] = 0x81 + @as(u8, @intCast(width));
        expected[1] = expected[0] - 1;
        @memcpy(expected[2..][0..width], scalar[0..width]);
        const inner = expected[if (short) 2 else 1 .. width + 2];
        const outer = expected[if (short) 2 else 0 .. width + 2];
        const entry = messages.SlotEntry{ .hash = zero_hash, .data = inner };
        const reply = messages.StorageRanges{ .request_id = 1, .slots = &.{&.{entry}}, .proof = &.{} };
        const wire = try reply.encode(t.allocator);
        defer t.allocator.free(wire);
        // The only field after the last slot is an empty proof list.
        try t.expect(std.mem.endsWith(u8, wire[0 .. wire.len - 1], outer));
        var decoded = try messages.StorageRanges.decode(t.allocator, wire);
        defer decoded.deinit(t.allocator);
        const payload = decoded.slots[0][0].data;
        try t.expectEqualSlices(u8, inner, payload);
        const value = try stream_client.decodeSlotRlpScalar(payload);
        var buf: [32]u8 = undefined;
        try t.expectEqualSlices(u8, scalar[0..width], flat_codec.encodeSlotValue(&buf, value));
    }
}

test "history: snap replies refresh stale roots before penalties and batch verified writes" {
    const messages = @import("snap_messages.zig");
    const t = std.testing;
    const pivot = @as([32]u8, @splat(0x71));
    const peer = 17;
    const Client = struct {
        fresh: ?[32]u8,
        lookups: usize = 0,
        drops: usize = 0,

        fn fetchSingleAccount(self: *@This(), arena: std.mem.Allocator, root: [32]u8, key: [32]u8) !?[]const u8 {
            try t.expectEqual(pivot, root);
            try t.expectEqual(@as([32]u8, @splat(2)), key);
            self.lookups += 1;
            const live = self.fresh orelse return null;
            var buf: [flat_codec.max_account_rlp_len]u8 = undefined;
            return try arena.dupe(u8, flat_codec.encodeSlimAccount(&buf, .{ .storage_root = live }));
        }

        fn dropPeer(self: *@This(), id: u64) void {
            if (id != peer) @panic("dropped unrelated peer");
            self.drops += 1;
        }
    };
    const Sync = struct {
        allocator: std.mem.Allocator = t.allocator,
        client: Client,
        host: struct { node: struct { kv: kv_mod.KvBackend } },
        repivots: std.atomic.Value(u64),
        storage_slots_synced: std.atomic.Value(usize) = .init(0),
    };
    const State = enum { current, stale, missing, unchanged, still_invalid };
    var prng = std.Random.DefaultPrng.init(0xa5bf1a4);
    for (0..160) |i| {
        const state: State = @fromBackingInt(@intCast(i % 5));
        var mem = kv_mod.MemKv.init(t.allocator);
        defer mem.deinit();
        const kv = mem.backend();
        const scalar = prng.random().int(u256) | 1;
        var buf: [33]u8 = undefined;
        const value = flat_codec.encodeSlotRlp(&buf, scalar);
        const key: [32]u8 = @splat(@intCast(i));
        const entry = messages.SlotEntry{ .hash = key, .data = value };
        const valid = try snap_trie.root(t.allocator, &.{.{ .key = key, .value = value }});
        const empty = i % 20 >= 10;
        const actual = if (empty) snap_trie.empty_root else valid;
        const fresh: ?[32]u8 = switch (state) {
            .current, .stale => actual,
            .missing => null,
            .unchanged => zero_hash,
            .still_invalid => max_hash,
        };
        var sync = Sync{
            .client = .{ .fresh = fresh },
            .host = .{ .node = .{ .kv = kv } },
            .repivots = .init((i / 5) % 2),
        };
        // Two good accounts bracket the test account. A skipped group must
        // neither discard a preceding write nor prevent a subsequent write.
        const tasks = [_]ContractTask{
            .{ .account_hash = @splat(1), .storage_root = valid },
            .{ .account_hash = @splat(2), .storage_root = if (state == .current) actual else zero_hash },
            .{ .account_hash = @splat(3), .storage_root = valid },
        };
        const group: []const messages.SlotEntry = &.{entry};
        const response = messages.StorageRanges{
            .request_id = i,
            .slots = &.{ group, if (empty) &.{} else group, group },
            .proof = &.{},
        };
        const wire = try response.encode(t.allocator);
        defer t.allocator.free(wire);
        var decoded = try messages.StorageRanges.decode(t.allocator, wire);
        defer decoded.deinit(t.allocator);
        const result = try applyStorageReply(&sync, pivot, &tasks, null, .{ .ranges = decoded, .peer = peer });
        try t.expectEqual(tasks.len, result.consumed);
        try t.expect(result.continuation == null);
        try t.expectEqual(@as(usize, @intFromBool(state != .current)), sync.client.lookups);
        try t.expectEqual(@as(usize, @intFromBool(state == .unchanged or state == .still_invalid)), sync.client.drops);
        const stored = !empty and (state == .current or state == .stale);
        try t.expectEqual(2 + @as(usize, @intFromBool(stored)), sync.storage_slots_synced.load(.monotonic));
        const refreshed = state != .current and fresh != null;
        // Each MemKv write publishes one even generation (+2). The three
        // groups must share one storage write, plus an optional account update.
        try t.expectEqual(@as(u64, if (refreshed) 4 else 2), mem.generation.load(.acquire));
        var bytes: std.ArrayList(u8) = .empty;
        defer bytes.deinit(t.allocator);
        try t.expectEqual(refreshed, try kv.get(.accounts, &tasks[1].account_hash, &bytes, t.allocator));
        if (refreshed) try t.expectEqual(fresh.?, (try flat_codec.decodeAccount(bytes.items)).storage_root);
        for (tasks, 0..) |task, index| {
            bytes.clearRetainingCapacity();
            const row = flat_keys.storageKey(task.account_hash, key);
            const found = try kv.get(.storage, &row, &bytes, t.allocator);
            try t.expectEqual(index != 1 or stored, found);
            if (found) try t.expectEqual(scalar, try flat_codec.decodeSlotValue(bytes.items));
        }
    }
}
