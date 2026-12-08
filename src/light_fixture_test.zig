//! In-process Beacon API and execution JSON-RPC endpoints for light-mode
//! tests. The chain serves real SSZ Merkle proofs and real RLP-hashed
//! execution headers, so the production verifier runs unchanged. Only the
//! BLS aggregate check is replaced, through the injected platform verifier.
const std = @import("std");
const native_io = @import("platform/native/io.zig");
const primitives = @import("primitives");
const consensus_verifier = @import("consensus_verifier.zig");
const platform = @import("platform/root.zig");
const runtime = @import("node/runtime.zig");
const jsonrpc = @import("jsonrpc");
const dispatcher = @import("rpc/dispatcher.zig");

pub const GENESIS_TIME: u64 = 1606824023;
const GENESIS_ROOT_HEX = "4b363db94e286120d76eb905340fdd4e54bfe9f06bf33ff6cf5ad27f511bfe95";
/// Mainnet Fulu slot, far from a sync committee period boundary.
const FIRST_SLOT: u64 = 411392 * 32 + 10;
const ZERO: [32]u8 = @splat(0);
const PUBKEY: [48]u8 = @splat(0xaa);
const AGGREGATE: [48]u8 = @splat(0xbb);

pub const EndpointMode = enum { healthy, down, lying };

const Endpoint = struct { name: []const u8, mode: EndpointMode = .healthy, requests: usize = 0 };

const Block = struct { hash: [32]u8, json: []const u8, receipts_json: []const u8 };

pub const Chain = struct {
    arena: std.heap.ArenaAllocator,
    mutex: native_io.Mutex = .{},
    now_seconds: u64 = 0,
    finalized: primitives.LightClientHeader.LightClientHeader = undefined,
    attested: primitives.LightClientHeader.LightClientHeader = undefined,
    bootstraps: std.ArrayList(primitives.LightClientHeader.LightClientHeader) = .empty,
    blocks: std.ArrayList(Block) = .empty,
    endpoints: [4]Endpoint = @splat(.{ .name = "" }),
    endpoint_count: usize = 0,

    /// Starts a chain with one finalized block and one newer attested block.
    pub fn init(self: *Chain, allocator: std.mem.Allocator) !void {
        self.* = .{ .arena = std.heap.ArenaAllocator.init(allocator) };
        const first = try self.storeEmptyBlock(null, 100, FIRST_SLOT);
        self.finalized = makeHeader(FIRST_SLOT, committeeStateRoot(), first);
        try self.bootstraps.append(self.arena.allocator(), self.finalized);
        self.attested = self.finalized;
        try self.addEmptyBlockLocked();
    }

    pub fn deinit(self: *Chain) void {
        self.arena.deinit();
    }

    /// Declares an endpoint by a substring of its URL so tests can fail it.
    pub fn endpoint(self: *Chain, name: []const u8, mode: EndpointMode) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        for (self.endpoints[0..self.endpoint_count]) |*entry| {
            if (std.mem.eql(u8, entry.name, name)) {
                entry.mode = mode;
                return;
            }
        }
        self.endpoints[self.endpoint_count] = .{ .name = name, .mode = mode };
        self.endpoint_count += 1;
    }

    pub fn requests(self: *Chain, name: []const u8) usize {
        self.mutex.lock();
        defer self.mutex.unlock();
        for (self.endpoints[0..self.endpoint_count]) |entry| {
            if (std.mem.eql(u8, entry.name, name)) return entry.requests;
        }
        return 0;
    }

    pub fn advanceClock(self: *Chain, seconds: u64) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        self.now_seconds += seconds;
    }

    pub fn checkpoint(self: *Chain) [32]u8 {
        self.mutex.lock();
        defer self.mutex.unlock();
        return consensus_verifier.beaconHeaderRoot(self.finalized.beacon);
    }

    pub fn headNumber(self: *Chain) u64 {
        self.mutex.lock();
        defer self.mutex.unlock();
        return self.attested.execution.block_number;
    }

    pub fn headHash(self: *Chain) [32]u8 {
        self.mutex.lock();
        defer self.mutex.unlock();
        return self.attested.execution.block_hash;
    }

    /// Appends an empty execution block and attests it one slot later.
    pub fn addEmptyBlock(self: *Chain) !void {
        self.mutex.lock();
        defer self.mutex.unlock();
        try self.addEmptyBlockLocked();
    }

    fn addEmptyBlockLocked(self: *Chain) !void {
        const slot = self.attested.beacon.slot + 1;
        const parent = self.attested.execution;
        const execution = try self.storeEmptyBlock(parent, parent.block_number + 1, slot);
        self.attest(slot, execution);
    }

    /// Attests an externally produced block, such as an execution-apis vector.
    pub fn addBlock(
        self: *Chain,
        execution: primitives.LightClientHeader.LightClientHeader.ExecutionPayloadHeaderFields,
        block_json: []const u8,
        receipts_json: []const u8,
    ) !void {
        self.mutex.lock();
        defer self.mutex.unlock();
        const a = self.arena.allocator();
        try self.blocks.append(a, .{
            .hash = execution.block_hash,
            .json = try a.dupe(u8, block_json),
            .receipts_json = try a.dupe(u8, receipts_json),
        });
        self.attest(self.attested.beacon.slot + 1, execution);
    }

    /// Finalizes the current head block at the next epoch boundary, where a
    /// checkpoint root is defined, then attests a new empty block that
    /// carries the finality proof.
    pub fn finalizeHead(self: *Chain) !void {
        self.mutex.lock();
        defer self.mutex.unlock();
        const boundary = (self.attested.beacon.slot / 32 + 1) * 32;
        self.finalized = makeHeader(boundary, committeeStateRoot(), self.attested.execution);
        self.attested.beacon.slot = boundary;
        try self.bootstraps.append(self.arena.allocator(), self.finalized);
        try self.addEmptyBlockLocked();
    }

    fn attest(
        self: *Chain,
        slot: u64,
        execution: primitives.LightClientHeader.LightClientHeader.ExecutionPayloadHeaderFields,
    ) void {
        const finalized_root = consensus_verifier.beaconHeaderRoot(self.finalized.beacon);
        self.attested = makeHeader(slot, foldZero(finalized_root, 169), execution);
        self.now_seconds = GENESIS_TIME + (slot + 3) * 12;
    }

    fn storeEmptyBlock(
        self: *Chain,
        parent: ?primitives.LightClientHeader.LightClientHeader.ExecutionPayloadHeaderFields,
        number: u64,
        slot: u64,
    ) !primitives.LightClientHeader.LightClientHeader.ExecutionPayloadHeaderFields {
        const a = self.arena.allocator();
        var header = primitives.BlockHeader.BlockHeader{};
        header.parent_hash = if (parent) |p| p.block_hash else ZERO;
        header.ommers_hash = primitives.BlockHeader.EMPTY_OMMERS_HASH;
        header.state_root = primitives.AccountState.EMPTY_TRIE_ROOT;
        header.transactions_root = primitives.BlockHeader.EMPTY_TRANSACTIONS_ROOT;
        header.receipts_root = primitives.BlockHeader.EMPTY_RECEIPTS_ROOT;
        header.number = number;
        header.gas_limit = 30_000_000;
        header.timestamp = GENESIS_TIME + slot * 12;
        header.base_fee_per_gas = 7;
        header.withdrawals_root = primitives.BlockHeader.EMPTY_WITHDRAWALS_ROOT;
        header.blob_gas_used = 0;
        header.excess_blob_gas = 0;
        header.parent_beacon_block_root = ZERO;
        header.requests_hash = @splat(0x5e);
        const encoded = try primitives.BlockHeader.rlpEncode(&header, a);
        const hash = primitives.Hash.keccak256(encoded);
        const json = try emptyBlockJson(a, &header, hash);
        try self.blocks.append(a, .{ .hash = hash, .json = json, .receipts_json = "[]" });

        var execution = std.mem.zeroes(primitives.LightClientHeader.LightClientHeader.ExecutionPayloadHeaderFields);
        execution.fork = .electra;
        execution.parent_hash = header.parent_hash;
        execution.state_root = header.state_root;
        execution.receipts_root = header.receipts_root;
        execution.block_number = number;
        execution.gas_limit = header.gas_limit;
        execution.timestamp = header.timestamp;
        execution.base_fee_per_gas = 7;
        execution.block_hash = hash;
        return execution;
    }

    pub fn clock(self: *Chain) platform.Clock {
        return .{ .ptr = self, .vtable = &.{ .nowUnixSeconds = nowUnixSeconds, .nowMonotonicNs = nowMonotonicNs } };
    }

    pub fn transport(self: *Chain) platform.HttpTransport {
        return .{ .ptr = self, .vtable = &.{ .send = send } };
    }

    pub fn blsVerifier(self: *Chain) platform.BlsVerifier {
        return .{ .ptr = self, .vtable = &.{ .verifySyncCommitteeSignature = acceptSignature } };
    }

    pub fn services(self: *Chain) platform.PlatformServices {
        return .{ .clock = self.clock(), .http = self.transport(), .bls_verifier = self.blsVerifier() };
    }

    fn nowUnixSeconds(ptr: *anyopaque) u64 {
        const self: *Chain = @ptrCast(@alignCast(ptr));
        self.mutex.lock();
        defer self.mutex.unlock();
        return self.now_seconds;
    }

    fn nowMonotonicNs(ptr: *anyopaque) i128 {
        return @as(i128, nowUnixSeconds(ptr)) * std.time.ns_per_s;
    }

    fn acceptSignature(
        _: *anyopaque,
        _: *const [512][48]u8,
        _: *const [64]u8,
        _: u64,
        _: *const [32]u8,
        _: *const [96]u8,
    ) platform.crypto.BlsVerifyError!void {}

    fn send(
        ptr: *anyopaque,
        allocator: std.mem.Allocator,
        request: platform.http.Request,
    ) platform.http.Error!platform.http.Response {
        const self: *Chain = @ptrCast(@alignCast(ptr));
        self.mutex.lock();
        defer self.mutex.unlock();
        var mode: EndpointMode = .healthy;
        for (self.endpoints[0..self.endpoint_count]) |*entry| {
            if (std.mem.find(u8, request.url, entry.name) == null) continue;
            entry.requests += 1;
            mode = entry.mode;
        }
        if (mode == .down) return error.NetworkFailed;
        var scratch = std.heap.ArenaAllocator.init(allocator);
        defer scratch.deinit();
        const body = self.respond(scratch.allocator(), request, mode == .lying) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return .{ .status = 404, .body = try allocator.dupe(u8, "{}") },
        };
        return .{ .status = 200, .body = try allocator.dupe(u8, body) };
    }

    fn respond(self: *Chain, a: std.mem.Allocator, request: platform.http.Request, lying: bool) ![]const u8 {
        const url = request.url;
        if (request.method == .POST) return self.respondExecution(a, request.body, lying);
        if (std.mem.find(u8, url, "/light_client/bootstrap/0x")) |at| {
            const root = try parseRoot(url[at + "/light_client/bootstrap/".len ..]);
            return bootstrapJson(a, try self.findBootstrap(root));
        }
        if (std.mem.endsWith(u8, url, "/beacon/genesis")) return std.fmt.allocPrint(
            a,
            "{{\"data\":{{\"genesis_time\":\"{}\",\"genesis_validators_root\":\"0x{s}\"}}}}",
            .{ GENESIS_TIME, GENESIS_ROOT_HEX },
        );
        if (std.mem.find(u8, url, "/beacon/headers/0x")) |at| {
            const root = try parseRoot(url[at + "/beacon/headers/".len ..]);
            const header = try self.findBootstrap(root);
            return std.fmt.allocPrint(a, "{{\"data\":{{\"root\":\"0x{x}\",\"header\":{{\"message\":{s}}}}}}}", .{
                &root, try beaconJson(a, header.beacon),
            });
        }
        if (std.mem.find(u8, url, "/light_client/updates") != null) return "[]";
        var attested = self.attested;
        // A lying endpoint claims a block the Beacon body root does not commit to.
        if (lying) attested.execution.block_number += 1;
        const signed = try std.fmt.allocPrint(a, "\"attested_header\":{s},\"sync_aggregate\":{{" ++
            "\"sync_committee_bits\":\"0x" ++ (std.mem.asBytes(&@as([64][2]u8, @splat("ff".*)))) ++ "\",\"sync_committee_signature\":\"0x" ++ (std.mem.asBytes(&@as([96][2]u8, @splat("00".*)))) ++
            "\"}},\"signature_slot\":\"{}\"", .{ try headerJson(a, attested), attested.beacon.slot + 1 });
        if (std.mem.endsWith(u8, url, "/light_client/optimistic_update")) {
            return std.fmt.allocPrint(a, "{{\"version\":\"fulu\",\"data\":{{{s}}}}}", .{signed});
        }
        if (!std.mem.endsWith(u8, url, "/light_client/finality_update")) return error.UnknownPath;
        return std.fmt.allocPrint(a, "{{\"version\":\"fulu\",\"data\":{{{s},\"finalized_header\":{s}," ++
            "\"finality_branch\":{s}}}}}", .{ signed, try headerJson(a, self.finalized), try zeroBranchJson(a, 7) });
    }

    fn findBootstrap(self: *Chain, root: [32]u8) !primitives.LightClientHeader.LightClientHeader {
        for (self.bootstraps.items) |header| {
            const candidate = consensus_verifier.beaconHeaderRoot(header.beacon);
            if (std.mem.eql(u8, &candidate, &root)) return header;
        }
        return error.UnknownRoot;
    }

    fn respondExecution(self: *Chain, a: std.mem.Allocator, body: []const u8, lying: bool) ![]const u8 {
        const envelope = try std.json.parseFromSliceLeaky(std.json.Value, a, body, .{});
        const method = envelope.object.get("method").?.string;
        const params = envelope.object.get("params").?.array.items;
        var result: []const u8 = "null";
        if (std.mem.eql(u8, method, "eth_maxPriorityFeePerGas")) result = "\"0x1\"";
        const by_hash = std.mem.eql(u8, method, "eth_getBlockByHash");
        if (by_hash or std.mem.eql(u8, method, "eth_getBlockReceipts")) {
            const hash = try parseRoot(params[0].string);
            for (self.blocks.items) |block| {
                if (!std.mem.eql(u8, &block.hash, &hash)) continue;
                result = if (by_hash) block.json else block.receipts_json;
            }
            // A lying endpoint serves a header that no longer hashes to the request.
            const forged = "\"gasUsed\":\"0x1\",\"x\":";
            if (lying and by_hash) result = try std.mem.replaceOwned(u8, a, result, "\"gasUsed\":", forged);
        }
        return std.fmt.allocPrint(a, "{{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{s}}}", .{result});
    }
};

fn parseRoot(text: []const u8) ![32]u8 {
    if (text.len < 66) return error.InvalidRoot;
    var root: [32]u8 = undefined;
    _ = try std.fmt.hexToBytes(&root, text[2..66]);
    return root;
}

fn foldZero(leaf: [32]u8, gindex: u64) [32]u8 {
    var root = leaf;
    var index = gindex;
    while (index > 1) : (index >>= 1) {
        root = if (index % 2 == 0)
            primitives.Ssz.merkle.hashPair(root, ZERO)
        else
            primitives.Ssz.merkle.hashPair(ZERO, root);
    }
    return root;
}

fn pubkeyRoot(key: [48]u8) [32]u8 {
    var tail: [32]u8 = @splat(0);
    @memcpy(tail[0..16], key[32..48]);
    return primitives.Ssz.merkle.hashPair(key[0..32].*, tail);
}

/// Beacon state root that commits to the fixture sync committee at the
/// Electra current-sync-committee generalized index.
fn committeeStateRoot() [32]u8 {
    var keys_root = pubkeyRoot(PUBKEY);
    for (0..9) |_| keys_root = primitives.Ssz.merkle.hashPair(keys_root, keys_root);
    return foldZero(primitives.Ssz.merkle.hashPair(keys_root, pubkeyRoot(AGGREGATE)), 86);
}

fn makeHeader(
    slot: u64,
    state_root: [32]u8,
    execution: primitives.LightClientHeader.LightClientHeader.ExecutionPayloadHeaderFields,
) primitives.LightClientHeader.LightClientHeader {
    const execution_root = consensus_verifier.executionPayloadHeaderFieldsRoot(&execution, .electra) catch ZERO;
    return primitives.LightClientHeader.LightClientHeader.fromWithFork(
        .electra,
        primitives.LightClientHeader.LightClientHeader.BeaconBlockHeader.from(
            slot,
            0,
            ZERO,
            state_root,
            foldZero(execution_root, 25),
        ),
        execution,
        @splat(ZERO),
    );
}

fn zeroBranchJson(a: std.mem.Allocator, len: usize) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.append(a, '[');
    for (0..len) |i| {
        if (i != 0) try out.append(a, ',');
        try out.appendSlice(a, "\"0x" ++ (std.mem.asBytes(&@as([32][2]u8, @splat("00".*)))) ++ "\"");
    }
    try out.append(a, ']');
    return out.items;
}

fn beaconJson(
    a: std.mem.Allocator,
    beacon: primitives.LightClientHeader.LightClientHeader.BeaconBlockHeader,
) ![]const u8 {
    return std.fmt.allocPrint(a, "{{\"slot\":\"{}\",\"proposer_index\":\"{}\",\"parent_root\":\"0x{x}\"," ++
        "\"state_root\":\"0x{x}\",\"body_root\":\"0x{x}\"}}", .{
        beacon.slot, beacon.proposer_index, &beacon.parent_root, &beacon.state_root, &beacon.body_root,
    });
}

fn headerJson(a: std.mem.Allocator, header: primitives.LightClientHeader.LightClientHeader) ![]const u8 {
    const e = header.execution;
    const execution = try std.fmt.allocPrint(a, "{{\"parent_hash\":\"0x{x}\",\"fee_recipient\":\"0x{x}\"," ++
        "\"state_root\":\"0x{x}\",\"receipts_root\":\"0x{x}\",\"logs_bloom\":\"0x{x}\",\"prev_randao\":\"0x{x}\"," ++
        "\"block_number\":\"{}\",\"gas_limit\":\"{}\",\"gas_used\":\"{}\",\"timestamp\":\"{}\"," ++
        "\"extra_data\":\"0x{x}\",\"base_fee_per_gas\":\"{}\",\"block_hash\":\"0x{x}\"," ++
        "\"transactions_root\":\"0x{x}\",\"withdrawals_root\":\"0x{x}\",\"blob_gas_used\":\"{}\"," ++
        "\"excess_blob_gas\":\"{}\"}}", .{
        &e.parent_hash,  &e.fee_recipient,   &e.state_root, &e.receipts_root,     &e.logs_bloom,
        &e.prev_randao,  e.block_number,     e.gas_limit,   e.gas_used,           e.timestamp,
        e.extraData(),   e.base_fee_per_gas, &e.block_hash, &e.transactions_root, &e.withdrawals_root,
        e.blob_gas_used, e.excess_blob_gas,
    });
    return std.fmt.allocPrint(a, "{{\"beacon\":{s},\"execution\":{s},\"execution_branch\":{s}}}", .{
        try beaconJson(a, header.beacon), execution, try zeroBranchJson(a, 4),
    });
}

fn bootstrapJson(a: std.mem.Allocator, header: primitives.LightClientHeader.LightClientHeader) ![]const u8 {
    var keys: std.ArrayList(u8) = .empty;
    for (0..512) |i| {
        if (i != 0) try keys.append(a, ',');
        try keys.appendSlice(a, "\"0x" ++ (std.mem.asBytes(&@as([48][2]u8, @splat("aa".*)))) ++ "\"");
    }
    return std.fmt.allocPrint(a, "{{\"version\":\"fulu\",\"data\":{{\"header\":{s},\"current_sync_committee\":{{" ++
        "\"pubkeys\":[{s}],\"aggregate_pubkey\":\"0x" ++ (std.mem.asBytes(&@as([48][2]u8, @splat("bb".*)))) ++ "\"}}," ++
        "\"current_sync_committee_branch\":{s}}}}}", .{
        try headerJson(a, header), keys.items, try zeroBranchJson(a, 6),
    });
}

fn emptyBlockJson(a: std.mem.Allocator, h: *const primitives.BlockHeader.BlockHeader, hash: [32]u8) ![]const u8 {
    return std.fmt.allocPrint(a, "{{\"hash\":\"0x{x}\",\"number\":\"0x{x}\",\"parentHash\":\"0x{x}\"," ++
        "\"sha3Uncles\":\"0x{x}\",\"miner\":\"0x{x}\",\"stateRoot\":\"0x{x}\",\"transactionsRoot\":\"0x{x}\"," ++
        "\"receiptsRoot\":\"0x{x}\",\"logsBloom\":\"0x{x}\",\"difficulty\":\"0x0\",\"gasLimit\":\"0x{x}\"," ++
        "\"gasUsed\":\"0x0\",\"timestamp\":\"0x{x}\",\"extraData\":\"0x\",\"mixHash\":\"0x{x}\"," ++
        "\"nonce\":\"0x0000000000000000\",\"baseFeePerGas\":\"0x{x}\",\"withdrawalsRoot\":\"0x{x}\"," ++
        "\"blobGasUsed\":\"0x0\",\"excessBlobGas\":\"0x0\",\"parentBeaconBlockRoot\":\"0x{x}\"," ++
        "\"requestsHash\":\"0x{x}\",\"transactions\":[],\"uncles\":[],\"withdrawals\":[]}}", .{
        &hash,                h.number,              &h.parent_hash,                &h.ommers_hash,
        &h.beneficiary.bytes, &h.state_root,         &h.transactions_root,          &h.receipts_root,
        &h.logs_bloom,        h.gas_limit,           h.timestamp,                   &h.mix_hash,
        h.base_fee_per_gas.?, &h.withdrawals_root.?, &h.parent_beacon_block_root.?, &h.requests_hash.?,
    });
}

pub const RuntimeOptions = struct {
    consensus: []const u8 = "http://beacon.test",
    execution: []const u8 = "http://execution.test",
    checkpoint: ?[32]u8 = null,
    checkpoint_dir: ?[]const u8 = null,
    checkpoint_store: ?platform.CheckpointStore = null,
    scheduler: ?platform.Scheduler = null,
    advance_on_request: bool = false,
};

/// Light runtime wired to the fixture chain. Without a scheduler the test
/// drives `startLightSync` and `advanceLightSync` itself.
pub fn initRuntime(chain: *Chain, options: RuntimeOptions) !runtime.NodeRuntime {
    var services = chain.services();
    services.checkpoint_store = options.checkpoint_store;
    services.scheduler = options.scheduler;
    return runtime.NodeRuntime.init(std.testing.allocator, .{
        .mode = .light,
        .platform = services,
        .light = .{
            .network = .mainnet,
            .consensus_rpc_url = options.consensus,
            .proof_rpc_url = options.execution,
            .advance_on_request = options.advance_on_request,
            .checkpoint = options.checkpoint,
            .checkpoint_dir = options.checkpoint_dir,
        },
    });
}

/// Dispatches one JSON-RPC call with `params_json` through installed handlers.
pub fn call(
    handlers: *const dispatcher.HandlerRegistry,
    method: []const u8,
    params_json: []const u8,
) !jsonrpc.envelope.ResponseEnvelope {
    const allocator = std.testing.allocator;
    const params = try std.json.parseFromSlice(std.json.Value, allocator, params_json, .{});
    defer params.deinit();
    return dispatcher.dispatch(allocator, .{
        .jsonrpc = "2.0",
        .id = .{ .integer = 1 },
        .method = method,
        .params = params.value,
    }, handlers);
}

pub const Vector = struct {
    execution: primitives.LightClientHeader.LightClientHeader.ExecutionPayloadHeaderFields,
    block: std.json.Value,
    receipts: std.json.Value,
};

fn vectorResult(a: std.mem.Allocator, comptime file: []const u8) !std.json.Value {
    const path = "lib/execution-apis/tests/" ++ file;
    const input = std.Io.Dir.cwd().readFileAlloc(native_io.handle(), path, a, .limited(1 << 20)) catch |err| switch (err) {
        error.FileNotFound => return error.SkipZigTest,
        else => return err,
    };
    var lines = std.mem.tokenizeScalar(u8, input, '\n');
    while (lines.next()) |line| {
        if (!std.mem.startsWith(u8, line, "<< ")) continue;
        const envelope = try std.json.parseFromSliceLeaky(std.json.Value, a, line[3..], .{});
        return envelope.object.get("result") orelse error.InvalidFixture;
    }
    return error.InvalidFixture;
}

/// The pinned execution-apis block with transactions, receipts and logs, plus
/// the Beacon execution payload fields that commit to it.
pub fn vector(a: std.mem.Allocator) !Vector {
    const block = try vectorResult(a, "eth_getBlockByNumber/get-latest.io");
    const batch = try vectorResult(a, "eth_getBlockReceipts/get-block-receipts-latest.io");
    const text = struct {
        fn get(value: std.json.Value, key: []const u8) []const u8 {
            return value.object.get(key).?.string;
        }
    }.get;
    var execution = std.mem.zeroes(primitives.LightClientHeader.LightClientHeader.ExecutionPayloadHeaderFields);
    execution.fork = .electra;
    execution.block_hash = try parseRoot(text(block, "hash"));
    execution.state_root = try parseRoot(text(block, "stateRoot"));
    execution.receipts_root = try parseRoot(text(block, "receiptsRoot"));
    _ = try std.fmt.hexToBytes(&execution.logs_bloom, text(block, "logsBloom")[2..]);
    execution.block_number = try std.fmt.parseInt(u64, text(block, "number")[2..], 16);
    execution.gas_limit = try std.fmt.parseInt(u64, text(block, "gasLimit")[2..], 16);
    execution.gas_used = try std.fmt.parseInt(u64, text(block, "gasUsed")[2..], 16);
    execution.base_fee_per_gas = try std.fmt.parseInt(u256, text(block, "baseFeePerGas")[2..], 16);
    return .{ .execution = execution, .block = block, .receipts = batch };
}

test "fixture chain serves a bootstrap that the production verifier accepts" {
    var chain: Chain = undefined;
    try chain.init(std.testing.allocator);
    defer chain.deinit();
    const consensus_sync = @import("consensus_sync.zig");
    var engine = consensus_sync.ConsensusSyncEngine.initWithServices(
        consensus_sync.NetworkConfig.mainnet("http://beacon.test"),
        chain.services(),
    );
    try engine.sync(std.testing.allocator, chain.checkpoint(), .{ .source = "test" });
    try std.testing.expectEqual(consensus_sync.SyncStatus.synced, engine.status);
    try std.testing.expectEqual(chain.headNumber(), engine.store.optimistic_header.execution.block_number);
    try std.testing.expectEqual(@as(u64, 100), engine.verifiedFinalizedHeader().execution.block_number);
}
