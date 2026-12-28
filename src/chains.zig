//! Zero-cost comptime multi-chain EVM specialization backed by Guillotine's
//! 20-chain / 35-network registry (`guillotine_chains`).
//!
//! ## Zero-Cost Comptime Design
//! - Library embedders parameterizing `ChainReusableEvm(comptime chain)` or
//!   `ConfiguredNode(.{ .chain = .monad }, .{})` compile ONLY that chain's
//!   `guillotine.Evm(evmConfigFor(chain, null))` specialization: chain-specific
//!   code size limits, cold access gas costs, EIP-7702 CREATE restrictions,
//!   disabled precompiles, and native chain precompile overrides resolve at
//!   compile time with zero runtime branches on the hot execution path.
//! - CLI runtime selection (`zevm --chain <name>`) maps all 35 networks onto a
//!   deduplicated set of 8 comptime `ExecutionClass` EVM instantiations
//!   (lazy-initialized on first use) so a single binary supports all 20 chains
//!   without multiplying binary size or compile time.
//! - On 32-bit / WASM targets (`!evm_backend.guillotine_supported`), only the
//!   lightweight `ChainId` enum and `ChainMetadata` table are compiled (zero
//!   Guillotine dependency and zero `zevm-light.wasm` overhead).

const std = @import("std");
const primitives = @import("primitives");
const evm_backend = @import("evm_backend.zig");
const guillotine_backend = @import("guillotine_backend.zig");

const guillotine = if (evm_backend.guillotine_supported) @import("guillotine") else struct {};
const guillotine_chains = if (evm_backend.guillotine_supported) @import("guillotine_chains") else struct {};

pub const ChainFamily = enum {
    ethereum_l1,
    op_stack,
    arbitrum_orbit,
    custom_l1,
};

/// Canonical chain & network identifiers covering all 20 chains (35 networks)
/// implemented in Guillotine's `chains` registry.
pub const ChainId = if (evm_backend.guillotine_supported)
    guillotine_chains.ChainId
else
    enum {
        ethereum,
        base,
        op_mainnet,
        arbitrum_one,
        arbitrum_nova,
        polygon,
        polygon_amoy,
        hyperevm,
        hyperevm_testnet,
        avalanche_fuji,
        avalanche,
        flare,
        bsc,
        bsc_chapel,
        gnosis,
        gnosis_chiado,
        monad,
        monad_testnet,
        cronos,
        cronos_testnet,
        plasma,
        plasma_testnet,
        arc,
        arc_testnet,
        tempo,
        tempo_moderato,
        ink,
        ink_sepolia,
        mantle,
        mantle_sepolia,
        op_sepolia,
        worldchain,
        worldchain_sepolia,
        xlayer,
        xlayer_testnet,
        robinhood,
        robinhood_testnet,

        pub const ALL = [_]@This(){
            .ethereum,
            .base,
            .op_mainnet,
            .arbitrum_one,
            .arbitrum_nova,
            .polygon,
            .polygon_amoy,
            .mantle,
            .mantle_sepolia,
            .hyperevm,
            .hyperevm_testnet,
            .avalanche_fuji,
            .avalanche,
            .flare,
            .bsc,
            .bsc_chapel,
            .gnosis,
            .gnosis_chiado,
            .monad,
            .monad_testnet,
            .cronos,
            .cronos_testnet,
            .plasma,
            .plasma_testnet,
            .arc,
            .arc_testnet,
            .tempo,
            .tempo_moderato,
            .ink,
            .ink_sepolia,
            .op_sepolia,
            .worldchain,
            .worldchain_sepolia,
            .xlayer,
            .xlayer_testnet,
        };
    };

/// Guillotine networks that no execution class below models. Robinhood Chain
/// accepts 96 KiB of code, so running it with Ethereum's 24 KiB limit would
/// return wrong results without an error.
fn isSupported(chain: ChainId) bool {
    return switch (chain) {
        .robinhood, .robinhood_testnet => false,
        else => true,
    };
}

/// Every network ZEVM runs.
pub const ALL: []const ChainId = blk: {
    var supported: []const ChainId = &.{};
    for (ChainId.ALL) |chain| {
        if (isSupported(chain)) supported = supported ++ .{chain};
    }
    break :blk supported;
};

/// Runtime-inspectable chain parameters derived at comptime from Guillotine's `ChainSpec`.
pub const ChainMetadata = struct {
    id: ChainId,
    name: []const u8,
    chain_id: u64,
    native_symbol: []const u8,
    family: ChainFamily,
    hardfork: primitives.Hardfork,
    max_bytecode_size: u32,
    max_initcode_size: u32,
    block_gas_limit: u64,
    block_time_ms: u32,
    cold_account_access_cost: u64,
    cold_sload_cost: u64,
    forbid_create_in_delegated: bool,
    precompile_override_count: usize,
    disabled_precompile_count: usize,
};

/// Deduplicated comptime execution classes used by `MultiChainReusableEvm` for
/// CLI `--chain <name>` runtime selection without instantiating 35 full EVMs.
pub const ExecutionClass = enum {
    ethereum,
    polygon,
    monad,
    op_stack,
    bsc,
    hyperevm,
    tempo,
    avalanche,
};

/// `error.UnsupportedChain` for networks that Guillotine lists and ZEVM does not run.
pub fn executionClassFor(chain: ChainId) error{UnsupportedChain}!ExecutionClass {
    if (!isSupported(chain)) return error.UnsupportedChain;
    return switch (chain) {
        .polygon, .polygon_amoy => .polygon,
        .monad, .monad_testnet => .monad,
        .op_mainnet, .op_sepolia, .ink, .ink_sepolia, .worldchain, .worldchain_sepolia, .xlayer, .xlayer_testnet => .op_stack,
        .bsc, .bsc_chapel => .bsc,
        .hyperevm, .hyperevm_testnet => .hyperevm,
        .tempo, .tempo_moderato => .tempo,
        .avalanche, .avalanche_fuji, .flare => .avalanche,
        else => .ethereum,
    };
}

/// Canonical kebab-case chain name (matches Guillotine's `ChainId.name()`).
pub fn canonicalName(chain: ChainId) []const u8 {
    if (comptime evm_backend.guillotine_supported) {
        return chain.name();
    }
    return metadata(chain).name;
}

/// Numeric EIP-155 chain ID.
pub fn numericId(chain: ChainId) u64 {
    if (comptime evm_backend.guillotine_supported) {
        return chain.numericId();
    }
    return metadata(chain).chain_id;
}

/// Look up a `ChainId` by its EIP-155 numeric chain ID.
pub fn fromNumericId(id: u64) ?ChainId {
    if (comptime evm_backend.guillotine_supported) {
        const chain = ChainId.fromNumericId(id) orelse return null;
        return if (isSupported(chain)) chain else null;
    }
    for (ALL) |cid| {
        if (metadata(cid).chain_id == id) return cid;
    }
    return null;
}

/// Parse a CLI/config chain name (case-insensitive; accepts kebab-case,
/// snake_case, and common aliases like `optimism`, `arbitrum`, `avax`, `bnb`, `matic`, `xdai`).
pub fn fromString(raw: []const u8) ?ChainId {
    if (raw.len == 0 or raw.len > 48) return null;
    var norm_buf: [48]u8 = undefined;
    for (raw, 0..) |c, i| {
        const lower = std.ascii.toLower(c);
        norm_buf[i] = if (lower == '_') '-' else lower;
    }
    const s = norm_buf[0..raw.len];

    inline for (ALL) |cid| {
        if (std.mem.eql(u8, s, comptime canonicalName(cid))) return cid;
    }

    // Common ecosystem aliases.
    if (std.mem.eql(u8, s, "eth") or std.mem.eql(u8, s, "mainnet") or std.mem.eql(u8, s, "ethereum-mainnet")) return .ethereum;
    if (std.mem.eql(u8, s, "op") or std.mem.eql(u8, s, "optimism")) return .op_mainnet;
    if (std.mem.eql(u8, s, "optimism-sepolia")) return .op_sepolia;
    if (std.mem.eql(u8, s, "arb") or std.mem.eql(u8, s, "arbitrum")) return .arbitrum_one;
    if (std.mem.eql(u8, s, "matic") or std.mem.eql(u8, s, "polygon-pos")) return .polygon;
    if (std.mem.eql(u8, s, "avax") or std.mem.eql(u8, s, "avalanche-c")) return .avalanche;
    if (std.mem.eql(u8, s, "fuji")) return .avalanche_fuji;
    if (std.mem.eql(u8, s, "bnb") or std.mem.eql(u8, s, "bnb-chain") or std.mem.eql(u8, s, "bsc-mainnet")) return .bsc;
    if (std.mem.eql(u8, s, "xdai") or std.mem.eql(u8, s, "gnosis-chain")) return .gnosis;
    if (std.mem.eql(u8, s, "chiado")) return .gnosis_chiado;
    if (std.mem.eql(u8, s, "hyper") or std.mem.eql(u8, s, "hyperliquid")) return .hyperevm;
    if (std.mem.eql(u8, s, "world") or std.mem.eql(u8, s, "world-chain")) return .worldchain;
    if (std.mem.eql(u8, s, "x-layer")) return .xlayer;
    return null;
}

/// Return the effective comptime `ChainSpec` for `chain`, merging OP Stack
/// precompile overrides for `.op_mainnet` and `.op_sepolia` (upstream
/// `op_mainnet/config.zig` intentionally leaves `precompile_entries` empty for
/// `OpMainnetHost` wiring, so ZEVM attaches the canonical OP Stack Jovian set).
fn effectiveSpecFor(comptime chain: ChainId) guillotine_chains.ChainSpec {
    var s = guillotine_chains.registry.specFor(chain);
    if (chain == .op_mainnet or chain == .op_sepolia) {
        s.precompile_entries = guillotine_chains.ink.precompiles.entries(.JOVIAN);
    }
    return s;
}

/// Return runtime-inspectable metadata for `chain`. On 64-bit native builds,
/// every field is populated directly at comptime from `effectiveSpecFor(chain)`.
pub fn metadata(chain: ChainId) ChainMetadata {
    if (comptime evm_backend.guillotine_supported) {
        const table = comptime blk: {
            const count = std.enums.values(ChainId).len;
            var arr: [count]ChainMetadata = undefined;
            for (ChainId.ALL) |cid| {
                const s = effectiveSpecFor(cid);
                arr[@backingInt(cid)] = .{
                    .id = cid,
                    .name = s.name,
                    .chain_id = s.chain_id,
                    .native_symbol = s.native_symbol,
                    .family = switch (s.family) {
                        .ethereum_l1 => .ethereum_l1,
                        .op_stack => .op_stack,
                        .arbitrum_orbit => .arbitrum_orbit,
                        .custom_l1 => .custom_l1,
                    },
                    .hardfork = s.hardfork,
                    .max_bytecode_size = s.max_bytecode_size,
                    .max_initcode_size = s.max_initcode_size,
                    .block_gas_limit = s.block_gas_limit,
                    .block_time_ms = s.block_time_ms,
                    .cold_account_access_cost = s.cold_account_access_cost,
                    .cold_sload_cost = s.cold_sload_cost,
                    .forbid_create_in_delegated = s.forbid_create_in_delegated,
                    .precompile_override_count = s.precompile_entries.len,
                    .disabled_precompile_count = s.disabled_precompiles.len,
                };
            }
            break :blk arr;
        };
        return table[@backingInt(chain)];
    } else {
        return wasmFallbackMetadata(chain);
    }
}

fn wasmFallbackMetadata(chain: ChainId) ChainMetadata {
    const default_code: u32 = 24_576;
    const default_init: u32 = 49_152;
    return switch (chain) {
        .ethereum => .{ .id = .ethereum, .name = "ethereum", .chain_id = 1, .native_symbol = "ETH", .family = .ethereum_l1, .hardfork = .OSAKA, .max_bytecode_size = default_code, .max_initcode_size = default_init, .block_gas_limit = 36_000_000, .block_time_ms = 12_000, .cold_account_access_cost = 2_600, .cold_sload_cost = 2_100, .forbid_create_in_delegated = false, .precompile_override_count = 0, .disabled_precompile_count = 0 },
        .base => .{ .id = .base, .name = "base", .chain_id = 8_453, .native_symbol = "ETH", .family = .op_stack, .hardfork = .OSAKA, .max_bytecode_size = default_code, .max_initcode_size = default_init, .block_gas_limit = 150_000_000, .block_time_ms = 200, .cold_account_access_cost = 2_600, .cold_sload_cost = 2_100, .forbid_create_in_delegated = false, .precompile_override_count = 0, .disabled_precompile_count = 0 },
        .op_mainnet => .{ .id = .op_mainnet, .name = "op-mainnet", .chain_id = 10, .native_symbol = "ETH", .family = .op_stack, .hardfork = .PRAGUE, .max_bytecode_size = default_code, .max_initcode_size = default_init, .block_gas_limit = 40_000_000, .block_time_ms = 2_000, .cold_account_access_cost = 2_600, .cold_sload_cost = 2_100, .forbid_create_in_delegated = false, .precompile_override_count = 5, .disabled_precompile_count = 0 },
        .op_sepolia => .{ .id = .op_sepolia, .name = "op-sepolia", .chain_id = 11_155_420, .native_symbol = "ETH", .family = .op_stack, .hardfork = .PRAGUE, .max_bytecode_size = default_code, .max_initcode_size = default_init, .block_gas_limit = 40_000_000, .block_time_ms = 2_000, .cold_account_access_cost = 2_600, .cold_sload_cost = 2_100, .forbid_create_in_delegated = false, .precompile_override_count = 5, .disabled_precompile_count = 0 },
        .arbitrum_one => .{ .id = .arbitrum_one, .name = "arbitrum-one", .chain_id = 42_161, .native_symbol = "ETH", .family = .arbitrum_orbit, .hardfork = .PRAGUE, .max_bytecode_size = default_code, .max_initcode_size = default_init, .block_gas_limit = 32_000_000, .block_time_ms = 250, .cold_account_access_cost = 2_600, .cold_sload_cost = 2_100, .forbid_create_in_delegated = false, .precompile_override_count = 0, .disabled_precompile_count = 0 },
        .arbitrum_nova => .{ .id = .arbitrum_nova, .name = "arbitrum-nova", .chain_id = 42_170, .native_symbol = "ETH", .family = .arbitrum_orbit, .hardfork = .PRAGUE, .max_bytecode_size = default_code, .max_initcode_size = default_init, .block_gas_limit = 32_000_000, .block_time_ms = 250, .cold_account_access_cost = 2_600, .cold_sload_cost = 2_100, .forbid_create_in_delegated = false, .precompile_override_count = 0, .disabled_precompile_count = 0 },
        .polygon => .{ .id = .polygon, .name = "polygon", .chain_id = 137, .native_symbol = "POL", .family = .custom_l1, .hardfork = .OSAKA, .max_bytecode_size = 32_768, .max_initcode_size = 49_152, .block_gas_limit = 60_000_000, .block_time_ms = 1_000, .cold_account_access_cost = 2_600, .cold_sload_cost = 2_100, .forbid_create_in_delegated = false, .precompile_override_count = 0, .disabled_precompile_count = 1 },
        .polygon_amoy => .{ .id = .polygon_amoy, .name = "polygon-amoy", .chain_id = 80_002, .native_symbol = "POL", .family = .custom_l1, .hardfork = .OSAKA, .max_bytecode_size = 32_768, .max_initcode_size = 49_152, .block_gas_limit = 60_000_000, .block_time_ms = 1_000, .cold_account_access_cost = 2_600, .cold_sload_cost = 2_100, .forbid_create_in_delegated = false, .precompile_override_count = 0, .disabled_precompile_count = 1 },
        .monad => .{ .id = .monad, .name = "monad", .chain_id = 143, .native_symbol = "MON", .family = .custom_l1, .hardfork = .PRAGUE, .max_bytecode_size = 131_072, .max_initcode_size = 262_144, .block_gas_limit = 200_000_000, .block_time_ms = 400, .cold_account_access_cost = 10_100, .cold_sload_cost = 8_100, .forbid_create_in_delegated = true, .precompile_override_count = 7, .disabled_precompile_count = 0 },
        .monad_testnet => .{ .id = .monad_testnet, .name = "monad-testnet", .chain_id = 10_143, .native_symbol = "MON", .family = .custom_l1, .hardfork = .PRAGUE, .max_bytecode_size = 131_072, .max_initcode_size = 262_144, .block_gas_limit = 200_000_000, .block_time_ms = 400, .cold_account_access_cost = 10_100, .cold_sload_cost = 8_100, .forbid_create_in_delegated = true, .precompile_override_count = 7, .disabled_precompile_count = 0 },
        .bsc => .{ .id = .bsc, .name = "bsc", .chain_id = 56, .native_symbol = "BNB", .family = .custom_l1, .hardfork = .OSAKA, .max_bytecode_size = default_code, .max_initcode_size = default_init, .block_gas_limit = 140_000_000, .block_time_ms = 450, .cold_account_access_cost = 2_600, .cold_sload_cost = 2_100, .forbid_create_in_delegated = false, .precompile_override_count = 6, .disabled_precompile_count = 0 },
        .bsc_chapel => .{ .id = .bsc_chapel, .name = "bsc-chapel", .chain_id = 97, .native_symbol = "BNB", .family = .custom_l1, .hardfork = .OSAKA, .max_bytecode_size = default_code, .max_initcode_size = default_init, .block_gas_limit = 140_000_000, .block_time_ms = 450, .cold_account_access_cost = 2_600, .cold_sload_cost = 2_100, .forbid_create_in_delegated = false, .precompile_override_count = 6, .disabled_precompile_count = 0 },
        .hyperevm => .{ .id = .hyperevm, .name = "hyperevm", .chain_id = 999, .native_symbol = "HYPE", .family = .custom_l1, .hardfork = .CANCUN, .max_bytecode_size = default_code, .max_initcode_size = default_init, .block_gas_limit = 30_000_000, .block_time_ms = 1_000, .cold_account_access_cost = 2_600, .cold_sload_cost = 2_100, .forbid_create_in_delegated = false, .precompile_override_count = 28, .disabled_precompile_count = 0 },
        .hyperevm_testnet => .{ .id = .hyperevm_testnet, .name = "hyperevm-testnet", .chain_id = 998, .native_symbol = "HYPE", .family = .custom_l1, .hardfork = .CANCUN, .max_bytecode_size = default_code, .max_initcode_size = default_init, .block_gas_limit = 30_000_000, .block_time_ms = 1_000, .cold_account_access_cost = 2_600, .cold_sload_cost = 2_100, .forbid_create_in_delegated = false, .precompile_override_count = 28, .disabled_precompile_count = 0 },
        .avalanche => .{ .id = .avalanche, .name = "avalanche", .chain_id = 43_114, .native_symbol = "AVAX", .family = .custom_l1, .hardfork = .CANCUN, .max_bytecode_size = default_code, .max_initcode_size = default_init, .block_gas_limit = 15_000_000, .block_time_ms = 1_000, .cold_account_access_cost = 2_600, .cold_sload_cost = 2_100, .forbid_create_in_delegated = false, .precompile_override_count = 1, .disabled_precompile_count = 0 },
        .avalanche_fuji => .{ .id = .avalanche_fuji, .name = "avalanche-fuji", .chain_id = 43_113, .native_symbol = "AVAX", .family = .custom_l1, .hardfork = .CANCUN, .max_bytecode_size = default_code, .max_initcode_size = default_init, .block_gas_limit = 15_000_000, .block_time_ms = 1_000, .cold_account_access_cost = 2_600, .cold_sload_cost = 2_100, .forbid_create_in_delegated = false, .precompile_override_count = 1, .disabled_precompile_count = 0 },
        .gnosis => .{ .id = .gnosis, .name = "gnosis", .chain_id = 100, .native_symbol = "xDAI", .family = .custom_l1, .hardfork = .OSAKA, .max_bytecode_size = default_code, .max_initcode_size = default_init, .block_gas_limit = 17_000_000, .block_time_ms = 5_000, .cold_account_access_cost = 2_600, .cold_sload_cost = 2_100, .forbid_create_in_delegated = false, .precompile_override_count = 0, .disabled_precompile_count = 0 },
        .gnosis_chiado => .{ .id = .gnosis_chiado, .name = "gnosis-chiado", .chain_id = 10_200, .native_symbol = "xDAI", .family = .custom_l1, .hardfork = .OSAKA, .max_bytecode_size = default_code, .max_initcode_size = default_init, .block_gas_limit = 17_000_000, .block_time_ms = 5_000, .cold_account_access_cost = 2_600, .cold_sload_cost = 2_100, .forbid_create_in_delegated = false, .precompile_override_count = 0, .disabled_precompile_count = 0 },
        .mantle => .{ .id = .mantle, .name = "mantle", .chain_id = 5_000, .native_symbol = "MNT", .family = .op_stack, .hardfork = .OSAKA, .max_bytecode_size = default_code, .max_initcode_size = default_init, .block_gas_limit = 200_000_000_000, .block_time_ms = 2_000, .cold_account_access_cost = 2_600, .cold_sload_cost = 2_100, .forbid_create_in_delegated = false, .precompile_override_count = 0, .disabled_precompile_count = 0 },
        .mantle_sepolia => .{ .id = .mantle_sepolia, .name = "mantle-sepolia", .chain_id = 5_003, .native_symbol = "MNT", .family = .op_stack, .hardfork = .OSAKA, .max_bytecode_size = default_code, .max_initcode_size = default_init, .block_gas_limit = 1 << 50, .block_time_ms = 2_000, .cold_account_access_cost = 2_600, .cold_sload_cost = 2_100, .forbid_create_in_delegated = false, .precompile_override_count = 0, .disabled_precompile_count = 0 },
        .flare => .{ .id = .flare, .name = "flare", .chain_id = 14, .native_symbol = "FLR", .family = .custom_l1, .hardfork = .CANCUN, .max_bytecode_size = default_code, .max_initcode_size = default_init, .block_gas_limit = 15_000_000, .block_time_ms = 1_800, .cold_account_access_cost = 2_600, .cold_sload_cost = 2_100, .forbid_create_in_delegated = false, .precompile_override_count = 1, .disabled_precompile_count = 0 },
        .cronos => .{ .id = .cronos, .name = "cronos", .chain_id = 25, .native_symbol = "CRO", .family = .custom_l1, .hardfork = .PRAGUE, .max_bytecode_size = default_code, .max_initcode_size = default_init, .block_gas_limit = 60_000_000, .block_time_ms = 1_000, .cold_account_access_cost = 2_600, .cold_sload_cost = 2_100, .forbid_create_in_delegated = false, .precompile_override_count = 0, .disabled_precompile_count = 0 },
        .cronos_testnet => .{ .id = .cronos_testnet, .name = "cronos-testnet", .chain_id = 338, .native_symbol = "tCRO", .family = .custom_l1, .hardfork = .PRAGUE, .max_bytecode_size = default_code, .max_initcode_size = default_init, .block_gas_limit = 60_000_000, .block_time_ms = 1_000, .cold_account_access_cost = 2_600, .cold_sload_cost = 2_100, .forbid_create_in_delegated = false, .precompile_override_count = 0, .disabled_precompile_count = 0 },
        .plasma => .{ .id = .plasma, .name = "plasma", .chain_id = 9_745, .native_symbol = "XPL", .family = .custom_l1, .hardfork = .PRAGUE, .max_bytecode_size = default_code, .max_initcode_size = default_init, .block_gas_limit = 36_000_000, .block_time_ms = 1_000, .cold_account_access_cost = 2_600, .cold_sload_cost = 2_100, .forbid_create_in_delegated = false, .precompile_override_count = 0, .disabled_precompile_count = 0 },
        .plasma_testnet => .{ .id = .plasma_testnet, .name = "plasma-testnet", .chain_id = 9_746, .native_symbol = "XPL", .family = .custom_l1, .hardfork = .PRAGUE, .max_bytecode_size = default_code, .max_initcode_size = default_init, .block_gas_limit = 36_000_000, .block_time_ms = 1_000, .cold_account_access_cost = 2_600, .cold_sload_cost = 2_100, .forbid_create_in_delegated = false, .precompile_override_count = 0, .disabled_precompile_count = 0 },
        .arc => .{ .id = .arc, .name = "arc", .chain_id = 5_042, .native_symbol = "USDC", .family = .custom_l1, .hardfork = .OSAKA, .max_bytecode_size = default_code, .max_initcode_size = default_init, .block_gas_limit = 30_000_000, .block_time_ms = 500, .cold_account_access_cost = 2_600, .cold_sload_cost = 2_100, .forbid_create_in_delegated = false, .precompile_override_count = 0, .disabled_precompile_count = 0 },
        .arc_testnet => .{ .id = .arc_testnet, .name = "arc-testnet", .chain_id = 5_042_002, .native_symbol = "USDC", .family = .custom_l1, .hardfork = .OSAKA, .max_bytecode_size = default_code, .max_initcode_size = default_init, .block_gas_limit = 30_000_000, .block_time_ms = 500, .cold_account_access_cost = 2_600, .cold_sload_cost = 2_100, .forbid_create_in_delegated = false, .precompile_override_count = 0, .disabled_precompile_count = 0 },
        .tempo => .{ .id = .tempo, .name = "tempo", .chain_id = 4_217, .native_symbol = "USD", .family = .custom_l1, .hardfork = .OSAKA, .max_bytecode_size = default_code, .max_initcode_size = default_init, .block_gas_limit = 500_000_000, .block_time_ms = 500, .cold_account_access_cost = 2_600, .cold_sload_cost = 2_100, .forbid_create_in_delegated = false, .precompile_override_count = 1, .disabled_precompile_count = 1 },
        .tempo_moderato => .{ .id = .tempo_moderato, .name = "tempo-moderato", .chain_id = 42_431, .native_symbol = "USD", .family = .custom_l1, .hardfork = .OSAKA, .max_bytecode_size = default_code, .max_initcode_size = default_init, .block_gas_limit = 500_000_000, .block_time_ms = 500, .cold_account_access_cost = 2_600, .cold_sload_cost = 2_100, .forbid_create_in_delegated = false, .precompile_override_count = 1, .disabled_precompile_count = 1 },
        .ink => .{ .id = .ink, .name = "ink", .chain_id = 57_073, .native_symbol = "ETH", .family = .op_stack, .hardfork = .PRAGUE, .max_bytecode_size = default_code, .max_initcode_size = default_init, .block_gas_limit = 30_000_000, .block_time_ms = 1_000, .cold_account_access_cost = 2_600, .cold_sload_cost = 2_100, .forbid_create_in_delegated = false, .precompile_override_count = 5, .disabled_precompile_count = 0 },
        .ink_sepolia => .{ .id = .ink_sepolia, .name = "ink-sepolia", .chain_id = 763_373, .native_symbol = "ETH", .family = .op_stack, .hardfork = .PRAGUE, .max_bytecode_size = default_code, .max_initcode_size = default_init, .block_gas_limit = 30_000_000, .block_time_ms = 1_000, .cold_account_access_cost = 2_600, .cold_sload_cost = 2_100, .forbid_create_in_delegated = false, .precompile_override_count = 5, .disabled_precompile_count = 0 },
        .worldchain => .{ .id = .worldchain, .name = "worldchain", .chain_id = 480, .native_symbol = "ETH", .family = .op_stack, .hardfork = .PRAGUE, .max_bytecode_size = default_code, .max_initcode_size = default_init, .block_gas_limit = 100_000_000, .block_time_ms = 2_000, .cold_account_access_cost = 2_600, .cold_sload_cost = 2_100, .forbid_create_in_delegated = false, .precompile_override_count = 5, .disabled_precompile_count = 0 },
        .worldchain_sepolia => .{ .id = .worldchain_sepolia, .name = "worldchain-sepolia", .chain_id = 4_801, .native_symbol = "ETH", .family = .op_stack, .hardfork = .PRAGUE, .max_bytecode_size = default_code, .max_initcode_size = default_init, .block_gas_limit = 100_000_000, .block_time_ms = 2_000, .cold_account_access_cost = 2_600, .cold_sload_cost = 2_100, .forbid_create_in_delegated = false, .precompile_override_count = 5, .disabled_precompile_count = 0 },
        .xlayer => .{ .id = .xlayer, .name = "xlayer", .chain_id = 196, .native_symbol = "OKB", .family = .op_stack, .hardfork = .PRAGUE, .max_bytecode_size = default_code, .max_initcode_size = default_init, .block_gas_limit = 210_000_000, .block_time_ms = 1_000, .cold_account_access_cost = 2_600, .cold_sload_cost = 2_100, .forbid_create_in_delegated = false, .precompile_override_count = 5, .disabled_precompile_count = 0 },
        .xlayer_testnet => .{ .id = .xlayer_testnet, .name = "xlayer-testnet", .chain_id = 1_952, .native_symbol = "OKB", .family = .op_stack, .hardfork = .PRAGUE, .max_bytecode_size = default_code, .max_initcode_size = default_init, .block_gas_limit = 210_000_000, .block_time_ms = 1_000, .cold_account_access_cost = 2_600, .cold_sload_cost = 2_100, .forbid_create_in_delegated = false, .precompile_override_count = 5, .disabled_precompile_count = 0 },
        .robinhood => .{ .id = .robinhood, .name = "robinhood", .chain_id = 4_663, .native_symbol = "ETH", .family = .arbitrum_orbit, .hardfork = .OSAKA, .max_bytecode_size = 98_304, .max_initcode_size = 196_608, .block_gas_limit = 1 << 50, .block_time_ms = 100, .cold_account_access_cost = 2_600, .cold_sload_cost = 2_100, .forbid_create_in_delegated = false, .precompile_override_count = 0, .disabled_precompile_count = 0 },
        .robinhood_testnet => .{ .id = .robinhood_testnet, .name = "robinhood-testnet", .chain_id = 46_630, .native_symbol = "ETH", .family = .arbitrum_orbit, .hardfork = .OSAKA, .max_bytecode_size = 98_304, .max_initcode_size = 196_608, .block_gas_limit = 1 << 50, .block_time_ms = 100, .cold_account_access_cost = 2_600, .cold_sload_cost = 2_100, .forbid_create_in_delegated = false, .precompile_override_count = 0, .disabled_precompile_count = 0 },
    };
}

/// Comptime `ChainSpec` from Guillotine's registry (available on 64-bit native builds).
pub fn specFor(comptime chain: ChainId) if (evm_backend.guillotine_supported) guillotine_chains.ChainSpec else ChainMetadata {
    if (comptime evm_backend.guillotine_supported) {
        return effectiveSpecFor(chain);
    }
    return wasmFallbackMetadata(chain);
}

/// Comptime-specialized `guillotine.EvmConfig` for `chain`, backed by ZEVM's
/// `guillotine_backend.HostDatabase` with zero runtime chain checks.
pub fn evmConfigFor(comptime chain: ChainId, comptime hardfork_override: ?primitives.Hardfork) guillotine.EvmConfig {
    if (comptime !evm_backend.guillotine_supported) {
        @compileError("chains.evmConfigFor requires 64-bit native Guillotine support");
    }
    const spec = comptime effectiveSpecFor(chain);
    var cfg = comptime guillotine_chains.evm_profiles.buildEvmConfig(spec, .optimized);
    if (hardfork_override) |hf| {
        cfg.eips.hardfork = hf;
    }
    cfg.DatabaseType = guillotine_backend.HostDatabase;
    cfg.block_gas_limit = std.math.maxInt(i64);
    cfg.loop_quota = null;
    cfg.enable_beacon_roots = false;
    cfg.enable_historical_block_hashes = false;
    cfg.enable_validator_deposits = false;
    cfg.enable_validator_withdrawals = false;
    return cfg;
}

/// Concrete `guillotine.Evm` type specialized at comptime for `chain`.
pub fn EvmTypeFor(comptime chain: ChainId, comptime hardfork_override: ?primitives.Hardfork) type {
    if (comptime !evm_backend.guillotine_supported) {
        @compileError("chains.EvmTypeFor requires 64-bit native Guillotine support");
    }
    return guillotine.Evm(evmConfigFor(chain, hardfork_override));
}

/// Zero-cost comptime-specialized reusable EVM runner for a single `comptime chain: ChainId`.
///
/// For chains in the `.ethereum` execution class (`ethereum`, `base`, `arbitrum_one`,
/// `arbitrum_nova`, `gnosis`, `mantle`, `cronos`, `plasma`, `arc` + testnets), wraps
/// `guillotine_backend.ReusableEvm` directly (Guillotine for London..Osaka, and
/// `guillotine-mini` for tracing and every other fork). For specialized non-Ethereum execution
/// classes (`polygon`, `monad`, `op_stack`, `bsc`, `hyperevm`, `tempo`, `avalanche`),
/// compiles ONLY that chain's single `EvmTypeFor(chain, null)` specialization with zero
/// runtime chain branching and rejects incompatible `guillotine-mini` inspector requests
/// with `error.UnsupportedChainInspector` rather than diverging silently.
pub fn ChainReusableEvm(comptime chain: ChainId) type {
    return ChainReusableEvmForFork(chain, null);
}

/// Like `ChainReusableEvm(chain)` with an explicit comptime `hardfork_override`.
pub fn ChainReusableEvmForFork(comptime chain: ChainId, comptime hardfork_override: ?primitives.Hardfork) type {
    if (comptime !evm_backend.guillotine_supported) {
        return struct {
            const Self = @This();
            pub const chain_id: ChainId = chain;

            pub fn init(_: std.mem.Allocator) Self {
                return .{};
            }

            pub fn deinit(_: *Self) void {}

            pub fn backend(_: *Self) evm_backend.Backend {
                return .guillotine_mini;
            }
        };
    }

    const execution_class = comptime executionClassFor(chain) catch
        @compileError("ZEVM does not run " ++ @tagName(chain));
    if (comptime execution_class == .ethereum and hardfork_override == null) {
        return struct {
            const Self = @This();
            pub const chain_id: ChainId = chain;

            inner: guillotine_backend.ReusableEvm,

            pub fn init(allocator: std.mem.Allocator) Self {
                return .{ .inner = guillotine_backend.ReusableEvm.init(allocator) };
            }

            pub fn deinit(self: *Self) void {
                self.inner.deinit();
            }

            pub fn backend(self: *Self) evm_backend.Backend {
                return self.inner.backend();
            }

            pub fn execute(
                self: *Self,
                result_allocator: std.mem.Allocator,
                request: evm_backend.ExecutionRequest,
            ) evm_backend.ExecuteError!evm_backend.ExecutionResult {
                return self.inner.execute(result_allocator, request);
            }
        };
    }

    const spec = comptime effectiveSpecFor(chain);
    const active_hardfork = comptime hardfork_override orelse spec.hardfork;
    const EvmT = EvmTypeFor(chain, hardfork_override);

    return struct {
        const Self = @This();
        pub const chain_id: ChainId = chain;
        pub const Spec = spec;
        pub const Evm = EvmT;

        allocator: std.mem.Allocator,
        db: guillotine_backend.HostDatabase,
        instance: ?*EvmT = null,
        recent_block_hashes: [256][32]u8 = undefined,

        pub fn init(allocator: std.mem.Allocator) Self {
            return .{
                .allocator = allocator,
                .db = guillotine_backend.HostDatabase.init(allocator),
            };
        }

        pub fn deinit(self: *Self) void {
            if (self.instance) |evm_ptr| {
                evm_ptr.deinit();
                self.allocator.destroy(evm_ptr);
                self.instance = null;
            }
            self.db.deinit();
        }

        pub fn backend(self: *Self) evm_backend.Backend {
            return .{ .external = .{
                .context = self,
                .execute = executeExternal,
            } };
        }

        fn executeExternal(
            context: ?*anyopaque,
            allocator: std.mem.Allocator,
            request: evm_backend.ExecutionRequest,
        ) evm_backend.ExecuteError!evm_backend.ExecutionResult {
            const self: *Self = @ptrCast(@alignCast(context.?));
            return self.execute(allocator, request);
        }

        pub fn execute(
            self: *Self,
            result_allocator: std.mem.Allocator,
            request: evm_backend.ExecutionRequest,
        ) evm_backend.ExecuteError!evm_backend.ExecutionResult {
            if (!guillotine_backend.handles(request)) {
                // Non-Ethereum execution classes carry custom gas costs, code-size
                // bounds, disabled precompiles, or native precompile overrides that
                // plain `guillotine-mini` does not model; fail explicitly rather than
                // returning divergent traced results.
                return error.UnsupportedChainInspector;
            }
            const prepared = guillotine_backend.prepareTxContext(&self.db, &self.recent_block_hashes, request);
            const evm = try self.getOrCreate(prepared.block_info, prepared.tx_context, request.gas_price, request.caller);
            return guillotine_backend.executeOnEvm(
                EvmT,
                active_hardfork,
                evm,
                &self.db,
                result_allocator,
                request,
                &.{},
            );
        }

        fn getOrCreate(
            self: *Self,
            block_info: guillotine.BlockInfo,
            tx_context: guillotine.TransactionContext,
            gas_price: u256,
            origin: primitives.Address,
        ) evm_backend.ExecuteError!*EvmT {
            if (self.instance) |evm_ptr| {
                evm_ptr.database = &self.db;
                evm_ptr.block_info = block_info;
                evm_ptr.context = tx_context;
                evm_ptr.gas_price = gas_price;
                evm_ptr.origin = origin;
                return evm_ptr;
            }
            const evm_ptr = self.allocator.create(EvmT) catch return error.OutOfMemory;
            errdefer self.allocator.destroy(evm_ptr);
            evm_ptr.initInPlace(
                self.allocator,
                &self.db,
                block_info,
                tx_context,
                gas_price,
                origin,
            ) catch |err| return guillotine_backend.mapInitError(err);
            self.instance = evm_ptr;
            return evm_ptr;
        }
    };
}

/// Runtime-selected multi-chain EVM pool used by `NodeRuntime` when `--chain <name>`
/// is chosen at CLI startup. Lazy-initializes ONLY the selected chain's deduplicated
/// comptime `ExecutionClass` EVM so Ethereum Mainnet incurs zero extra allocation or
/// runtime overhead.
pub const MultiChainReusableEvm = struct {
    chain: ChainId,
    allocator: std.mem.Allocator,
    impl: Impl,

    const Impl = if (evm_backend.guillotine_supported) union(ExecutionClass) {
        ethereum: ChainReusableEvm(.ethereum),
        polygon: ChainReusableEvm(.polygon),
        monad: ChainReusableEvm(.monad),
        op_stack: ChainReusableEvm(.op_mainnet),
        bsc: ChainReusableEvm(.bsc),
        hyperevm: ChainReusableEvm(.hyperevm),
        tempo: ChainReusableEvm(.tempo),
        avalanche: ChainReusableEvm(.avalanche),
    } else struct {};

    pub fn init(allocator: std.mem.Allocator, chain: ChainId) error{UnsupportedChain}!MultiChainReusableEvm {
        const execution_class = try executionClassFor(chain);
        if (comptime !evm_backend.guillotine_supported) {
            return .{ .chain = chain, .allocator = allocator, .impl = .{} };
        }
        return .{
            .chain = chain,
            .allocator = allocator,
            .impl = switch (execution_class) {
                .ethereum => .{ .ethereum = ChainReusableEvm(.ethereum).init(allocator) },
                .polygon => .{ .polygon = ChainReusableEvm(.polygon).init(allocator) },
                .monad => .{ .monad = ChainReusableEvm(.monad).init(allocator) },
                .op_stack => .{ .op_stack = ChainReusableEvm(.op_mainnet).init(allocator) },
                .bsc => .{ .bsc = ChainReusableEvm(.bsc).init(allocator) },
                .hyperevm => .{ .hyperevm = ChainReusableEvm(.hyperevm).init(allocator) },
                .tempo => .{ .tempo = ChainReusableEvm(.tempo).init(allocator) },
                .avalanche => .{ .avalanche = ChainReusableEvm(.avalanche).init(allocator) },
            },
        };
    }

    pub fn deinit(self: *MultiChainReusableEvm) void {
        if (comptime !evm_backend.guillotine_supported) return;
        switch (self.impl) {
            inline else => |*runner| runner.deinit(),
        }
    }

    pub fn backend(self: *MultiChainReusableEvm) evm_backend.Backend {
        if (comptime !evm_backend.guillotine_supported) return .guillotine_mini;
        return switch (self.impl) {
            inline else => |*runner| runner.backend(),
        };
    }
};

// ============================================================================
// Tests
// ============================================================================

test "chains registry roundtrips all 35 networks and common aliases" {
    try std.testing.expectEqual(@as(usize, 35), ALL.len);
    inline for (ALL) |cid| {
        const meta = metadata(cid);
        try std.testing.expectEqual(cid, meta.id);
        try std.testing.expectEqual(numericId(cid), meta.chain_id);
        try std.testing.expectEqualStrings(canonicalName(cid), meta.name);
        try std.testing.expectEqual(cid, fromNumericId(meta.chain_id).?);
        try std.testing.expectEqual(cid, fromString(meta.name).?);
    }

    try std.testing.expectEqual(ChainId.ethereum, fromString("ETH").?);
    try std.testing.expectEqual(ChainId.op_mainnet, fromString("optimism").?);
    try std.testing.expectEqual(ChainId.arbitrum_one, fromString("arbitrum").?);
    try std.testing.expectEqual(ChainId.polygon, fromString("matic").?);
    try std.testing.expectEqual(ChainId.bsc, fromString("bnb").?);
    try std.testing.expectEqual(ChainId.avalanche, fromString("avax").?);
    try std.testing.expectEqual(ChainId.gnosis, fromString("xdai").?);
    try std.testing.expectEqual(ChainId.monad, fromString("monad").?);
    try std.testing.expectEqual(ChainId.hyperevm, fromString("hyperliquid").?);
    try std.testing.expectEqual(ChainId.worldchain, fromString("world_chain").?);
    try std.testing.expect(fromString("nonexistent-chain") == null);
    try std.testing.expect(fromNumericId(0) == null);
    // Guillotine lists Robinhood Chain. ZEVM has no execution class for it.
    try std.testing.expect(fromString("robinhood") == null);
    try std.testing.expect(fromString("robinhood-testnet") == null);
    try std.testing.expect(fromNumericId(4_663) == null);
    try std.testing.expect(fromNumericId(46_630) == null);
    try std.testing.expectError(error.UnsupportedChain, executionClassFor(.robinhood));
    try std.testing.expectError(error.UnsupportedChain, MultiChainReusableEvm.init(std.testing.allocator, .robinhood_testnet));
}

test "comptime evmConfigFor encodes exact chain-specific limits, gas costs, and precompiles" {
    if (comptime !evm_backend.guillotine_supported) return;

    const poly_cfg = comptime evmConfigFor(.polygon, null);
    try std.testing.expectEqual(@as(u32, 32_768), poly_cfg.max_bytecode_size);
    try std.testing.expect(!poly_cfg.eips.is_eip_active(4844));
    try std.testing.expect(EvmTypeFor(.polygon, null).isDisabledPrecompile(primitives.Address.fromU256(0x0A)));

    const monad_cfg = comptime evmConfigFor(.monad, null);
    try std.testing.expectEqual(@as(u32, 131_072), monad_cfg.max_bytecode_size);
    try std.testing.expectEqual(@as(u32, 262_144), monad_cfg.max_initcode_size);
    try std.testing.expectEqual(@as(u64, 10_100), monad_cfg.cold_account_access_cost);
    try std.testing.expectEqual(@as(u64, 8_100), monad_cfg.cold_sload_cost);
    try std.testing.expect(monad_cfg.forbid_create_in_delegated);

    const hyper_cfg = comptime evmConfigFor(.hyperevm, null);
    try std.testing.expectEqual(@as(usize, 28), hyper_cfg.precompile_overrides.len);

    const op_cfg = comptime evmConfigFor(.ink, null);
    try std.testing.expectEqual(@as(usize, 5), op_cfg.precompile_overrides.len);

    const tempo_cfg = comptime evmConfigFor(.tempo, null);
    try std.testing.expectEqual(@as(usize, 1), tempo_cfg.precompile_overrides.len);
}

test "ChainReusableEvm(.monad) charges Monad cold BALANCE/SLOAD gas and allows >24KiB bytecode" {
    if (comptime !evm_backend.guillotine_supported) return;

    const state_manager = @import("state-manager");
    const host_adapter = @import("host_adapter.zig");
    const allocator = std.testing.allocator;

    const caller = primitives.Address.fromU256(0x1000);
    const target = primitives.Address.fromU256(0x2000);
    // PUSH2 0xbeef, BALANCE, POP, PUSH0, SLOAD, POP, STOP
    const probe_code = [_]u8{ 0x61, 0xbe, 0xef, 0x31, 0x50, 0x5f, 0x54, 0x50, 0x00 };

    var sm_eth = try state_manager.StateManager.init(allocator, null);
    defer sm_eth.deinit();
    try sm_eth.setCode(target, &probe_code);
    var adapter_eth = host_adapter.HostAdapter{ .state = &sm_eth };

    var sm_monad = try state_manager.StateManager.init(allocator, null);
    defer sm_monad.deinit();
    try sm_monad.setCode(target, &probe_code);
    var adapter_monad = host_adapter.HostAdapter{ .state = &sm_monad };

    var eth_evm = ChainReusableEvm(.ethereum).init(allocator);
    defer eth_evm.deinit();
    var monad_evm = ChainReusableEvm(.monad).init(allocator);
    defer monad_evm.deinit();

    const base_ctx = @import("guillotine_mini").BlockContext{
        .chain_id = 1,
        .block_number = 10,
        .block_timestamp = 1_760_000_000,
        .block_difficulty = 0,
        .block_prevrandao = 0x11,
        .block_coinbase = primitives.Address.fromU256(0x300),
        .block_gas_limit = 30_000_000,
        .block_base_fee = 1,
        .blob_base_fee = 1,
        .block_hashes = &.{},
    };

    var res_eth = try eth_evm.execute(allocator, .{
        .host = adapter_eth.hostInterface(),
        .hardfork = .PRAGUE,
        .block_context = base_ctx,
        .caller = caller,
        .to = target,
        .value = 0,
        .input = &.{},
        .gas = 200_000,
        .gas_price = 1,
        .code = &probe_code,
    });
    defer res_eth.deinit(allocator);

    var monad_ctx = base_ctx;
    monad_ctx.chain_id = 143;
    var res_monad = try monad_evm.execute(allocator, .{
        .host = adapter_monad.hostInterface(),
        .hardfork = .PRAGUE,
        .block_context = monad_ctx,
        .caller = caller,
        .to = target,
        .value = 0,
        .input = &.{},
        .gas = 200_000,
        .gas_price = 1,
        .code = &probe_code,
    });
    defer res_monad.deinit(allocator);

    try std.testing.expect(res_eth.success);
    try std.testing.expect(res_monad.success);
    const gas_eth = 200_000 - res_eth.gas_left;
    const gas_monad = 200_000 - res_monad.gas_left;
    // Cold BALANCE: 10,100 vs 2,600 (+7,500); cold SLOAD: 8,100 vs 2,100 (+6,000) => +13,500 gas.
    try std.testing.expectEqual(@as(u64, 13_500), gas_monad - gas_eth);

    // Deploy a 30 KiB runtime contract (30,720 > Ethereum 24,576, <= Monad 131,072).
    // Initcode: PUSH2 0x7800 (30720), PUSH0, RETURN (returns 30 KiB of 0x00 STOP bytes).
    const big_create_init = [_]u8{ 0x61, 0x78, 0x00, 0x5f, 0xf3 };
    try sm_eth.setNonce(caller, 1);
    try sm_monad.setNonce(caller, 1);

    var eth_create = try eth_evm.execute(allocator, .{
        .host = adapter_eth.hostInterface(),
        .hardfork = .PRAGUE,
        .block_context = base_ctx,
        .caller = caller,
        .to = null,
        .value = 0,
        .input = &big_create_init,
        .gas = 10_000_000,
        .gas_price = 1,
        .code = &.{},
    });
    defer eth_create.deinit(allocator);
    try std.testing.expect(!eth_create.success);

    var monad_create = try monad_evm.execute(allocator, .{
        .host = adapter_monad.hostInterface(),
        .hardfork = .PRAGUE,
        .block_context = monad_ctx,
        .caller = caller,
        .to = null,
        .value = 0,
        .input = &big_create_init,
        .gas = 10_000_000,
        .gas_price = 1,
        .code = &.{},
    });
    defer monad_create.deinit(allocator);
    try std.testing.expect(monad_create.success);
    try std.testing.expect(monad_create.created_address != null);
    try std.testing.expectEqual(@as(usize, 30_720), adapter_monad.hostInterface().getCode(monad_create.created_address.?).len);
}

test "ChainReusableEvm(.polygon) allows 30KiB contract deployment and disables KZG 0x0A" {
    if (comptime !evm_backend.guillotine_supported) return;

    const state_manager = @import("state-manager");
    const host_adapter = @import("host_adapter.zig");
    const allocator = std.testing.allocator;

    const caller = primitives.Address.fromU256(0x1000);
    var sm = try state_manager.StateManager.init(allocator, null);
    defer sm.deinit();
    try sm.setNonce(caller, 1);
    var adapter = host_adapter.HostAdapter{ .state = &sm };

    var poly_evm = ChainReusableEvm(.polygon).init(allocator);
    defer poly_evm.deinit();

    const ctx = @import("guillotine_mini").BlockContext{
        .chain_id = 137,
        .block_number = 70_000_000,
        .block_timestamp = 1_760_000_000,
        .block_difficulty = 0,
        .block_prevrandao = 0x11,
        .block_coinbase = primitives.Address.fromU256(0x300),
        .block_gas_limit = 60_000_000,
        .block_base_fee = 1,
        .blob_base_fee = 1,
        .block_hashes = &.{},
    };

    // 30 KiB contract fits within Polygon Ahmedabad's 32 KiB (32,768B) limit.
    const big_create_init = [_]u8{ 0x61, 0x78, 0x00, 0x5f, 0xf3 };
    var create_res = try poly_evm.execute(allocator, .{
        .host = adapter.hostInterface(),
        .hardfork = .OSAKA,
        .block_context = ctx,
        .caller = caller,
        .to = null,
        .value = 0,
        .input = &big_create_init,
        .gas = 10_000_000,
        .gas_price = 1,
        .code = &.{},
    });
    defer create_res.deinit(allocator);
    try std.testing.expect(create_res.success);
    try std.testing.expectEqual(@as(usize, 30_720), adapter.hostInterface().getCode(create_res.created_address.?).len);

    // Negative runtime check: calling disabled KZG 0x0A with malformed 1-byte input
    // behaves as an empty account on Polygon (succeeds cheaply with 0 return bytes)
    // while failing on Ethereum Osaka because KZG rejects malformed input.
    const malformed = [_]u8{0xde};
    var poly_kzg = try poly_evm.execute(allocator, .{
        .host = adapter.hostInterface(),
        .hardfork = .OSAKA,
        .block_context = ctx,
        .caller = caller,
        .to = primitives.Address.fromU256(0x0A),
        .value = 0,
        .input = &malformed,
        .gas = 100_000,
        .gas_price = 1,
        .code = &.{},
    });
    defer poly_kzg.deinit(allocator);
    try std.testing.expect(poly_kzg.success);
    try std.testing.expectEqual(@as(usize, 0), poly_kzg.output.len);

    var eth_evm = ChainReusableEvm(.ethereum).init(allocator);
    defer eth_evm.deinit();
    var eth_kzg = try eth_evm.execute(allocator, .{
        .host = adapter.hostInterface(),
        .hardfork = .OSAKA,
        .block_context = ctx,
        .caller = caller,
        .to = primitives.Address.fromU256(0x0A),
        .value = 0,
        .input = &malformed,
        .gas = 100_000,
        .gas_price = 1,
        .code = &.{},
    });
    defer eth_kzg.deinit(allocator);
    try std.testing.expect(!eth_kzg.success);
}

test "wasmFallbackMetadata matches effective comptime ChainSpec for every listed network" {
    if (comptime !evm_backend.guillotine_supported) return;
    inline for (ChainId.ALL) |cid| {
        const expected = metadata(cid);
        const fallback = wasmFallbackMetadata(cid);
        try std.testing.expectEqual(expected.id, fallback.id);
        try std.testing.expectEqualStrings(expected.name, fallback.name);
        try std.testing.expectEqual(expected.chain_id, fallback.chain_id);
        try std.testing.expectEqualStrings(expected.native_symbol, fallback.native_symbol);
        try std.testing.expectEqual(expected.family, fallback.family);
        try std.testing.expectEqual(expected.hardfork, fallback.hardfork);
        try std.testing.expectEqual(expected.max_bytecode_size, fallback.max_bytecode_size);
        try std.testing.expectEqual(expected.max_initcode_size, fallback.max_initcode_size);
        try std.testing.expectEqual(expected.block_gas_limit, fallback.block_gas_limit);
        try std.testing.expectEqual(expected.block_time_ms, fallback.block_time_ms);
        try std.testing.expectEqual(expected.cold_account_access_cost, fallback.cold_account_access_cost);
        try std.testing.expectEqual(expected.cold_sload_cost, fallback.cold_sload_cost);
        try std.testing.expectEqual(expected.forbid_create_in_delegated, fallback.forbid_create_in_delegated);
        try std.testing.expectEqual(expected.precompile_override_count, fallback.precompile_override_count);
        try std.testing.expectEqual(expected.disabled_precompile_count, fallback.disabled_precompile_count);
    }
}

test "live positive and negative execution vectors across all 8 execution classes and MultiChainReusableEvm parity" {
    if (comptime !evm_backend.guillotine_supported) return;

    const state_manager = @import("state-manager");
    const host_adapter = @import("host_adapter.zig");
    const gm = @import("guillotine_mini");
    const allocator = std.testing.allocator;

    const caller = primitives.Address.fromU256(0x1000);
    const p256_addr = primitives.Address.fromU256(0x100);
    const ecrecover_addr = primitives.Address.fromU256(0x01);
    const modexp_addr = primitives.Address.fromU256(0x05);
    const bsc_secp256k1_addr = primitives.Address.fromU256(0x69);
    const bsc_deprecated_tm_addr = primitives.Address.fromU256(0x64);
    const hypercore_read_addr = primitives.Address.fromU256(0x800);

    var p256_vec: [160]u8 = undefined;
    _ = try std.fmt.hexToBytes(&p256_vec, "4cee90eb86eaa050036147a12d49004b6b9c72bd725d39d4785011fe190f0b4d" ++
        "a73bd4903f0ce3b639bbbf6e8e80d16931ff4bcf5993d58468e8fb19086e8cac" ++
        "36dbcd03009df8c59286b162af3bd7fcc0450c9aa81be5d10d312af6c66b1d60" ++
        "4aebd3099c618202fcfe16ae7770b0c49ab5eadf74b754204a3bb6060e44eff3" ++
        "7618b065f9832de4ca6ca971a7a1adc826d0f7c00181a5fb2ddf79ae00b4e10e");

    var sm = try state_manager.StateManager.init(allocator, null);
    defer sm.deinit();
    var adapter = host_adapter.HostAdapter{ .state = &sm };

    const base_ctx = gm.BlockContext{
        .chain_id = 1,
        .block_number = 100,
        .block_timestamp = 1_760_000_000,
        .block_difficulty = 0,
        .block_prevrandao = 0x11,
        .block_coinbase = primitives.Address.fromU256(0x300),
        .block_gas_limit = 30_000_000,
        .block_base_fee = 1,
        .blob_base_fee = 1,
        .block_hashes = &.{},
    };

    // 1. OP Stack (.op_mainnet): P256VERIFY 0x100 succeeds at exact 3,450 gas, fails at 3,449 gas,
    //    and matches MultiChainReusableEvm(.op_mainnet) differentially.
    {
        try std.testing.expectEqual(@as(usize, 5), (comptime evmConfigFor(.op_mainnet, null)).precompile_overrides.len);
        var op_direct = ChainReusableEvm(.op_mainnet).init(allocator);
        defer op_direct.deinit();
        var op_multi = try MultiChainReusableEvm.init(allocator, .op_mainnet);
        defer op_multi.deinit();

        var ctx = base_ctx;
        ctx.chain_id = 10;
        var res_ok = try op_direct.execute(allocator, .{
            .host = adapter.hostInterface(),
            .hardfork = .PRAGUE,
            .block_context = ctx,
            .caller = caller,
            .to = p256_addr,
            .value = 0,
            .input = &p256_vec,
            .gas = 3_450,
            .gas_price = 1,
        });
        defer res_ok.deinit(allocator);
        try std.testing.expect(res_ok.success);
        try std.testing.expectEqual(@as(u64, 0), res_ok.gas_left);
        try std.testing.expectEqual(@as(usize, 32), res_ok.output.len);
        try std.testing.expectEqual(@as(u8, 1), res_ok.output[31]);

        var res_multi = try op_multi.backend().execute(allocator, .{
            .host = adapter.hostInterface(),
            .hardfork = .PRAGUE,
            .block_context = ctx,
            .caller = caller,
            .to = p256_addr,
            .value = 0,
            .input = &p256_vec,
            .gas = 3_450,
            .gas_price = 1,
        });
        defer res_multi.deinit(allocator);
        try std.testing.expectEqual(res_ok.success, res_multi.success);
        try std.testing.expectEqual(res_ok.gas_left, res_multi.gas_left);
        try std.testing.expectEqualSlices(u8, res_ok.output, res_multi.output);

        var res_oog = try op_direct.execute(allocator, .{
            .host = adapter.hostInterface(),
            .hardfork = .PRAGUE,
            .block_context = ctx,
            .caller = caller,
            .to = p256_addr,
            .value = 0,
            .input = &p256_vec,
            .gas = 3_449,
            .gas_price = 1,
        });
        defer res_oog.deinit(allocator);
        try std.testing.expect(!res_oog.success);
    }

    // 2. Avalanche (.avalanche & .flare): Granite P256VERIFY 0x100 succeeds at 6,900 gas (EIP-7951) on CANCUN
    //    and fails at 6,899 gas, matching MultiChainReusableEvm(.avalanche).
    {
        var avax_direct = ChainReusableEvm(.avalanche).init(allocator);
        defer avax_direct.deinit();
        var avax_multi = try MultiChainReusableEvm.init(allocator, .avalanche);
        defer avax_multi.deinit();

        var ctx = base_ctx;
        ctx.chain_id = 43_114;
        var res_ok = try avax_direct.execute(allocator, .{
            .host = adapter.hostInterface(),
            .hardfork = .CANCUN,
            .block_context = ctx,
            .caller = caller,
            .to = p256_addr,
            .value = 0,
            .input = &p256_vec,
            .gas = 6_900,
            .gas_price = 1,
        });
        defer res_ok.deinit(allocator);
        try std.testing.expect(res_ok.success);
        try std.testing.expectEqual(@as(u64, 0), res_ok.gas_left);
        try std.testing.expectEqual(@as(usize, 32), res_ok.output.len);
        try std.testing.expectEqual(@as(u8, 1), res_ok.output[31]);

        var res_multi = try avax_multi.backend().execute(allocator, .{
            .host = adapter.hostInterface(),
            .hardfork = .CANCUN,
            .block_context = ctx,
            .caller = caller,
            .to = p256_addr,
            .value = 0,
            .input = &p256_vec,
            .gas = 6_900,
            .gas_price = 1,
        });
        defer res_multi.deinit(allocator);
        try std.testing.expectEqualSlices(u8, res_ok.output, res_multi.output);

        var res_oog = try avax_direct.execute(allocator, .{
            .host = adapter.hostInterface(),
            .hardfork = .CANCUN,
            .block_context = ctx,
            .caller = caller,
            .to = p256_addr,
            .value = 0,
            .input = &p256_vec,
            .gas = 6_899,
            .gas_price = 1,
        });
        defer res_oog.deinit(allocator);
        try std.testing.expect(!res_oog.success);
    }

    // 3. HyperEVM (.hyperevm): ECRECOVER charges 5x (15,000 gas -> fails at 10,000, succeeds at 15,000),
    //    and unrecorded HyperCore read precompile 0x800 fails (whereas Ethereum treats 0x800 as empty).
    {
        var hyper_direct = ChainReusableEvm(.hyperevm).init(allocator);
        defer hyper_direct.deinit();
        var hyper_multi = try MultiChainReusableEvm.init(allocator, .hyperevm);
        defer hyper_multi.deinit();
        var eth = ChainReusableEvm(.ethereum).init(allocator);
        defer eth.deinit();

        var ctx = base_ctx;
        ctx.chain_id = 999;
        var res_ok = try hyper_direct.execute(allocator, .{
            .host = adapter.hostInterface(),
            .hardfork = .CANCUN,
            .block_context = ctx,
            .caller = caller,
            .to = ecrecover_addr,
            .value = 0,
            .input = &.{},
            .gas = 20_000,
            .gas_price = 1,
        });
        defer res_ok.deinit(allocator);
        try std.testing.expect(res_ok.success);
        try std.testing.expectEqual(@as(u64, 15_000), 20_000 - res_ok.gas_left);

        var res_multi = try hyper_multi.backend().execute(allocator, .{
            .host = adapter.hostInterface(),
            .hardfork = .CANCUN,
            .block_context = ctx,
            .caller = caller,
            .to = ecrecover_addr,
            .value = 0,
            .input = &.{},
            .gas = 20_000,
            .gas_price = 1,
        });
        defer res_multi.deinit(allocator);
        try std.testing.expectEqual(res_ok.gas_left, res_multi.gas_left);

        // Negative: 10,000 gas is enough for Ethereum ECRECOVER (3,000) but OOG on HyperEVM (15,000).
        var hyper_oog = try hyper_direct.execute(allocator, .{
            .host = adapter.hostInterface(),
            .hardfork = .CANCUN,
            .block_context = ctx,
            .caller = caller,
            .to = ecrecover_addr,
            .value = 0,
            .input = &.{},
            .gas = 10_000,
            .gas_price = 1,
        });
        defer hyper_oog.deinit(allocator);
        try std.testing.expect(!hyper_oog.success);

        var eth_ok = try eth.execute(allocator, .{
            .host = adapter.hostInterface(),
            .hardfork = .CANCUN,
            .block_context = base_ctx,
            .caller = caller,
            .to = ecrecover_addr,
            .value = 0,
            .input = &.{},
            .gas = 10_000,
            .gas_price = 1,
        });
        defer eth_ok.deinit(allocator);
        try std.testing.expect(eth_ok.success);
        try std.testing.expectEqual(@as(u64, 3_000), 10_000 - eth_ok.gas_left);

        // Unrecorded HyperCore read 0x800 fails on HyperEVM.
        var hc_fail = try hyper_direct.execute(allocator, .{
            .host = adapter.hostInterface(),
            .hardfork = .CANCUN,
            .block_context = ctx,
            .caller = caller,
            .to = hypercore_read_addr,
            .value = 0,
            .input = &.{},
            .gas = 10_000,
            .gas_price = 1,
        });
        defer hc_fail.deinit(allocator);
        try std.testing.expect(!hc_fail.success);
    }

    // 4. Tempo (.tempo): Prague EIP-2565 MODEXP (200 min gas vs Osaka 500) + disabled P256VERIFY 0x100.
    {
        var tempo_direct = ChainReusableEvm(.tempo).init(allocator);
        defer tempo_direct.deinit();
        var tempo_multi = try MultiChainReusableEvm.init(allocator, .tempo);
        defer tempo_multi.deinit();
        var eth = ChainReusableEvm(.ethereum).init(allocator);
        defer eth.deinit();

        // base=3, exp=2, mod=5 => 3^2 mod 5 = 4
        var modexp_input = @as([99]u8, @splat(0));
        modexp_input[31] = 1;
        modexp_input[63] = 1;
        modexp_input[95] = 1;
        modexp_input[96] = 3;
        modexp_input[97] = 2;
        modexp_input[98] = 5;

        var ctx = base_ctx;
        ctx.chain_id = 4_217;
        var tempo_modexp = try tempo_direct.execute(allocator, .{
            .host = adapter.hostInterface(),
            .hardfork = .OSAKA,
            .block_context = ctx,
            .caller = caller,
            .to = modexp_addr,
            .value = 0,
            .input = &modexp_input,
            .gas = 300,
            .gas_price = 1,
        });
        defer tempo_modexp.deinit(allocator);
        try std.testing.expect(tempo_modexp.success);
        try std.testing.expectEqual(@as(u64, 200), 300 - tempo_modexp.gas_left);
        try std.testing.expectEqualSlices(u8, &[_]u8{4}, tempo_modexp.output);

        var tempo_multi_modexp = try tempo_multi.backend().execute(allocator, .{
            .host = adapter.hostInterface(),
            .hardfork = .OSAKA,
            .block_context = ctx,
            .caller = caller,
            .to = modexp_addr,
            .value = 0,
            .input = &modexp_input,
            .gas = 300,
            .gas_price = 1,
        });
        defer tempo_multi_modexp.deinit(allocator);
        try std.testing.expectEqual(tempo_modexp.gas_left, tempo_multi_modexp.gas_left);
        try std.testing.expectEqualSlices(u8, tempo_modexp.output, tempo_multi_modexp.output);

        // Negative vs Ethereum Osaka (EIP-7883 raises MODEXP min gas to 500 -> OOG at 300).
        var eth_modexp = try eth.execute(allocator, .{
            .host = adapter.hostInterface(),
            .hardfork = .OSAKA,
            .block_context = base_ctx,
            .caller = caller,
            .to = modexp_addr,
            .value = 0,
            .input = &modexp_input,
            .gas = 300,
            .gas_price = 1,
        });
        defer eth_modexp.deinit(allocator);
        try std.testing.expect(!eth_modexp.success);

        // Negative: P256VERIFY 0x100 is disabled on Tempo (returns empty 0 bytes vs 32-byte 0x..01 on Osaka).
        var tempo_p256 = try tempo_direct.execute(allocator, .{
            .host = adapter.hostInterface(),
            .hardfork = .OSAKA,
            .block_context = ctx,
            .caller = caller,
            .to = p256_addr,
            .value = 0,
            .input = &p256_vec,
            .gas = 10_000,
            .gas_price = 1,
        });
        defer tempo_p256.deinit(allocator);
        try std.testing.expect(tempo_p256.success);
        try std.testing.expectEqual(@as(usize, 0), tempo_p256.output.len);
    }

    // 5. BSC (.bsc): Tendermint secp256k1 recover precompile 0x69 + deprecated 0x64 failure
    //    + MultiChainReusableEvm(.bsc) parity.
    {
        var bsc_direct = ChainReusableEvm(.bsc).init(allocator);
        defer bsc_direct.deinit();
        var bsc_multi = try MultiChainReusableEvm.init(allocator, .bsc);
        defer bsc_multi.deinit();

        const crypto = @import("crypto");
        const curve = crypto.secp256k1;
        const n = curve.SECP256K1_N;
        const hash = @as([32]u8, @splat(0x33));
        const k: u256 = 0x1337;
        const r = curve.AffinePoint.generator().scalarMul(k).x % n;
        const e = std.mem.readInt(u256, &hash, .big) % n;
        var s = curve.unauditedMulmod(curve.unauditedInvmod(k, n).?, curve.unauditedAddmod(e, r, n), n);
        if (s > n / 2) s = n - s;
        var input: [129]u8 = undefined;
        input[0] = 0x02;
        std.mem.writeInt(u256, input[1..33], curve.SECP256K1_GX, .big);
        std.mem.writeInt(u256, input[33..65], r, .big);
        std.mem.writeInt(u256, input[65..97], s, .big);
        @memcpy(input[97..129], &hash);

        var expected_addr: [20]u8 = undefined;
        _ = try std.fmt.hexToBytes(&expected_addr, "751e76e8199196d454941c45d1b3a323f1433bd6");

        var ctx = base_ctx;
        ctx.chain_id = 56;
        var bsc_ok = try bsc_direct.execute(allocator, .{
            .host = adapter.hostInterface(),
            .hardfork = .OSAKA,
            .block_context = ctx,
            .caller = caller,
            .to = bsc_secp256k1_addr,
            .value = 0,
            .input = &input,
            .gas = 5_000,
            .gas_price = 1,
        });
        defer bsc_ok.deinit(allocator);
        try std.testing.expect(bsc_ok.success);
        try std.testing.expectEqual(@as(u64, 3_000), 5_000 - bsc_ok.gas_left);
        try std.testing.expectEqualSlices(u8, &expected_addr, bsc_ok.output);

        var bsc_multi_ok = try bsc_multi.backend().execute(allocator, .{
            .host = adapter.hostInterface(),
            .hardfork = .OSAKA,
            .block_context = ctx,
            .caller = caller,
            .to = bsc_secp256k1_addr,
            .value = 0,
            .input = &input,
            .gas = 5_000,
            .gas_price = 1,
        });
        defer bsc_multi_ok.deinit(allocator);
        try std.testing.expectEqualSlices(u8, bsc_ok.output, bsc_multi_ok.output);

        // Negative: Pasteur deprecated 0x64 fails on every input.
        var bsc_dep = try bsc_direct.execute(allocator, .{
            .host = adapter.hostInterface(),
            .hardfork = .OSAKA,
            .block_context = ctx,
            .caller = caller,
            .to = bsc_deprecated_tm_addr,
            .value = 0,
            .input = &.{},
            .gas = 5_000,
            .gas_price = 1,
        });
        defer bsc_dep.deinit(allocator);
        try std.testing.expect(!bsc_dep.success);
    }

    // 6. Traced / inspector rejection on non-Ethereum specialized execution classes:
    //    prevents silent fallback to plain Ethereum guillotine-mini with divergent gas/precompiles.
    {
        var monad_evm = ChainReusableEvm(.monad).init(allocator);
        defer monad_evm.deinit();
        var dummy_ctx: u8 = 0;
        const dummy_inspector = gm.Inspector{
            .ptr = &dummy_ctx,
            .vtable = &.{},
        };
        try std.testing.expectError(
            error.UnsupportedChainInspector,
            monad_evm.execute(allocator, .{
                .host = adapter.hostInterface(),
                .hardfork = .PRAGUE,
                .block_context = base_ctx,
                .caller = caller,
                .to = caller,
                .value = 0,
                .input = &.{},
                .gas = 50_000,
                .gas_price = 1,
                .inspector = dummy_inspector,
            }),
        );
    }

    // 7. Ethereum-class chain (.base) matches ChainReusableEvm(.ethereum) and MultiChainReusableEvm(.base).
    {
        var base_direct = ChainReusableEvm(.base).init(allocator);
        defer base_direct.deinit();
        var base_multi = try MultiChainReusableEvm.init(allocator, .base);
        defer base_multi.deinit();

        var ctx = base_ctx;
        ctx.chain_id = 8_453;
        var res_a = try base_direct.execute(allocator, .{
            .host = adapter.hostInterface(),
            .hardfork = .OSAKA,
            .block_context = ctx,
            .caller = caller,
            .to = p256_addr,
            .value = 0,
            .input = &p256_vec,
            .gas = 10_000,
            .gas_price = 1,
        });
        defer res_a.deinit(allocator);
        var res_b = try base_multi.backend().execute(allocator, .{
            .host = adapter.hostInterface(),
            .hardfork = .OSAKA,
            .block_context = ctx,
            .caller = caller,
            .to = p256_addr,
            .value = 0,
            .input = &p256_vec,
            .gas = 10_000,
            .gas_price = 1,
        });
        defer res_b.deinit(allocator);
        try std.testing.expect(res_a.success);
        try std.testing.expectEqual(@as(u64, 6_900), 10_000 - res_a.gas_left);
        try std.testing.expectEqual(res_a.gas_left, res_b.gas_left);
        try std.testing.expectEqualSlices(u8, res_a.output, res_b.output);
    }
}
