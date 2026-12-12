//! Deterministic, seeded multi-block EVM workload.
//!
//! The same seed always yields the same genesis, blocks, and transactions.
//! The first block of every chain contains one transaction of every `Kind`;
//! later blocks draw kinds and envelopes from the seeded PRNG. Envelopes cover
//! legacy, EIP-2930, EIP-1559, EIP-4844 and EIP-7702 (with signed, applied
//! and deliberately skipped authorization tuples).
const std = @import("std");
const primitives = @import("primitives");
const state_manager = @import("state-manager");
const guillotine_mini = @import("guillotine_mini");
const crypto = @import("crypto");
const zevm = @import("zevm");
const asm_ = @import("asm.zig");

pub const Kind = enum {
    transfer,
    transfer_new_account,
    transfer_zero_value_new_account,
    storage_write,
    storage_clear,
    logs,
    revert,
    out_of_gas,
    invalid_opcode,
    precompiles,
    env_probe,
    factory_create_create2_selfdestruct,
    router_nested_storage,
    router_nested_revert,
    router_nested_logs,
    create_contract,
    create_reverting,
    create_selfdestruct,
    call_delegated_authority,
};

pub const Envelope = enum { legacy, eip2930, eip1559, eip4844, eip7702 };

pub const Contract = enum {
    storage_loop,
    log_emitter,
    reverter,
    gas_burner,
    invalid,
    precompile_caller,
    env_probe,
    factory,
    router,
};

pub const sender_count: usize = 10;
pub const authority_count: usize = 3;
const sender_balance: u256 = 1_000_000 * 1_000_000_000_000_000_000;
const block_gas_limit: u64 = 30_000_000;
const gas_budget: u64 = 28_000_000;
const gwei: u256 = 1_000_000_000;
const max_blob_txs_per_block: usize = 3;

pub fn address(seed: u64) primitives.Address {
    var addr = primitives.Address.ZERO;
    std.mem.writeInt(u64, addr.bytes[12..20], seed, .big);
    return addr;
}

pub fn contractAddress(c: Contract) primitives.Address {
    return address(0xC000 + @as(u64, @backingInt(c)));
}

pub fn senderAddress(i: usize) primitives.Address {
    return address(0xA000 + @as(u64, i));
}

/// The address as a right-aligned 32-byte word (calldata argument form).
pub fn addressWord(addr: primitives.Address) u256 {
    return std.mem.readInt(u160, &addr.bytes, .big);
}

pub fn coinbase() primitives.Address {
    return address(0xC0FFEE);
}

pub const TxMeta = struct { kind: Kind, envelope: Envelope };

pub const Block = struct {
    ctx: guillotine_mini.BlockContext,
    parent_hash: [32]u8,
    beacon_root: [32]u8,
    withdrawals: []const primitives.BlockBody.Withdrawal,
    txs: []const zevm.tx_processor.ExecutionTx,
    meta: []const TxMeta,
};

pub const Chain = struct {
    fork: zevm.block_builder.Hardfork,
    name: []const u8,
    blocks: []const Block,
};

pub const Workload = struct {
    arena: std.heap.ArenaAllocator,
    seed: u64,
    codes: [@typeInfo(Contract).@"enum".fields.len][]const u8,
    chains: []const Chain,
    tx_count: usize,

    pub fn deinit(self: *Workload) void {
        self.arena.deinit();
    }

    /// Installs the genesis state: funded senders, deployed contracts, and
    /// the Prague system contracts. `extra_wei` perturbs one balance (used
    /// only by the fail-closed self-check).
    pub fn installGenesis(self: *const Workload, sm: *state_manager.StateManager, extra_wei: u256) !void {
        try zevm.system_contracts.installGenesis(sm);
        for (0..sender_count) |i| try sm.setBalance(senderAddress(i), sender_balance);
        try sm.setBalance(senderAddress(0), sender_balance + extra_wei);
        for (self.codes, 0..) |code, i| {
            const addr = contractAddress(@fromBackingInt(i));
            try sm.setCode(addr, code);
            try sm.setNonce(addr, 1);
            try sm.setBalance(addr, 1_000_000_000_000_000_000);
        }
        // Pre-existing storage so clears and overwrites hit live slots.
        for (0..64) |slot| try sm.setStorage(contractAddress(.storage_loop), slot + 1, slot + 1);
    }

    pub fn totalGasHint(self: *const Workload) u64 {
        var total: u64 = 0;
        for (self.chains) |chain| {
            for (chain.blocks) |blk| {
                for (blk.txs) |tx| total += tx.tx.gas_limit;
            }
        }
        return total;
    }
};

pub const Options = struct {
    seed: u64,
    blocks_per_chain: usize = 4,
    txs_per_block: usize = 28,
};

const Generator = struct {
    arena: std.mem.Allocator,
    rng: std.Random.DefaultPrng,
    nonces: [sender_count]u64 = @as([sender_count]u64, @splat(0)),
    auth_keys: [authority_count][32]u8,
    authorities: [authority_count]primitives.Address,
    auth_nonces: [authority_count]u64 = @as([authority_count]u64, @splat(0)),
    fresh: u64 = 0,
    withdrawal_index: u64 = 0,

    fn random(self: *Generator) std.Random {
        return self.rng.random();
    }

    fn freshAddress(self: *Generator) primitives.Address {
        self.fresh += 1;
        return address(0xF000_0000 + self.fresh);
    }

    fn words(self: *Generator, values: []const u256) ![]const u8 {
        const out = try self.arena.alloc(u8, values.len * 32);
        for (values, 0..) |v, i| std.mem.writeInt(u256, out[i * 32 ..][0..32], v, .big);
        return out;
    }

    fn randomBytes(self: *Generator, len: usize) ![]const u8 {
        const out = try self.arena.alloc(u8, len);
        self.random().bytes(out);
        return out;
    }
};

pub fn generate(allocator: std.mem.Allocator, options: Options) !Workload {
    var w = Workload{
        .arena = std.heap.ArenaAllocator.init(allocator),
        .seed = options.seed,
        .codes = undefined,
        .chains = &.{},
        .tx_count = 0,
    };
    errdefer w.arena.deinit();
    const arena = w.arena.allocator();
    w.codes = .{
        try asm_.storageLoop(arena),
        try asm_.logEmitter(arena),
        try asm_.reverter(arena),
        try asm_.gasBurner(arena),
        try arena.dupe(u8, &.{@backingInt(asm_.Op.invalid)}),
        try asm_.precompileCaller(arena),
        try asm_.envProbe(arena),
        try asm_.factory(arena),
        try asm_.router(arena),
    };

    const forks = [_]struct { fork: zevm.block_builder.Hardfork, name: []const u8, ts: u64 }{
        .{ .fork = .prague, .name = "prague", .ts = 1_750_000_000 },
        .{ .fork = .osaka, .name = "osaka", .ts = 1_770_000_000 },
    };
    // Chains run in sequence on one state, so one generator carries sender
    // nonces, authority nonces, and block numbers across them.
    var gen = try initGenerator(arena, options.seed);
    var number: u64 = 0;
    const chains = try arena.alloc(Chain, forks.len);
    for (forks, 0..) |f, ci| {
        const blocks = try arena.alloc(Block, options.blocks_per_chain);
        for (blocks, 0..) |*blk, bi| {
            number += 1;
            blk.* = try generateBlock(&gen, number, bi == 0, f.ts, options.txs_per_block);
            w.tx_count += blk.txs.len;
        }
        chains[ci] = .{ .fork = f.fork, .name = f.name, .blocks = blocks };
    }
    w.chains = chains;
    return w;
}

fn initGenerator(arena: std.mem.Allocator, seed: u64) !Generator {
    var gen = Generator{
        .arena = arena,
        .rng = std.Random.DefaultPrng.init(seed),
        .auth_keys = undefined,
        .authorities = undefined,
    };
    for (0..authority_count) |i| {
        gen.auth_keys[i] = @as([32]u8, @splat(0));
        gen.auth_keys[i][31] = @intCast(0x10 + i);
        gen.authorities[i] = (try crypto.Crypto.unaudited_getPublicKey(gen.auth_keys[i])).toAddress();
    }
    return gen;
}

fn generateBlock(gen: *Generator, number: u64, first: bool, ts0: u64, txs_per_block: usize) !Block {
    var number_be: [8]u8 = undefined;
    std.mem.writeInt(u64, &number_be, number, .big);
    var parent_hash: [32]u8 = undefined;
    std.crypto.hash.sha3.Keccak256.hash(&number_be, &parent_hash, .{});
    var beacon_root: [32]u8 = undefined;
    gen.random().bytes(&beacon_root);

    const txs = try gen.arena.alloc(zevm.tx_processor.ExecutionTx, txs_per_block);
    const meta = try gen.arena.alloc(TxMeta, txs_per_block);
    var gas_used: u64 = 0;
    var blob_txs: usize = 0;
    const all_kinds = @typeInfo(Kind).@"enum".fields.len;
    for (0..txs_per_block) |ti| {
        var kind: Kind = if (first and ti < all_kinds)
            @fromBackingInt(ti)
        else
            gen.random().enumValue(Kind);
        var call = try buildCall(gen, kind);
        // Envelope extras add at most 2 * 25k (EIP-7702) to the call's gas.
        if (gas_used + call.gas + 50_000 > gas_budget) {
            kind = .transfer;
            call = try buildCall(gen, kind);
        }
        const envelope = pickEnvelope(gen, kind, ti, blob_txs);
        const tx = try buildTx(gen, call, envelope, ti);
        if (envelope == .eip4844) blob_txs += 1;
        gas_used += tx.tx.gas_limit;
        txs[ti] = tx;
        meta[ti] = .{ .kind = kind, .envelope = envelope };
    }

    const withdrawals = try gen.arena.alloc(primitives.BlockBody.Withdrawal, 2);
    for (withdrawals, 0..) |*wd, i| {
        wd.* = .{
            .index = gen.withdrawal_index,
            .validator_index = 100 + i,
            .address = if (i == 0)
                senderAddress(gen.random().uintLessThan(usize, sender_count))
            else
                gen.freshAddress(),
            .amount = gen.random().intRangeAtMost(u64, 1, 1_000_000),
        };
        gen.withdrawal_index += 1;
    }

    return .{
        .ctx = .{
            .chain_id = 1,
            .block_number = number,
            .block_timestamp = ts0 + number * 12,
            .block_difficulty = 0,
            .block_prevrandao = gen.random().int(u256),
            .block_coinbase = coinbase(),
            .block_gas_limit = block_gas_limit,
            .block_base_fee = gwei,
            .blob_base_fee = 1,
            .block_hashes = &.{},
        },
        .parent_hash = parent_hash,
        .beacon_root = beacon_root,
        .withdrawals = withdrawals,
        .txs = txs,
        .meta = meta,
    };
}

fn isCreate(kind: Kind) bool {
    return switch (kind) {
        .create_contract, .create_reverting, .create_selfdestruct => true,
        else => false,
    };
}

fn pickEnvelope(gen: *Generator, kind: Kind, ti: usize, blob_txs: usize) Envelope {
    const all = [_]Envelope{ .legacy, .eip2930, .eip1559, .eip4844, .eip7702 };
    if (isCreate(kind)) return all[ti % 3];
    const e = gen.random().enumValue(Envelope);
    // The first block's env probe always carries blobs so BLOBHASH is live.
    if (kind == .env_probe and blob_txs < max_blob_txs_per_block) return .eip4844;
    if (e == .eip4844 and blob_txs >= max_blob_txs_per_block) return .eip1559;
    return e;
}

const Call = struct {
    to: ?primitives.Address,
    value: u256 = 0,
    data: []const u8 = &.{},
    gas: u64,
};

fn buildCall(gen: *Generator, kind: Kind) !Call {
    const r = gen.random();
    return switch (kind) {
        .transfer => .{
            .to = senderAddress(r.uintLessThan(usize, sender_count)),
            .value = r.intRangeAtMost(u64, 1, 1_000_000_000_000_000),
            .gas = 21_000,
        },
        .transfer_new_account => .{
            .to = gen.freshAddress(),
            .value = r.intRangeAtMost(u64, 1, 1_000_000),
            .gas = 21_000,
        },
        .transfer_zero_value_new_account => .{ .to = gen.freshAddress(), .gas = 21_000 },
        .storage_write, .storage_clear => .{
            .to = contractAddress(.storage_loop),
            .data = try gen.words(&.{
                r.uintLessThan(u64, 64),
                r.intRangeAtMost(u64, 1, 16),
                @intFromBool(kind == .storage_write),
            }),
            .gas = 600_000,
        },
        .logs => .{
            .to = contractAddress(.log_emitter),
            .data = try gen.words(&.{r.uintAtMost(u64, 8)}),
            .gas = 120_000,
        },
        .revert => .{ .to = contractAddress(.reverter), .value = r.uintAtMost(u64, 1000), .gas = 100_000 },
        .out_of_gas => .{ .to = contractAddress(.gas_burner), .gas = r.intRangeAtMost(u64, 60_000, 120_000) },
        .invalid_opcode => .{ .to = contractAddress(.invalid), .gas = 80_000 },
        .precompiles => .{
            .to = contractAddress(.precompile_caller),
            .data = try precompileInput(gen),
            .gas = 1_600_000,
        },
        .env_probe => .{
            .to = contractAddress(.env_probe),
            .value = r.uintAtMost(u64, 1000),
            .data = try gen.randomBytes(r.uintAtMost(usize, 64)),
            .gas = 300_000,
        },
        .factory_create_create2_selfdestruct => .{
            .to = contractAddress(.factory),
            .data = try gen.words(&.{r.uintLessThan(u64, 4)}),
            .gas = 500_000,
        },
        else => buildCallTail(gen, kind),
    };
}

fn buildCallTail(gen: *Generator, kind: Kind) !Call {
    const r = gen.random();
    return switch (kind) {
        .router_nested_storage => .{
            .to = contractAddress(.router),
            .value = r.uintAtMost(u64, 1000),
            .data = try gen.words(&.{
                addressWord(contractAddress(.storage_loop)),
                r.uintLessThan(u64, 64),
                r.intRangeAtMost(u64, 1, 8),
                1,
            }),
            .gas = 700_000,
        },
        .router_nested_revert => .{
            .to = contractAddress(.router),
            .value = r.uintAtMost(u64, 1000),
            .data = try gen.words(&.{addressWord(contractAddress(.reverter))}),
            .gas = 200_000,
        },
        .router_nested_logs => .{
            .to = contractAddress(.router),
            .data = try gen.words(&.{ addressWord(contractAddress(.log_emitter)), r.uintAtMost(u64, 6) }),
            .gas = 200_000,
        },
        .create_contract => .{
            .to = null,
            .data = try asm_.deployer(gen.arena, try asm_.logEmitter(gen.arena)),
            .gas = 400_000,
        },
        .create_reverting => .{
            .to = null,
            .value = r.uintAtMost(u64, 1000),
            .data = try asm_.reverter(gen.arena),
            .gas = 150_000,
        },
        .create_selfdestruct => .{ .to = null, .value = 1000, .data = try selfdestructInitcode(gen), .gas = 150_000 },
        .call_delegated_authority => .{
            .to = gen.authorities[r.uintLessThan(usize, authority_count)],
            .data = try gen.words(&.{ r.intRangeAtMost(u64, 1, 4), r.intRangeAtMost(u64, 1, 6), 1 }),
            .gas = 600_000,
        },
        else => unreachable,
    };
}

/// 128 bytes: a valid MODEXP header (lengths 1,1,1; 3^5 mod 7) followed by
/// seeded bytes, so SHA256/RIPEMD/IDENTITY see varying input and the curve
/// precompiles see deterministic invalid points.
fn precompileInput(gen: *Generator) ![]const u8 {
    const out = try gen.arena.alloc(u8, 128);
    @memset(out[0..96], 0);
    out[31] = 1;
    out[63] = 1;
    out[95] = 1;
    out[96] = 3;
    out[97] = 5;
    out[98] = 7;
    gen.random().bytes(out[99..]);
    return out;
}

/// PUSH20 <fresh beneficiary> SELFDESTRUCT.
fn selfdestructInitcode(gen: *Generator) ![]const u8 {
    const out = try gen.arena.alloc(u8, 22);
    out[0] = 0x73;
    @memcpy(out[1..21], &gen.freshAddress().bytes);
    out[21] = @backingInt(asm_.Op.selfdestruct);
    return out;
}

fn buildTx(gen: *Generator, call: Call, envelope: Envelope, ti: usize) !zevm.tx_processor.ExecutionTx {
    const sender = ti % sender_count;
    var item = zevm.tx_processor.ExecutionTx{
        .caller = senderAddress(sender),
        .tx = .{
            .nonce = gen.nonces[sender],
            .gas_price = 2 * gwei,
            .gas_limit = call.gas,
            .to = call.to,
            .value = call.value,
            .data = call.data,
            .v = 27,
            .r = @as([32]u8, @splat(1)),
            .s = @as([32]u8, @splat(1)),
        },
    };
    gen.nonces[sender] += 1;
    try applyEnvelope(gen, &item, envelope, call);
    return item;
}

fn applyEnvelope(gen: *Generator, item: *zevm.tx_processor.ExecutionTx, envelope: Envelope, call: Call) !void {
    const r = gen.random();
    item.receipt_type = switch (envelope) {
        .legacy => .legacy,
        .eip2930 => .eip2930,
        .eip1559 => .eip1559,
        .eip4844 => .eip4844,
        .eip7702 => .eip7702,
    };
    if (envelope == .legacy) return;
    if (envelope == .eip2930) {
        const keys = try gen.arena.alloc([32]u8, 2);
        for (keys, 0..) |*k, i| {
            k.* = @as([32]u8, @splat(0));
            k[31] = @intCast(r.uintAtMost(u8, 64) +| @as(u8, @intCast(i)));
        }
        const entries = try gen.arena.alloc(primitives.AccessList.AccessListEntry, 2);
        entries[0] = .{ .address = call.to orelse contractAddress(.storage_loop), .storage_keys = keys };
        entries[1] = .{ .address = coinbase(), .storage_keys = &.{} };
        item.access_list = entries;
        item.tx.gas_limit += 2 * 2400 + 2 * 1900;
        return;
    }
    const max_fee = 3 * gwei;
    item.tx.gas_price = max_fee;
    item.max_fee_per_gas = max_fee;
    item.max_priority_fee_per_gas = r.uintAtMost(u64, 2_000_000_000);
    if (envelope == .eip4844) {
        const hashes = try gen.arena.alloc([32]u8, r.intRangeAtMost(usize, 1, 2));
        for (hashes) |*h| {
            r.bytes(h);
            h[0] = 0x01;
        }
        item.blob_versioned_hashes = hashes;
        item.max_fee_per_blob_gas = 10;
    } else if (envelope == .eip7702) {
        item.authorization_list = try authorizations(gen);
        item.tx.gas_limit += 25_000 * item.authorization_list.?.len;
    }
}

/// One valid tuple that is applied (bumps the authority nonce), and on some
/// transactions a second tuple for another authority with a stale nonce that
/// EIP-7702 skips. Delegates rotate between the storage loop, the log
/// emitter, and the zero address (which clears the delegation).
fn authorizations(gen: *Generator) ![]const primitives.Authorization.Authorization {
    const r = gen.random();
    const with_skipped = r.boolean();
    const out = try gen.arena.alloc(primitives.Authorization.Authorization, if (with_skipped) 2 else 1);
    const a = r.uintLessThan(usize, authority_count);
    const targets = [_]primitives.Address{
        contractAddress(.storage_loop),
        contractAddress(.log_emitter),
        primitives.Address.ZERO,
    };
    const target = if (r.uintLessThan(u8, 5) == 0) targets[2] else targets[r.uintLessThan(usize, 2)];
    out[0] = try signedAuthorization(gen, a, target, gen.auth_nonces[a]);
    gen.auth_nonces[a] += 1;
    if (with_skipped) {
        const b = (a + 1) % authority_count;
        out[1] = try signedAuthorization(gen, b, targets[0], gen.auth_nonces[b] + 7);
    }
    return out;
}

fn signedAuthorization(
    gen: *Generator,
    authority: usize,
    target: primitives.Address,
    nonce: u64,
) !primitives.Authorization.Authorization {
    return primitives.Authorization.createAuthorization(gen.arena, 1, target, nonce, gen.auth_keys[authority]);
}
