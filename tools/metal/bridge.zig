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
        // Grow geometrically so a run of slightly larger blocks reuses the engine.
        const capacity = try std.math.ceilPowerOfTwo(usize, @max(256, input.transactions.len));
        // A run has at most one group per transaction. Rounding to whole
        // 32-lane groups still fits this capacity, even on a retry.
        var classes = gpu.engine.lanes.default;
        for (&classes) |*class| class.lanes = @intCast(@min(class.lanes, capacity));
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
                .classes = classes,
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

fn submit(handle: *?*Session, input: *const abi.Block, promote: bool) !void {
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
    // load drains prior work and resets compiler records. Straight-line
    // programs can use the prebuilt interpreter without a cold JIT stall.
    engine.core.options.promote_hot_contracts = promote;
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
    if (outcome == .refused) return error.RolledBack;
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

// Read the complete nonzero storage projection before the next submit.
// Account existence, balances, nonces and bytecode never cross back into zEVM.
export fn zevm_metal_storage_v1(handle: ?*Session, visitor: *const abi.StorageVisitor) u8 {
    const session = handle orelse return 2;
    if (session.pending != 0) return 2;
    var arena = std.heap.ArenaAllocator.init(std.heap.c_allocator);
    defer arena.deinit();
    const accounts = session.engine.dump(arena.allocator()) catch return 2;
    for (accounts) |*entry| {
        for (entry.storage) |slot| {
            var key: abi.Word = undefined;
            var value: abi.Word = undefined;
            std.mem.writeInt(u256, &key, slot.key, .big);
            std.mem.writeInt(u256, &value, slot.value, .big);
            visitor.visit(visitor.context, &entry.address, &key, &value);
        }
    }
    return 0;
}

export fn zevm_metal_submit_v1(handle: *?*Session, input: *const abi.Block) u8 {
    return zevm_metal_submit_v2(handle, input, true);
}

export fn zevm_metal_submit_v2(handle: *?*Session, input: *const abi.Block, promote: bool) u8 {
    submit(handle, input, promote) catch {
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
        // Only an explicit engine refusal guarantees a drained, rolled-back
        // session. The next submit still loads a complete CPU snapshot.
        if (err == error.RolledBack) return 1;
        zevm_metal_close_v1(handle.*);
        handle.* = null;
        return if (err == error.Refused) 1 else 2;
    };
    return 0;
}

test "session growth caps scratch without reducing dispatch width or per-lane limits" {
    // Opening the engine only reads the fork and transaction count.
    var input: abi.Block = undefined;
    input.fork = 2;
    for ([_]usize{ 1, 256, 257, 513, 65536 }, [_]usize{ 256, 256, 512, 1024, 65536 }) |count, capacity| {
        input.transactions.len = count;
        const session = try Session.open(&input);
        defer zevm_metal_close_v1(session);
        try std.testing.expectEqual(capacity, session.capacity);
        const lanes = &session.engine.core.launcher.lanes;
        for (lanes.classes, gpu.engine.lanes.default) |actual, original| {
            var expected = original;
            expected.lanes = @intCast(@min(original.lanes, capacity));
            try std.testing.expectEqualDeep(expected, actual);
            // Check every legal run, including partial 32-thread groups.
            for (1..capacity + 1) |groups| {
                const aligned = std.mem.alignForward(usize, groups, 32);
                try std.testing.expectEqual(@min(original.lanes, aligned), @min(actual.lanes, aligned));
            }
        }
        if (count == 1) {
            // Ask the device for the actual class-0 scratch layout.
            const before = session.engine.memory();
            _ = try lanes.get(0);
            const bytes = lanes.bytes();
            try std.testing.expect(bytes > 0);
            // Metal rounds each backing buffer up to a whole page.
            var reserved: usize = 0;
            for (lanes.words[0]) |words| {
                reserved += std.mem.alignForward(usize, @max(4, capacity * words * 4), gpu.device.page);
            }
            try std.testing.expectEqual(reserved, session.engine.memory() - before);
            std.debug.print("class 0 scratch: {d} bytes, {d} reserved for {d} lanes\n", .{ bytes, reserved, capacity });
        }
    }
}
