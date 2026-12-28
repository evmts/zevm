const std = @import("std");
const native_io = @import("platform/native/io.zig");
const primitives = @import("primitives");
const guillotine_mini = @import("guillotine_mini");

/// Hardhat `console.sol` target: `0x000000000000000000636f6e736f6c652e6c6f67` (ASCII "console.log").
pub const ADDRESS = primitives.Address{ .bytes = .{
    0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x63,
    0x6f, 0x6e, 0x73, 0x6f, 0x6c, 0x65, 0x2e, 0x6c, 0x6f, 0x67,
} };

pub const DEFAULT_CAPACITY: usize = 4096;
/// Maximum bytes captured per console.log entry to bound memory usage against
/// adversarial calldata DoS. Oversized entries are truncated to this limit.
pub const MAX_ENTRY_BYTES: usize = 64 * 1024;

/// Node-owned O(1) circular FIFO ring buffer of raw calldata sent to the Hardhat
/// console address. When full, the oldest entry is overwritten in O(1).
pub const ConsoleLogBuffer = struct {
    allocator: std.mem.Allocator,
    capacity: usize = DEFAULT_CAPACITY,
    mutex: native_io.Mutex = .{},
    slots: std.ArrayList([]u8) = .empty,
    head: usize = 0,
    count: usize = 0,

    pub const Drained = struct {
        allocator: std.mem.Allocator,
        entries: std.ArrayList([]u8),

        pub fn deinit(self: *Drained) void {
            for (self.entries.items) |entry| self.allocator.free(entry);
            self.entries.deinit(self.allocator);
        }
    };

    pub fn init(allocator: std.mem.Allocator) ConsoleLogBuffer {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *ConsoleLogBuffer) void {
        var drained = self.drain();
        drained.deinit();
    }

    /// Records one console call. Capture is best effort: an allocation failure
    /// drops the entry instead of failing the EVM call. Payloads larger than
    /// `MAX_ENTRY_BYTES` are truncated.
    pub fn record(self: *ConsoleLogBuffer, calldata: []const u8) void {
        if (self.capacity == 0) return;
        const capped = calldata[0..@min(calldata.len, MAX_ENTRY_BYTES)];
        const copy = self.allocator.dupe(u8, capped) catch return;

        self.mutex.lock();
        defer self.mutex.unlock();

        const cap = self.capacity;
        if (cap == 0) {
            self.allocator.free(copy);
            return;
        }

        // Keep exactly one physical slot per live item. On shrink, rotate
        // the newest cap entries to the front before freeing the old prefix.
        // A full-ring overwrite below can then advance modulo the new length.
        std.debug.assert(self.slots.items.len == self.count);
        if (self.count > cap) {
            const start = if (self.head >= cap) self.head - cap else self.count - (cap - self.head);
            std.mem.rotate([]u8, self.slots.items, start);
            for (self.slots.items[cap..]) |entry| self.allocator.free(entry);
            self.slots.items.len = cap;
            self.count = cap;
            self.head = 0;
        }

        if (self.count < cap) {
            // If capacity grew after wrap-around, linearize before appending.
            if (self.head != 0) {
                std.mem.rotate([]u8, self.slots.items, self.head);
                self.head = 0;
            }
            self.slots.append(self.allocator, copy) catch {
                self.allocator.free(copy);
                return;
            };
            self.count += 1;
        } else {
            // Ring is full: O(1) overwrite of the oldest slot.
            self.allocator.free(self.slots.items[self.head]);
            self.slots.items[self.head] = copy;
            self.head = (self.head + 1) % self.slots.items.len;
        }
    }

    pub fn len(self: *ConsoleLogBuffer) usize {
        self.mutex.lock();
        defer self.mutex.unlock();
        return self.count;
    }

    /// Removes and returns every captured entry in FIFO order without allocating.
    /// Caller calls `deinit`.
    pub fn drain(self: *ConsoleLogBuffer) Drained {
        self.mutex.lock();
        defer self.mutex.unlock();
        var entries = self.slots;
        const head = self.head;
        const count = self.count;
        self.slots = .empty;
        self.head = 0;
        self.count = 0;

        if (count == 0) {
            entries.deinit(self.allocator);
            entries = .empty;
        } else {
            if (head != 0) {
                std.mem.rotate([]u8, entries.items, head);
            }
            entries.items.len = count;
        }
        return .{ .allocator = self.allocator, .entries = entries };
    }

    /// EVM hook: a call to `ADDRESS` succeeds with empty output, uses no gas, and records calldata.
    pub fn precompileOverride(self: *ConsoleLogBuffer) guillotine_mini.PrecompileOverride {
        return .{
            .address = ADDRESS,
            .execute = executeCapture,
            .context = self,
        };
    }

    fn executeCapture(
        ctx: ?*anyopaque,
        allocator: std.mem.Allocator,
        input: []const u8,
        gas_limit: u64,
    ) anyerror!guillotine_mini.PrecompileOutput {
        _ = allocator;
        _ = gas_limit;
        const self: *ConsoleLogBuffer = @ptrCast(@alignCast(ctx.?));
        self.record(input);
        return .{ .output = &.{}, .gas_used = 0, .success = true };
    }
};

test "console address matches the Hardhat console.log address" {
    const expected = try primitives.Address.fromHex("0x000000000000000000636f6e736f6c652e6c6f67");
    try std.testing.expect(ADDRESS.equals(expected));
    try std.testing.expectEqualSlices(u8, "console.log", ADDRESS.bytes[9..]);
}

test "ConsoleLogBuffer drains entries in FIFO order and clears" {
    var buffer = ConsoleLogBuffer.init(std.testing.allocator);
    defer buffer.deinit();

    buffer.record(&.{ 0x01, 0x02 });
    buffer.record(&.{});
    buffer.record(&.{0x03});

    var drained = buffer.drain();
    defer drained.deinit();
    try std.testing.expectEqual(@as(usize, 3), drained.entries.items.len);
    try std.testing.expectEqualSlices(u8, &.{ 0x01, 0x02 }, drained.entries.items[0]);
    try std.testing.expectEqualSlices(u8, &.{}, drained.entries.items[1]);
    try std.testing.expectEqualSlices(u8, &.{0x03}, drained.entries.items[2]);
    try std.testing.expectEqual(@as(usize, 0), buffer.len());
}

test "ConsoleLogBuffer drops the oldest entry when full across multiple wrap-arounds" {
    var buffer = ConsoleLogBuffer.init(std.testing.allocator);
    defer buffer.deinit();
    buffer.capacity = 3;

    for (1..10) |i| {
        const byte = [_]u8{@intCast(i)};
        buffer.record(&byte);
    }

    var drained = buffer.drain();
    defer drained.deinit();
    try std.testing.expectEqual(@as(usize, 3), drained.entries.items.len);
    try std.testing.expectEqualSlices(u8, &.{7}, drained.entries.items[0]);
    try std.testing.expectEqualSlices(u8, &.{8}, drained.entries.items[1]);
    try std.testing.expectEqualSlices(u8, &.{9}, drained.entries.items[2]);
}

test "ConsoleLogBuffer truncates oversized entries to MAX_ENTRY_BYTES" {
    const allocator = std.testing.allocator;
    var buffer = ConsoleLogBuffer.init(allocator);
    defer buffer.deinit();

    const huge = try allocator.alloc(u8, MAX_ENTRY_BYTES + 1024);
    defer allocator.free(huge);
    @memset(huge, 0xab);
    huge[0] = 0x11;
    huge[MAX_ENTRY_BYTES - 1] = 0x22;

    buffer.record(huge);

    var drained = buffer.drain();
    defer drained.deinit();
    try std.testing.expectEqual(@as(usize, 1), drained.entries.items.len);
    try std.testing.expectEqual(MAX_ENTRY_BYTES, drained.entries.items[0].len);
    try std.testing.expectEqual(@as(u8, 0x11), drained.entries.items[0][0]);
    try std.testing.expectEqual(@as(u8, 0x22), drained.entries.items[0][MAX_ENTRY_BYTES - 1]);
}

test "ConsoleLogBuffer precompile override succeeds with empty output and records calldata" {
    var buffer = ConsoleLogBuffer.init(std.testing.allocator);
    defer buffer.deinit();

    const override = buffer.precompileOverride();
    try std.testing.expect(override.address.equals(ADDRESS));
    const output = try override.execute(override.context, std.testing.allocator, &.{ 0xf8, 0x2c, 0x50, 0xf1 }, 100);
    try std.testing.expect(output.success);
    try std.testing.expectEqual(@as(usize, 0), output.output.len);
    try std.testing.expectEqual(@as(u64, 0), output.gas_used);
    try std.testing.expectEqual(@as(usize, 1), buffer.len());
}

test "history: console FIFO retains exactly the newest entries after shrink and regrowth" {
    const allocator = std.testing.allocator;
    var prng = std.Random.DefaultPrng.init(0xd16e2f6);
    for (0..64) |_| {
        var ring = ConsoleLogBuffer.init(allocator);
        defer ring.deinit();
        var model = std.ArrayList(u8).empty;
        defer model.deinit(allocator);
        for (0..48) |step| {
            const capacity = switch (step) {
                0...5 => @as(usize, 4),
                6 => @as(usize, 2),
                7 => @as(usize, 7),
                else => 1 + prng.random().uintLessThan(usize, 16),
            };
            ring.capacity = capacity;
            const payload = [_]u8{@intCast(step)};
            ring.record(&payload);
            try model.append(allocator, payload[0]);
            while (model.items.len > capacity) _ = model.orderedRemove(0);
            try std.testing.expectEqual(model.items.len, ring.len());
            // Only live entries participate in modulo indexing.
            try std.testing.expectEqual(ring.count, ring.slots.items.len);
            for (model.items, 0..) |expected, index| {
                const slot = (ring.head + index) % ring.slots.items.len;
                try std.testing.expectEqualSlices(u8, &.{expected}, ring.slots.items[slot]);
            }
        }
        var drained = ring.drain();
        defer drained.deinit();
        try std.testing.expectEqual(model.items.len, drained.entries.items.len);
        for (model.items, drained.entries.items) |expected, actual| {
            try std.testing.expectEqualSlices(u8, &.{expected}, actual);
        }
        try std.testing.expectEqual(@as(usize, 0), ring.len());
    }
}

test "history: full-ring overwrite allocates only the payload and drain allocates nothing" {
    var counting = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var ring = ConsoleLogBuffer.init(counting.allocator());
    defer ring.deinit();
    ring.capacity = 17;
    for (0..ring.capacity) |_| ring.record("warm");
    const slots = ring.slots.items.ptr;
    const before = counting.alloc_index;
    for (0..1024) |_| ring.record("entry");
    try std.testing.expectEqual(before + 1024, counting.alloc_index);
    try std.testing.expect(ring.slots.items.ptr == slots);
    var drained = ring.drain();
    defer drained.deinit();
    try std.testing.expectEqual(before + 1024, counting.alloc_index);
    try std.testing.expectEqual(ring.capacity, drained.entries.items.len);
    for (drained.entries.items) |entry| try std.testing.expectEqualStrings("entry", entry);
}
