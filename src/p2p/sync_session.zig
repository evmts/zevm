//! Download state of one sync session (see `sync_scheduler.zig`): the header
//! chunks between the common ancestor and the anchor, and one slot per block.
//!
//! Headers are verified top-down: the chunk that ends at the anchor must hash
//! to the anchor hash, and each chunk below must end at the parent hash of the
//! chunk above. Only verified headers get body requests, and bodies are only
//! fetched inside a window above the import cursor to bound memory.
const std = @import("std");
const sync_peers = @import("sync_peers.zig");
const sync_ancestor = @import("sync_ancestor.zig");
const sync_header = @import("sync_header.zig");

pub const Phase = enum { ancestor, anchor, download };

/// Bodies are requested only for the next `body_window` blocks to import.
pub const body_window: usize = 512;

pub const ChunkState = enum { pending, requested, delivered, verified };

pub const Chunk = struct {
    first: u64,
    count: u64,
    state: ChunkState = .pending,
    peer: sync_peers.PeerId = 0,
    raws: [][]u8 = &.{},

    fn last(self: Chunk) u64 {
        return self.first + self.count - 1;
    }

    fn freeRaws(self: *Chunk, allocator: std.mem.Allocator) void {
        for (self.raws) |raw| allocator.free(raw);
        allocator.free(self.raws);
        self.raws = &.{};
    }
};

pub const SlotState = enum { no_header, pending, requested, ready, imported };

pub const Slot = struct {
    hash: [32]u8 = @as([32]u8, @splat(0)),
    header: []u8 = &.{},
    body: ?[]u8 = null,
    state: SlotState = .no_header,
};

/// `other_branch`: a well-formed chunk that does not hash to the expected
/// block, delivered by a peer on another branch. `detached`: the verified
/// chain does not reach the common ancestor (or no peer agreed with the anchor).
pub const VerifyResult = union(enum) { ok, other_branch: sync_peers.PeerId, detached };

pub const StoreResult = enum {
    stored,
    /// The request is no longer open (late or duplicate reply).
    stale,
    /// Fewer headers than requested: the peer does not have the range.
    short,
    /// Headers that are not a linked run at the requested numbers.
    malformed,
};

pub const Run = struct { first: usize, count: usize };

pub const Session = struct {
    /// Unique per scheduler; peers that cannot serve this session carry it in `skip_session`.
    id: u64,
    /// Local head and finalized block when the session started.
    local_head: u64,
    finalized: u64 = 0,
    target_peer: sync_peers.PeerId,
    target_hash: [32]u8,
    target_number: u64,
    search: sync_ancestor.Search,
    phase: Phase = .ancestor,
    probe_outstanding: bool = false,
    base: u64 = 0,
    base_hash: [32]u8 = @as([32]u8, @splat(0)),
    chunks: []Chunk = &.{},
    slots: []Slot = &.{},
    /// Chunks `[0, unverified)` still await top-down verification.
    unverified: usize = 0,
    expected_hash: [32]u8 = @as([32]u8, @splat(0)),
    next_import: usize = 0,

    pub fn deinit(self: *Session, allocator: std.mem.Allocator) void {
        for (self.chunks) |*chunk| chunk.freeRaws(allocator);
        allocator.free(self.chunks);
        for (self.slots) |*slot| {
            allocator.free(slot.header);
            if (slot.body) |body| allocator.free(body);
        }
        allocator.free(self.slots);
        self.chunks = &.{};
        self.slots = &.{};
    }

    /// Lays out chunks and slots for `(base, target_number]`.
    pub fn beginDownload(self: *Session, allocator: std.mem.Allocator, header_batch: u64) !void {
        std.debug.assert(self.target_number > self.base and header_batch > 0);
        const total = self.target_number - self.base;
        const chunk_count = std.math.cast(usize, (total + header_batch - 1) / header_batch) orelse
            return error.OutOfMemory;
        const chunks = try allocator.alloc(Chunk, chunk_count);
        errdefer allocator.free(chunks);
        const slots = try allocator.alloc(Slot, std.math.cast(usize, total) orelse return error.OutOfMemory);
        @memset(slots, .{});
        for (chunks, 0..) |*chunk, index| {
            const first = self.base + 1 + index * header_batch;
            chunk.* = .{ .first = first, .count = @min(header_batch, self.target_number - first + 1) };
        }
        std.debug.assert(chunks[chunk_count - 1].last() == self.target_number);
        self.chunks = chunks;
        self.slots = slots;
        self.unverified = chunk_count;
        self.expected_hash = self.target_hash;
        self.phase = .download;
    }

    /// Reserves the highest pending chunk `peer` can serve.
    pub fn takeChunk(self: *Session, peer_head: u64, peer: sync_peers.PeerId) ?usize {
        var index = self.chunks.len;
        while (index > 0) {
            index -= 1;
            const chunk = &self.chunks[index];
            if (chunk.state != .pending or chunk.last() > peer_head) continue;
            chunk.state = .requested;
            chunk.peer = peer;
            return index;
        }
        return null;
    }

    pub fn releaseChunk(self: *Session, index: usize) void {
        if (index >= self.chunks.len) return;
        if (self.chunks[index].state == .requested) self.chunks[index].state = .pending;
    }

    /// Stores a delivered chunk when it is a complete linked run.
    pub fn storeChunk(
        self: *Session,
        allocator: std.mem.Allocator,
        index: usize,
        peer: sync_peers.PeerId,
        headers: []const []const u8,
    ) !StoreResult {
        if (index >= self.chunks.len) return .stale;
        const chunk = &self.chunks[index];
        if (chunk.state != .requested or chunk.peer != peer) return .stale;
        if (headers.len < chunk.count) return .short;
        if (headers.len > chunk.count) return .malformed;
        _ = sync_header.checkRun(headers, chunk.first) catch return .malformed;
        const raws = try allocator.alloc([]u8, headers.len);
        var copied: usize = 0;
        errdefer {
            for (raws[0..copied]) |raw| allocator.free(raw);
            allocator.free(raws);
        }
        for (headers, raws) |header, *raw| {
            raw.* = try allocator.dupe(u8, header);
            copied += 1;
        }
        chunk.raws = raws;
        chunk.state = .delivered;
        return .stored;
    }

    /// True while the session still needs data only a peer can provide.
    pub fn needsPeers(self: *const Session) bool {
        if (self.phase != .download or self.unverified > 0) return true;
        for (self.slots[self.next_import..]) |slot| {
            if (slot.state != .ready) return true;
        }
        return false;
    }

    /// Verifies delivered chunks from the anchor downwards and turns their
    /// headers into body-fetchable slots. The deliverer of every chunk that
    /// verified in this call is appended to `verified_by`.
    pub fn verify(
        self: *Session,
        allocator: std.mem.Allocator,
        verified_by: *std.ArrayListUnmanaged(sync_peers.PeerId),
    ) !VerifyResult {
        while (self.unverified > 0 and self.chunks[self.unverified - 1].state == .delivered) {
            const chunk = &self.chunks[self.unverified - 1];
            const last_info = try sync_header.parse(chunk.raws[chunk.raws.len - 1]);
            if (!std.mem.eql(u8, &last_info.hash, &self.expected_hash)) {
                chunk.freeRaws(allocator);
                chunk.state = .pending;
                return .{ .other_branch = chunk.peer };
            }
            const first_info = try sync_header.parse(chunk.raws[0]);
            try verified_by.append(allocator, chunk.peer);
            const offset: usize = @intCast(chunk.first - self.base - 1);
            for (chunk.raws, self.slots[offset .. offset + chunk.raws.len]) |raw, *slot| {
                std.debug.assert(slot.state == .no_header);
                slot.* = .{ .hash = (try sync_header.parse(raw)).hash, .header = raw, .state = .pending };
            }
            allocator.free(chunk.raws);
            chunk.raws = &.{};
            chunk.state = .verified;
            self.expected_hash = first_info.parent_hash;
            self.unverified -= 1;
        }
        if (self.unverified == 0 and !std.mem.eql(u8, &self.expected_hash, &self.base_hash)) return .detached;
        return .ok;
    }

    /// Reserves a contiguous run of pending bodies inside the import window.
    pub fn takeBodies(self: *Session, peer_head: u64, max: usize) ?Run {
        if (self.unverified != 0) return null;
        const limit = @min(self.slots.len, self.next_import + body_window);
        var first = self.next_import;
        while (first < limit and self.slots[first].state != .pending) first += 1;
        if (first >= limit or self.base + 1 + first > peer_head) return null;
        var count: usize = 0;
        while (first + count < limit and count < max) : (count += 1) {
            const slot = &self.slots[first + count];
            if (slot.state != .pending or self.base + 1 + first + count > peer_head) break;
            slot.state = .requested;
        }
        std.debug.assert(count > 0);
        return .{ .first = first, .count = count };
    }

    pub fn releaseBodies(self: *Session, first: usize, count: usize) void {
        if (first >= self.slots.len) return;
        for (self.slots[first..@min(self.slots.len, first + count)]) |*slot| {
            if (slot.state == .requested) slot.state = .pending;
        }
    }

    /// Frees the block at the import cursor and advances it.
    pub fn finishSlot(self: *Session, allocator: std.mem.Allocator) void {
        std.debug.assert(self.next_import < self.slots.len);
        const slot = &self.slots[self.next_import];
        std.debug.assert(slot.state == .ready);
        allocator.free(slot.header);
        if (slot.body) |body| allocator.free(body);
        slot.* = .{ .hash = slot.hash, .state = .imported };
        self.next_import += 1;
    }
};
