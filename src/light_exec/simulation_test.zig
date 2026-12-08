const std = @import("std");
const primitives = @import("primitives");
const proof = @import("../light_proof.zig");
const sim = @import("../rpc/handlers/simulation.zig");
const dispatch_wiring = @import("../rpc/dispatch_wiring.zig");

const target = "0x1111111111111111111111111111111111111111";
const tx = "{\"from\":\"" ++ target ++ "\",\"to\":\"" ++ target ++ "\"}";
const params = "[" ++ tx ++ ",\"latest\"]";
const key_zero = "0x" ++ (std.mem.asBytes(&@as([32][2]u8, @splat("00".*))));
// SLOAD(0), increment, SSTORE(0), SLOAD(0), return the resulting word.
const increment = [_]u8{ 0x60, 0, 0x54, 0x60, 1, 0x01, 0x60, 0, 0x55, 0x60, 0, 0x54, 0x60, 0, 0x52, 0x60, 32, 0x60, 0, 0xf3 };

const Fixture = struct {
    account_leaf: []u8,
    storage_leaf: []u8,
    code: []const u8,
    header: primitives.LightClientHeader.LightClientHeader.ExecutionPayloadHeaderFields,
    parent_json: ?[]const u8 = null,
    parent_reads: usize = 0,
    accounts: usize = 0,
    codes: usize = 0,
    slots: usize = 0,
    fault: enum { none, bad_code, bad_slot, bad_account, malformed_slot, timeout } = .none,

    fn init(code: []const u8) !Fixture {
        const allocator = std.testing.allocator;
        const address: [20]u8 = @splat(0x11);
        const key: [32]u8 = @splat(0);
        const slot_path = [_]u8{0x20} ++ primitives.Hash.keccak256(&key);
        const storage = try primitives.Rlp.encode(allocator, [_][]const u8{ &slot_path, &.{42} });
        errdefer allocator.free(storage);
        const account = primitives.AccountState.AccountState.from(.{
            .balance = 1000,
            .nonce = 1,
            .code_hash = primitives.Hash.keccak256(code),
            .storage_root = primitives.Hash.keccak256(storage),
        });
        const leaf_path = [_]u8{0x20} ++ primitives.Hash.keccak256(&address);
        const value = try account.rlpEncode(allocator);
        defer allocator.free(value);
        const leaf = try primitives.Rlp.encode(allocator, [_][]const u8{ &leaf_path, value });
        errdefer allocator.free(leaf);
        var header = std.mem.zeroes(primitives.LightClientHeader.LightClientHeader.ExecutionPayloadHeaderFields);
        header.fork = .deneb;
        header.state_root = primitives.Hash.keccak256(leaf);
        header.block_number = 20_000_000;
        header.timestamp = 1_720_000_000;
        header.gas_limit = 30_000_000;
        header.base_fee_per_gas = 199;
        header.parent_hash = @splat(0x77);
        const block = primitives.BlockHeader.BlockHeader{
            .state_root = header.state_root,
            .parent_hash = header.parent_hash,
            .number = header.block_number,
            .timestamp = header.timestamp,
            .gas_limit = header.gas_limit,
            .base_fee_per_gas = header.base_fee_per_gas,
        };
        const encoded = try primitives.BlockHeader.rlpEncode(&block, allocator);
        defer allocator.free(encoded);
        header.block_hash = primitives.Hash.keccak256(encoded);
        return .{ .code = code, .storage_leaf = storage, .account_leaf = leaf, .header = header };
    }

    fn deinit(self: *Fixture) void {
        std.testing.allocator.free(self.account_leaf);
        std.testing.allocator.free(self.storage_leaf);
    }

    fn run(self: *Fixture, method: sim.LightMethod, json: []const u8) !std.json.Value {
        const allocator = std.testing.allocator;
        const input = try std.json.parseFromSlice(std.json.Value, allocator, json, .{});
        defer input.deinit();
        const source = proof.ProofSource{ .url = "fixture", .resolver = .{ .context = self, .resolve = resolve } };
        return sim.simulateLightAtHeader(allocator, source, .mainnet, &self.header, method, input.value);
    }

    fn resolve(context: ?*anyopaque, allocator: std.mem.Allocator, request: proof.RpcRequest) ![]u8 {
        const self: *Fixture = @ptrCast(@alignCast(context.?));
        const input = try std.json.parseFromSlice(std.json.Value, allocator, request.params_json, .{});
        defer input.deinit();
        const args = input.value.array.items;
        if (std.mem.eql(u8, request.method, "eth_getBlockByHash")) {
            self.parent_reads += 1;
            const requested = try @import("../rpc/parse.zig").parseHash32Value(args[0]);
            try std.testing.expectEqual(self.header.parent_hash, requested);
            return allocator.dupe(u8, self.parent_json orelse "null");
        }
        try std.testing.expectEqualStrings("0x1312d00", args[args.len - 1].string);
        const present = std.mem.eql(u8, args[0].string, target);
        if (std.mem.eql(u8, request.method, "eth_getCode")) {
            self.codes += 1;
            try std.testing.expect(present);
            if (self.fault == .bad_code) return allocator.dupe(u8, "\"0xff\"");
            return std.fmt.allocPrint(allocator, "\"0x{x}\"", .{self.code});
        }
        try std.testing.expectEqualStrings("eth_getProof", request.method);
        var slots: []const u8 = "";
        defer if (slots.len != 0) allocator.free(slots);
        if (args[1].array.items.len == 0) {
            self.accounts += 1;
        } else {
            self.slots += 1;
            if (self.fault == .timeout) return error.UpstreamTimeout;
            if (self.fault == .malformed_slot) return allocator.dupe(u8, "{}");
            const slot = args[1].array.items[0].string;
            const v: u8 = if (self.fault == .bad_slot) 41 else if (std.mem.eql(u8, slot, key_zero)) 42 else 0;
            slots = try std.fmt.allocPrint(allocator, "{{\"key\":\"{s}\",\"value\":\"0x{x}\",\"proof\":[\"0x{x}\"]}}", .{ slot, v, self.storage_leaf });
        }
        const balance: u64 = if (self.fault == .bad_account) 1 else if (present) 1000 else 0;
        return std.fmt.allocPrint(allocator, "{{\"nonce\":\"0x{x}\",\"balance\":\"0x{x}\",\"codeHash\":\"0x{x}\",\"storageHash\":\"0x{x}\"," ++
            "\"accountProof\":[\"0x{x}\"],\"storageProof\":[{s}]}}", .{
            @intFromBool(present),                                                                          balance,
            if (present) primitives.Hash.keccak256(self.code) else primitives.AccountState.EMPTY_CODE_HASH, if (present) primitives.Hash.keccak256(self.storage_leaf) else primitives.AccountState.EMPTY_TRIE_ROOT,
            self.account_leaf,                                                                              slots,
        });
    }
};

test "light simulation executes authenticated SLOAD and isolates SSTORE across requests and probes" {
    var fixture = try Fixture.init(&increment);
    defer fixture.deinit();
    var call = try fixture.run(.call, params);
    defer dispatch_wiring.deinitJsonValue(std.testing.allocator, &call);
    try std.testing.expectEqualStrings("0x" ++ (std.mem.asBytes(&@as([31][2]u8, @splat("00".*)))) ++ "2b", call.string);
    var gas = try fixture.run(.estimate_gas, params);
    defer dispatch_wiring.deinitJsonValue(std.testing.allocator, &gas);
    try std.testing.expect(try std.fmt.parseInt(u64, gas.string[2..], 16) > 21_000);
    var list = try fixture.run(.create_access_list, params);
    defer dispatch_wiring.deinitJsonValue(std.testing.allocator, &list);
    const entry = list.object.get("accessList").?.array.items[0].object;
    try std.testing.expectEqualStrings(target, entry.get("address").?.string);
    try std.testing.expectEqualStrings(key_zero, entry.get("storageKeys").?.array.items[0].string);
    try std.testing.expect(list.object.get("error") == null);
    try std.testing.expectEqual(@as(usize, 3), fixture.accounts);
    try std.testing.expectEqual(@as(usize, 3), fixture.codes);
    try std.testing.expectEqual(@as(usize, 3), fixture.slots);
}

test "light simulation rejects tampered Merkle proofs, bytecode, malformed and failed reads for every method" {
    var fixture = try Fixture.init(&increment);
    defer fixture.deinit();
    for ([_]sim.LightMethod{ .call, .estimate_gas, .create_access_list }) |method| {
        fixture.fault = .bad_account;
        try std.testing.expectError(error.ProofVerifyFailed, fixture.run(method, params));
        fixture.fault = .bad_code;
        try std.testing.expectError(error.ProofVerifyFailed, fixture.run(method, params));
        fixture.fault = .bad_slot;
        try std.testing.expectError(error.ProofVerifyFailed, fixture.run(method, params));
        fixture.fault = .malformed_slot;
        try std.testing.expectError(error.MalformedProof, fixture.run(method, params));
        fixture.fault = .timeout;
        try std.testing.expectError(error.UpstreamTimeout, fixture.run(method, params));
    }
}

test "light simulation full storage replacement shadows unseen slots and sparse overrides preserve them" {
    var fixture = try Fixture.init(&increment);
    defer fixture.deinit();
    const prefix = "[" ++ tx ++ ",\"latest\",{\"" ++ target ++ "\":{";
    var replaced = try fixture.run(.call, prefix ++ "\"state\":{}}}]");
    defer dispatch_wiring.deinitJsonValue(std.testing.allocator, &replaced);
    try std.testing.expectEqualStrings("0x" ++ (std.mem.asBytes(&@as([31][2]u8, @splat("00".*)))) ++ "01", replaced.string);
    try std.testing.expectEqual(@as(usize, 0), fixture.slots);
    var patched = try fixture.run(.call, prefix ++ "\"stateDiff\":{}}}]");
    defer dispatch_wiring.deinitJsonValue(std.testing.allocator, &patched);
    try std.testing.expectEqualStrings("0x" ++ (std.mem.asBytes(&@as([31][2]u8, @splat("00".*)))) ++ "2b", patched.string);
    try std.testing.expectEqual(@as(usize, 1), fixture.slots);
    try std.testing.expectError(error.InvalidParams, fixture.run(.call, prefix ++ "\"state\":{},\"stateDiff\":{}}}]"));
}

test "light simulation BASEFEE and BLOCKHASH use the selected verified payload even without gasPrice" {
    var fixture = try Fixture.init(&increment);
    defer fixture.deinit();
    const prefix = "[" ++ tx ++ ",\"latest\",{\"" ++ target ++ "\":{\"code\":\"0x";
    const suffix = "60005260206000f3\"}}]";
    var base = try fixture.run(.call, prefix ++ "48" ++ suffix);
    defer dispatch_wiring.deinitJsonValue(std.testing.allocator, &base);
    try std.testing.expectEqualStrings("0x" ++ (std.mem.asBytes(&@as([31][2]u8, @splat("00".*)))) ++ "c7", base.string);
    var parent = try fixture.run(.call, prefix ++ "6301312cff40" ++ suffix);
    defer dispatch_wiring.deinitJsonValue(std.testing.allocator, &parent);
    try std.testing.expectEqualStrings("0x" ++ (std.mem.asBytes(&@as([32][2]u8, @splat("77".*)))), parent.string);
    try std.testing.expectError(error.ProofVerifyFailed, fixture.run(.call, prefix ++ "6301312cfe40" ++ suffix));
    try std.testing.expectEqual(@as(usize, 0), fixture.codes);
}

test "light simulation block overrides use the verified root for reads and apply to every method" {
    var fixture = try Fixture.init(&increment);
    defer fixture.deinit();
    // SLOAD(0) + NUMBER, returned as a word. Fixture checks every proof tag
    // refers to the original head, even though NUMBER sees the override.
    const overridden = "[" ++ tx ++ ",\"latest\",{\"" ++ target ++
        "\":{\"code\":\"0x600054430160005260206000f3\"}},{\"number\":\"0x3\"}]";
    for ([_]sim.LightMethod{ .call, .estimate_gas, .create_access_list }) |method| {
        var v = try fixture.run(method, overridden);
        defer dispatch_wiring.deinitJsonValue(std.testing.allocator, &v);
        switch (method) {
            .call => try std.testing.expectEqualStrings("0x" ++ (std.mem.asBytes(&@as([31][2]u8, @splat("00".*)))) ++ "2d", v.string),
            .estimate_gas => try std.testing.expect(try std.fmt.parseInt(u64, v.string[2..], 16) > 21000),
            .create_access_list => {
                const entry = v.object.get("accessList").?.array.items[0].object;
                try std.testing.expectEqualStrings(key_zero, entry.get("storageKeys").?.array.items[0].string);
            },
        }
    }
    try std.testing.expectEqual(@as(usize, 3), fixture.slots);
    try std.testing.expectEqual(@as(usize, 0), fixture.codes);
}

test "light simulation runtime selects the safe header and RPC propagates failed proofs" {
    const runtime = @import("../node/runtime.zig");
    const dispatcher = @import("../rpc/dispatcher.zig");
    const pipeline = @import("../rpc/pipeline.zig");
    const allocator = std.testing.allocator;
    var fixture = try Fixture.init(&increment);
    defer fixture.deinit();
    var rt = try runtime.NodeRuntime.init(allocator, .{
        .mode = .light,
        .light = .{
            .network = .mainnet,
            .consensus_rpc_url = "fixture://beacon",
            .proof_resolver = .{ .context = &fixture, .resolve = Fixture.resolve },
            .advance_on_request = false,
            .checkpoint = @splat(0xaa),
            .checkpoint_source = .explicit,
        },
    });
    defer rt.deinit();
    try rt.setLightSyncProgress(.synced, 3, 2, 1, fixture.header.block_number + 1);
    try rt.setLightSafeReadHead(.fromExecution(fixture.header));
    var handlers = dispatcher.HandlerRegistry{};
    dispatch_wiring.install(&handlers, &rt);
    const rpc = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"eth_call\",\"params\":[" ++ tx ++ ",\"safe\"]}";
    const success = (try pipeline.handleJsonRpcBytes(allocator, rpc, &handlers, .{})).?;
    defer allocator.free(success);
    const result = try std.json.parseFromSlice(std.json.Value, allocator, success, .{});
    defer result.deinit();
    try std.testing.expectEqualStrings("0x" ++ (std.mem.asBytes(&@as([31][2]u8, @splat("00".*)))) ++ "2b", result.value.object.get("result").?.string);
    fixture.fault = .bad_slot;
    const failure = (try pipeline.handleJsonRpcBytes(allocator, rpc, &handlers, .{})).?;
    defer allocator.free(failure);
    const envelope = try std.json.parseFromSlice(std.json.Value, allocator, failure, .{});
    defer envelope.deinit();
    try std.testing.expectEqual(@as(i64, -32014), envelope.value.object.get("error").?.object.get("code").?.integer);
}

test "light simulation creation uses proven caller nonce and exclusion for the fresh contract" {
    var fixture = try Fixture.init(&increment);
    defer fixture.deinit();
    // Returning 0xfe installs one byte into the transiently created account.
    const creation = "[{\"from\":\"" ++ target ++ "\",\"nonce\":\"0x1\"," ++
        "\"data\":\"0x60fe60005360016000f3\"},\"latest\"]";
    var v = try fixture.run(.call, creation);
    defer dispatch_wiring.deinitJsonValue(std.testing.allocator, &v);
    try std.testing.expectEqualStrings("0xfe", v.string);
    try std.testing.expectEqual(@as(usize, 2), fixture.accounts);
    try std.testing.expectEqual(@as(usize, 0), fixture.slots);
}

test "light simulation keeps user-supplied access list entries across warm probes" {
    var fixture = try Fixture.init(&increment);
    defer fixture.deinit();
    const extra = "0x3333333333333333333333333333333333333333";
    const json = "[{\"to\":\"" ++ target ++ "\",\"accessList\":[{\"address\":\"" ++ extra ++
        "\",\"storageKeys\":[]}]}]";
    var v = try fixture.run(.create_access_list, json);
    defer dispatch_wiring.deinitJsonValue(std.testing.allocator, &v);
    const list = v.object.get("accessList").?.array.items;
    try std.testing.expectEqual(@as(usize, 2), list.len);
    try std.testing.expectEqualStrings(extra, list[1].object.get("address").?.string);
}

test "light simulation rejects a bad storage proof inside a nested call whose caller discards its result" {
    var fixture = try Fixture.init(&increment);
    defer fixture.deinit();
    fixture.fault = .bad_slot;
    const outer = "0x2222222222222222222222222222222222222222";
    const json = "[{\"to\":\"" ++ outer ++ "\"},\"latest\",{\"" ++ outer ++
        "\":{\"code\":\"0x6000600060006000600073" ++ (std.mem.asBytes(&@as([20][2]u8, @splat("11".*)))) ++ "5af15000\"}}]";
    try std.testing.expectError(error.ProofVerifyFailed, fixture.run(.call, json));
    try std.testing.expectEqual(@as(usize, 1), fixture.slots);
}

test "light simulation checks the nonce override and returns the authenticated revert payload" {
    var fixture = try Fixture.init(&increment);
    defer fixture.deinit();
    const json = "[{\"from\":\"" ++ target ++ "\",\"to\":\"" ++ target ++ "\",\"nonce\":\"0x7\"},\"latest\"," ++
        "{\"" ++ target ++ "\":{\"nonce\":\"0x7\",\"code\":\"0x60005460005260206000fd\"}}]";
    try std.testing.expectError(error.ExecutionFailed, fixture.run(.call, json));
    try std.testing.expectEqualStrings("0x" ++ (std.mem.asBytes(&@as([31][2]u8, @splat("00".*)))) ++ "2a", sim.takeLastExecutionErrorData().?);
}

test "light simulation BLOCKHASH verifies ancestor header RLP and reuses it across gas probes" {
    const allocator = std.testing.allocator;
    var fixture = try Fixture.init(&increment);
    defer fixture.deinit();
    const parent = primitives.BlockHeader.BlockHeader{
        .parent_hash = @splat(0x33),
        .number = fixture.header.block_number - 1,
        .base_fee_per_gas = 1,
    };
    const rlp = try primitives.BlockHeader.rlpEncode(&parent, allocator);
    defer allocator.free(rlp);
    fixture.header.parent_hash = primitives.Hash.keccak256(rlp);
    const zero = comptime "0x" ++ (std.mem.asBytes(&@as([32][2]u8, @splat("00".*))));
    const response = try std.fmt.allocPrint(allocator, "{{\"hash\":\"0x{x}\",\"parentHash\":\"0x{x}\",\"sha3Uncles\":\"" ++ zero ++ "\"," ++
        "\"miner\":\"0x" ++ (std.mem.asBytes(&@as([20][2]u8, @splat("00".*)))) ++ "\",\"stateRoot\":\"" ++ zero ++ "\",\"transactionsRoot\":\"" ++ zero ++ "\"," ++
        "\"receiptsRoot\":\"" ++ zero ++ "\",\"logsBloom\":\"0x" ++ (std.mem.asBytes(&@as([256][2]u8, @splat("00".*)))) ++ "\",\"difficulty\":\"0x0\"," ++
        "\"number\":\"0x{x}\",\"gasLimit\":\"0x0\",\"gasUsed\":\"0x0\",\"timestamp\":\"0x0\",\"extraData\":\"0x\"," ++
        "\"mixHash\":\"" ++ zero ++ "\",\"nonce\":\"0x0000000000000000\",\"baseFeePerGas\":\"0x1\"}}", .{ fixture.header.parent_hash, parent.parent_hash, parent.number });
    defer allocator.free(response);
    fixture.parent_json = response;
    const json = "[" ++ tx ++ ",\"latest\",{\"" ++ target ++
        "\":{\"code\":\"0x6301312cfe4060005260206000f3\"}}]";
    var v = try fixture.run(.call, json);
    defer dispatch_wiring.deinitJsonValue(allocator, &v);
    try std.testing.expectEqualStrings("0x" ++ (std.mem.asBytes(&@as([32][2]u8, @splat("33".*)))), v.string);
    var gas = try fixture.run(.estimate_gas, json);
    defer dispatch_wiring.deinitJsonValue(allocator, &gas);
    try std.testing.expectEqual(@as(usize, 2), fixture.parent_reads);
    const fee = std.mem.find(u8, response, "baseFeePerGas\":\"0x1").? + "baseFeePerGas\":\"0x".len;
    response[fee] = '2';
    try std.testing.expectError(error.ProofVerifyFailed, fixture.run(.call, json));
}
