//! Public-network presets for trusted mode (`--network mainnet|sepolia|hoodi`).
//!
//! Every constant is transcribed from go-ethereum v1.17.10:
//! `params/chainspecs/<network>.json` (chain id, forks, BPO blob schedule,
//! deposit contract), `params/config.go` (genesis hashes), `core/genesis.go`
//! (genesis header fields) and `params/bootnodes.go` (bootnodes). Sepolia's
//! `merge_block` is `mergeForkBlock` from execution-specs `assets/sepolia.json`.
//!
//! This file is pure data and links into every target. The genesis
//! allocations live in `network_presets_genesis.zig`, which only the native
//! CLI references, so the browser reactor never embeds them.
const std = @import("std");
const primitives = @import("primitives");
const cli = @import("cli.zig");
const hardfork_schedule = @import("hardfork_schedule.zig");

/// Genesis header fields that are not derived from the fork schedule.
pub const GenesisHeader = struct {
    nonce: u64,
    timestamp: u64,
    extra_data: []const u8,
    gas_limit: u64,
    difficulty: u64,
    /// EIP-1559 genesis base fee; null when London is not active at genesis.
    base_fee_per_gas: ?u64,
};

pub const Preset = struct {
    network: cli.Network,
    chain_id: u64,
    /// Well-known genesis block hash; startup fails when the built genesis
    /// block hashes to anything else.
    genesis_hash: [32]u8,
    genesis: GenesisHeader,
    chain_config: hardfork_schedule.ChainConfig,
    /// devp2p bootstrap nodes (`enode://` entries of geth's list). Static
    /// data: nothing dials them unless P2P is enabled.
    bootnodes: []const []const u8,

    pub fn name(self: *const Preset) []const u8 {
        return cli.networkName(self.network);
    }
};

fn hash32(comptime hex: *const [64]u8) [32]u8 {
    var out: [32]u8 = undefined;
    _ = std.fmt.hexToBytes(&out, hex) catch @compileError("invalid preset hash");
    return out;
}

fn address(comptime hex: *const [40]u8) primitives.Address {
    var out: [20]u8 = undefined;
    _ = std.fmt.hexToBytes(&out, hex) catch @compileError("invalid preset address");
    return .{ .bytes = out };
}

fn blobSchedule(comptime bpo1_time: u64, comptime bpo2_time: u64) hardfork_schedule.BlobSchedule {
    return hardfork_schedule.BlobSchedule.init(&.{
        .{ .timestamp = bpo1_time, .target = 10, .max = 15, .base_fee_update_fraction = 8_346_193 },
        .{ .timestamp = bpo2_time, .target = 14, .max = 21, .base_fee_update_fraction = 11_684_671 },
    }) catch @compileError("invalid preset blob schedule");
}

const GETH_INITIAL_BASE_FEE: u64 = 1_000_000_000;

pub const MAINNET = Preset{
    .network = .mainnet,
    .chain_id = 1,
    .genesis_hash = hash32("d4e56740f876aef8c010b86a40d5f56745a118d0906a34e69aec8c0db1cb8fa3"),
    .genesis = .{
        .nonce = 66,
        .timestamp = 0,
        .extra_data = &hash32("11bbe8db4e347b4e8c937c1c8370e4b5ed33adb3db69cbdb7a38e1e50b1b82fa"),
        .gas_limit = 5000,
        .difficulty = 17_179_869_184,
        .base_fee_per_gas = null,
    },
    .chain_config = .{
        .homestead_block = 1_150_000,
        .dao_block = 1_920_000,
        .tangerine_whistle_block = 2_463_000,
        .spurious_dragon_block = 2_675_000,
        .byzantium_block = 4_370_000,
        .constantinople_block = 7_280_000,
        .petersburg_block = 7_280_000,
        .istanbul_block = 9_069_000,
        .muir_glacier_block = 9_200_000,
        .berlin_block = 12_244_000,
        .london_block = 12_965_000,
        .arrow_glacier_block = 13_773_000,
        .gray_glacier_block = 15_050_000,
        .merge_block = 15_537_394,
        .shanghai_timestamp = 1_681_338_455,
        .cancun_timestamp = 1_710_338_135,
        .prague_timestamp = 1_746_612_311,
        .osaka_timestamp = 1_764_798_551,
        .blob_schedule = blobSchedule(1_765_290_071, 1_767_747_671),
        .deposit_contract_address = address("00000000219ab540356cbb839cbe05303d7705fa"),
    },
    .bootnodes = &.{
        "enode://d860a01f9722d78051619d1e2351aba3f43f943f6f00718d1b9baa4101932a1f" ++
            "5011f16bb2b1bb35db20d6fe28fa0bf09636d26a87d31de9ec6203eeedb1f666@18.138.108.67:30303",
        "enode://22a8232c3abc76a16ae9d6c3b164f98775fe226f0917b0ca871128a74a8e9630" ++
            "b458460865bab457221f1d448dd9791d24c4e5d88786180ac185df813a68d4de@3.209.45.79:30303",
        "enode://2b252ab6a1d0f971d9722cb839a42cb81db019ba44c08754628ab4a823487071" ++
            "b5695317c8ccd085219c3a03af063495b2f1da8d18218da2d6a82981b45e6ffc@65.108.70.101:30303",
        "enode://4aeb4ab6c14b23e2c4cfdce879c04b0748a20d8e9b59e25ded2a08143e265c6c" ++
            "25936e74cbc8e641e3312ca288673d91f2f93f8e277de3cfa444ecdaaf982052@157.90.35.166:30303",
    },
};

/// Sepolia has no glacier forks; they sit at genesis so the block-fork order
/// stays non-decreasing. They only delay a difficulty bomb that Sepolia's
/// block heights never reach, so London rules are unchanged.
pub const SEPOLIA = Preset{
    .network = .sepolia,
    .chain_id = 11_155_111,
    .genesis_hash = hash32("25a5cc106eea7138acab33231d7160d69cb777ee0c2c553fcddf5138993e6dd9"),
    .genesis = .{
        .nonce = 0,
        .timestamp = 1_633_267_481,
        .extra_data = "Sepolia, Athens, Attica, Greece!",
        .gas_limit = 0x1c9c380,
        .difficulty = 0x20000,
        .base_fee_per_gas = GETH_INITIAL_BASE_FEE,
    },
    .chain_config = .{
        .homestead_block = 0,
        .dao_block = 0,
        .tangerine_whistle_block = 0,
        .spurious_dragon_block = 0,
        .byzantium_block = 0,
        .constantinople_block = 0,
        .petersburg_block = 0,
        .istanbul_block = 0,
        .muir_glacier_block = 0,
        .berlin_block = 0,
        .london_block = 0,
        .arrow_glacier_block = 0,
        .gray_glacier_block = 0,
        .merge_block = 1_450_409,
        .merge_netsplit_block = 1_735_371,
        .shanghai_timestamp = 1_677_557_088,
        .cancun_timestamp = 1_706_655_072,
        .prague_timestamp = 1_741_159_776,
        .osaka_timestamp = 1_760_427_360,
        .blob_schedule = blobSchedule(1_761_017_184, 1_761_607_008),
        .deposit_contract_address = address("7f02c3e3c98b133055b8b348b2ac625669ed295d"),
    },
    .bootnodes = &.{
        "enode://4e5e92199ee224a01932a377160aa432f31d0b351f84ab413a8e0a42f4f36476" ++
            "f8fb1cbe914af0d9aef0d51665c214cf653c651c4bbd9d5550a934f241f1682b@138.197.51.181:30303",
        "enode://143e11fb766781d22d92a2e33f8f104cddae4411a122295ed1fdb6638de96a6c" ++
            "e65f5b7c964ba3763bba27961738fef7d3ecc739268f3e5e771fb4c87b6234ba@146.190.1.103:30303",
        "enode://8b61dc2d06c3f96fddcbebb0efb29d60d3598650275dc469c22229d3e5620369" ++
            "b0d3dedafd929835fe7f489618f19f456fe7c0df572bf2d914a9f4e006f783a9@170.64.250.88:30303",
        "enode://10d62eff032205fcef19497f35ca8477bea0eadfff6d769a147e895d8b2b8f8a" ++
            "e6341630c645c30f5df6e67547c03494ced3d9c5764e8622a26587b083b028e8@139.59.49.206:30303",
        "enode://9e9492e2e8836114cc75f5b929784f4f46c324ad01daf87d956f98b3b6c5fcba" ++
            "95524d6e5cf9861dc96a2c8a171ea7105bb554a197455058de185fa870970c7c@138.68.123.152:30303",
    },
};

/// Hoodi starts post-Merge with Shanghai and Cancun active at genesis.
pub const HOODI = Preset{
    .network = .hoodi,
    .chain_id = 560_048,
    .genesis_hash = hash32("bbe312868b376a3001692a646dd2d7d1e4406380dfd86b98aa8a34d1557c971b"),
    .genesis = .{
        .nonce = 0x1234,
        .timestamp = 1_742_212_800,
        .extra_data = "",
        .gas_limit = 0x2255100,
        .difficulty = 1,
        .base_fee_per_gas = GETH_INITIAL_BASE_FEE,
    },
    .chain_config = .{
        .homestead_block = 0,
        .dao_block = 0,
        .tangerine_whistle_block = 0,
        .spurious_dragon_block = 0,
        .byzantium_block = 0,
        .constantinople_block = 0,
        .petersburg_block = 0,
        .istanbul_block = 0,
        .muir_glacier_block = 0,
        .berlin_block = 0,
        .london_block = 0,
        .arrow_glacier_block = 0,
        .gray_glacier_block = 0,
        .merge_block = 0,
        .merge_netsplit_block = 0,
        .shanghai_timestamp = 0,
        .cancun_timestamp = 0,
        .prague_timestamp = 1_742_999_832,
        .osaka_timestamp = 1_761_677_592,
        .blob_schedule = blobSchedule(1_762_365_720, 1_762_955_544),
        .deposit_contract_address = address("00000000219ab540356cbb839cbe05303d7705fa"),
    },
    .bootnodes = &.{
        "enode://2112dd3839dd752813d4df7f40936f06829fc54c0e051a93967c26e5f5d27d99" ++
            "d886b57b4ffcc3c475e930ec9e79c56ef1dbb7d86ca5ee83a9d2ccf36e5c240c@134.209.138.84:30303",
        "enode://60203fcb3524e07c5df60a14ae1c9c5b24023ea5d47463dfae051d2c9f3219f3" ++
            "09657537576090ca0ae641f73d419f53d8e8000d7a464319d4784acd7d2abc41@209.38.124.160:30303",
        "enode://8ae4a48101b2299597341263da0deb47cc38aa4d3ef4b7430b897d49bfa10eb1" ++
            "ccfe1655679b1ed46928ef177fbf21b86837bd724400196c508427a6f41602cd@134.199.184.23:30303",
    },
};

/// Returns the trusted-mode preset, or null for a network that only light
/// mode supports (Holesky).
pub fn get(network: cli.Network) ?*const Preset {
    const preset: *const Preset = switch (network) {
        .mainnet => &MAINNET,
        .sepolia => &SEPOLIA,
        .hoodi => &HOODI,
        .holesky => return null,
    };
    std.debug.assert(preset.network == network);
    std.debug.assert(preset.chain_id != 0);
    return preset;
}

/// Joins the preset bootnodes into the comma-separated form `--bootnodes`
/// takes. Caller owns the result.
pub fn bootnodeList(allocator: std.mem.Allocator, preset: *const Preset) std.mem.Allocator.Error![]u8 {
    std.debug.assert(preset.bootnodes.len > 0);
    return std.mem.join(allocator, ",", preset.bootnodes);
}

test {
    _ = @import("network_presets_test.zig");
}
