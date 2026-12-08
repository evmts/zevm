//! Request/response rendezvous for callers that wait synchronously on one
//! peer reply (engine ancestor backfill, snap state sync). The waiting thread
//! reserves a request id, sends the request, and blocks in `wait`; the peer's
//! reader thread hands the reply over with `deliver`.
//!
//! Mailbox ids carry `id_flag` so the service can route a reply either here
//! or to the block downloader, whose request ids never set that bit.
const std = @import("std");
const native_io = @import("../platform/native/io.zig");

pub const id_flag: u64 = 1 << 62;

pub const Reply = struct {
    peer: u64,
    /// Owned by the receiver of the reply.
    data: []u8,
};

const Slot = struct {
    peer: u64,
    data: ?[]u8 = null,
};

pub const Mailbox = struct {
    allocator: std.mem.Allocator,
    mutex: native_io.Mutex = .{},
    cond: native_io.Condition = .{},
    slots: std.AutoHashMapUnmanaged(u64, Slot) = .empty,
    next: u64 = 1,
    /// Callers currently blocked in `wait`.
    waiters: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),

    pub fn init(allocator: std.mem.Allocator) Mailbox {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *Mailbox) void {
        var it = self.slots.valueIterator();
        while (it.next()) |slot| {
            if (slot.data) |data| self.allocator.free(data);
        }
        self.slots.deinit(self.allocator);
    }

    pub fn isMailboxId(request_id: u64) bool {
        return request_id & id_flag != 0;
    }

    /// Reserves a request id whose reply must come from `peer`.
    pub fn reserve(self: *Mailbox, peer: u64) !u64 {
        self.mutex.lock();
        defer self.mutex.unlock();
        const request_id = id_flag | self.next;
        try self.slots.put(self.allocator, request_id, .{ .peer = peer });
        self.next += 1;
        return request_id;
    }

    /// Called by reader threads. Returns false for unknown ids, replies from
    /// the wrong peer, and duplicates.
    pub fn deliver(self: *Mailbox, request_id: u64, peer: u64, data: []const u8) bool {
        self.mutex.lock();
        defer self.mutex.unlock();
        const slot = self.slots.getPtr(request_id) orelse return false;
        if (slot.peer != peer or slot.data != null) return false;
        slot.data = self.allocator.dupe(u8, data) catch return false;
        self.cond.broadcast();
        return true;
    }

    /// Waits up to `timeout_ms` for the reply and releases the reservation.
    pub fn wait(self: *Mailbox, request_id: u64, timeout_ms: u64) ?Reply {
        std.debug.assert(isMailboxId(request_id));
        _ = self.waiters.fetchAdd(1, .seq_cst);
        defer _ = self.waiters.fetchSub(1, .seq_cst);
        self.mutex.lock();
        defer self.mutex.unlock();
        var timer = native_io.Timer.start() catch return self.take(request_id);
        const budget_ns = timeout_ms * std.time.ns_per_ms;
        while (true) {
            const slot = self.slots.getPtr(request_id) orelse return null;
            if (slot.data != null) break;
            const elapsed = timer.read();
            if (elapsed >= budget_ns) break;
            self.cond.timedWait(&self.mutex, budget_ns - elapsed) catch break;
        }
        return self.take(request_id);
    }

    fn take(self: *Mailbox, request_id: u64) ?Reply {
        const entry = self.slots.fetchRemove(request_id) orelse return null;
        const data = entry.value.data orelse return null;
        return .{ .peer = entry.value.peer, .data = data };
    }

    /// Drops a reservation whose request was never sent.
    pub fn cancel(self: *Mailbox, request_id: u64) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        if (self.slots.fetchRemove(request_id)) |entry| {
            if (entry.value.data) |data| self.allocator.free(data);
        }
    }
};

test "p2p sync mailbox: reply reaches the waiter, wrong peer and timeouts do not" {
    const allocator = std.testing.allocator;
    var mailbox = Mailbox.init(allocator);
    defer mailbox.deinit();

    const id = try mailbox.reserve(7);
    try std.testing.expect(Mailbox.isMailboxId(id));
    try std.testing.expect(!mailbox.deliver(id, 8, "x"));
    try std.testing.expect(!mailbox.deliver(id + 1, 7, "x"));
    const Sender = struct {
        fn run(box: *Mailbox, request_id: u64) void {
            native_io.sleep(20 * std.time.ns_per_ms);
            _ = box.deliver(request_id, 7, "reply");
        }
    };
    const thread = try std.Thread.spawn(.{}, Sender.run, .{ &mailbox, id });
    const reply = mailbox.wait(id, 5_000).?;
    thread.join();
    defer allocator.free(reply.data);
    try std.testing.expectEqualStrings("reply", reply.data);
    try std.testing.expect(!mailbox.deliver(id, 7, "late"));

    const lost = try mailbox.reserve(7);
    try std.testing.expect(mailbox.wait(lost, 30) == null);
    try std.testing.expectEqual(@as(u32, 0), mailbox.waiters.load(.seq_cst));
    const unsent = try mailbox.reserve(7);
    try std.testing.expect(mailbox.deliver(unsent, 7, "kept"));
    mailbox.cancel(unsent);
    try std.testing.expectEqual(@as(u32, 0), mailbox.slots.count());
}
