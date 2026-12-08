const std = @import("std");
const zevm_build_options = @import("zevm_build_options");
const cli = @import("cli.zig");
const consensus_sync = @import("consensus_sync.zig");
const hardfork_schedule = @import("hardfork_schedule.zig");
const mining = @import("mining.zig");
const network_presets = @import("network_presets.zig");
const node_runtime = @import("node/runtime.zig");
const chains = if (zevm_build_options.light_only_wasm) struct {
    pub const ChainId = enum { ethereum };
} else @import("chains.zig");

pub const Mode = cli.Mode;
pub const Network = cli.Network;

pub const DEFAULT_HOST = "127.0.0.1";
pub const DEFAULT_PORT: u16 = 8545;
pub const DEFAULT_ENGINE_PORT: u16 = 8551;
pub const DEFAULT_BLOCK_GAS_LIMIT: u64 = node_runtime.DEFAULT_BLOCK_GAS_LIMIT;
pub const DEFAULT_MAX_CHECKPOINT_AGE_SECONDS: u64 = 1_209_600;
const DEFAULT_CHECKPOINT_DIR_TEMPLATE = ".zevm/checkpoints/<network>";

pub const LoadError = error{
    InvalidConfig,
    OutOfMemory,
};

pub const LoadFailureClass = enum {
    cli,
    missing_file,
    unreadable_file,
    malformed_json,
    schema,
    validation,
    out_of_memory,

    pub fn name(self: LoadFailureClass) []const u8 {
        return switch (self) {
            .cli => "cli",
            .missing_file => "missing-file",
            .unreadable_file => "unreadable-file",
            .malformed_json => "malformed-json",
            .schema => "schema",
            .validation => "validation",
            .out_of_memory => "out-of-memory",
        };
    }
};

pub const LoadDiagnostics = struct {
    config_path: ?[]const u8 = null,
    failure_class: LoadFailureClass = .validation,
};

pub const RpcConfig = struct {
    host: []const u8,
    port: u16,
};

/// Engine API listener. `jwt_secret_file` names a file holding a hex-encoded
/// 32-byte secret (`--authrpc.jwtsecret`); null means startup generates one.
pub const EngineRpcConfig = struct {
    host: []const u8,
    port: u16,
    jwt_secret_file: ?[]const u8 = null,

    pub fn listener(self: EngineRpcConfig) RpcConfig {
        return .{ .host = self.host, .port = self.port };
    }
};

pub const ENGINE_JWT_SECRET_BYTES: usize = 32;
const MAX_JWT_SECRET_FILE_BYTES: usize = 1024;

pub const JwtSecretError = error{
    InvalidJwtSecret,
};

/// Parses a geth/reth-style JWT secret: 64 hex digits, optional `0x` prefix,
/// surrounding whitespace ignored.
pub fn parseJwtSecretHex(text: []const u8) JwtSecretError![ENGINE_JWT_SECRET_BYTES]u8 {
    var hex = std.mem.trim(u8, text, " \t\r\n");
    if (std.mem.startsWith(u8, hex, "0x") or std.mem.startsWith(u8, hex, "0X")) hex = hex[2..];
    if (hex.len != ENGINE_JWT_SECRET_BYTES * 2) return error.InvalidJwtSecret;

    var secret: [ENGINE_JWT_SECRET_BYTES]u8 = undefined;
    _ = std.fmt.hexToBytes(&secret, hex) catch return error.InvalidJwtSecret;
    return secret;
}

/// Reads and parses a JWT secret file.
pub fn loadJwtSecretFile(allocator: std.mem.Allocator, path: []const u8) ![ENGINE_JWT_SECRET_BYTES]u8 {
    const bytes = try std.fs.cwd().readFileAlloc(allocator, path, MAX_JWT_SECRET_FILE_BYTES);
    defer {
        std.crypto.secureZero(u8, bytes);
        allocator.free(bytes);
    }
    return parseJwtSecretHex(bytes);
}

pub const ForkConfig = struct {
    url: []const u8,
    block_number: ?u64 = null,
    /// Follow the upstream head and rebase local transactions onto it.
    follow: bool = false,
};

pub const TrustedConfig = struct {
    chain_id: u64,
    coinbase_index: u8,
    initial_balance: u256,
    gas_price: u256,
    base_fee: u256,
    blob_base_fee: u256,
    max_priority_fee_per_gas: u256,
    block_gas_limit: u64,
    mining_config: mining.MiningConfig,
    hardfork_config: hardfork_schedule.ChainConfig,
    fork: ?ForkConfig,
    engine_sync_fallback_url: ?[]const u8,
    genesis_alloc_path: ?[]const u8,
    chain_rlp_path: ?[]const u8,
    execution_apis: bool = false,
    /// Explicit opt-in directory of recorded `.io` JSON-RPC fixtures
    /// (`--execution-fixture-rpc-dir`). Never inferred from other paths.
    execution_fixture_rpc_dir: ?[]const u8 = null,
    /// `--datadir`: crash-safe persistent state + chain directory.
    datadir: ?[]const u8 = null,
    /// `--storage-engine`: explicit override (`flat_lsm` or `legacy_disk`).
    storage_engine: ?cli.StorageEngine = null,
    /// `--sync-mode`: full-node sync strategy (`snap` default for `--network`, `full` otherwise).
    sync_mode: cli.SyncMode = .full,
    /// `--cache-mb`: bounded RAM cache budget in MiB (default 2048).
    cache_mb: u32 = DEFAULT_CACHE_MB,
    /// `--storage-lookahead`: prefetch storage slots predicted from bytecode during flat_lsm block import.
    storage_lookahead: bool = false,
    /// `--era1-dir`: optional directory of pre-Merge era1 files for genesis full sync.
    era1_dir: ?[]const u8 = null,
    /// `--history-retention`: blocks of reverse changesets kept in the
    /// datadir. Null keeps all; zero keeps none.
    history_retention: ?u64 = node_runtime.DEFAULT_HISTORY_RETENTION,
    /// `--persistence`: when finalized `flat_lsm` state reaches disk.
    persistence: cli.PersistenceMode = .sync,
    /// devp2p settings; null when P2P networking is disabled (the default).
    p2p: ?P2pConfig = null,
    /// `--network` preset (mainnet, sepolia, hoodi). Startup materializes its
    /// genesis file and passes the path as `NodeConfig.genesis_alloc_path`.
    network: ?Network = null,
    /// `--chain` preset from Guillotine's 20-chain / 35-network registry.
    chain: ?chains.ChainId = null,
    /// The preset's well-known genesis hash, checked by runtime init.
    expected_genesis_hash: ?[32]u8 = null,

    pub fn toNodeConfig(self: TrustedConfig) node_runtime.NodeConfig {
        return .{
            .chain_id = self.chain_id,
            .coinbase_index = self.coinbase_index,
            .initial_balance = self.initial_balance,
            .gas_price = self.gas_price,
            .base_fee = self.base_fee,
            .blob_base_fee = self.blob_base_fee,
            .max_priority_fee = self.max_priority_fee_per_gas,
            .block_gas_limit = self.block_gas_limit,
            .mining_config = self.mining_config,
            .hardfork_config = self.hardfork_config,
            .fork_url = if (self.fork) |fork| fork.url else null,
            .fork_block_number = if (self.fork) |fork| fork.block_number else null,
            .fork_follow = if (self.fork) |fork| fork.follow else false,
            .engine_sync_fallback_url = self.engine_sync_fallback_url,
            .genesis_alloc_path = self.genesis_alloc_path,
            .expected_genesis_hash = self.expected_genesis_hash,
            .chain_rlp_path = self.chain_rlp_path,
            .datadir = self.datadir,
            .storage_engine = if (@import("zevm_build_options").light_only_wasm) {} else blk: {
                if (self.storage_engine) |engine| {
                    break :blk switch (engine) {
                        .flat_lsm => .flat_lsm,
                        .legacy_disk => .legacy_disk,
                    };
                }
                break :blk if (self.network != null or self.era1_dir != null) .flat_lsm else .legacy_disk;
            },
            .cache_mb = if (@import("zevm_build_options").light_only_wasm) {} else self.cache_mb,
            .storage_lookahead = if (@import("zevm_build_options").light_only_wasm) {} else self.storage_lookahead,
            .era1_dir = if (@import("zevm_build_options").light_only_wasm) {} else self.era1_dir,
            .history_retention = self.history_retention,
            .persistence = if (@import("zevm_build_options").light_only_wasm) {} else switch (self.persistence) {
                .sync => .sync,
                .fixed => .fixed,
                .adaptive => .adaptive,
            },
        };
    }
};

pub const DEFAULT_P2P_PORT: u16 = 30303;
pub const DEFAULT_MAX_PEERS: u32 = 25;
pub const DEFAULT_CACHE_MB: u32 = 2048;
pub const MIN_CACHE_MB: u32 = 16;

pub const P2pConfig = struct {
    port: u16 = DEFAULT_P2P_PORT,
    /// Comma-separated `enode://` URLs, owned.
    bootnodes: ?[]const u8 = null,
    max_peers: u32 = DEFAULT_MAX_PEERS,
    /// Advertise and serve snap/1 (`--snap`, `mode.trusted.p2p.snap`).
    snap: bool = false,
    /// `--fork-policy`, `mode.trusted.p2p.forkPolicy`.
    fork_policy: cli.P2pForkPolicy = .extend_only,
};

pub const CheckpointSource = enum {
    explicit,
    persisted,
    default,
};

pub const LightConfig = struct {
    network: Network,
    consensus_rpc_url: []const u8,
    execution_rpc_url: ?[]const u8,
    checkpoint: [32]u8,
    checkpoint_source: CheckpointSource,
    checkpoint_dir: []const u8,
    max_checkpoint_age_seconds: u64,
    strict_checkpoint_age: bool,

    pub fn toNodeConfig(self: LightConfig) node_runtime.NodeConfig {
        return .{
            .mode = .light,
            .light = .{
                .network = lightNetworkToRuntime(self.network),
                .consensus_rpc_url = self.consensus_rpc_url,
                .proof_rpc_url = self.execution_rpc_url,
                .checkpoint = self.checkpoint,
                .checkpoint_dir = self.checkpoint_dir,
                .checkpoint_source = checkpointSourceToRuntime(self.checkpoint_source),
                .max_checkpoint_age_seconds = self.max_checkpoint_age_seconds,
                .strict_checkpoint_age = self.strict_checkpoint_age,
            },
        };
    }
};

pub const ModeConfig = union(Mode) {
    trusted: TrustedConfig,
    light: LightConfig,
};

pub const MetricsConfig = struct {
    host: []u8,
    port: u16,
};

pub const ShadowDiffConfig = struct {
    rpc_url: ?[]u8 = null,
    engine_url: ?[]u8 = null,
    fail_fast: bool = true,
    dump_path: ?[]u8 = null,
    raw_dump: bool = false,
};

pub const AppConfig = struct {
    rpc: RpcConfig,
    engine_rpc: ?EngineRpcConfig = null,
    metrics: ?MetricsConfig = null,
    shadow_diff: ?ShadowDiffConfig = null,
    mode: ModeConfig,

    pub fn deinit(self: *AppConfig, allocator: std.mem.Allocator) void {
        allocator.free(self.rpc.host);
        if (self.engine_rpc) |engine_rpc| freeEngineRpc(allocator, engine_rpc);
        if (self.metrics) |m| allocator.free(m.host);
        if (self.shadow_diff) |sd| freeShadowDiff(allocator, sd);
        deinitModeConfig(allocator, self.mode);
    }
};

fn lightNetworkToRuntime(network: Network) node_runtime.LightNetwork {
    return switch (network) {
        .mainnet => .mainnet,
        .sepolia => .sepolia,
        .holesky => .holesky,
        .hoodi => .hoodi,
    };
}

fn checkpointSourceToRuntime(source: CheckpointSource) node_runtime.CheckpointSource {
    return switch (source) {
        .explicit => .explicit,
        .persisted => .persisted,
        .default => .default,
    };
}

const FileRpc = struct {
    host: ?[]const u8 = null,
    port: ?u16 = null,
    jwt_secret_file: ?[]const u8 = null,
};

const FileFork = struct {
    url: []const u8,
    block_number: ?u64 = null,
    follow: bool = false,
};

const FileTrusted = struct {
    chain: ?[]const u8 = null,
    chain_id: ?u64 = null,
    coinbase_index: ?u8 = null,
    initial_balance: ?u256 = null,
    gas_price: ?u256 = null,
    base_fee: ?u256 = null,
    blob_base_fee: ?u256 = null,
    max_priority_fee_per_gas: ?u256 = null,
    block_gas_limit: ?u64 = null,
    mining_config: ?mining.MiningConfig = null,
    hardfork_config: ?FileHardforkConfig = null,
    fork: ?FileFork = null,
    engine_sync_fallback_url: ?[]const u8 = null,
    genesis_alloc_path: ?[]const u8 = null,
    chain_rlp_path: ?[]const u8 = null,
    execution_fixture_rpc_dir: ?[]const u8 = null,
    datadir: ?[]const u8 = null,
    storage_engine: ?cli.StorageEngine = null,
    in_memory: ?bool = null,
    sync_mode: ?cli.SyncMode = null,
    persistence: ?cli.PersistenceMode = null,
    cache_mb: ?u32 = null,
    storage_lookahead: ?bool = null,
    era1_dir: ?[]const u8 = null,
    p2p_port: ?u16 = null,
    bootnodes: ?[]const u8 = null,
    max_peers: ?u32 = null,
    network: ?Network = null,
    p2p: FileP2p = .{},
};

/// `mode.trusted.p2p` object.
const FileP2p = struct {
    snap: ?bool = null,
    fork_policy: ?cli.P2pForkPolicy = null,
};

const FileHardforkConfig = struct {
    homestead_block: ?u64 = null,
    dao_block: ?u64 = null,
    tangerine_whistle_block: ?u64 = null,
    spurious_dragon_block: ?u64 = null,
    byzantium_block: ?u64 = null,
    constantinople_block: ?u64 = null,
    petersburg_block: ?u64 = null,
    istanbul_block: ?u64 = null,
    muir_glacier_block: ?u64 = null,
    berlin_block: ?u64 = null,
    london_block: ?u64 = null,
    arrow_glacier_block: ?u64 = null,
    gray_glacier_block: ?u64 = null,
    merge_block: ?u64 = null,
    merge_netsplit_block: ?u64 = null,
    shanghai_timestamp: ?u64 = null,
    cancun_timestamp: ?u64 = null,
    prague_timestamp: ?u64 = null,
    osaka_timestamp: ?u64 = null,
    seconds_per_slot: ?u64 = null,
    /// EIP-7892 BPO entries. Replaces the chain default (mainnet BPO1/BPO2 on
    /// chain 1, empty on dev chains); `[]` disables BPO forks.
    blob_schedule: ?hardfork_schedule.BlobSchedule = null,
};

const FileLight = struct {
    network: ?Network = null,
    consensus_rpc_url: ?[]const u8 = null,
    execution_rpc_url: ?[]const u8 = null,
    checkpoint: ?[32]u8 = null,
    checkpoint_dir: ?[]const u8 = null,
    max_checkpoint_age_seconds: ?u64 = null,
    strict_checkpoint_age: ?bool = null,
};

const FileMode = union(Mode) {
    trusted: FileTrusted,
    light: FileLight,
};

const FileConfig = struct {
    rpc: FileRpc = .{},
    engine_rpc: ?FileRpc = null,
    mode: FileMode,
};

pub fn load(allocator: std.mem.Allocator, args: []const []const u8) LoadError!AppConfig {
    var diagnostics = LoadDiagnostics{};
    return loadWithDiagnostics(allocator, args, &diagnostics);
}

pub fn loadWithDiagnostics(
    allocator: std.mem.Allocator,
    args: []const []const u8,
    diagnostics: *LoadDiagnostics,
) LoadError!AppConfig {
    diagnostics.* = .{};
    const options = cli.parse(args) catch {
        diagnostics.failure_class = .cli;
        return error.InvalidConfig;
    };

    if (options.config_path) |path| {
        diagnostics.config_path = path;
        const bytes = std.fs.cwd().readFileAlloc(allocator, path, 1024 * 1024) catch |err| {
            diagnostics.failure_class = classifyConfigReadError(err);
            return mapIoOrAllocError(err);
        };
        defer allocator.free(bytes);

        var parsed = std.json.parseFromSlice(std.json.Value, allocator, bytes, .{
            .allocate = .alloc_always,
        }) catch |err| {
            diagnostics.failure_class = switch (err) {
                error.OutOfMemory => .out_of_memory,
                else => .malformed_json,
            };
            return mapLoadError(err);
        };
        defer parsed.deinit();

        const file_config = parseFileConfig(parsed.value) catch |err| {
            diagnostics.failure_class = switch (err) {
                error.OutOfMemory => .out_of_memory,
                else => .schema,
            };
            return mapLoadError(err);
        };
        return resolve(allocator, options, file_config) catch |err| {
            diagnostics.failure_class = switch (err) {
                error.OutOfMemory => .out_of_memory,
                else => .validation,
            };
            return mapLoadError(err);
        };
    }

    return resolve(allocator, options, null) catch |err| {
        diagnostics.failure_class = switch (err) {
            error.OutOfMemory => .out_of_memory,
            else => .validation,
        };
        return mapLoadError(err);
    };
}

fn resolve(
    allocator: std.mem.Allocator,
    options: cli.Options,
    file_config: ?FileConfig,
) LoadError!AppConfig {
    const resolved_mode = try resolveMode(options, file_config);

    if (resolved_mode == .trusted and options.hasLightOnly()) {
        return error.InvalidConfig;
    }
    if (resolved_mode == .light and options.hasTrustedOnly()) {
        return error.InvalidConfig;
    }
    if (resolved_mode == .light and (options.hasEngineRpc() or options.debug_shadow_engine != null)) {
        return error.InvalidConfig;
    }

    const rpc = try resolveRpc(allocator, options, file_config);
    errdefer allocator.free(rpc.host);
    if (options.execution_apis and !@import("rpc/server.zig").isLoopbackHost(rpc.host)) return error.InvalidConfig;
    const engine_rpc = try resolveEngineRpc(allocator, options, file_config, resolved_mode, rpc.host);
    errdefer if (engine_rpc) |value| freeEngineRpc(allocator, value);
    const metrics = try resolveMetrics(allocator, options, rpc.host);
    errdefer if (metrics) |m| allocator.free(m.host);
    const shadow_diff = try resolveShadowDiff(allocator, options);
    errdefer if (shadow_diff) |sd| freeShadowDiff(allocator, sd);

    const mode_config: ModeConfig = switch (resolved_mode) {
        .trusted => .{ .trusted = try resolveTrusted(allocator, options, fileTrusted(file_config)) },
        .light => .{ .light = try resolveLight(allocator, options, fileLight(file_config)) },
    };
    errdefer deinitModeConfig(allocator, mode_config);

    return .{
        .rpc = rpc,
        .engine_rpc = engine_rpc,
        .metrics = metrics,
        .shadow_diff = shadow_diff,
        .mode = mode_config,
    };
}

fn resolveMetrics(allocator: std.mem.Allocator, options: cli.Options, _: []const u8) LoadError!?MetricsConfig {
    const port = options.metrics_port orelse {
        if (options.metrics_host != null) return error.InvalidConfig;
        return null;
    };
    const host = options.metrics_host orelse "127.0.0.1";
    if (std.mem.trim(u8, host, " \t\r\n").len == 0) return error.InvalidConfig;
    return .{ .host = try allocator.dupe(u8, host), .port = port };
}

fn resolveShadowDiff(allocator: std.mem.Allocator, options: cli.Options) LoadError!?ShadowDiffConfig {
    if (options.debug_shadow_rpc == null and options.debug_shadow_engine == null) {
        if (options.debug_shadow_no_abort or options.debug_shadow_dump != null or options.debug_shadow_raw_dump) {
            return error.InvalidConfig;
        }
        return null;
    }
    const rpc_url = if (options.debug_shadow_rpc) |u| try allocator.dupe(u8, u) else null;
    errdefer if (rpc_url) |u| allocator.free(u);
    const engine_url = if (options.debug_shadow_engine) |u| try allocator.dupe(u8, u) else null;
    errdefer if (engine_url) |u| allocator.free(u);
    const dump_path = if (options.debug_shadow_dump) |p| try allocator.dupe(u8, p) else null;
    return .{
        .rpc_url = rpc_url,
        .engine_url = engine_url,
        .fail_fast = !options.debug_shadow_no_abort,
        .dump_path = dump_path,
        .raw_dump = options.debug_shadow_raw_dump,
    };
}

fn freeShadowDiff(allocator: std.mem.Allocator, sd: ShadowDiffConfig) void {
    if (sd.rpc_url) |u| allocator.free(u);
    if (sd.engine_url) |u| allocator.free(u);
    if (sd.dump_path) |p| allocator.free(p);
}

fn resolveMode(options: cli.Options, file_config: ?FileConfig) LoadError!Mode {
    if (file_config) |file| {
        const file_mode = std.meta.activeTag(file.mode);
        if (options.mode) |user_mode| {
            if (user_mode != file_mode) {
                return error.InvalidConfig;
            }
        }
        return file_mode;
    }

    return options.mode orelse .trusted;
}

fn resolveRpc(
    allocator: std.mem.Allocator,
    options: cli.Options,
    file_config: ?FileConfig,
) LoadError!RpcConfig {
    const file_rpc = if (file_config) |file| file.rpc else FileRpc{};
    const host = options.host orelse file_rpc.host orelse DEFAULT_HOST;
    if (std.mem.trim(u8, host, " \t\r\n").len == 0) return error.InvalidConfig;
    return .{
        .host = try allocator.dupe(u8, host),
        .port = options.port orelse file_rpc.port orelse DEFAULT_PORT,
    };
}

fn resolveEngineRpc(
    allocator: std.mem.Allocator,
    options: cli.Options,
    file_config: ?FileConfig,
    resolved_mode: Mode,
    fallback_host: []const u8,
) LoadError!?EngineRpcConfig {
    const file_engine_rpc = if (file_config) |file| file.engine_rpc else null;
    const enabled = options.hasEngineRpc() or file_engine_rpc != null;
    if (!enabled) return null;
    if (resolved_mode != .trusted) return error.InvalidConfig;

    const file_rpc = file_engine_rpc orelse FileRpc{};
    const host = options.engine_host orelse file_rpc.host orelse fallback_host;
    if (std.mem.trim(u8, host, " \t\r\n").len == 0) return error.InvalidConfig;
    const jwt_secret_file_value = options.engine_jwt_secret_file orelse file_rpc.jwt_secret_file;
    if (jwt_secret_file_value) |path| {
        if (std.mem.trim(u8, path, " \t\r\n").len == 0) return error.InvalidConfig;
    }

    const owned_host = try allocator.dupe(u8, host);
    errdefer allocator.free(owned_host);
    const owned_jwt_secret_file = if (jwt_secret_file_value) |path| try allocator.dupe(u8, path) else null;
    return .{
        .host = owned_host,
        .port = options.engine_port orelse file_rpc.port orelse DEFAULT_ENGINE_PORT,
        .jwt_secret_file = owned_jwt_secret_file,
    };
}

fn freeEngineRpc(allocator: std.mem.Allocator, engine_rpc: EngineRpcConfig) void {
    allocator.free(engine_rpc.host);
    if (engine_rpc.jwt_secret_file) |path| allocator.free(path);
}

fn resolveTrusted(
    allocator: std.mem.Allocator,
    options: cli.Options,
    file: ?FileTrusted,
) LoadError!TrustedConfig {
    const file_value = file orelse FileTrusted{};
    const coinbase_index = options.coinbase_index orelse file_value.coinbase_index orelse 0;
    if (coinbase_index >= node_runtime.DEFAULT_DEV_ACCOUNTS.len) {
        return error.InvalidConfig;
    }
    const preset = try resolvePreset(options, file_value);

    const fork = try resolveFork(allocator, options, file_value.fork);
    errdefer freeFork(allocator, fork);
    const genesis_path_value = options.genesis_alloc_path orelse file_value.genesis_alloc_path;
    const genesis_alloc_path = try dupeOptional(allocator, genesis_path_value);
    errdefer if (genesis_alloc_path) |path| allocator.free(path);
    const chain_rlp_path = try dupeOptional(allocator, options.chain_rlp_path orelse file_value.chain_rlp_path);
    errdefer if (chain_rlp_path) |path| allocator.free(path);
    const engine_sync_fallback_url = try dupeOptional(allocator, file_value.engine_sync_fallback_url);
    errdefer if (engine_sync_fallback_url) |url| allocator.free(url);
    const execution_fixture_rpc_dir = try dupeOptional(
        allocator,
        options.execution_fixture_rpc_dir orelse file_value.execution_fixture_rpc_dir,
    );
    errdefer if (execution_fixture_rpc_dir) |path| allocator.free(path);
    const datadir = try resolveDatadir(allocator, options, file_value, fork != null, preset);
    errdefer if (datadir) |path| allocator.free(path);
    const era1_dir = try dupeOptional(allocator, options.era1_dir orelse file_value.era1_dir);
    errdefer if (era1_dir) |path| allocator.free(path);
    const cache_mb = options.cache_mb orelse file_value.cache_mb orelse DEFAULT_CACHE_MB;
    if (cache_mb < MIN_CACHE_MB) return error.InvalidConfig;
    const sync_mode = options.sync_mode orelse file_value.sync_mode orelse
        if (preset != null) cli.SyncMode.snap else cli.SyncMode.full;
    const p2p = try resolveP2p(allocator, options, file_value, preset);
    errdefer freeP2p(allocator, p2p);

    const selected_chain: ?chains.ChainId = if (comptime zevm_build_options.light_only_wasm)
        null
    else blk: {
        const raw_chain = options.chain orelse file_value.chain orelse break :blk null;
        const parsed_chain = chains.fromString(raw_chain) orelse return error.InvalidConfig;
        if (preset != null and parsed_chain != .ethereum) return error.InvalidConfig;
        break :blk parsed_chain;
    };
    const chain_meta: ?(if (zevm_build_options.light_only_wasm) void else chains.ChainMetadata) = if (comptime zevm_build_options.light_only_wasm)
        null
    else if (selected_chain) |cid|
        chains.metadata(cid)
    else
        null;

    // Zero values are syntactically valid but semantically broken: chain id 0
    // disables EIP-155 replay protection and a zero gas limit mines nothing.
    const default_chain_id = if (preset) |value|
        value.chain_id
    else if (comptime !zevm_build_options.light_only_wasm)
        (if (chain_meta) |m| m.chain_id else node_runtime.DEFAULT_CHAIN_ID)
    else
        node_runtime.DEFAULT_CHAIN_ID;
    const chain_id = options.chain_id orelse file_value.chain_id orelse default_chain_id;
    if (chain_id == 0) return error.InvalidConfig;
    const default_block_gas_limit = if (comptime !zevm_build_options.light_only_wasm)
        (if (chain_meta) |m| m.block_gas_limit else DEFAULT_BLOCK_GAS_LIMIT)
    else
        DEFAULT_BLOCK_GAS_LIMIT;
    const block_gas_limit = options.block_gas_limit orelse file_value.block_gas_limit orelse default_block_gas_limit;
    if (block_gas_limit == 0) return error.InvalidConfig;
    if (preset) |value| std.debug.assert(chain_id == value.chain_id and genesis_alloc_path == null and fork == null);

    return .{
        .chain_id = chain_id,
        .coinbase_index = coinbase_index,
        .initial_balance = options.initial_balance orelse file_value.initial_balance orelse node_runtime.DEFAULT_BALANCE,
        .gas_price = options.gas_price orelse file_value.gas_price orelse node_runtime.DEFAULT_GAS_PRICE,
        .base_fee = options.base_fee orelse file_value.base_fee orelse node_runtime.DEFAULT_BASE_FEE,
        .blob_base_fee = options.blob_base_fee orelse file_value.blob_base_fee orelse node_runtime.DEFAULT_BLOB_BASE_FEE,
        .max_priority_fee_per_gas = options.max_priority_fee_per_gas orelse file_value.max_priority_fee_per_gas orelse node_runtime.DEFAULT_MAX_PRIORITY_FEE,
        .block_gas_limit = block_gas_limit,
        .mining_config = try resolveMining(options, file_value.mining_config, preset != null),
        .hardfork_config = if (preset) |value|
            value.chain_config
        else if (file_value.hardfork_config == null and !zevm_build_options.light_only_wasm and chain_meta != null and selected_chain.? != .ethereum)
            hardfork_schedule.chainConfigForHardfork(chain_meta.?.hardfork)
        else
            try resolveHardforkConfig(chain_id, file_value.hardfork_config),
        .fork = fork,
        .engine_sync_fallback_url = engine_sync_fallback_url,
        .genesis_alloc_path = genesis_alloc_path,
        .chain_rlp_path = chain_rlp_path,
        .execution_apis = options.execution_apis,
        .execution_fixture_rpc_dir = execution_fixture_rpc_dir,
        .datadir = datadir,
        .storage_engine = options.storage_engine orelse file_value.storage_engine,
        .sync_mode = sync_mode,
        .cache_mb = cache_mb,
        .storage_lookahead = options.storage_lookahead or (file_value.storage_lookahead orelse false),
        .era1_dir = era1_dir,
        .history_retention = resolveHistoryRetention(options),
        .persistence = options.persistence orelse file_value.persistence orelse .sync,
        .p2p = p2p,
        .network = if (preset) |value| value.network else null,
        .chain = selected_chain,
        .expected_genesis_hash = if (preset) |value| value.genesis_hash else null,
    };
}

fn dupeOptional(allocator: std.mem.Allocator, value: ?[]const u8) LoadError!?[]u8 {
    return if (value) |text| try allocator.dupe(u8, text) else null;
}

/// `--network` / `mode.trusted.network` selects a public-network preset. The
/// preset owns the chain id, genesis and fork schedule, so settings that would
/// redefine them are rejected: a different chain id, a genesis file, a fork,
/// and a `hardfork` override. Holesky has no trusted preset.
fn resolvePreset(options: cli.Options, file_value: FileTrusted) LoadError!?*const network_presets.Preset {
    const network = options.network orelse file_value.network orelse return null;
    const preset = network_presets.get(network) orelse return error.InvalidConfig;
    if (options.chain_id orelse file_value.chain_id) |chain_id| {
        if (chain_id != preset.chain_id) return error.InvalidConfig;
    }
    if (options.genesis_alloc_path != null or file_value.genesis_alloc_path != null) return error.InvalidConfig;
    if (options.hasForkUnit() or file_value.fork != null) return error.InvalidConfig;
    if (file_value.hardfork_config != null) return error.InvalidConfig;
    hardfork_schedule.validateForkOrder(preset.chain_config) catch return error.InvalidConfig;
    return preset;
}

/// `--history-retention all` arrives as `maxInt(u64)` and means "never prune".
fn resolveHistoryRetention(options: cli.Options) ?u64 {
    const value = options.history_retention orelse return node_runtime.DEFAULT_HISTORY_RETENTION;
    return if (value == std.math.maxInt(u64)) null else value;
}
/// `--datadir` persists a local chain, so it cannot be combined with forking or
/// `--in-memory`. When `--network` is selected without `--datadir` or
/// `--in-memory`, defaults to a standard file-based datadir (`~/.zevm/<network>`).
fn resolveDatadir(
    allocator: std.mem.Allocator,
    options: cli.Options,
    file_value: FileTrusted,
    forked: bool,
    preset: ?*const network_presets.Preset,
) LoadError!?[]u8 {
    const in_memory = options.in_memory or (file_value.in_memory orelse false);
    if (options.datadir orelse file_value.datadir) |path| {
        if (forked or in_memory) return error.InvalidConfig;
        return try allocator.dupe(u8, path);
    }
    if (in_memory or forked) return null;
    const net = preset orelse return null;
    return try defaultNetworkDatadir(allocator, net.network);
}

fn envVarOrNull(allocator: std.mem.Allocator, name: []const u8) LoadError!?[]u8 {
    return std.process.getEnvVarOwned(allocator, name) catch |err| switch (err) {
        error.EnvironmentVariableNotFound, error.InvalidWtf8 => null,
        error.OutOfMemory => error.OutOfMemory,
    };
}

fn defaultNetworkDatadir(allocator: std.mem.Allocator, network: Network) LoadError![]u8 {
    const net_name = cli.networkName(network);
    if (try envVarOrNull(allocator, "XDG_DATA_HOME")) |xdg| {
        defer allocator.free(xdg);
        if (xdg.len > 0) return try std.fs.path.join(allocator, &.{ xdg, "zevm", net_name });
    }
    if (try envVarOrNull(allocator, "HOME")) |home| {
        defer allocator.free(home);
        if (home.len > 0) return try std.fs.path.join(allocator, &.{ home, ".zevm", net_name });
    }
    return try std.fs.path.join(allocator, &.{ ".zevm", net_name });
}

/// P2P turns on when any of `--p2p-port`, `--bootnodes`, `--max-peers`,
/// `--snap`, `--fork-policy` (or the file equivalents) is set; otherwise the
/// node opens no P2P sockets. A network preset never enables P2P: it only
/// supplies bootnodes when none are given.
fn resolveP2p(
    allocator: std.mem.Allocator,
    options: cli.Options,
    file_value: FileTrusted,
    preset: ?*const network_presets.Preset,
) LoadError!?P2pConfig {
    const port = options.p2p_port orelse file_value.p2p_port;
    const bootnodes = options.bootnodes orelse file_value.bootnodes;
    const max_peers = options.max_peers orelse file_value.max_peers;
    const snap: ?bool = if (options.snap) true else file_value.p2p.snap;
    const fork_policy = options.fork_policy orelse file_value.p2p.fork_policy;
    if (port == null and bootnodes == null and max_peers == null and snap == null and fork_policy == null) return null;
    if (max_peers) |count| if (count == 0) return error.InvalidConfig;
    return .{
        .port = port orelse DEFAULT_P2P_PORT,
        .bootnodes = if (bootnodes) |text|
            try allocator.dupe(u8, text)
        else if (preset) |value|
            try network_presets.bootnodeList(allocator, value)
        else
            null,
        .max_peers = max_peers orelse DEFAULT_MAX_PEERS,
        .snap = snap orelse false,
        .fork_policy = fork_policy orelse .extend_only,
    };
}

fn freeP2p(allocator: std.mem.Allocator, p2p: ?P2pConfig) void {
    const value = p2p orelse return;
    if (value.bootnodes) |text| allocator.free(text);
}

fn resolveHardforkConfig(chain_id: u64, file_config: ?FileHardforkConfig) LoadError!hardfork_schedule.ChainConfig {
    var config = node_runtime.defaultHardforkConfigForChainId(chain_id);
    const overrides = file_config orelse FileHardforkConfig{};
    if (overrides.homestead_block) |value| config.homestead_block = value;
    if (overrides.dao_block) |value| config.dao_block = value;
    if (overrides.tangerine_whistle_block) |value| config.tangerine_whistle_block = value;
    if (overrides.spurious_dragon_block) |value| config.spurious_dragon_block = value;
    if (overrides.byzantium_block) |value| config.byzantium_block = value;
    if (overrides.constantinople_block) |value| config.constantinople_block = value;
    if (overrides.petersburg_block) |value| config.petersburg_block = value;
    if (overrides.istanbul_block) |value| config.istanbul_block = value;
    if (overrides.muir_glacier_block) |value| config.muir_glacier_block = value;
    if (overrides.berlin_block) |value| config.berlin_block = value;
    if (overrides.london_block) |value| config.london_block = value;
    if (overrides.arrow_glacier_block) |value| config.arrow_glacier_block = value;
    if (overrides.gray_glacier_block) |value| config.gray_glacier_block = value;
    if (overrides.merge_block) |value| config.merge_block = value;
    if (overrides.merge_netsplit_block) |value| config.merge_netsplit_block = value;
    if (overrides.shanghai_timestamp) |value| config.shanghai_timestamp = value;
    if (overrides.cancun_timestamp) |value| config.cancun_timestamp = value;
    if (overrides.prague_timestamp) |value| config.prague_timestamp = value;
    if (overrides.osaka_timestamp) |value| config.osaka_timestamp = value;
    if (overrides.seconds_per_slot) |value| config.seconds_per_slot = value;
    if (overrides.blob_schedule) |value| config.blob_schedule = value;
    hardfork_schedule.validateForkOrder(config) catch return error.InvalidConfig;
    return config;
}

/// A node on a public-network preset never mines unless asked to: its default
/// is `manual`, where a dev chain defaults to `auto`.
fn resolveMining(
    options: cli.Options,
    file_mining: ?mining.MiningConfig,
    has_preset: bool,
) LoadError!mining.MiningConfig {
    if (options.hasMiningUnit()) {
        const mining_type = options.mining orelse .auto;
        return makeMiningConfig(mining_type, options.block_time);
    }

    return file_mining orelse if (has_preset) .manual else mining.MiningConfig.default();
}

fn makeMiningConfig(mining_type: cli.MiningType, block_time: ?u64) LoadError!mining.MiningConfig {
    return switch (mining_type) {
        .auto => if (block_time == null) .auto else error.InvalidConfig,
        .manual => if (block_time == null) .manual else error.InvalidConfig,
        .interval => blk: {
            const interval_seconds = block_time orelse return error.InvalidConfig;
            // A zero interval would spin the mining thread.
            if (interval_seconds == 0) return error.InvalidConfig;
            break :blk .{ .interval = .{ .block_time = interval_seconds } };
        },
    };
}

fn resolveFork(
    allocator: std.mem.Allocator,
    options: cli.Options,
    file_fork: ?FileFork,
) LoadError!?ForkConfig {
    if (options.hasForkUnit()) {
        // `--fork-url`, `--fork-block-number`, and `--fork-follow` resolve as one
        // unit: any CLI fork flag replaces the config file fork entirely, so the
        // CLI must name the URL itself.
        const fork_url = options.fork_url orelse return error.InvalidConfig;
        return .{
            .url = try allocator.dupe(u8, fork_url),
            .block_number = options.fork_block_number,
            .follow = options.fork_follow,
        };
    }

    if (file_fork) |fork| {
        return .{
            .url = try allocator.dupe(u8, fork.url),
            .block_number = fork.block_number,
            .follow = fork.follow,
        };
    }

    return null;
}

fn resolveLight(
    allocator: std.mem.Allocator,
    options: cli.Options,
    file: ?FileLight,
) LoadError!LightConfig {
    const file_value = file orelse FileLight{};
    const network = options.network orelse file_value.network orelse .mainnet;

    const consensus_rpc_url = options.consensus_rpc_url orelse file_value.consensus_rpc_url orelse return error.InvalidConfig;
    const owned_consensus_rpc_url = try allocator.dupe(u8, consensus_rpc_url);
    errdefer allocator.free(owned_consensus_rpc_url);

    const execution_rpc_url = options.execution_rpc_url orelse file_value.execution_rpc_url;
    const owned_execution_rpc_url = if (execution_rpc_url) |url| try allocator.dupe(u8, url) else null;
    errdefer if (owned_execution_rpc_url) |url| allocator.free(url);

    const checkpoint_dir_template = options.checkpoint_dir orelse file_value.checkpoint_dir orelse DEFAULT_CHECKPOINT_DIR_TEMPLATE;
    const checkpoint_dir = try resolveCheckpointDir(allocator, checkpoint_dir_template, network);
    errdefer allocator.free(checkpoint_dir);

    const selected_checkpoint = try selectCheckpoint(
        allocator,
        network,
        options.checkpoint,
        file_value.checkpoint,
        checkpoint_dir,
    );

    return .{
        .network = network,
        .consensus_rpc_url = owned_consensus_rpc_url,
        .execution_rpc_url = owned_execution_rpc_url,
        .checkpoint = selected_checkpoint.hash,
        .checkpoint_source = selected_checkpoint.source,
        .checkpoint_dir = checkpoint_dir,
        .max_checkpoint_age_seconds = options.max_checkpoint_age_seconds orelse file_value.max_checkpoint_age_seconds orelse DEFAULT_MAX_CHECKPOINT_AGE_SECONDS,
        .strict_checkpoint_age = if (options.strict_checkpoint_age_present) true else file_value.strict_checkpoint_age orelse false,
    };
}

const SelectedCheckpoint = struct {
    hash: [32]u8,
    source: CheckpointSource,
};

fn selectCheckpoint(
    allocator: std.mem.Allocator,
    network: Network,
    cli_checkpoint: ?[32]u8,
    config_checkpoint: ?[32]u8,
    checkpoint_dir: []const u8,
) LoadError!SelectedCheckpoint {
    if (cli_checkpoint) |hash| {
        return .{ .hash = hash, .source = .explicit };
    }
    if (config_checkpoint) |hash| {
        return .{ .hash = hash, .source = .explicit };
    }

    if (try readPersistedCheckpoint(allocator, checkpoint_dir)) |hash| {
        return .{ .hash = hash, .source = .persisted };
    }

    return .{ .hash = defaultCheckpoint(network), .source = .default };
}

fn readPersistedCheckpoint(
    allocator: std.mem.Allocator,
    checkpoint_dir: []const u8,
) LoadError!?[32]u8 {
    var dir = std.fs.openDirAbsolute(checkpoint_dir, .{}) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return null,
        else => return error.InvalidConfig,
    };
    defer dir.close();

    const bytes = dir.readFileAlloc(allocator, "checkpoint", 1024) catch |err| switch (err) {
        error.FileNotFound => return null,
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidConfig,
    };
    defer allocator.free(bytes);

    const trimmed = std.mem.trim(u8, bytes, " \t\r\n");
    return cli.parseUnprefixedHash32(trimmed) catch error.InvalidConfig;
}

fn defaultCheckpoint(network: Network) [32]u8 {
    return switch (network) {
        .mainnet => consensus_sync.NetworkConfig.mainnet("").default_checkpoint,
        .sepolia => consensus_sync.NetworkConfig.sepolia("").default_checkpoint,
        .holesky => consensus_sync.NetworkConfig.holesky("").default_checkpoint,
        .hoodi => consensus_sync.NetworkConfig.hoodi("").default_checkpoint,
    };
}

fn resolveCheckpointDir(
    allocator: std.mem.Allocator,
    template: []const u8,
    network: Network,
) LoadError![]u8 {
    const expanded = try expandNetworkTemplate(allocator, template, cli.networkName(network));
    defer allocator.free(expanded);

    if (std.fs.path.isAbsolute(expanded)) {
        return allocator.dupe(u8, expanded);
    }

    const cwd = std.process.getCwdAlloc(allocator) catch |err| return mapIoOrAllocError(err);
    defer allocator.free(cwd);

    return std.fs.path.resolve(allocator, &.{ cwd, expanded });
}

fn expandNetworkTemplate(
    allocator: std.mem.Allocator,
    template: []const u8,
    network_name: []const u8,
) LoadError![]u8 {
    var output = std.ArrayList(u8).empty;
    errdefer output.deinit(allocator);

    var remainder = template;
    while (std.mem.indexOf(u8, remainder, "<network>")) |index| {
        try output.appendSlice(allocator, remainder[0..index]);
        try output.appendSlice(allocator, network_name);
        remainder = remainder[index + "<network>".len ..];
    }
    try output.appendSlice(allocator, remainder);

    return output.toOwnedSlice(allocator);
}

fn parseFileConfig(value: std.json.Value) LoadError!FileConfig {
    const object = switch (value) {
        .object => |object| object,
        else => return error.InvalidConfig,
    };

    var rpc = FileRpc{};
    var engine_rpc: ?FileRpc = null;
    var mode: ?FileMode = null;

    var iterator = object.iterator();
    while (iterator.next()) |entry| {
        const key = entry.key_ptr.*;
        if (std.mem.eql(u8, key, "rpc")) {
            rpc = try parseRpc(entry.value_ptr.*);
        } else if (std.mem.eql(u8, key, "engineRpc")) {
            engine_rpc = try parseRpcWithOptions(entry.value_ptr.*, true);
        } else if (std.mem.eql(u8, key, "mode")) {
            mode = try parseModeObject(entry.value_ptr.*);
        } else {
            return error.InvalidConfig;
        }
    }

    return .{
        .rpc = rpc,
        .engine_rpc = engine_rpc,
        .mode = mode orelse return error.InvalidConfig,
    };
}

fn parseRpc(value: std.json.Value) LoadError!FileRpc {
    return parseRpcWithOptions(value, false);
}

fn parseRpcWithOptions(value: std.json.Value, allow_jwt_secret_file: bool) LoadError!FileRpc {
    const object = switch (value) {
        .object => |object| object,
        else => return error.InvalidConfig,
    };

    var rpc = FileRpc{};
    var iterator = object.iterator();
    while (iterator.next()) |entry| {
        const key = entry.key_ptr.*;
        if (std.mem.eql(u8, key, "host")) {
            rpc.host = try parseString(entry.value_ptr.*);
        } else if (std.mem.eql(u8, key, "port")) {
            rpc.port = try parseU16(entry.value_ptr.*);
        } else if (allow_jwt_secret_file and std.mem.eql(u8, key, "jwtSecretFile")) {
            rpc.jwt_secret_file = try parseOptionalString(entry.value_ptr.*);
        } else {
            return error.InvalidConfig;
        }
    }
    return rpc;
}

fn parseModeObject(value: std.json.Value) LoadError!FileMode {
    const object = switch (value) {
        .object => |object| object,
        else => return error.InvalidConfig,
    };

    var trusted: ?FileTrusted = null;
    var light: ?FileLight = null;
    var branch_count: u8 = 0;

    var iterator = object.iterator();
    while (iterator.next()) |entry| {
        const key = entry.key_ptr.*;
        if (std.mem.eql(u8, key, "trusted")) {
            trusted = try parseTrusted(entry.value_ptr.*);
            branch_count += 1;
        } else if (std.mem.eql(u8, key, "light")) {
            light = try parseLight(entry.value_ptr.*);
            branch_count += 1;
        } else {
            return error.InvalidConfig;
        }
    }

    if (branch_count != 1) {
        return error.InvalidConfig;
    }
    if (trusted) |trusted_value| {
        return .{ .trusted = trusted_value };
    }
    return .{ .light = light.? };
}

fn parseTrusted(value: std.json.Value) LoadError!FileTrusted {
    const object = switch (value) {
        .object => |object| object,
        else => return error.InvalidConfig,
    };

    var trusted = FileTrusted{};
    var iterator = object.iterator();
    while (iterator.next()) |entry| {
        const key = entry.key_ptr.*;
        if (std.mem.eql(u8, key, "chain")) {
            trusted.chain = try parseOptionalString(entry.value_ptr.*);
        } else if (std.mem.eql(u8, key, "chainId")) {
            trusted.chain_id = try parseU64(entry.value_ptr.*);
        } else if (std.mem.eql(u8, key, "coinbaseIndex")) {
            trusted.coinbase_index = try parseU8(entry.value_ptr.*);
        } else if (std.mem.eql(u8, key, "initialBalance")) {
            trusted.initial_balance = try parseDecimalU256String(entry.value_ptr.*);
        } else if (std.mem.eql(u8, key, "gasPrice")) {
            trusted.gas_price = try parseDecimalU256String(entry.value_ptr.*);
        } else if (std.mem.eql(u8, key, "baseFee")) {
            trusted.base_fee = try parseDecimalU256String(entry.value_ptr.*);
        } else if (std.mem.eql(u8, key, "blobBaseFee")) {
            trusted.blob_base_fee = try parseDecimalU256String(entry.value_ptr.*);
        } else if (std.mem.eql(u8, key, "maxPriorityFeePerGas")) {
            trusted.max_priority_fee_per_gas = try parseDecimalU256String(entry.value_ptr.*);
        } else if (std.mem.eql(u8, key, "blockGasLimit")) {
            trusted.block_gas_limit = try parseU64(entry.value_ptr.*);
        } else if (std.mem.eql(u8, key, "mining")) {
            trusted.mining_config = try parseMining(entry.value_ptr.*);
        } else if (std.mem.eql(u8, key, "hardfork")) {
            trusted.hardfork_config = try parseHardforkConfig(entry.value_ptr.*);
        } else if (std.mem.eql(u8, key, "fork")) {
            trusted.fork = try parseFork(entry.value_ptr.*);
        } else if (std.mem.eql(u8, key, "engineSyncFallbackRpc")) {
            trusted.engine_sync_fallback_url = try parseOptionalString(entry.value_ptr.*);
        } else if (std.mem.eql(u8, key, "genesis")) {
            trusted.genesis_alloc_path = try parseOptionalString(entry.value_ptr.*);
        } else if (std.mem.eql(u8, key, "chainRlp")) {
            trusted.chain_rlp_path = try parseOptionalString(entry.value_ptr.*);
        } else if (std.mem.eql(u8, key, "executionFixtureRpcDir")) {
            trusted.execution_fixture_rpc_dir = try parseOptionalString(entry.value_ptr.*);
        } else if (std.mem.eql(u8, key, "datadir")) {
            trusted.datadir = try parseOptionalString(entry.value_ptr.*);
        } else if (std.mem.eql(u8, key, "storageEngine")) {
            const text = try parseString(entry.value_ptr.*);
            trusted.storage_engine = cli.storageEngineFromString(text) orelse return error.InvalidConfig;
        } else if (std.mem.eql(u8, key, "persistence")) {
            const text = try parseString(entry.value_ptr.*);
            trusted.persistence = cli.persistenceModeFromString(text) orelse return error.InvalidConfig;
        } else if (std.mem.eql(u8, key, "inMemory")) {
            trusted.in_memory = try parseBool(entry.value_ptr.*);
        } else if (std.mem.eql(u8, key, "syncMode")) {
            const text = try parseString(entry.value_ptr.*);
            trusted.sync_mode = cli.syncModeFromString(text) orelse return error.InvalidConfig;
        } else if (std.mem.eql(u8, key, "cacheMb")) {
            trusted.cache_mb = std.math.cast(u32, try parseU64(entry.value_ptr.*)) orelse return error.InvalidConfig;
        } else if (std.mem.eql(u8, key, "storageLookahead")) {
            trusted.storage_lookahead = try parseBool(entry.value_ptr.*);
        } else if (std.mem.eql(u8, key, "era1Dir")) {
            trusted.era1_dir = try parseOptionalString(entry.value_ptr.*);
        } else if (std.mem.eql(u8, key, "bootnodes")) {
            trusted.bootnodes = try parseOptionalString(entry.value_ptr.*);
        } else if (std.mem.eql(u8, key, "p2pPort")) {
            trusted.p2p_port = std.math.cast(u16, try parseU64(entry.value_ptr.*)) orelse return error.InvalidConfig;
        } else if (std.mem.eql(u8, key, "maxPeers")) {
            trusted.max_peers = std.math.cast(u32, try parseU64(entry.value_ptr.*)) orelse return error.InvalidConfig;
        } else if (std.mem.eql(u8, key, "network")) {
            const name = try parseString(entry.value_ptr.*);
            trusted.network = cli.networkFromString(name) orelse return error.InvalidConfig;
        } else if (std.mem.eql(u8, key, "p2p")) {
            trusted.p2p = try parseP2p(entry.value_ptr.*);
        } else {
            return error.InvalidConfig;
        }
    }
    return trusted;
}

fn parseP2p(value: std.json.Value) LoadError!FileP2p {
    const object = switch (value) {
        .object => |object| object,
        else => return error.InvalidConfig,
    };
    var p2p = FileP2p{};
    var iterator = object.iterator();
    while (iterator.next()) |entry| {
        const key = entry.key_ptr.*;
        if (std.mem.eql(u8, key, "snap")) {
            p2p.snap = try parseBool(entry.value_ptr.*);
        } else if (std.mem.eql(u8, key, "forkPolicy")) {
            const text = try parseString(entry.value_ptr.*);
            p2p.fork_policy = cli.forkPolicyFromString(text) orelse return error.InvalidConfig;
        } else {
            return error.InvalidConfig;
        }
    }
    return p2p;
}

fn parseHardforkConfig(value: std.json.Value) LoadError!FileHardforkConfig {
    const object = switch (value) {
        .object => |object| object,
        else => return error.InvalidConfig,
    };

    var config = FileHardforkConfig{};
    var iterator = object.iterator();
    while (iterator.next()) |entry| {
        const key = entry.key_ptr.*;
        if (std.mem.eql(u8, key, "homesteadBlock")) {
            config.homestead_block = try parseU64(entry.value_ptr.*);
        } else if (std.mem.eql(u8, key, "daoBlock")) {
            config.dao_block = try parseU64(entry.value_ptr.*);
        } else if (std.mem.eql(u8, key, "tangerineWhistleBlock")) {
            config.tangerine_whistle_block = try parseU64(entry.value_ptr.*);
        } else if (std.mem.eql(u8, key, "spuriousDragonBlock")) {
            config.spurious_dragon_block = try parseU64(entry.value_ptr.*);
        } else if (std.mem.eql(u8, key, "byzantiumBlock")) {
            config.byzantium_block = try parseU64(entry.value_ptr.*);
        } else if (std.mem.eql(u8, key, "constantinopleBlock")) {
            config.constantinople_block = try parseU64(entry.value_ptr.*);
        } else if (std.mem.eql(u8, key, "petersburgBlock")) {
            config.petersburg_block = try parseU64(entry.value_ptr.*);
        } else if (std.mem.eql(u8, key, "istanbulBlock")) {
            config.istanbul_block = try parseU64(entry.value_ptr.*);
        } else if (std.mem.eql(u8, key, "muirGlacierBlock")) {
            config.muir_glacier_block = try parseU64(entry.value_ptr.*);
        } else if (std.mem.eql(u8, key, "berlinBlock")) {
            config.berlin_block = try parseU64(entry.value_ptr.*);
        } else if (std.mem.eql(u8, key, "londonBlock")) {
            config.london_block = try parseU64(entry.value_ptr.*);
        } else if (std.mem.eql(u8, key, "arrowGlacierBlock")) {
            config.arrow_glacier_block = try parseU64(entry.value_ptr.*);
        } else if (std.mem.eql(u8, key, "grayGlacierBlock")) {
            config.gray_glacier_block = try parseU64(entry.value_ptr.*);
        } else if (std.mem.eql(u8, key, "mergeBlock")) {
            config.merge_block = try parseU64(entry.value_ptr.*);
        } else if (std.mem.eql(u8, key, "mergeNetsplitBlock")) {
            config.merge_netsplit_block = try parseU64(entry.value_ptr.*);
        } else if (std.mem.eql(u8, key, "shanghaiTimestamp")) {
            config.shanghai_timestamp = try parseU64(entry.value_ptr.*);
        } else if (std.mem.eql(u8, key, "cancunTimestamp")) {
            config.cancun_timestamp = try parseU64(entry.value_ptr.*);
        } else if (std.mem.eql(u8, key, "pragueTimestamp")) {
            config.prague_timestamp = try parseU64(entry.value_ptr.*);
        } else if (std.mem.eql(u8, key, "osakaTimestamp")) {
            config.osaka_timestamp = try parseU64(entry.value_ptr.*);
        } else if (std.mem.eql(u8, key, "secondsPerSlot")) {
            config.seconds_per_slot = try parseU64(entry.value_ptr.*);
        } else if (std.mem.eql(u8, key, "blobSchedule")) {
            config.blob_schedule = try parseBlobSchedule(entry.value_ptr.*);
        } else {
            return error.InvalidConfig;
        }
    }
    return config;
}

/// Parses `[{ "timestamp", "target", "max", "baseFeeUpdateFraction" }, ...]`.
/// Entries must have strictly increasing timestamps and valid parameters.
fn parseBlobSchedule(value: std.json.Value) LoadError!hardfork_schedule.BlobSchedule {
    const items = switch (value) {
        .array => |array| array.items,
        else => return error.InvalidConfig,
    };
    if (items.len > hardfork_schedule.MAX_BLOB_SCHEDULE_ENTRIES) return error.InvalidConfig;

    var entries: [hardfork_schedule.MAX_BLOB_SCHEDULE_ENTRIES]hardfork_schedule.BlobScheduleEntry = undefined;
    for (items, 0..) |item, index| {
        entries[index] = try parseBlobScheduleEntry(item);
    }
    return hardfork_schedule.BlobSchedule.init(entries[0..items.len]) catch error.InvalidConfig;
}

fn parseBlobScheduleEntry(value: std.json.Value) LoadError!hardfork_schedule.BlobScheduleEntry {
    const object = switch (value) {
        .object => |object| object,
        else => return error.InvalidConfig,
    };
    var timestamp: ?u64 = null;
    var target: ?u64 = null;
    var max: ?u64 = null;
    var fraction: ?u64 = null;
    var iterator = object.iterator();
    while (iterator.next()) |entry| {
        const key = entry.key_ptr.*;
        if (std.mem.eql(u8, key, "timestamp")) {
            timestamp = try parseU64(entry.value_ptr.*);
        } else if (std.mem.eql(u8, key, "target")) {
            target = try parseU64(entry.value_ptr.*);
        } else if (std.mem.eql(u8, key, "max")) {
            max = try parseU64(entry.value_ptr.*);
        } else if (std.mem.eql(u8, key, "baseFeeUpdateFraction")) {
            fraction = try parseU64(entry.value_ptr.*);
        } else {
            return error.InvalidConfig;
        }
    }
    return .{
        .timestamp = timestamp orelse return error.InvalidConfig,
        .target = target orelse return error.InvalidConfig,
        .max = max orelse return error.InvalidConfig,
        .base_fee_update_fraction = fraction orelse return error.InvalidConfig,
    };
}

fn parseMining(value: std.json.Value) LoadError!mining.MiningConfig {
    const object = switch (value) {
        .object => |object| object,
        else => return error.InvalidConfig,
    };

    var mining_type: ?cli.MiningType = null;
    var block_time: ?u64 = null;

    var iterator = object.iterator();
    while (iterator.next()) |entry| {
        const key = entry.key_ptr.*;
        if (std.mem.eql(u8, key, "type")) {
            mining_type = cli.miningTypeFromString(try parseString(entry.value_ptr.*)) orelse return error.InvalidConfig;
        } else if (std.mem.eql(u8, key, "blockTime")) {
            block_time = try parseU64(entry.value_ptr.*);
        } else {
            return error.InvalidConfig;
        }
    }

    return makeMiningConfig(mining_type orelse return error.InvalidConfig, block_time);
}

fn parseFork(value: std.json.Value) LoadError!?FileFork {
    if (value == .null) {
        return null;
    }

    const object = switch (value) {
        .object => |object| object,
        else => return error.InvalidConfig,
    };

    var url: ?[]const u8 = null;
    var block_number: ?u64 = null;
    var follow = false;

    var iterator = object.iterator();
    while (iterator.next()) |entry| {
        const key = entry.key_ptr.*;
        if (std.mem.eql(u8, key, "url")) {
            url = try parseString(entry.value_ptr.*);
        } else if (std.mem.eql(u8, key, "blockNumber")) {
            block_number = try parseU64(entry.value_ptr.*);
        } else if (std.mem.eql(u8, key, "follow")) {
            follow = try parseBool(entry.value_ptr.*);
        } else {
            return error.InvalidConfig;
        }
    }

    return .{
        .url = url orelse return error.InvalidConfig,
        .block_number = block_number,
        .follow = follow,
    };
}

fn parseLight(value: std.json.Value) LoadError!FileLight {
    const object = switch (value) {
        .object => |object| object,
        else => return error.InvalidConfig,
    };

    var light = FileLight{};
    var iterator = object.iterator();
    while (iterator.next()) |entry| {
        const key = entry.key_ptr.*;
        if (std.mem.eql(u8, key, "network")) {
            light.network = cli.networkFromString(try parseString(entry.value_ptr.*)) orelse return error.InvalidConfig;
        } else if (std.mem.eql(u8, key, "consensusRpcUrl")) {
            light.consensus_rpc_url = try parseString(entry.value_ptr.*);
        } else if (std.mem.eql(u8, key, "executionRpcUrl")) {
            light.execution_rpc_url = try parseString(entry.value_ptr.*);
        } else if (std.mem.eql(u8, key, "checkpoint")) {
            light.checkpoint = try parseOptionalPrefixedHash32(entry.value_ptr.*);
        } else if (std.mem.eql(u8, key, "checkpointDir")) {
            light.checkpoint_dir = try parseString(entry.value_ptr.*);
        } else if (std.mem.eql(u8, key, "maxCheckpointAgeSeconds")) {
            light.max_checkpoint_age_seconds = try parseU64(entry.value_ptr.*);
        } else if (std.mem.eql(u8, key, "strictCheckpointAge")) {
            light.strict_checkpoint_age = try parseBool(entry.value_ptr.*);
        } else {
            return error.InvalidConfig;
        }
    }
    return light;
}

fn parseOptionalPrefixedHash32(value: std.json.Value) LoadError!?[32]u8 {
    if (value == .null) {
        return null;
    }
    return cli.parsePrefixedHash32(try parseString(value)) catch error.InvalidConfig;
}

fn parseString(value: std.json.Value) LoadError![]const u8 {
    return switch (value) {
        .string => |string| string,
        else => error.InvalidConfig,
    };
}

fn parseOptionalString(value: std.json.Value) LoadError!?[]const u8 {
    return switch (value) {
        .null => null,
        .string => |string| string,
        else => error.InvalidConfig,
    };
}

fn parseBool(value: std.json.Value) LoadError!bool {
    return switch (value) {
        .bool => |boolean| boolean,
        else => error.InvalidConfig,
    };
}

fn parseU64(value: std.json.Value) LoadError!u64 {
    return switch (value) {
        .integer => |integer| std.math.cast(u64, integer) orelse error.InvalidConfig,
        .number_string => |number| std.fmt.parseInt(u64, number, 10) catch error.InvalidConfig,
        else => error.InvalidConfig,
    };
}

fn parseU16(value: std.json.Value) LoadError!u16 {
    const integer = try parseU64(value);
    if (integer > std.math.maxInt(u16)) {
        return error.InvalidConfig;
    }
    return @intCast(integer);
}

fn parseU8(value: std.json.Value) LoadError!u8 {
    const integer = try parseU64(value);
    if (integer > std.math.maxInt(u8)) {
        return error.InvalidConfig;
    }
    return @intCast(integer);
}

fn parseDecimalU256String(value: std.json.Value) LoadError!u256 {
    return std.fmt.parseInt(u256, try parseString(value), 10) catch error.InvalidConfig;
}

fn fileTrusted(file_config: ?FileConfig) ?FileTrusted {
    if (file_config) |file| {
        return switch (file.mode) {
            .trusted => |trusted| trusted,
            .light => null,
        };
    }
    return null;
}

fn fileLight(file_config: ?FileConfig) ?FileLight {
    if (file_config) |file| {
        return switch (file.mode) {
            .trusted => null,
            .light => |light| light,
        };
    }
    return null;
}

fn deinitModeConfig(allocator: std.mem.Allocator, mode_config: ModeConfig) void {
    switch (mode_config) {
        .trusted => |trusted| {
            freeFork(allocator, trusted.fork);
            if (trusted.engine_sync_fallback_url) |url| allocator.free(url);
            if (trusted.genesis_alloc_path) |path| allocator.free(path);
            if (trusted.chain_rlp_path) |path| allocator.free(path);
            if (trusted.execution_fixture_rpc_dir) |path| allocator.free(path);
            if (trusted.datadir) |path| allocator.free(path);
            if (trusted.era1_dir) |path| allocator.free(path);
            freeP2p(allocator, trusted.p2p);
        },
        .light => |light| {
            allocator.free(light.consensus_rpc_url);
            if (light.execution_rpc_url) |url| allocator.free(url);
            allocator.free(light.checkpoint_dir);
        },
    }
}

fn freeFork(allocator: std.mem.Allocator, fork: ?ForkConfig) void {
    if (fork) |value| {
        allocator.free(value.url);
    }
}

fn mapLoadError(err: anyerror) LoadError {
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.InvalidConfig,
    };
}

fn classifyConfigReadError(err: anyerror) LoadFailureClass {
    return switch (err) {
        error.OutOfMemory => .out_of_memory,
        error.FileNotFound => .missing_file,
        else => .unreadable_file,
    };
}

fn mapIoOrAllocError(err: anyerror) LoadError {
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.InvalidConfig,
    };
}
