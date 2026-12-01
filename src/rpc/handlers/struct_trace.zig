//! Geth-style opcode tracing over the execution backend's inspector.
const std = @import("std");
const guillotine_mini = @import("guillotine_mini");

const StorageKey = struct {
    address: [20]u8,
    slot: u256,
};

const PendingStep = struct {
    frame: u64,
    token: usize,
    address: [20]u8,
};

const StorageUndo = struct {
    key: StorageKey,
    prev: ?u256,
};

pub const Logger = struct {
    tracer: guillotine_mini.trace.Tracer,
    steps: std.ArrayList(PendingStep) = .empty,
    storage: std.AutoArrayHashMapUnmanaged(StorageKey, u256) = .{},
    frame_marks: std.ArrayList(usize) = .empty,
    storage_undo: std.ArrayList(StorageUndo) = .empty,
    failed: ?std.mem.Allocator.Error = null,

    pub fn init(
        allocator: std.mem.Allocator,
        config: @FieldType(guillotine_mini.trace.Tracer, "config"),
    ) Logger {
        var tracer = guillotine_mini.trace.Tracer.init(allocator);
        tracer.config = config;
        tracer.enable();
        tracer.max_entries = 100_000;
        return .{ .tracer = tracer };
    }

    pub fn deinit(self: *Logger) void {
        self.steps.deinit(self.tracer.allocator);
        self.storage.deinit(self.tracer.allocator);
        self.frame_marks.deinit(self.tracer.allocator);
        self.storage_undo.deinit(self.tracer.allocator);
        self.tracer.deinit();
    }

    pub fn inspector(self: *Logger) guillotine_mini.Inspector {
        return .{
            .ptr = self,
            .vtable = &.{
                .onEnter = enterFrame,
                .onExit = exitFrame,
                .onOpcode = beginOpcode,
                .onOpcodeEnd = endOpcode,
                .onStorageChange = observeStorage,
            },
            .capture_memory = self.tracer.config.tracksMemory(),
        };
    }

    fn enterFrame(ctx: *anyopaque, _: guillotine_mini.inspector.FrameEnterEvent) void {
        const self: *Logger = @ptrCast(@alignCast(ctx));
        if (self.failed != null or !self.tracer.config.tracksStorage()) return;
        self.frame_marks.append(self.tracer.allocator, self.storage_undo.items.len) catch |err| {
            self.failed = err;
        };
    }

    fn exitFrame(ctx: *anyopaque, event: guillotine_mini.inspector.FrameExitEvent) void {
        const self: *Logger = @ptrCast(@alignCast(ctx));
        if (self.failed != null or !self.tracer.config.tracksStorage()) return;
        const mark = self.frame_marks.pop() orelse return;
        if (!event.reverted) return;
        while (self.storage_undo.items.len > mark) {
            const undo = self.storage_undo.pop().?;
            if (undo.prev) |prev| {
                self.storage.put(self.tracer.allocator, undo.key, prev) catch |err| {
                    self.failed = err;
                    return;
                };
            } else {
                _ = self.storage.swapRemove(undo.key);
            }
        }
    }

    fn beginOpcode(ctx: *anyopaque, event: guillotine_mini.inspector.OpcodeEvent) void {
        const self: *Logger = @ptrCast(@alignCast(ctx));
        if (self.failed != null) return;
        if (!self.tracer.willCapture()) {
            self.tracer.truncated = true;
            return;
        }
        self.steps.ensureUnusedCapacity(self.tracer.allocator, 1) catch |err| {
            self.failed = err;
            return;
        };
        const token = self.tracer.capture(.{
            .pc = event.pc,
            .op = event.op,
            .gas = event.gas,
            .gasCost = 0,
            .memory = event.memory,
            .memSize = event.memory_size,
            .stack = event.stack,
            .returnData = event.return_data,
            .depth = event.depth,
            .refund = event.refund,
            .opName = event.op_name,
        }, false) catch |err| {
            self.failed = err;
            return;
        };
        if (token) |index| self.steps.appendAssumeCapacity(.{
            .frame = event.frame_id,
            .token = index,
            .address = event.address.bytes,
        });
    }

    fn endOpcode(ctx: *anyopaque, event: guillotine_mini.inspector.OpcodeEndEvent) void {
        const self: *Logger = @ptrCast(@alignCast(ctx));
        if (self.failed != null or self.steps.items.len == 0) return;
        const step = self.steps.items[self.steps.items.len - 1];
        const entry = &self.tracer.entries.items[step.token];
        if (step.frame != event.frame_id or entry.pc != event.pc or entry.op != event.op) return;
        _ = self.steps.pop();
        self.tracer.finishStep(step.token, event.gas_cost, event.error_name);
        const is_storage_step = entry.op == 0x54 or entry.op == 0x55;
        if (event.error_name == null and self.tracer.config.tracksStorage() and is_storage_step) {
            entry.storage = self.storageSnapshot(step.address) catch |err| snapshot: {
                self.failed = err;
                break :snapshot null;
            };
        }
    }

    fn observeStorage(ctx: *anyopaque, event: guillotine_mini.inspector.StorageChangeEvent) void {
        const self: *Logger = @ptrCast(@alignCast(ctx));
        if (self.failed != null or !self.tracer.config.tracksStorage()) return;
        // Track storage mutations even on the final captured step (when
        // entries.len == max_entries and willCapture() is now false) and
        // across reverted frames so parent snapshots stay exact.
        const key: StorageKey = .{ .address = event.address.bytes, .slot = event.slot };
        const prev = self.storage.get(key);
        self.storage_undo.append(self.tracer.allocator, .{ .key = key, .prev = prev }) catch |err| {
            self.failed = err;
            return;
        };
        self.storage.put(self.tracer.allocator, key, event.new_value) catch |err| {
            self.failed = err;
        };
    }

    fn storageSnapshot(self: *Logger, address: [20]u8) !?[]guillotine_mini.trace.StorageEntry {
        var snapshot: std.ArrayList(guillotine_mini.trace.StorageEntry) = .empty;
        defer snapshot.deinit(self.tracer.allocator);
        for (self.storage.keys(), self.storage.values()) |key, value| {
            if (std.mem.eql(u8, &key.address, &address)) {
                try snapshot.append(self.tracer.allocator, .{ .slot = key.slot, .value = value });
            }
        }
        if (snapshot.items.len == 0) return null;
        return try snapshot.toOwnedSlice(self.tracer.allocator);
    }

    pub fn writeJson(self: *const Logger, writer: *std.Io.Writer, gas: u256, success: bool, output: []const u8) !void {
        if (self.failed) |err| return err;
        try writer.print("{{\"gas\":{d},\"failed\":{},\"returnValue\":\"0x{x}\"", .{ gas, !success, output });
        if (self.tracer.truncated) try writer.writeAll(",\"truncated\":true");
        try writer.writeAll(",\"structLogs\":[");
        for (self.tracer.entries.items, 0..) |entry, index| {
            if (index != 0) try writer.writeByte(',');
            try writeStep(writer, entry, self.tracer.config.tracksStack());
        }
        try writer.writeAll("]}");
    }
};

fn writeStep(
    writer: *std.Io.Writer,
    entry: guillotine_mini.trace.TraceEntry,
    include_stack: bool,
) !void {
    try writer.print("{{\"pc\":{d},\"op\":", .{entry.pc});
    try std.json.Stringify.value(entry.opName, .{}, writer);
    try writer.print(",\"gas\":{d},\"gasCost\":{d},\"depth\":{d}", .{ entry.gas, entry.gasCost, entry.depth });
    if (entry.refund != 0) try writer.print(",\"refund\":{d}", .{entry.refund});
    if (include_stack) {
        try writer.writeAll(",\"stack\":[");
        for (entry.stack, 0..) |word, index| {
            if (index != 0) try writer.writeByte(',');
            try writer.print("\"0x{x}\"", .{word});
        }
        try writer.writeByte(']');
    }
    if (entry.memory) |memory| if (memory.len != 0) {
        try writer.writeAll(",\"memory\":[");
        var offset: usize = 0;
        while (offset < memory.len) : (offset += 32) {
            if (offset != 0) try writer.writeByte(',');
            var word: [32]u8 = @splat(0);
            const count = @min(memory.len - offset, word.len);
            @memcpy(word[0..count], memory[offset..][0..count]);
            try writer.print("\"0x{x}\"", .{&word});
        }
        try writer.writeByte(']');
    };
    if (entry.returnData) |data| if (data.len != 0) try writer.print(",\"returnData\":\"0x{x}\"", .{data});
    if (entry.storage) |slots| {
        try writer.writeAll(",\"storage\":{");
        for (slots, 0..) |slot, index| {
            if (index != 0) try writer.writeByte(',');
            try writer.print("\"0x{x:0>64}\":\"0x{x:0>64}\"", .{ slot.slot, slot.value });
        }
        try writer.writeByte('}');
    }
    if (entry.error_msg) |message| {
        try writer.writeAll(",\"error\":");
        try std.json.Stringify.value(message, .{}, writer);
    }
    try writer.writeByte('}');
}
