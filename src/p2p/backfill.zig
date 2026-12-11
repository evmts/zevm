//! Engine-API-triggered ancestor backfill over devp2p.
//!
//! When `engine_newPayload` / `engine_forkchoiceUpdated` reference a block
//! whose ancestors the node lacks, `NodeRuntime.importEngineMissingAncestors`
//! asks this source for each missing hash. One request fetches a batch of
//! ancestors (`GetBlockHeaders(hash, n, reverse)` then `GetBlockBodies`), so
//! the following parent lookups are served from the batch.
//!
//! `fetch` runs on the Engine API thread with `runtime_mutex` held. While it
//! waits, `active` is set so peer reader threads skip work that needs the
//! runtime lock instead of blocking in front of the awaited reply.
const std = @import("std");
const portable_atomic = @import("../portable_atomic.zig");
const chain = @import("chain.zig");
const sync_link = @import("sync_link.zig");
const sync_header = @import("sync_header.zig");
const runtime_mod = @import("../node/runtime.zig");
const log = @import("../log.zig");

pub const batch_blocks: u64 = 16;
pub const request_timeout_ms: u64 = 3_000;
const max_cached_blocks: u32 = 64;
const max_peers_tried: usize = 3;

pub const Source = struct {
    allocator: std.mem.Allocator,
    link: sync_link.Link,
    active: *std.atomic.Value(bool),
    /// Fetched blocks (RLP) not yet handed to the runtime, by hash.
    cache: std.AutoHashMapUnmanaged([32]u8, []u8) = .empty,
    blocks_fetched: portable_atomic.Value(u64) = portable_atomic.Value(u64).init(0),
    requests_sent: portable_atomic.Value(u64) = portable_atomic.Value(u64).init(0),

    pub fn init(allocator: std.mem.Allocator, link: sync_link.Link, active: *std.atomic.Value(bool)) Source {
        return .{ .allocator = allocator, .link = link, .active = active };
    }

    pub fn deinit(self: *Source) void {
        self.clearCache();
        self.cache.deinit(self.allocator);
    }

    fn clearCache(self: *Source) void {
        var it = self.cache.valueIterator();
        while (it.next()) |block| self.allocator.free(block.*);
        self.cache.clearRetainingCapacity();
    }

    pub fn runtimeHook(self: *Source) runtime_mod.EngineAncestorSource {
        return .{ .ctx = self, .fetch = fetch };
    }

    fn fetch(ctx: *anyopaque, allocator: std.mem.Allocator, hash: [32]u8) anyerror!?[]u8 {
        const self: *Source = @ptrCast(@alignCast(ctx));
        if (self.take(allocator, hash)) |cached| return try cached;
        if (self.cache.count() > max_cached_blocks) self.clearCache();
        self.active.store(true, .seq_cst);
        defer self.active.store(false, .seq_cst);
        var ids: [16]u64 = undefined;
        const peers = self.link.peers(false, &ids);
        for (peers[0..@min(peers.len, max_peers_tried)]) |peer| {
            self.fetchBatch(peer, hash) catch |err| switch (err) {
                error.OutOfMemory => return err,
                else => {
                    log.debug(.p2p, "backfill_peer_failed peer={} error={s}", .{ peer, @errorName(err) });
                    continue;
                },
            };
            if (self.take(allocator, hash)) |cached| return try cached;
        }
        return null;
    }

    fn take(self: *Source, allocator: std.mem.Allocator, hash: [32]u8) ?(error{OutOfMemory}![]u8) {
        const entry = self.cache.fetchRemove(hash) orelse return null;
        defer self.allocator.free(entry.value);
        return allocator.dupe(u8, entry.value);
    }

    /// Fetches `hash` and up to `batch_blocks - 1` ancestors from one peer
    /// and caches every block whose header chain and body verify.
    fn fetchBatch(self: *Source, peer: u64, hash: [32]u8) !void {
        _ = self.requests_sent.fetchAdd(1, .seq_cst);
        var headers = (try self.link.fetchHeaders(
            self.allocator,
            peer,
            .{ .hash = hash },
            batch_blocks,
            true,
            request_timeout_ms,
        )) orelse return error.NoReply;
        defer headers.deinit(self.allocator);
        const raws = headers.items.items;
        if (raws.len == 0) return error.UnknownBlock;

        // Descending chain: raws[0] is `hash`, each next one is its parent.
        const hashes = try self.allocator.alloc([32]u8, raws.len);
        defer self.allocator.free(hashes);
        var expected = hash;
        for (raws, hashes) |raw, *slot| {
            const info = try sync_header.parse(raw);
            if (!std.mem.eql(u8, &info.hash, &expected)) return error.UnlinkedHeaders;
            slot.* = info.hash;
            expected = info.parent_hash;
        }

        var bodies = (try self.link.fetchBodies(self.allocator, peer, hashes, request_timeout_ms)) orelse
            return error.NoReply;
        defer bodies.deinit(self.allocator);
        const count = @min(raws.len, bodies.items.items.len);
        for (raws[0..count], bodies.items.items[0..count], hashes[0..count]) |raw, body, block_hash| {
            if (!try chain.bodyMatchesHeader(self.allocator, raw, body)) return error.BodyMismatch;
            const block_rlp = try chain.assembleBlock(self.allocator, raw, body);
            errdefer self.allocator.free(block_rlp);
            const slot = try self.cache.getOrPut(self.allocator, block_hash);
            if (slot.found_existing) self.allocator.free(slot.value_ptr.*);
            slot.value_ptr.* = block_rlp;
            _ = self.blocks_fetched.fetchAdd(1, .seq_cst);
        }
    }
};
