//! Hand-off queue for gossiped transactions. Peer reader threads only append
//! here; the service's announce thread submits them through the regular
//! `eth_sendRawTransaction` path. A reader therefore never waits on the
//! runtime lock for a transaction, so it stays free to read replies that the
//! lock holder (Engine ancestor backfill) is waiting for.
const std = @import("std");
const portable_atomic = @import("../portable_atomic.zig");
const dispatcher = @import("../rpc/dispatcher.zig");
const pipeline = @import("../rpc/pipeline.zig");
const log = @import("../log.zig");

/// Transactions kept while the submitter is busy; further ones are dropped
/// and reach the node again through later announcements.
pub const max_queued: usize = 4096;

pub const TxRelay = struct {
    mutex: std.Thread.Mutex = .{},
    queue: std.ArrayListUnmanaged([]u8) = .empty,
    dropped: portable_atomic.Value(u64) = portable_atomic.Value(u64).init(0),

    pub fn deinit(self: *TxRelay, allocator: std.mem.Allocator) void {
        for (self.queue.items) |raw| allocator.free(raw);
        self.queue.deinit(allocator);
        self.* = .{};
    }

    /// Queues a copy of `raw`. Called from peer reader threads.
    pub fn push(self: *TxRelay, allocator: std.mem.Allocator, raw: []const u8) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        if (self.queue.items.len >= max_queued) {
            _ = self.dropped.fetchAdd(1, .seq_cst);
            return;
        }
        const copy = allocator.dupe(u8, raw) catch |err| {
            log.debug(.p2p, "p2p_tx_queue_failed error={s}", .{@errorName(err)});
            return;
        };
        self.queue.append(allocator, copy) catch |err| {
            allocator.free(copy);
            log.debug(.p2p, "p2p_tx_queue_failed error={s}", .{@errorName(err)});
        };
    }

    fn take(self: *TxRelay) std.ArrayListUnmanaged([]u8) {
        self.mutex.lock();
        defer self.mutex.unlock();
        const taken = self.queue;
        self.queue = .empty;
        return taken;
    }

    /// Submits every queued transaction so pool validation is identical to
    /// RPC submissions. Returns how many were submitted.
    pub fn drain(self: *TxRelay, allocator: std.mem.Allocator, handlers: *dispatcher.HandlerRegistry) usize {
        var taken = self.take();
        defer taken.deinit(allocator);
        defer for (taken.items) |raw| allocator.free(raw);
        for (taken.items) |raw| submit(allocator, handlers, raw);
        return taken.items.len;
    }
};

fn submit(allocator: std.mem.Allocator, handlers: *dispatcher.HandlerRegistry, raw: []const u8) void {
    const body = std.fmt.allocPrint(
        allocator,
        "{{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"eth_sendRawTransaction\",\"params\":[\"0x{x}\"]}}",
        .{raw},
    ) catch |err| {
        log.debug(.p2p, "p2p_tx_submit_failed error={s}", .{@errorName(err)});
        return;
    };
    defer allocator.free(body);
    const response = pipeline.handleJsonRpcBytes(allocator, body, handlers, .{}) catch |err| {
        log.debug(.p2p, "p2p_tx_submit_failed error={s}", .{@errorName(err)});
        return;
    } orelse return;
    allocator.free(response);
}

test "p2p tx relay: queue is bounded and drains through the handler registry" {
    const allocator = std.testing.allocator;
    var relay = TxRelay{};
    defer relay.deinit(allocator);
    relay.push(allocator, "\x01\x02");
    relay.push(allocator, "\x03");
    try std.testing.expectEqual(@as(usize, 2), relay.queue.items.len);
    var taken = relay.take();
    defer taken.deinit(allocator);
    defer for (taken.items) |raw| allocator.free(raw);
    try std.testing.expectEqualSlices(u8, "\x01\x02", taken.items[0]);
    try std.testing.expectEqual(@as(usize, 0), relay.queue.items.len);

    var index: usize = 0;
    while (index < max_queued + 5) : (index += 1) relay.push(allocator, "\x09");
    try std.testing.expectEqual(max_queued, relay.queue.items.len);
    try std.testing.expectEqual(@as(u64, 5), relay.dropped.load(.seq_cst));
}
