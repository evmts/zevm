//! Intrusive doubly linked list of queued `Job`s, one per scheduling class.
//! The jobs are caller-owned, so linking and unlinking never allocate.
const std = @import("std");
const executor_mod = @import("../executor.zig");

pub const ReadyList = struct {
    head: ?*executor_mod.Job = null,
    tail: ?*executor_mod.Job = null,

    pub fn append(self: *ReadyList, job: *executor_mod.Job) void {
        job.prev = self.tail;
        job.next = null;
        if (self.tail) |tail| tail.next = job else self.head = job;
        self.tail = job;
    }

    pub fn remove(self: *ReadyList, job: *executor_mod.Job) void {
        if (job.prev) |prev| prev.next = job.next else self.head = job.next;
        if (job.next) |next| next.prev = job.prev else self.tail = job.prev;
        job.prev = null;
        job.next = null;
    }
};

test "ReadyList appends in order and removes from any position" {
    var jobs = [_]executor_mod.Job{.{}} ** 3;
    var list = ReadyList{};
    for (&jobs) |*job| list.append(job);
    try std.testing.expectEqual(&jobs[0], list.head.?);
    try std.testing.expectEqual(&jobs[2], list.tail.?);

    list.remove(&jobs[1]);
    try std.testing.expectEqual(&jobs[2], jobs[0].next.?);
    try std.testing.expectEqual(&jobs[0], jobs[2].prev.?);
    list.remove(&jobs[0]);
    list.remove(&jobs[2]);
    try std.testing.expect(list.head == null and list.tail == null);
}
