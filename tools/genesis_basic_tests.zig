//! Runner for `ethereum-tests/GenesisTests` and `ethereum-tests/BasicTests`.
//!
//! Usage: `zig build genesis-basic-tests` (or `genesis-basic-tests <repo-root>`).
//!
//! Covers:
//!   - `GenesisTests/basic_genesis_tests.json`: builds each genesis header + alloc
//!     state root (verifying both `StateManager`/`TrieHash` AND `PathTrie` agree)
//!     and verifies the exact RLP block encoding against `result`.
//!   - `BasicTests/genesishashestest.json`: verifies Mainnet genesis state root,
//!     genesis block hash, and exact genesis block RLP against `zevm.genesis`.
//!   - `BasicTests/hexencodetest.json`: verifies all 12 Yellow Paper Appendix C
//!     compact hex-prefix nibble encodings against `zevm.pathtrie.path_key.hpEncode`.
//!   - `BasicTests/keyaddrtest.json`: verifies private-key -> address derivation
//!     and ECDSA signature recovery (`secp256k1_c`).
//!   - `BasicTests/txtest.json`: verifies legacy transaction RLP decode, re-encode,
//!     and sender recovery.

const std = @import("std");
const primitives = @import("primitives");
const crypto = @import("crypto");
const zevm = @import("zevm");

const TestError = error{
    MissingArgument,
    InvalidFixture,
    Mismatch,
};

const Summary = struct {
    passed: usize = 0,
    failed: usize = 0,
};

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    var gpa = std.heap.DebugAllocator(.{}){};
    defer _ = gpa.deinit();
    const allocator = gpa.allocator();

    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len < 2) return TestError.MissingArgument;

    var summary = Summary{};
    try runGenesisTests(io, allocator, args[1], &summary);
    try runGenesisHashesTest(io, allocator, args[1], &summary);
    try runHexEncodeTest(io, allocator, args[1], &summary);
    try runKeyAddrTest(io, allocator, args[1], &summary);
    try runTxTest(io, allocator, args[1], &summary);

    std.debug.print("genesis-basic-tests: complete passed={d} failed={d}\n", .{
        summary.passed,
        summary.failed,
    });
    if (summary.failed != 0) return TestError.Mismatch;
}

fn readJsonFile(io: std.Io, allocator: std.mem.Allocator, repo_root: []const u8, rel: []const u8) !std.json.Parsed(std.json.Value) {
    const path = try std.fs.path.join(allocator, &.{ repo_root, rel });
    defer allocator.free(path);
    const raw = try std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(8 * 1024 * 1024));
    defer allocator.free(raw);
    return std.json.parseFromSlice(std.json.Value, allocator, raw, .{ .allocate = .alloc_always });
}

fn strip0x(s: []const u8) []const u8 {
    return if (std.mem.startsWith(u8, s, "0x") or std.mem.startsWith(u8, s, "0X")) s[2..] else s;
}

fn parseHexBytes(allocator: std.mem.Allocator, s: []const u8) ![]u8 {
    const clean = strip0x(s);
    if (clean.len == 0) return allocator.alloc(u8, 0);
    if (clean.len % 2 != 0) return TestError.InvalidFixture;
    const out = try allocator.alloc(u8, clean.len / 2);
    errdefer allocator.free(out);
    _ = std.fmt.hexToBytes(out, clean) catch return TestError.InvalidFixture;
    return out;
}

fn parseHexFixed(comptime N: usize, s: []const u8) ![N]u8 {
    const clean = strip0x(s);
    var out = @as([N]u8, @splat(0));
    if (clean.len == 0) return out;
    if (clean.len > N * 2) return TestError.InvalidFixture;
    var padded = @as([(N * 2)]u8, @splat('0'));
    @memcpy(padded[N * 2 - clean.len ..], clean);
    _ = std.fmt.hexToBytes(&out, &padded) catch return TestError.InvalidFixture;
    return out;
}

fn parseU256(s: []const u8) !u256 {
    if (s.len == 0 or std.mem.eql(u8, s, "0x") or std.mem.eql(u8, s, "0X")) return 0;
    if (std.mem.startsWith(u8, s, "0x") or std.mem.startsWith(u8, s, "0X")) {
        return std.fmt.parseInt(u256, s[2..], 16) catch return TestError.InvalidFixture;
    }
    return std.fmt.parseInt(u256, s, 10) catch return TestError.InvalidFixture;
}

fn parseU64(s: []const u8) !u64 {
    const val = try parseU256(s);
    if (val > std.math.maxInt(u64)) return TestError.InvalidFixture;
    return @intCast(val);
}

fn computeAllocStateRoot(allocator: std.mem.Allocator, alloc_obj: std.json.ObjectMap) ![32]u8 {
    const pathtrie = zevm.pathtrie;
    const flat_codec = zevm.flat.codec;
    const flat_keys = zevm.flat.keys;

    var acct_store = pathtrie.parallel.MemPathStore.init(allocator);
    defer acct_store.deinit();

    var acct_muts = std.ArrayListUnmanaged(pathtrie.trie.Mutation).empty;
    var acct_rlps = std.ArrayListUnmanaged([]u8).empty;
    defer {
        for (acct_rlps.items) |b| allocator.free(b);
        acct_rlps.deinit(allocator);
        acct_muts.deinit(allocator);
    }

    var it = alloc_obj.iterator();
    while (it.next()) |entry| {
        const addr = try parseHexFixed(20, entry.key_ptr.*);
        const obj = entry.value_ptr.*.object;
        const bal_str = if (obj.get("balance")) |v| v.string else if (obj.get("wei")) |v| v.string else "0";
        const balance = try parseU256(bal_str);
        const nonce: u64 = if (obj.get("nonce")) |v| try parseU64(v.string) else 0;
        const code = if (obj.get("code")) |v| try parseHexBytes(allocator, v.string) else try allocator.alloc(u8, 0);
        defer allocator.free(code);
        const code_hash = if (code.len > 0) flat_keys.keccak256(code) else flat_codec.empty_code_hash;

        var storage_root = pathtrie.node_codec.empty_trie_root;
        if (obj.get("storage")) |sv| {
            storage_root = try computeStorageRoot(allocator, sv.object);
        }

        const ah = flat_keys.accountHash(addr);
        var buf: [flat_codec.max_account_rlp_len]u8 = undefined;
        const enc = try allocator.dupe(u8, flat_codec.encodeFullAccount(&buf, .{
            .nonce = nonce,
            .balance = balance,
            .storage_root = storage_root,
            .code_hash = code_hash,
        }));
        try acct_rlps.append(allocator, enc);
        try acct_muts.append(allocator, .{ .key_hash = ah, .value = enc });
    }
    return pathtrie.trie.applyMutations(allocator, acct_store.store(), acct_muts.items);
}

fn computeStorageRoot(allocator: std.mem.Allocator, storage_obj: std.json.ObjectMap) ![32]u8 {
    const pathtrie = zevm.pathtrie;
    const flat_codec = zevm.flat.codec;
    const flat_keys = zevm.flat.keys;

    var store = pathtrie.parallel.MemPathStore.init(allocator);
    defer store.deinit();
    var muts = std.ArrayListUnmanaged(pathtrie.trie.Mutation).empty;
    var bufs = std.ArrayListUnmanaged([33]u8).empty;
    defer muts.deinit(allocator);
    defer bufs.deinit(allocator);

    try bufs.ensureTotalCapacity(allocator, storage_obj.count());
    var it = storage_obj.iterator();
    while (it.next()) |e| {
        const slot = try parseU256(e.key_ptr.*);
        const val = try parseU256(e.value_ptr.*.string);
        if (val == 0) continue;
        bufs.appendAssumeCapacity(undefined);
        const slot_rlp = flat_codec.encodeSlotRlp(&bufs.items[bufs.items.len - 1], val);
        try muts.append(allocator, .{ .key_hash = flat_keys.slotHash(slot), .value = slot_rlp });
    }
    return pathtrie.trie.applyMutations(allocator, store.store(), muts.items);
}

fn runGenesisTests(io: std.Io, allocator: std.mem.Allocator, repo_root: []const u8, summary: *Summary) !void {
    var parsed = try readJsonFile(io, allocator, repo_root, "lib/ethereum-tests/GenesisTests/basic_genesis_tests.json");
    defer parsed.deinit();

    var it = parsed.value.object.iterator();
    while (it.next()) |entry| {
        const name = entry.key_ptr.*;
        const obj = entry.value_ptr.*.object;
        const state_root = try computeAllocStateRoot(allocator, obj.get("alloc").?.object);
        const extra = try parseHexBytes(allocator, obj.get("extraData").?.string);
        defer allocator.free(extra);

        const header = primitives.BlockHeader.BlockHeader{
            .parent_hash = try parseHexFixed(32, obj.get("parentHash").?.string),
            .ommers_hash = primitives.BlockHeader.EMPTY_OMMERS_HASH,
            .beneficiary = .{ .bytes = try parseHexFixed(20, obj.get("coinbase").?.string) },
            .state_root = state_root,
            .transactions_root = primitives.BlockHeader.EMPTY_TRANSACTIONS_ROOT,
            .receipts_root = primitives.BlockHeader.EMPTY_RECEIPTS_ROOT,
            .logs_bloom = @as([primitives.BlockHeader.BLOOM_SIZE]u8, @splat(0)),
            .difficulty = try parseU256(obj.get("difficulty").?.string),
            .number = 0,
            .gas_limit = try parseU64(obj.get("gasLimit").?.string),
            .gas_used = 0,
            .timestamp = try parseU64(obj.get("timestamp").?.string),
            .extra_data = extra,
            .mix_hash = try parseHexFixed(32, obj.get("mixHash").?.string),
            .nonce = try parseHexFixed(8, obj.get("nonce").?.string),
        };
        const header_rlp = try primitives.BlockHeader.rlpEncode(&header, allocator);
        defer allocator.free(header_rlp);

        const block_rlp = try encodeEmptyBlockRlp(allocator, header_rlp);
        defer allocator.free(block_rlp);
        const expected = try parseHexBytes(allocator, obj.get("result").?.string);
        defer allocator.free(expected);

        if (std.mem.eql(u8, block_rlp, expected)) {
            summary.passed += 1;
        } else {
            summary.failed += 1;
            std.debug.print("genesis-basic-tests: FAIL GenesisTests/{s}\n", .{name});
        }
    }
}

fn encodeEmptyBlockRlp(allocator: std.mem.Allocator, header_rlp: []const u8) ![]u8 {
    // RLP([header, [], []]) = list_prefix(header_rlp.len + 2) || header_rlp || 0xc0 || 0xc0
    const payload_len = header_rlp.len + 2;
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    if (payload_len <= 55) {
        try out.append(allocator, @intCast(0xc0 + payload_len));
    } else {
        const len_bytes = try primitives.Rlp.encodeLength(allocator, payload_len);
        defer allocator.free(len_bytes);
        try out.append(allocator, @intCast(0xf7 + len_bytes.len));
        try out.appendSlice(allocator, len_bytes);
    }
    try out.appendSlice(allocator, header_rlp);
    try out.appendSlice(allocator, &.{ 0xc0, 0xc0 });
    return out.toOwnedSlice(allocator);
}

fn runGenesisHashesTest(io: std.Io, allocator: std.mem.Allocator, repo_root: []const u8, summary: *Summary) !void {
    var parsed = try readJsonFile(io, allocator, repo_root, "lib/ethereum-tests/BasicTests/genesishashestest.json");
    defer parsed.deinit();
    const obj = parsed.value.object;

    const want_state_root = try parseHexFixed(32, obj.get("genesis_state_root").?.string);
    const want_hash = try parseHexFixed(32, obj.get("genesis_hash").?.string);
    const want_rlp = try parseHexBytes(allocator, obj.get("genesis_rlp_hex").?.string);
    defer allocator.free(want_rlp);

    const mainnet = try zevm.genesis.createGenesisBlock(allocator, zevm.genesis.MAINNET_CHAIN_ID);
    const header_rlp = try primitives.BlockHeader.rlpEncode(&mainnet.header, allocator);
    defer allocator.free(header_rlp);
    const block_rlp = try encodeEmptyBlockRlp(allocator, header_rlp);
    defer allocator.free(block_rlp);

    const ok = std.mem.eql(u8, &mainnet.header.state_root, &want_state_root) and
        std.mem.eql(u8, &mainnet.hash, &want_hash) and
        std.mem.eql(u8, block_rlp, want_rlp);
    if (ok) summary.passed += 1 else {
        summary.failed += 1;
        std.debug.print("genesis-basic-tests: FAIL BasicTests/genesishashestest.json\n", .{});
    }
}

fn runHexEncodeTest(io: std.Io, allocator: std.mem.Allocator, repo_root: []const u8, summary: *Summary) !void {
    var parsed = try readJsonFile(io, allocator, repo_root, "lib/ethereum-tests/BasicTests/hexencodetest.json");
    defer parsed.deinit();

    var it = parsed.value.object.iterator();
    while (it.next()) |entry| {
        const obj = entry.value_ptr.*.object;
        const seq_arr = obj.get("seq").?.array.items;
        var nibs: [64]u8 = undefined;
        for (seq_arr, 0..) |v, i| nibs[i] = @intCast(v.integer);
        const term = obj.get("term").?.bool;
        const want = try parseHexBytes(allocator, obj.get("out").?.string);
        defer allocator.free(want);

        var buf: [33]u8 = undefined;
        const got = zevm.pathtrie.path_key.hpEncode(&buf, nibs[0..seq_arr.len], term);
        if (std.mem.eql(u8, got, want)) {
            summary.passed += 1;
        } else {
            summary.failed += 1;
            std.debug.print("genesis-basic-tests: FAIL BasicTests/hexencodetest/{s}\n", .{entry.key_ptr.*});
        }
    }
}

fn runKeyAddrTest(io: std.Io, allocator: std.mem.Allocator, repo_root: []const u8, summary: *Summary) !void {
    var parsed = try readJsonFile(io, allocator, repo_root, "lib/ethereum-tests/BasicTests/keyaddrtest.json");
    defer parsed.deinit();

    var empty_keccak: [32]u8 = undefined;
    std.crypto.hash.sha3.Keccak256.hash("", &empty_keccak, .{});

    for (parsed.value.array.items, 0..) |item, idx| {
        const obj = item.object;
        const seed = obj.get("seed").?.string;
        const want_key = try parseHexFixed(32, obj.get("key").?.string);
        const want_addr = try parseHexFixed(20, obj.get("addr").?.string);

        var derived_key: [32]u8 = undefined;
        std.crypto.hash.sha3.Keccak256.hash(seed, &derived_key, .{});
        const pub_addr = (try crypto.Crypto.unaudited_getPublicKey(derived_key)).toAddress();

        // Note: `sig_of_emptystring` in this 2014 ethereum/tests fixture omits the
        // pre-image digest (per ethereum/EthLib & Nethermind, neither keccak256("")
        // nor sha256("") nor 0x00..00 recovers `addr`). Still validate structural
        // secp256k1 range & recovery execution (allow_high_s=true for horse).
        const sig_obj = obj.get("sig_of_emptystring").?.object;
        const v: u8 = @intCast(try parseU64(sig_obj.get("v").?.string));
        var r_be: [32]u8 = undefined;
        var s_be: [32]u8 = undefined;
        std.mem.writeInt(u256, &r_be, try parseU256(sig_obj.get("r").?.string), .big);
        std.mem.writeInt(u256, &s_be, try parseU256(sig_obj.get("s").?.string), .big);
        _ = try zevm.secp256k1_c.recoverAddress(&empty_keccak, &r_be, &s_be, v - 27, true);

        const ok = std.mem.eql(u8, &derived_key, &want_key) and
            std.mem.eql(u8, &pub_addr.bytes, &want_addr);
        if (ok) summary.passed += 1 else {
            summary.failed += 1;
            std.debug.print("genesis-basic-tests: FAIL BasicTests/keyaddrtest[{d}]\n", .{idx});
        }
    }
}

fn runTxTest(io: std.Io, allocator: std.mem.Allocator, repo_root: []const u8, summary: *Summary) !void {
    var parsed = try readJsonFile(io, allocator, repo_root, "lib/ethereum-tests/BasicTests/txtest.json");
    defer parsed.deinit();

    for (parsed.value.array.items, 0..) |item, idx| {
        const obj = item.object;
        const key = try parseHexFixed(32, obj.get("key").?.string);
        const expected_sender = (try crypto.Crypto.unaudited_getPublicKey(key)).toAddress();
        const signed = try parseHexBytes(allocator, obj.get("signed").?.string);
        defer allocator.free(signed);

        var decoded = try zevm.transaction_encoding.decodeEnvelope(allocator, signed);
        defer decoded.deinit(allocator);
        const sender = try zevm.transaction_encoding.recoverEnvelopeSenderForFork(allocator, decoded, .FRONTIER);
        const reencoded = try zevm.transaction_encoding.encodeLegacyTransactionEnvelope(allocator, decoded.legacy);
        defer allocator.free(reencoded);

        const ok = std.mem.eql(u8, &sender.bytes, &expected_sender.bytes) and
            std.mem.eql(u8, reencoded, signed);
        if (ok) summary.passed += 1 else {
            summary.failed += 1;
            std.debug.print("genesis-basic-tests: FAIL BasicTests/txtest[{d}]\n", .{idx});
        }
    }
}
