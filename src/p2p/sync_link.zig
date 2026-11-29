//! Synchronous request/reply access to connected peers, on top of the
//! service's send path and `sync_mailbox.Mailbox`. Used by callers that own a
//! thread and want "ask one peer, wait for the answer": engine ancestor
//! backfill and snap state sync.
const std = @import("std");
const eth68 = @import("eth68.zig");
const snap_messages = @import("snap_messages.zig");
const sync_mailbox = @import("sync_mailbox.zig");

pub const Code = union(enum) { eth: eth68.MessageCode, snap: snap_messages.MessageCode };

pub const Link = struct {
    ctx: *anyopaque,
    mailbox: *sync_mailbox.Mailbox,
    sendFn: *const fn (ctx: *anyopaque, peer: u64, code: Code, data: []const u8) bool,
    peersFn: *const fn (ctx: *anyopaque, snap_only: bool, out: []u64) usize,
    dropFn: *const fn (ctx: *anyopaque, peer: u64) void,

    /// Live peer ids, written into `out`.
    pub fn peers(self: Link, snap_only: bool, out: []u64) []u64 {
        return out[0..self.peersFn(self.ctx, snap_only, out)];
    }

    pub fn drop(self: Link, peer: u64) void {
        self.dropFn(self.ctx, peer);
    }

    pub fn reserve(self: Link, peer: u64) !u64 {
        return self.mailbox.reserve(peer);
    }

    /// Sends `payload` (already carrying `request_id`) and waits for the
    /// reply. Returns the caller-owned reply payload, or null on timeout or
    /// when the peer is gone.
    pub fn exchange(
        self: Link,
        peer: u64,
        request_id: u64,
        code: Code,
        payload: []const u8,
        timeout_ms: u64,
    ) ?[]u8 {
        if (!self.sendFn(self.ctx, peer, code, payload)) {
            self.mailbox.cancel(request_id);
            return null;
        }
        const reply = self.mailbox.wait(request_id, timeout_ms) orelse return null;
        std.debug.assert(reply.peer == peer);
        return reply.data;
    }

    /// `GetBlockHeaders` round trip. Null means no (valid) answer in time.
    pub fn fetchHeaders(
        self: Link,
        allocator: std.mem.Allocator,
        peer: u64,
        origin: eth68.HeaderOrigin,
        amount: u64,
        reverse: bool,
        timeout_ms: u64,
    ) !?eth68.BlockHeaders {
        const request_id = try self.reserve(peer);
        const req = eth68.GetBlockHeaders{
            .request_id = request_id,
            .origin = origin,
            .amount = amount,
            .skip = 0,
            .reverse = reverse,
        };
        const bytes = req.encode(allocator) catch |err| {
            self.mailbox.cancel(request_id);
            return err;
        };
        defer allocator.free(bytes);
        const reply = self.exchange(peer, request_id, .{ .eth = .get_block_headers }, bytes, timeout_ms) orelse
            return null;
        defer allocator.free(reply);
        const decoded = eth68.BlockHeaders.decode(allocator, reply) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => return null,
        };
        return decoded;
    }

    /// `GetBlockBodies` round trip. Null means no (valid) answer in time.
    pub fn fetchBodies(
        self: Link,
        allocator: std.mem.Allocator,
        peer: u64,
        hashes: []const [32]u8,
        timeout_ms: u64,
    ) !?eth68.BlockBodies {
        const request_id = try self.reserve(peer);
        const req = eth68.GetBlockBodies{ .request_id = request_id, .hashes = hashes };
        const bytes = req.encode(allocator) catch |err| {
            self.mailbox.cancel(request_id);
            return err;
        };
        defer allocator.free(bytes);
        const reply = self.exchange(peer, request_id, .{ .eth = .get_block_bodies }, bytes, timeout_ms) orelse
            return null;
        defer allocator.free(reply);
        const decoded = eth68.BlockBodies.decode(allocator, reply) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => return null,
        };
        return decoded;
    }
};
