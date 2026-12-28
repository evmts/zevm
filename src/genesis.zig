const std = @import("std");
const native_io = @import("platform/native/io.zig");
const primitives = @import("primitives");
const state_manager = @import("state-manager");
const blockchain_mod = @import("blockchain");
const database = @import("database/root.zig");
const block_builder = @import("block_builder.zig");
const system_contracts = @import("system_contracts.zig");

pub const CHAIN_ID: u64 = 31337;
pub const MAINNET_CHAIN_ID: u64 = 1;
pub const DEVNET_CHAIN_ID: u64 = CHAIN_ID;
pub const DEV_BALANCE: u256 = 10_000 * 1_000_000_000_000_000_000;
pub const DEFAULT_GAS_LIMIT: u64 = 30_000_000;
/// EIP-7935 recommended default block gas limit for Osaka networks.
pub const DEFAULT_OSAKA_GAS_LIMIT: u64 = block_builder.OSAKA_DEFAULT_BLOCK_GAS_LIMIT;
pub const DEFAULT_BASE_FEE: u256 = 1_000_000_000;
/// Fixed devnet genesis timestamp. Using a constant (rather than wall-clock
/// native_io.timestamp()) keeps the genesis block hash deterministic across
/// restarts, so anything that pins to the genesis hash (peer comparison,
/// persisted-DB validation, snapshots) stays stable. Mirrors the mainnet
/// genesis header which also uses a fixed timestamp of 0.
pub const DEFAULT_DEVNET_GENESIS_TIMESTAMP: u64 = 0;
pub const NUM_ACCOUNTS: usize = 10;
pub const MNEMONIC = "test test test test test test test test test test test junk";
pub const DERIVATION_PATH = "m/44'/60'/0'/0/";
pub const DEFAULT_MAINNET_ALLOC_JSON_PATH = "../guillotine-mini/execution-specs/src/ethereum/assets/mainnet.json";

pub const MAINNET_STATE_ROOT: primitives.Hash.Hash = .{
    0xd7, 0xf8, 0x97, 0x4f, 0xb5, 0xac, 0x78, 0xd9,
    0xac, 0x09, 0x9b, 0x9a, 0xd5, 0x01, 0x8b, 0xed,
    0xc2, 0xce, 0x0a, 0x72, 0xda, 0xd1, 0x82, 0x7a,
    0x17, 0x09, 0xda, 0x30, 0x58, 0x0f, 0x05, 0x44,
};

pub const MAINNET_EXTRA_DATA: [32]u8 = .{
    0x11, 0xbb, 0xe8, 0xdb, 0x4e, 0x34, 0x7b, 0x4e,
    0x8c, 0x93, 0x7c, 0x1c, 0x83, 0x70, 0xe4, 0xb5,
    0xed, 0x33, 0xad, 0xb3, 0xdb, 0x69, 0xcb, 0xdb,
    0x7a, 0x38, 0xe1, 0xe5, 0x0b, 0x1b, 0x82, 0xfa,
};

pub const MAINNET_NONCE: [8]u8 = .{ 0, 0, 0, 0, 0, 0, 0, 0x42 };

pub const MAINNET_GENESIS_HASH: primitives.Hash.Hash = .{
    0xd4, 0xe5, 0x67, 0x40, 0xf8, 0x76, 0xae, 0xf8,
    0xc0, 0x10, 0xb8, 0x6a, 0x40, 0xd5, 0xf5, 0x67,
    0x45, 0xa1, 0x18, 0xd0, 0x90, 0x6a, 0x34, 0xe6,
    0x9a, 0xec, 0x8c, 0x0d, 0xb1, 0xcb, 0x8f, 0xa3,
};

pub const GenesisProfile = enum {
    mainnet,
    devnet,
};

pub const DevAccount = struct {
    address: primitives.Address.Address,
    private_key: [32]u8,
};

pub const DEV_ACCOUNTS: [10]DevAccount = .{
    // Account 0: 0xf39Fd6e51aad88F6F4ce6aB8827279cffFb92266
    .{
        .address = .{ .bytes = .{ 0xf3, 0x9f, 0xd6, 0xe5, 0x1a, 0xad, 0x88, 0xf6, 0xf4, 0xce, 0x6a, 0xb8, 0x82, 0x72, 0x79, 0xcf, 0xff, 0xb9, 0x22, 0x66 } },
        .private_key = .{ 0xac, 0x09, 0x74, 0xbe, 0xc3, 0x9a, 0x17, 0xe3, 0x6b, 0xa4, 0xa6, 0xb4, 0xd2, 0x38, 0xff, 0x94, 0x4b, 0xac, 0xb4, 0x78, 0xcb, 0xed, 0x5e, 0xfc, 0xae, 0x78, 0x4d, 0x7b, 0xf4, 0xf2, 0xff, 0x80 },
    },
    // Account 1: 0x70997970C51812dc3A010C7d01b50e0d17dc79C8
    .{
        .address = .{ .bytes = .{ 0x70, 0x99, 0x79, 0x70, 0xc5, 0x18, 0x12, 0xdc, 0x3a, 0x01, 0x0c, 0x7d, 0x01, 0xb5, 0x0e, 0x0d, 0x17, 0xdc, 0x79, 0xc8 } },
        .private_key = .{ 0x59, 0xc6, 0x99, 0x5e, 0x99, 0x8f, 0x97, 0xa5, 0xa0, 0x04, 0x49, 0x66, 0xf0, 0x94, 0x53, 0x89, 0xdc, 0x9e, 0x86, 0xda, 0xe8, 0x8c, 0x7a, 0x84, 0x12, 0xf4, 0x60, 0x3b, 0x6b, 0x78, 0x69, 0x0d },
    },
    // Account 2: 0x3C44CdDdB6a900fa2b585dd299e03d12FA4293BC
    .{
        .address = .{ .bytes = .{ 0x3c, 0x44, 0xcd, 0xdd, 0xb6, 0xa9, 0x00, 0xfa, 0x2b, 0x58, 0x5d, 0xd2, 0x99, 0xe0, 0x3d, 0x12, 0xfa, 0x42, 0x93, 0xbc } },
        .private_key = .{ 0x5d, 0xe4, 0x11, 0x1a, 0xfa, 0x1a, 0x4b, 0x94, 0x90, 0x8f, 0x83, 0x10, 0x3e, 0xb1, 0xf1, 0x70, 0x63, 0x67, 0xc2, 0xe6, 0x8c, 0xa8, 0x70, 0xfc, 0x3f, 0xb9, 0xa8, 0x04, 0xcd, 0xab, 0x36, 0x5a },
    },
    // Account 3: 0x90F79bf6EB2c4f870365E785982E1f101E93b906
    .{
        .address = .{ .bytes = .{ 0x90, 0xf7, 0x9b, 0xf6, 0xeb, 0x2c, 0x4f, 0x87, 0x03, 0x65, 0xe7, 0x85, 0x98, 0x2e, 0x1f, 0x10, 0x1e, 0x93, 0xb9, 0x06 } },
        .private_key = .{ 0x7c, 0x85, 0x21, 0x18, 0x29, 0x4e, 0x51, 0xe6, 0x53, 0x71, 0x2a, 0x81, 0xe0, 0x58, 0x00, 0xf4, 0x19, 0x14, 0x17, 0x51, 0xbe, 0x58, 0xf6, 0x05, 0xc3, 0x71, 0xe1, 0x51, 0x41, 0xb0, 0x07, 0xa6 },
    },
    // Account 4: 0x15d34AAf54267DB7D7c367839AAf71A00a2C6A65
    .{
        .address = .{ .bytes = .{ 0x15, 0xd3, 0x4a, 0xaf, 0x54, 0x26, 0x7d, 0xb7, 0xd7, 0xc3, 0x67, 0x83, 0x9a, 0xaf, 0x71, 0xa0, 0x0a, 0x2c, 0x6a, 0x65 } },
        .private_key = .{ 0x47, 0xe1, 0x79, 0xec, 0x19, 0x74, 0x88, 0x59, 0x3b, 0x18, 0x7f, 0x80, 0xa0, 0x0e, 0xb0, 0xda, 0x91, 0xf1, 0xb9, 0xd0, 0xb1, 0x3f, 0x87, 0x33, 0x63, 0x9f, 0x19, 0xc3, 0x0a, 0x34, 0x92, 0x6a },
    },
    // Account 5: 0x9965507D1a55bcC2695C58ba16FB37d819B0A4dc
    .{
        .address = .{ .bytes = .{ 0x99, 0x65, 0x50, 0x7d, 0x1a, 0x55, 0xbc, 0xc2, 0x69, 0x5c, 0x58, 0xba, 0x16, 0xfb, 0x37, 0xd8, 0x19, 0xb0, 0xa4, 0xdc } },
        .private_key = .{ 0x8b, 0x3a, 0x35, 0x0c, 0xf5, 0xc3, 0x4c, 0x91, 0x94, 0xca, 0x85, 0x82, 0x9a, 0x2d, 0xf0, 0xec, 0x31, 0x53, 0xbe, 0x03, 0x18, 0xb5, 0xe2, 0xd3, 0x34, 0x8e, 0x87, 0x20, 0x92, 0xed, 0xff, 0xba },
    },
    // Account 6: 0x976EA74026E726554dB657fA54763abd0C3a0aa9
    .{
        .address = .{ .bytes = .{ 0x97, 0x6e, 0xa7, 0x40, 0x26, 0xe7, 0x26, 0x55, 0x4d, 0xb6, 0x57, 0xfa, 0x54, 0x76, 0x3a, 0xbd, 0x0c, 0x3a, 0x0a, 0xa9 } },
        .private_key = .{ 0x92, 0xdb, 0x14, 0xe4, 0x03, 0xb8, 0x3d, 0xfe, 0x3d, 0xf2, 0x33, 0xf8, 0x3d, 0xfa, 0x3a, 0x0d, 0x70, 0x96, 0xf2, 0x1c, 0xa9, 0xb0, 0xd6, 0xd6, 0xb8, 0xd8, 0x8b, 0x2b, 0x4e, 0xc1, 0x56, 0x4e },
    },
    // Account 7: 0x14dC79964da2C08b23698B3D3cc7Ca32193d9955
    .{
        .address = .{ .bytes = .{ 0x14, 0xdc, 0x79, 0x96, 0x4d, 0xa2, 0xc0, 0x8b, 0x23, 0x69, 0x8b, 0x3d, 0x3c, 0xc7, 0xca, 0x32, 0x19, 0x3d, 0x99, 0x55 } },
        .private_key = .{ 0x4b, 0xbb, 0xf8, 0x5c, 0xe3, 0x37, 0x74, 0x67, 0xaf, 0xe5, 0xd4, 0x6f, 0x80, 0x4f, 0x22, 0x18, 0x13, 0xb2, 0xbb, 0x87, 0xf2, 0x4d, 0x81, 0xf6, 0x0f, 0x1f, 0xcd, 0xbf, 0x7c, 0xbf, 0x43, 0x56 },
    },
    // Account 8: 0x23618e81E3f5cdF7f54C3d65f7FBc0aBf5B21E8f
    .{
        .address = .{ .bytes = .{ 0x23, 0x61, 0x8e, 0x81, 0xe3, 0xf5, 0xcd, 0xf7, 0xf5, 0x4c, 0x3d, 0x65, 0xf7, 0xfb, 0xc0, 0xab, 0xf5, 0xb2, 0x1e, 0x8f } },
        .private_key = .{ 0xdb, 0xda, 0x18, 0x21, 0xb8, 0x05, 0x51, 0xc9, 0xd6, 0x59, 0x39, 0x32, 0x92, 0x50, 0x29, 0x8a, 0xa3, 0x47, 0x2b, 0xa2, 0x2f, 0xee, 0xa9, 0x21, 0xc0, 0xcf, 0x5d, 0x62, 0x0e, 0xa6, 0x7b, 0x97 },
    },
    // Account 9: 0xa0Ee7A142d267C1f36714E4a8F75612F20a79720
    .{
        .address = .{ .bytes = .{ 0xa0, 0xee, 0x7a, 0x14, 0x2d, 0x26, 0x7c, 0x1f, 0x36, 0x71, 0x4e, 0x4a, 0x8f, 0x75, 0x61, 0x2f, 0x20, 0xa7, 0x97, 0x20 } },
        .private_key = .{ 0x2a, 0x87, 0x1d, 0x07, 0x98, 0xf9, 0x7d, 0x79, 0x84, 0x8a, 0x01, 0x3d, 0x49, 0x36, 0xa7, 0x3b, 0xf4, 0xcc, 0x92, 0x2c, 0x82, 0x5d, 0x33, 0xc1, 0xcf, 0x70, 0x73, 0xdf, 0xf6, 0xd4, 0x09, 0xc6 },
    },
};

pub const GenesisResult = struct {
    chain_id: u64,
    profile: GenesisProfile,
    genesis_hash: primitives.Hash.Hash,
    state_root: primitives.Hash.Hash,
    coinbase: primitives.Address.Address,
    managed_accounts: []const DevAccount,
};

pub const PremineAccount = struct {
    address: primitives.Address.Address,
    balance: u256,
    nonce: u64 = 0,
    /// Runtime bytecode. Empty for externally owned accounts.
    code: []const u8 = &.{},
};

/// Accounts in the devnet genesis allocation: the funded dev accounts plus
/// the Cancun/Prague system contracts.
pub const DEVNET_PREMINE_LEN: usize = DEV_ACCOUNTS.len + system_contracts.ALL.len;

const NO_MANAGED_ACCOUNTS: [0]DevAccount = .{};

pub fn profileForChainId(chain_id: u64) !GenesisProfile {
    return switch (chain_id) {
        MAINNET_CHAIN_ID => .mainnet,
        DEVNET_CHAIN_ID => .devnet,
        else => error.UnsupportedGenesisChainId,
    };
}

pub fn createGenesisBlock(allocator: std.mem.Allocator, chain_id: u64) !primitives.Block.Block {
    const profile = try profileForChainId(chain_id);
    const state_root = switch (profile) {
        .mainnet => MAINNET_STATE_ROOT,
        .devnet => try computeDevnetStateRoot(allocator),
    };
    return try createGenesisBlockWithProfile(allocator, profile, chain_id, state_root);
}

pub fn createGenesisBlockWithProfile(
    allocator: std.mem.Allocator,
    profile: GenesisProfile,
    chain_id: u64,
    state_root: primitives.Hash.Hash,
) !primitives.Block.Block {
    try validateProfileChainId(profile, chain_id);

    if (profile == .mainnet and !primitives.Hash.equals(&state_root, &MAINNET_STATE_ROOT)) {
        return error.GenesisStateRootMismatch;
    }

    const header = switch (profile) {
        .mainnet => primitives.BlockHeader.BlockHeader{
            .parent_hash = primitives.Hash.ZERO,
            .ommers_hash = primitives.BlockHeader.EMPTY_OMMERS_HASH,
            .beneficiary = primitives.Address.ZERO_ADDRESS,
            .state_root = state_root,
            .transactions_root = primitives.BlockHeader.EMPTY_TRANSACTIONS_ROOT,
            .receipts_root = primitives.BlockHeader.EMPTY_RECEIPTS_ROOT,
            .logs_bloom = @as([primitives.BlockHeader.BLOOM_SIZE]u8, @splat(0)),
            .difficulty = 0x400000000,
            .number = 0,
            .gas_limit = 0x1388,
            .gas_used = 0,
            .timestamp = 0,
            .extra_data = &MAINNET_EXTRA_DATA,
            .mix_hash = primitives.Hash.ZERO,
            .nonce = MAINNET_NONCE,
        },
        .devnet => primitives.BlockHeader.BlockHeader{
            .number = 0,
            .gas_limit = DEFAULT_GAS_LIMIT,
            .base_fee_per_gas = DEFAULT_BASE_FEE,
            .timestamp = DEFAULT_DEVNET_GENESIS_TIMESTAMP,
            .beneficiary = DEV_ACCOUNTS[0].address,
            .state_root = state_root,
            .difficulty = 0,
            .ommers_hash = primitives.BlockHeader.EMPTY_OMMERS_HASH,
            .transactions_root = primitives.BlockHeader.EMPTY_TRANSACTIONS_ROOT,
            .receipts_root = primitives.BlockHeader.EMPTY_RECEIPTS_ROOT,
        },
    };
    const body = primitives.BlockBody.init();
    return primitives.Block.from(&header, &body, allocator);
}

pub fn initGenesisState(
    allocator: std.mem.Allocator,
    db: *database.Database,
    profile: GenesisProfile,
    mainnet_alloc_path: ?[]const u8,
) !primitives.Hash.Hash {
    return switch (profile) {
        .mainnet => blk: {
            const allocation = try loadMainnetAllocation(allocator, mainnet_alloc_path orelse DEFAULT_MAINNET_ALLOC_JSON_PATH);
            defer allocator.free(allocation);

            const state_root = try applyPremineAllocation(allocator, db, allocation);
            if (!primitives.Hash.equals(&state_root, &MAINNET_STATE_ROOT)) {
                return error.GenesisStateRootMismatch;
            }
            break :blk state_root;
        },
        .devnet => try applyDevnetPremine(allocator, db),
    };
}

pub fn initGenesis(
    allocator: std.mem.Allocator,
    db: *database.Database,
    chain: *blockchain_mod.Blockchain,
    chain_id: u64,
    mainnet_alloc_path: ?[]const u8,
) !GenesisResult {
    const profile = try profileForChainId(chain_id);
    return try initGenesisWithProfile(allocator, db, chain, profile, chain_id, mainnet_alloc_path);
}

pub fn initGenesisWithProfile(
    allocator: std.mem.Allocator,
    db: *database.Database,
    chain: *blockchain_mod.Blockchain,
    profile: GenesisProfile,
    chain_id: u64,
    mainnet_alloc_path: ?[]const u8,
) !GenesisResult {
    try validateProfileChainId(profile, chain_id);

    const state_root = try initGenesisState(allocator, db, profile, mainnet_alloc_path);
    const genesis_block = try createGenesisBlockWithProfile(allocator, profile, chain_id, state_root);

    try chain.putBlock(genesis_block);
    try chain.setCanonicalHead(genesis_block.hash);

    return .{
        .chain_id = chain_id,
        .profile = profile,
        .genesis_hash = genesis_block.hash,
        .state_root = state_root,
        .coinbase = if (profile == .devnet) DEV_ACCOUNTS[0].address else primitives.Address.ZERO_ADDRESS,
        .managed_accounts = if (profile == .devnet) &DEV_ACCOUNTS else &NO_MANAGED_ACCOUNTS,
    };
}

pub fn applyPremineAllocation(
    allocator: std.mem.Allocator,
    db: *database.Database,
    allocation: []const PremineAccount,
) !primitives.Hash.Hash {
    for (allocation) |account| {
        try db.state.initAccount(account.address, account.balance);
        if (account.nonce != 0) {
            try db.state.setNonce(account.address, account.nonce);
        }
        if (account.code.len != 0) {
            try db.state.setCode(account.address, account.code);
        }
        try db.syncAccountToTrie(allocator, account.address);
    }

    return try computeStateRootFromPremine(allocator, allocation);
}

pub fn computeStateRootFromPremine(
    allocator: std.mem.Allocator,
    allocation: []const PremineAccount,
) !primitives.Hash.Hash {
    if (allocation.len == 0) {
        return primitives.State.EMPTY_TRIE_ROOT;
    }

    const keys = try allocator.alloc([]const u8, allocation.len);
    defer allocator.free(keys);
    const values = try allocator.alloc([]const u8, allocation.len);
    defer allocator.free(values);
    const rlp_bufs = try allocator.alloc([110]u8, allocation.len);
    defer allocator.free(rlp_bufs);

    for (allocation, 0..) |*account, index| {
        var code_hash = primitives.State.EMPTY_CODE_HASH;
        if (account.code.len != 0) {
            std.crypto.hash.sha3.Keccak256.hash(account.code, &code_hash, .{});
        }
        keys[index] = &account.address.bytes;
        values[index] = encodeAccountRlpBuf(
            &rlp_bufs[index],
            account.nonce,
            account.balance,
            primitives.State.EMPTY_TRIE_ROOT,
            code_hash,
        );
    }

    // `secure_trie_root` hashes keys with Keccak-256 and deduplicates identical
    // addresses in-place (last entry wins, matching `applyPremineAllocation`).
    return try primitives.TrieHash.secure_trie_root(allocator, keys, values);
}

pub fn loadMainnetAllocation(allocator: std.mem.Allocator, path: []const u8) ![]PremineAccount {
    const json_bytes = try std.Io.Dir.cwd().readFileAlloc(native_io.handle(), path, allocator, .limited(8 * 1024 * 1024 + 1));
    defer allocator.free(json_bytes);

    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, json_bytes, .{
        .allocate = .alloc_if_needed,
    });
    defer parsed.deinit();

    const root_object = switch (parsed.value) {
        .object => |object| object,
        else => return error.InvalidGenesisAlloc,
    };
    const alloc_value = root_object.get("alloc") orelse return error.InvalidGenesisAlloc;
    const alloc_object = switch (alloc_value) {
        .object => |object| object,
        else => return error.InvalidGenesisAlloc,
    };

    var allocation: std.ArrayList(PremineAccount) = .empty;
    errdefer allocation.deinit(allocator);
    try allocation.ensureTotalCapacity(allocator, alloc_object.count());

    var iterator = alloc_object.iterator();
    while (iterator.next()) |entry| {
        const account_object = switch (entry.value_ptr.*) {
            .object => |object| object,
            else => return error.InvalidGenesisAlloc,
        };
        const balance_value = account_object.get("balance") orelse return error.InvalidGenesisAlloc;
        const balance_text = switch (balance_value) {
            .string => |text| text,
            else => return error.InvalidGenesisAlloc,
        };

        allocation.appendAssumeCapacity(.{
            .address = try parseHexAddress(entry.key_ptr.*),
            .balance = try parseHexU256(balance_text),
        });
    }

    return try allocation.toOwnedSlice(allocator);
}

fn validateProfileChainId(profile: GenesisProfile, chain_id: u64) !void {
    const expected = try profileForChainId(chain_id);
    if (profile != expected) {
        return error.ProfileChainIdMismatch;
    }
}

fn computeDevnetStateRoot(allocator: std.mem.Allocator) !primitives.Hash.Hash {
    var allocation: [DEVNET_PREMINE_LEN]PremineAccount = undefined;
    fillDevnetPremine(&allocation);
    return try computeStateRootFromPremine(allocator, &allocation);
}

fn applyDevnetPremine(allocator: std.mem.Allocator, db: *database.Database) !primitives.Hash.Hash {
    var allocation: [DEVNET_PREMINE_LEN]PremineAccount = undefined;
    fillDevnetPremine(&allocation);
    return try applyPremineAllocation(allocator, db, &allocation);
}

/// Devnet genesis allocation: funded dev accounts, then the canonical system
/// contracts that Cancun and Prague block processing calls. Without these
/// contracts the first Prague or Osaka block fails with `SystemContractMissingCode`.
pub fn fillDevnetPremine(allocation: *[DEVNET_PREMINE_LEN]PremineAccount) void {
    for (&DEV_ACCOUNTS, 0..) |*account, index| {
        allocation[index] = .{
            .address = account.address,
            .balance = DEV_BALANCE,
        };
    }
    for (&system_contracts.ALL, DEV_ACCOUNTS.len..) |*contract, index| {
        allocation[index] = .{
            .address = contract.address,
            .balance = 0,
            .nonce = system_contracts.DEPLOYED_NONCE,
            .code = contract.code,
        };
    }
}

/// Seeds a state manager with the node-owned dev genesis: `accounts` funded
/// with `balance`, plus the canonical system contracts. A forked state reads
/// the system contracts from the remote chain instead, so `forked` skips them.
pub fn seedDevGenesisState(
    sm: *state_manager.StateManager,
    accounts: []const DevAccount,
    balance: u256,
    forked: bool,
) !void {
    // initAccount bypasses fork backend reads: dev accounts are unconditional
    // local overrides regardless of remote state.
    for (accounts) |account| {
        try sm.initAccount(account.address, balance);
    }
    if (!forked) try system_contracts.installGenesis(sm);
}

fn encodeUintRlp(out: []u8, pos: usize, value: anytype) usize {
    if (value == 0) {
        out[pos] = 0x80;
        return pos + 1;
    }
    if (value < 0x80) {
        out[pos] = @intCast(value);
        return pos + 1;
    }
    const T = @TypeOf(value);
    const bit_len: usize = @bitSizeOf(T) - @as(usize, @clz(value));
    const byte_len: usize = (bit_len + 7) / 8;
    out[pos] = 0x80 + @as(u8, @intCast(byte_len));
    var i: usize = 0;
    while (i < byte_len) : (i += 1) {
        const shift: std.math.Log2Int(T) = @intCast((byte_len - 1 - i) * 8);
        out[pos + 1 + i] = @truncate(value >> shift);
    }
    return pos + 1 + byte_len;
}

fn uintRlpLen(value: anytype) usize {
    if (value == 0 or value < 0x80) return 1;
    const bit_len: usize = @bitSizeOf(@TypeOf(value)) - @as(usize, @clz(value));
    return 1 + (bit_len + 7) / 8;
}

fn encodeAccountRlpBuf(
    out: *[110]u8,
    nonce: u64,
    balance: u256,
    storage_root: [32]u8,
    code_hash: [32]u8,
) []const u8 {
    const payload_len: usize = uintRlpLen(nonce) + uintRlpLen(balance) + 33 + 33;
    out[0] = 0xf8;
    out[1] = @intCast(payload_len);
    var pos: usize = 2;
    pos = encodeUintRlp(out, pos, nonce);
    pos = encodeUintRlp(out, pos, balance);
    out[pos] = 0xa0;
    @memcpy(out[pos + 1 .. pos + 33], &storage_root);
    pos += 33;
    out[pos] = 0xa0;
    @memcpy(out[pos + 1 .. pos + 33], &code_hash);
    pos += 33;
    return out[0..pos];
}

fn parseHexAddress(text: []const u8) !primitives.Address.Address {
    const hex = stripHexPrefix(text);
    if (hex.len != 40) {
        return error.InvalidHex;
    }
    var address: primitives.Address.Address = undefined;
    _ = std.fmt.hexToBytes(&address.bytes, hex) catch return error.InvalidHex;
    return address;
}

/// Parses a genesis quantity string: `0x`/`0X`-prefixed values are base-16,
/// unprefixed values are base-10 (matching Geth genesis format and `genesis_alloc.zig`).
fn parseHexU256(text: []const u8) !u256 {
    if (text.len >= 2 and text[0] == '0' and (text[1] == 'x' or text[1] == 'X')) {
        if (text.len == 2) return 0;
        return std.fmt.parseInt(u256, text[2..], 16) catch error.InvalidHex;
    }
    if (text.len == 0) {
        return 0;
    }
    return std.fmt.parseInt(u256, text, 10) catch error.InvalidHex;
}

fn stripHexPrefix(text: []const u8) []const u8 {
    if (text.len >= 2 and text[0] == '0' and (text[1] == 'x' or text[1] == 'X')) {
        return text[2..];
    }
    return text;
}

pub fn devnetHeaderForTests(state_root: primitives.Hash.Hash) primitives.BlockHeader.BlockHeader {
    return .{
        .number = 0,
        .gas_limit = DEFAULT_GAS_LIMIT,
        .base_fee_per_gas = DEFAULT_BASE_FEE,
        .timestamp = DEFAULT_DEVNET_GENESIS_TIMESTAMP,
        .beneficiary = DEV_ACCOUNTS[0].address,
        .state_root = state_root,
        .difficulty = 0,
        .ommers_hash = primitives.BlockHeader.EMPTY_OMMERS_HASH,
        .transactions_root = primitives.BlockHeader.EMPTY_TRANSACTIONS_ROOT,
        .receipts_root = primitives.BlockHeader.EMPTY_RECEIPTS_ROOT,
    };
}

pub fn printBanner(writer: anytype) !void {
    try writer.writeAll("\nzevm - Ethereum local node\n");
    try writer.print("Chain ID: {d}\n\n", .{CHAIN_ID});
    try writer.writeAll("Available Accounts\n==================\n");
    for (&DEV_ACCOUNTS, 0..) |*account, i| {
        const addr_hex = std.fmt.bytesToHex(account.address.bytes, .lower);
        try writer.print("({d}) 0x{s} (10000 ETH)\n", .{ i, addr_hex });
    }
    try writer.writeAll("\nPrivate Keys\n==================\n");
    for (&DEV_ACCOUNTS, 0..) |*account, i| {
        const key_hex = std.fmt.bytesToHex(account.private_key, .lower);
        try writer.print("({d}) 0x{s}\n", .{ i, key_hex });
    }
    try writer.print("\nWallet\n==================\nMnemonic: {s}\nDerivation path: {s}\n", .{ MNEMONIC, DERIVATION_PATH });
    try writer.print("\nBase Fee: {d} (1 gwei)\nGas Limit: {d}\n\n", .{ @as(u64, @intCast(DEFAULT_BASE_FEE)), DEFAULT_GAS_LIMIT });
}
