//! Built with Guillotine's Zig. The zEVM caller only owns an opaque handle.
const std = @import("std");
const gpu = @import("gpu");
const abi = @import("abi");

const Session = struct {
    engine: gpu.engine.Engine,
    fork: u8,
    capacity: usize,
    pending: usize = 0,

    fn open(input: *const abi.Block) !*Session {
        const a = std.heap.c_allocator;
        const self = try a.create(Session);
        errdefer a.destroy(self);
        const capacity = @max(256, input.transactions.len);
        self.* = .{
            .fork = input.fork,
            .capacity = capacity,
            .engine = try .init(a, .{
                .fork = switch (input.fork) {
                    0 => .cancun,
                    1 => .prague,
                    2 => .osaka,
                    else => return error.UnsupportedFork,
                },
                .accounts = 1024,
                .slots = 1024,
                .data_bytes = 65536,
                .max_txs = @intCast(capacity),
                .blocking_wait = true,
            }),
        };
        return self;
    }
};

export fn zevm_metal_close_v1(handle: ?*Session) void {
    if (handle) |session| {
        session.engine.deinit();
        std.heap.c_allocator.destroy(session);
    }
}

fn number(word: abi.Word) u256 {
    return std.mem.readInt(u256, &word, .big);
}

fn account(a: std.mem.Allocator, src: *const abi.Account) !gpu.types.Account {
    const storage = try a.alloc(gpu.types.Slot, src.storage.len);
    for (storage, src.storage.itemsView()) |*dst, slot| {
        dst.* = .{ .key = number(slot.key), .value = number(slot.value) };
    }
    return .{
        .address = src.address,
        .balance = number(src.balance),
        .nonce = src.nonce,
        .code = src.code.itemsView(),
        .storage = storage,
    };
}

fn transaction(a: std.mem.Allocator, src: *const abi.Transaction) !gpu.types.Transaction {
    const access = try a.alloc(gpu.types.Access, src.access.len);
    for (access, src.access.itemsView()) |*dst, entry| {
        const keys = try a.alloc(u256, entry.keys.len);
        for (keys, entry.keys.itemsView()) |*key, value| key.* = number(value);
        dst.* = .{ .address = entry.address, .keys = keys };
    }
    return .{
        .kind = switch (src.kind) {
            0 => .legacy,
            1 => .access_list,
            2 => .dynamic_fee,
            else => return error.UnsupportedType,
        },
        .from = src.from,
        .to = if (src.create) null else src.to,
        .nonce = src.nonce,
        .gas_limit = src.gas,
        .max_fee = number(src.fee),
        .priority_fee = number(src.tip),
        .value = number(src.value),
        .data = src.data.itemsView(),
        .access_list = access,
    };
}

fn submit(handle: *?*Session, input: *const abi.Block) !void {
    const count = input.transactions.len;
    if (count == 0 or count > 65536) return error.InvalidBatch;
    if (handle.*) |old| {
        if (old.fork != input.fork or count > old.capacity) {
            zevm_metal_close_v1(old);
            handle.* = null;
        }
    }
    if (handle.* == null) handle.* = try Session.open(input);
    const engine = &handle.*.?.engine;
    var arena = std.heap.ArenaAllocator.init(std.heap.c_allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const accounts = try a.alloc(gpu.types.Account, input.accounts.len);
    for (accounts, input.accounts.itemsView()) |*dst, *src| dst.* = try account(a, src);
    const txs = try a.alloc(gpu.types.Transaction, count);
    for (txs, input.transactions.itemsView()) |*dst, *src| dst.* = try transaction(a, src);
    try engine.load(accounts);
    try engine.submit(try engine.encode(txs), .{
        .number = input.number,
        .timestamp = input.timestamp,
        .gas_limit = input.limit,
        .coinbase = input.coinbase,
        .chain_id = input.chain_id,
        .prevrandao = number(input.randao),
        .base_fee = std.math.cast(u128, number(input.base)) orelse return error.FeeOverflow,
        .blob_base_fee = std.math.cast(u128, number(input.blob)) orelse return error.FeeOverflow,
        .hashes = input.hashes.itemsView(),
    });
    handle.*.?.pending = count;
}

fn finish(session: *Session, out: [*]abi.Result, count: usize, visitor: ?*const abi.LogVisitor) !void {
    if (session.pending != count) return error.InvalidBatch;
    const engine = &session.engine;
    const outcome = try engine.finish();
    session.pending = 0;
    if (outcome != .committed) return error.Refused;
    // Validate all payloads and chunk totals while the completed flight is
    // still live. Reject the entire batch before calling any log visitor.
    const view = try engine.checkedView(outcome);
    if (view.receipts.len != count) return error.InvalidBatch;
    for (view.receipts, 0..) |*item, i| {
        const status: gpu.types.Status = @fromBackingInt(item.status);
        out[i] = .{
            .success = switch (status.class()) {
                .success => true,
                .revert, .halt => false,
                else => return error.Refused,
            },
            .gas = item.gas_used,
            .logs = item.log_count,
        };
    }
    const sink = visitor orelse return;
    for (view.receipts, 0..) |*item, i| {
        if (item.log_count == 0) continue;
        var it = try view.logIterator(i);
        var j: usize = 0;
        while (try it.next()) |event| : (j += 1) {
            var topics: [4]abi.Word = undefined;
            for (event.topics, 0..) |value, k| std.mem.writeInt(u256, &topics[k], value, .big);
            const borrowed = abi.Log{
                .address = event.address,
                .topics = .from(topics[0..event.topics.len]),
                .data = .from(event.data),
            };
            sink.visit(sink.context, i, j, &borrowed);
        }
    }
}

export fn zevm_metal_submit_v1(handle: *?*Session, input: *const abi.Block) u8 {
    submit(handle, input) catch {
        zevm_metal_close_v1(handle.*);
        handle.* = null;
        return 2;
    };
    return 0;
}

export fn zevm_metal_finish_v1(handle: *?*Session, out: [*]abi.Result, count: usize) u8 {
    return zevm_metal_finish_logs_v1(handle, out, count, null);
}

export fn zevm_metal_finish_logs_v1(handle: *?*Session, out: [*]abi.Result, count: usize, visitor: ?*const abi.LogVisitor) u8 {
    finish(handle.* orelse return 2, out, count, visitor) catch |err| {
        zevm_metal_close_v1(handle.*);
        handle.* = null;
        return if (err == error.Refused) 1 else 2;
    };
    return 0;
}
