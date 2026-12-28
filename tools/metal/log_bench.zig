//! Compare scalar-only finish with synchronous event checks. Build like abi_test.zig.
const std = @import("std");
const abi = @import("abi");

extern fn zevm_metal_submit_v1(handle: *?*anyopaque, block: *const abi.Block) u8;
extern fn zevm_metal_finish_v1(handle: *?*anyopaque, out: [*]abi.Result, count: usize) u8;
extern fn zevm_metal_finish_logs_v1(handle: *?*anyopaque, out: [*]abi.Result, count: usize, visitor: *const abi.LogVisitor) u8;
extern fn zevm_metal_close_v1(handle: ?*anyopaque) void;

fn word(n: u256) abi.Word {
    var value: abi.Word = undefined;
    std.mem.writeInt(u256, &value, n, .big);
    return value;
}

const contract: abi.Address = @splat(0x22);
const topics = [_]abi.Word{ word(1), word(2), word(3), word(4) };

// Copy calldata to memory. Emit its last 31 bytes with LOG4, then an empty LOG0.
const code = [_]u8{
    0x5f, 0x35, 0x5f, 0x52,
    0x60, 4,    0x60, 3,
    0x60, 2,    0x60, 1,
    0x60, 31,   0x60, 1,
    0xa4, 0x5f, 0x5f, 0xa0,
    0x00,
};

const Check = struct {
    inputs: []const abi.Word,
    seen: usize = 0,
    valid: bool = true,

    fn visit(context: *anyopaque, tx: usize, index: usize, event: *const abi.Log) callconv(.c) void {
        const self: *Check = @ptrCast(@alignCast(context));
        self.valid = self.valid and tx < self.inputs.len and tx == self.seen / 2 and index == self.seen % 2 and
            std.mem.eql(u8, &contract, &event.address) and
            (if (index == 0)
                std.mem.eql(u8, std.mem.sliceAsBytes(event.topics.itemsView()), std.mem.sliceAsBytes(&topics)) and
                    std.mem.eql(u8, event.data.itemsView(), self.inputs[tx][1..])
            else
                event.topics.len == 0 and event.data.len == 0);
        self.seen += 1;
    }
};

const warmups = 2;
const pairs = warmups + 12;
const first_size = 256;

fn now(io: std.Io) std.Io.Timestamp {
    return std.Io.Timestamp.now(io, .awake);
}

fn measure(io: std.Io, n: usize, growth: bool, w: *std.Io.Writer) !void {
    var arena = std.heap.ArenaAllocator.init(std.heap.c_allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const accounts = try a.alloc(abi.Account, n + 1);
    const txs = try a.alloc(abi.Transaction, n);
    const inputs = try a.alloc(abi.Word, n);
    const out = try a.alloc(abi.Result, n);
    var handle: ?*anyopaque = null;
    defer zevm_metal_close_v1(handle);
    accounts[n] = .{ .address = contract, .balance = word(0), .nonce = 1, .code = .from(&code), .storage = .from(&.{}) };
    for (txs, 0..) |*tx, i| {
        var sender: abi.Address = @splat(0x11);
        std.mem.writeInt(u64, sender[12..], i, .big);
        accounts[i] = .{ .address = sender, .balance = word(1000000), .nonce = 0, .code = .from(&.{}), .storage = .from(&.{}) };
        tx.* = .{
            .kind = 0,
            .from = sender,
            .to = contract,
            .create = false,
            .nonce = 0,
            .gas = 30000,
            .fee = word(2),
            .tip = word(0),
            .value = word(0),
            .data = .from(&inputs[i]),
            .access = .from(&.{}),
        };
    }
    var block = abi.Block{
        .fork = 2,
        .number = 1,
        .timestamp = 1,
        .chain_id = 1,
        .limit = 30000000,
        .coinbase = @splat(0x12),
        .base = word(1),
        .blob = word(1),
        .randao = word(0),
        .hashes = .from(&.{}),
        .accounts = .from(accounts),
        .transactions = .from(txs),
    };
    for (0..pairs) |pair| {
        // Nonzero calldata keeps intrinsic gas constant while the payload changes.
        for (inputs, 0..) |*input, i| {
            for (input, 0..) |*b, j| b.* = @intCast(1 + (i + pair + j) % 255);
            input[31] = @intCast(1 + i / 255);
        }
        // Hold the state size fixed. The first submission at each new size
        // includes any session rebuild, the second uses the same session.
        const count = if (growth) first_size + pair else n;
        block.transactions = .from(txs[0..count]);
        var ns: [2]u64 = undefined;
        for (0..2) |i| {
            const side = if (growth) i else (i + pair) % 2;
            var check = Check{ .inputs = inputs[0..count] };
            const visitor = abi.LogVisitor{ .context = &check, .visit = Check.visit };
            const start = now(io);
            if (zevm_metal_submit_v1(&handle, &block) != 0) return error.Submit;
            const events = growth or side == 1;
            const status = if (events)
                zevm_metal_finish_logs_v1(&handle, out.ptr, count, &visitor)
            else
                zevm_metal_finish_v1(&handle, out.ptr, count);
            ns[side] = @intCast(start.durationTo(now(io)).nanoseconds);
            if (status != 0 or ns[side] == 0) return error.Finish;
            if (events and (!check.valid or check.seen != count * 2)) return error.EventMismatch;
            // 21,512 intrinsic + 13 memory + 2,141 LOG4 + 379 LOG0.
            for (out[0..count]) |receipt| {
                if (!receipt.success or receipt.gas != 24045 or receipt.logs != 2) return error.ReceiptMismatch;
            }
        }
        if (pair >= warmups) try w.print("{d},{d},{d},{d}\n", .{ count, pair - warmups, ns[0], ns[1] });
    }
    try w.flush();
}

pub fn main(init: std.process.Init) !void {
    var buffer: [4096]u8 = undefined;
    var out = std.Io.File.stdout().writerStreaming(init.io, &buffer);
    const writer = &out.interface;
    var args = init.minimal.args.iterate();
    _ = args.next();
    if (args.next()) |arg| {
        if (!std.mem.eql(u8, arg, "--growth") or args.next() != null) return error.InvalidArgument;
        try writer.writeAll("transactions,pair,growth_ns,repeat_ns\n");
        return measure(init.io, first_size + pairs - 1, true, writer);
    }
    try writer.writeAll("transactions,pair,scalar_ns,events_ns\n");
    for ([_]usize{ 1, 64, 512 }) |n| try measure(init.io, n, false, writer);
}
