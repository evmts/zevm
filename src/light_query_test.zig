//! Verify externally produced header, signed transactions and receipts from the pinned execution-apis chain.
const std = @import("std");
const native_io = @import("platform/native/io.zig");
const query = @import("light_query.zig");
const j = @import("light_query_json.zig");
const runtime = @import("node/runtime.zig");
const proof = @import("light_proof.zig");
const blocks = @import("light_query_block.zig");
const receipts = @import("light_query_receipts.zig");
const primitives = @import("primitives");

fn vector(a: std.mem.Allocator, comptime file: []const u8) !std.json.Value {
    const input = std.Io.Dir.cwd().readFileAlloc(native_io.handle(), "lib/execution-apis/tests/" ++ file, a, .limited(1 << 20)) catch |err| switch (err) {
        error.FileNotFound => return error.SkipZigTest,
        else => return err,
    };
    var lines = std.mem.tokenizeScalar(u8, input, '\n');
    while (lines.next()) |line| {
        if (std.mem.startsWith(u8, line, "<< ")) {
            const envelope = try std.json.parseFromSliceLeaky(std.json.Value, a, line[3..], .{});
            return j.field(envelope, "result");
        }
    }
    return error.InvalidFixture;
}

const Fixture = struct {
    block: std.json.Value,
    batch: std.json.Value,
    anchor: runtime.LightReadHead,
    block_reads: usize = 0,
    receipt_reads: usize = 0,
    relay_hash: std.json.Value = .null,

    fn init(a: std.mem.Allocator) !Fixture {
        const b = try vector(a, "eth_getBlockByNumber/get-latest.io");
        const batch = try vector(a, "eth_getBlockReceipts/get-block-receipts-latest.io");
        var e = std.mem.zeroes(primitives.LightClientHeader.LightClientHeader.ExecutionPayloadHeaderFields);
        e.fork = .electra;
        e.block_hash = try j.fixed(32, .{
            .string = "0xe27a3e81bd7cfe2aec2cc9e832c73a17c93e7efcf659cf4b39883b96c48708c2",
        });
        e.state_root = try j.fixed(32, try j.field(b, "stateRoot"));
        e.logs_bloom = try j.fixed(256, try j.field(b, "logsBloom"));
        e.receipts_root = try j.fixed(32, try j.field(b, "receiptsRoot"));
        e.block_number = 45;
        e.base_fee_per_gas = try j.num(u256, b, "baseFeePerGas");
        return .{ .block = b, .batch = batch, .anchor = runtime.LightReadHead.fromExecution(e) };
    }

    fn resolve(ctx: ?*anyopaque, a: std.mem.Allocator, request: proof.RpcRequest) anyerror![]u8 {
        const f: *Fixture = @ptrCast(@alignCast(ctx.?));
        const method = request.method;
        const result: std.json.Value = if (std.mem.eql(u8, method, "eth_getBlockByHash")) blk: {
            f.block_reads += 1;
            const args = try std.json.parseFromSlice(std.json.Value, a, request.params_json, .{});
            defer args.deinit();
            try std.testing.expect(args.value.array.items[1].bool);
            try std.testing.expectEqualStrings((try j.field(f.block, "hash")).string, args.value.array.items[0].string);
            break :blk f.block;
        } else if (std.mem.eql(u8, method, "eth_getBlockReceipts")) blk: {
            f.receipt_reads += 1;
            break :blk f.batch;
        } else if (std.mem.eql(u8, method, "eth_getTransactionReceipt"))
            f.batch.array.items[4]
        else if (std.mem.eql(u8, method, "eth_getTransactionByHash"))
            (try j.field(f.block, "transactions")).array.items[4]
        else if (std.mem.eql(u8, method, "eth_maxPriorityFeePerGas"))
            .{ .string = "0xffffffff" }
        else if (std.mem.eql(u8, method, "eth_sendRawTransaction"))
            f.relay_hash
        else
            return error.UnexpectedMethod;
        return std.json.Stringify.valueAlloc(a, result, .{});
    }

    fn initRuntime(f: *Fixture) !runtime.NodeRuntime {
        var rt = try runtime.NodeRuntime.init(std.testing.allocator, .{
            .mode = .light,
            .light = .{
                .network = .mainnet,
                .consensus_rpc_url = "fixture://beacon",
                .proof_resolver = .{ .context = f, .resolve = resolve },
                .advance_on_request = false,
                .checkpoint = @splat(0xaa),
                .checkpoint_source = .explicit,
            },
        });
        errdefer rt.deinit();
        try rt.setLightSyncProgress(.synced, 12, 11, 10, 45);
        rt.light.?.engine.store.optimistic_header.execution = f.anchor.execution.?;
        return rt;
    }
};

fn call(rt: *runtime.NodeRuntime, name: []const u8, values: []const std.json.Value) !std.json.Value {
    const a = std.testing.allocator;
    var args = j.array(a);
    defer args.array.deinit();
    try args.array.appendSlice(values);
    return query.dispatch(a, rt, name, args);
}

test "light query verifies Prague header and trie roots even for hash-only blocks" {
    var scratch = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer scratch.deinit();
    const a = scratch.allocator();
    var f = try Fixture.init(a);
    const hash_only = try blocks.verify(a, f.anchor, f.block, false);
    const hashes = (try j.field(hash_only.json, "transactions")).array.items;
    try std.testing.expectEqual(@as(usize, 6), hashes.len);
    const setcode_hash = "0x16f6724ad864e7664c367893cae3e176d362bea3a47495cec3b246555a7228da";
    try std.testing.expectEqualStrings(setcode_hash, hashes[1].string);
    const txs = (try j.field(f.block, "transactions")).array.items;
    const first = txs[0];
    txs[0] = txs[1];
    try std.testing.expectError(error.ProofVerifyFailed, blocks.verify(a, f.anchor, f.block, false));
    txs[0] = first;
    const array = f.block.object.getPtr("transactions").?;
    array.array.items = txs[0 .. txs.len - 1];
    try std.testing.expectError(error.ProofVerifyFailed, blocks.verify(a, f.anchor, f.block, false));
    array.array.items = txs;
    const sender = try j.field(txs[0], "from");
    try txs[0].object.put(a, "from", .{ .string = "0x" ++ (std.mem.asBytes(&@as([20][2]u8, @splat("ee".*)))) });
    try std.testing.expectError(error.ProofVerifyFailed, blocks.verify(a, f.anchor, f.block, true));
    try txs[0].object.put(a, "from", sender);
    const clean = try blocks.verify(a, f.anchor, f.block, true);
    try std.testing.expect(!(try j.field(clean.json, "transactions")).array.items[0].object.contains("blockTimestamp"));
    try f.block.object.put(a, "miner", .{ .string = "0x" ++ (std.mem.asBytes(&@as([20][2]u8, @splat("ab".*)))) });
    try std.testing.expectError(error.ProofVerifyFailed, blocks.verify(a, f.anchor, f.block, false));
}

test "light query external receipts reject forged gas status and global log position" {
    var scratch = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer scratch.deinit();
    const a = scratch.allocator();
    const f = try Fixture.init(a);
    const b = try blocks.verify(a, f.anchor, f.block, false);
    const verified = try receipts.verify(a, &b, 1, f.batch);
    try std.testing.expectEqual(@as(u32, 1), verified.records[4].logs[0].log_index.?);
    const r = &f.batch.array.items[4];
    const entry = &(try j.field(r.*, "logs")).array.items[0];
    try entry.object.put(a, "logIndex", .{ .string = "0x0" });
    try std.testing.expectError(error.ProofVerifyFailed, receipts.verify(a, &b, 1, f.batch));
    try entry.object.put(a, "logIndex", .{ .string = "0x1" });
    const gas = try j.field(r.*, "gasUsed");
    try r.object.put(a, "gasUsed", .{ .string = "0x0" });
    try std.testing.expectError(error.ProofVerifyFailed, receipts.verify(a, &b, 1, f.batch));
    try r.object.put(a, "gasUsed", gas);
    try r.object.put(a, "status", .{ .string = "0x0" });
    try std.testing.expectError(error.ProofVerifyFailed, receipts.verify(a, &b, 1, f.batch));
}

test "light query RPCs bind index hints logs fees and relay to local commitments" {
    var scratch = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer scratch.deinit();
    const a = scratch.allocator();
    var f = try Fixture.init(a);
    var rt = try f.initRuntime();
    defer rt.deinit();
    const block_hash = try j.field(f.block, "hash");
    var by_hash = try call(&rt, "eth_getBlockByHash", &.{ block_hash, .{ .bool = false } });
    defer j.deinit(std.testing.allocator, &by_hash);
    var by_number = try call(&rt, "eth_getBlockByNumber", &.{ .{ .string = "latest" }, .{ .bool = true } });
    defer j.deinit(std.testing.allocator, &by_number);
    const hydrated = (try j.field(by_number, "transactions")).array.items[4];
    const hash = try j.field(hydrated, "hash");
    try std.testing.expectEqualStrings(hash.string, (try j.field(by_hash, "transactions")).array.items[4].string);
    var batch = try call(&rt, "eth_getBlockReceipts", &.{block_hash});
    defer j.deinit(std.testing.allocator, &batch);
    try std.testing.expectEqualStrings(hash.string, (try j.field(batch.array.items[4], "transactionHash")).string);
    for ([_][]const u8{ "eth_getTransactionReceipt", "eth_getTransactionByHash" }) |name| {
        var result = try call(&rt, name, &.{hash});
        defer j.deinit(std.testing.allocator, &result);
        try std.testing.expectEqualStrings("0x4", (try j.field(result, "transactionIndex")).string);
    }
    var filter = j.object(a);
    try filter.object.put(a, "address", .{ .string = "0x" ++ (std.mem.asBytes(&@as([20][2]u8, @splat("ab".*)))) });
    const reads = f.block_reads;
    var empty = try call(&rt, "eth_getLogs", &.{filter});
    defer j.deinit(std.testing.allocator, &empty);
    try std.testing.expectEqual(@as(usize, 0), empty.array.items.len);
    try std.testing.expectEqual(reads, f.block_reads);
    const log = (try j.field(f.batch.array.items[4], "logs")).array.items[0];
    try filter.object.put(a, "address", try j.field(log, "address"));
    var matched = try call(&rt, "eth_getLogs", &.{filter});
    defer j.deinit(std.testing.allocator, &matched);
    try std.testing.expect(matched.array.items.len > 0);
    try std.testing.expectEqual(reads + 1, f.block_reads);
    var price = try call(&rt, "eth_gasPrice", &.{});
    defer j.deinit(std.testing.allocator, &price);
    const expected_price = f.anchor.execution.?.base_fee_per_gas + rt.max_priority_fee;
    try std.testing.expectEqual(expected_price, try j.integer(u256, price));
    var tip = try call(&rt, "eth_maxPriorityFeePerGas", &.{});
    defer j.deinit(std.testing.allocator, &tip);
    try std.testing.expectEqual(rt.max_priority_fee, try j.integer(u256, tip));
    var blob = try call(&rt, "eth_blobBaseFee", &.{});
    defer j.deinit(std.testing.allocator, &blob);
    try std.testing.expectEqualStrings("0x1", blob.string);
    const b = try blocks.verify(a, f.anchor, f.block, false);
    rt.chain_id = 0xc72dd9d5e883e;
    const raw = try j.hex(a, b.transactions[4].raw);
    f.relay_hash = hash;
    var relayed = try call(&rt, "eth_sendRawTransaction", &.{raw});
    defer j.deinit(std.testing.allocator, &relayed);
    try std.testing.expectEqualStrings(hash.string, relayed.string);
    f.relay_hash = try j.hex(a, &b.hash);
    try std.testing.expectError(error.ProofVerifyFailed, call(&rt, "eth_sendRawTransaction", &.{raw}));
    try std.testing.expectError(error.InvalidParams, call(&rt, "eth_sendRawTransaction", &.{.{ .string = "0xc0" }}));
}

test "light query reconstructs the external type-three signed envelope and sender" {
    var scratch = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer scratch.deinit();
    const a = scratch.allocator();
    const v = try vector(a, "eth_getTransactionByHash/get-blob-tx.io");
    const h = try vector(a, "eth_getBlockByNumber/get-block-cancun-fork.io");
    const tx = try @import("light_query_transaction.zig").fromRpc(
        a,
        v,
        try j.fixed(32, try j.field(h, "hash")),
        try j.num(u64, h, "number"),
        0,
        try j.num(u256, h, "baseFeePerGas"),
    );
    try std.testing.expectEqual(@as(u8, 3), tx.raw[0]);
    try std.testing.expectEqualSlices(u8, &try j.fixed(20, try j.field(v, "from")), &tx.sender.bytes);
    const hash = (try j.field(h, "transactions")).array.items[0];
    try std.testing.expectEqualSlices(u8, &try j.fixed(32, hash), &tx.hash);
}

const HistoryFixture = struct {
    block: std.json.Value,
    account_proof: []const u8,
    storage_proof: []const u8,
    storage_root: [32]u8,
    state_root: [32]u8,
    code_hash: [32]u8,
    block_hash: [32]u8,
    block_number: u64,
    tampered: bool = false,

    fn init(a: std.mem.Allocator, fixture: Fixture) !HistoryFixture {
        const system = @import("system_contracts.zig");
        const execution = fixture.anchor.execution.?;
        const code_hash = primitives.Hash.keccak256(&system.HISTORY_STORAGE_CODE);
        var key: [32]u8 = undefined;
        std.mem.writeInt(u256, &key, execution.block_number % 8191, .big);
        const path = [_]u8{0x20} ++ primitives.Hash.keccak256(&key);
        const value = try primitives.Rlp.encodeBytes(a, &execution.block_hash);
        const storage = try primitives.Rlp.encode(a, [_][]const u8{ &path, value });
        const storage_root = primitives.Hash.keccak256(storage);
        const account = primitives.AccountState.AccountState.from(.{
            .balance = 0,
            .nonce = 1,
            .code_hash = code_hash,
            .storage_root = storage_root,
        });
        const account_path = [_]u8{0x20} ++ primitives.Hash.keccak256(&system.HISTORY_STORAGE_ADDRESS.bytes);
        const account_rlp = try account.rlpEncode(a);
        const account_proof = try primitives.Rlp.encode(a, [_][]const u8{ &account_path, account_rlp });
        return .{
            .block = fixture.block,
            .account_proof = account_proof,
            .storage_proof = storage,
            .storage_root = storage_root,
            .state_root = primitives.Hash.keccak256(account_proof),
            .code_hash = code_hash,
            .block_hash = execution.block_hash,
            .block_number = execution.block_number,
        };
    }

    fn resolve(context: ?*anyopaque, a: std.mem.Allocator, request: proof.RpcRequest) ![]u8 {
        const self: *HistoryFixture = @ptrCast(@alignCast(context.?));
        const parsed = try std.json.parseFromSlice(std.json.Value, a, request.params_json, .{});
        defer parsed.deinit();
        const args = parsed.value.array.items;
        if (std.mem.eql(u8, request.method, "eth_getBlockByHash")) {
            try std.testing.expectEqual(self.block_hash, try j.fixed(32, args[0]));
            return std.json.Stringify.valueAlloc(a, self.block, .{});
        }
        try std.testing.expectEqualStrings("eth_getProof", request.method);
        try std.testing.expectEqual(self.block_number + 2, try j.integer(u64, args[2]));
        const keys = try j.items(args[1]);
        const storage = if (keys.len == 0) "" else blk: {
            var value = self.block_hash;
            if (self.tampered) value[31] ^= 1;
            break :blk try std.fmt.allocPrint(
                a,
                "{{\"key\":\"{s}\",\"value\":\"0x{x}\",\"proof\":[\"0x{x}\"]}}",
                .{ keys[0].string, value, self.storage_proof },
            );
        };
        defer if (keys.len != 0) a.free(storage);
        return std.fmt.allocPrint(
            a,
            "{{\"nonce\":\"0x1\",\"balance\":\"0x0\",\"codeHash\":\"0x{x}\",\"storageHash\":\"0x{x}\"," ++
                "\"accountProof\":[\"0x{x}\"],\"storageProof\":[{s}]}}",
            .{ self.code_hash, self.storage_root, self.account_proof, storage },
        );
    }
};

test "light historical block number and hash verify the EIP-2935 proof before returning" {
    var scratch = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer scratch.deinit();
    const a = scratch.allocator();
    var fixture = try Fixture.init(a);
    var history = try HistoryFixture.init(a, fixture);
    var rt = try fixture.initRuntime();
    defer rt.deinit();
    var latest = fixture.anchor.execution.?;
    latest.block_number += 2;
    latest.block_hash = @splat(0x47);
    latest.state_root = history.state_root;
    latest.timestamp = 1_770_000_000;
    rt.light.?.engine.store.optimistic_header.execution = latest;
    rt.light.?.proof_source.resolver = .{ .context = &history, .resolve = HistoryFixture.resolve };
    rt.light.?.retained_heads.clearRetainingCapacity();
    rt.head_block_number = latest.block_number;

    const cases = [_][2][]const u8{
        .{ "eth_getBlockByNumber", "0x2d" },
        .{ "eth_getBlockByHash", (try j.field(fixture.block, "hash")).string },
    };
    for (cases) |item| {
        var result = try call(&rt, item[0], &.{ .{ .string = item[1] }, .{ .bool = false } });
        defer j.deinit(std.testing.allocator, &result);
        try std.testing.expectEqual(history.block_hash, try j.fixed(32, try j.field(result, "hash")));
    }
    history.tampered = true;
    try std.testing.expectError(error.ProofVerifyFailed, call(&rt, cases[0][0], &.{
        .{ .string = cases[0][1] }, .{ .bool = false },
    }));
}
