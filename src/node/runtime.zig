const exex = @import("../exex.zig");
const evm_backend = @import("../evm_backend.zig");
const execution_fixture_rpc = @import("../execution_fixture_rpc.zig");
const platform_mod = @import("../platform/root.zig");
const rebase_fork = @import("../rebase_fork.zig");
const std = @import("std");
const portable_atomic = @import("../portable_atomic.zig");
const subscriptions = @import("../rpc/subscriptions.zig");
const state_manager = @import("state-manager");
const primitives = @import("primitives");
const blockchain_mod = @import("blockchain");
const mining = @import("../mining.zig");
const mining_coordinator = @import("../mining_coordinator.zig");
const block_builder = @import("../block_builder.zig");
const account_trie_cache = @import("../account_trie_cache.zig");
const state_diff = @import("../state_diff.zig");
const engine_pending = @import("engine_pending.zig");
const sender_recovery = @import("sender_recovery.zig");
const tx_processor = @import("../tx_processor.zig");
const txpool = @import("../txpool.zig");
const genesis = @import("../genesis.zig");
const genesis_alloc = @import("../genesis_alloc.zig");
const chain_import = @import("../chain_import.zig");
const console_log = @import("../console_log.zig");
const host_adapter = @import("../host_adapter.zig");
const dev_runtime_mod = @import("../rpc/dev_runtime.zig");
const receipt_index_mod = @import("../receipt_index.zig");
const log_index_mod = @import("../log_index.zig");
const checkpoint = @import("../checkpoint.zig");
const consensus_sync = @import("../consensus_sync.zig");
const hardfork_schedule = @import("../hardfork_schedule.zig");
const post_quantum = @import("../post_quantum.zig");
const blob_fee = @import("../blob_fee.zig");
const blob_kzg = @import("../blob_kzg.zig");
const beacon_api = @import("../beacon_api.zig");
const light_proof = @import("../light_proof.zig");
const light_history = @import("../light_history.zig");
const light_endpoints = @import("../light_endpoints.zig");
const light_follow = @import("../light_follow.zig");
const light_subscriptions = @import("../light_subscriptions.zig");
const tx_encoding = @import("../transaction_encoding.zig");
const log = @import("../log.zig");
const telemetry = @import("../telemetry.zig");
const rpc_parse = @import("../rpc/parse.zig");
const guillotine_mini = @import("guillotine_mini");
const database = @import("../database/root.zig");
const datadir_lock = @import("datadir_lock.zig");
const runtime_disk = @import("runtime_disk.zig");
const runtime_full = if (zevm_build_options.light_only_wasm) struct {} else @import("runtime_full.zig");
const parallel_exec = if (zevm_build_options.light_only_wasm) struct {} else @import("parallel_exec.zig");
const prewarmer_mod = if (zevm_build_options.light_only_wasm) struct {} else @import("../prewarm/prewarmer.zig");
const fork_header = @import("fork_header.zig");
const fork_disk_cache = @import("fork_disk_cache.zig");
const history_index = @import("history_index.zig");
const zevm_build_options = @import("zevm_build_options");

/// Hardhat/Anvil-style deterministic dev accounts.
/// These are the same 10 accounts used by Hardhat/Anvil (derived from mnemonic
/// "test test test test test test test test test test test junk").
pub const DEFAULT_DEV_ACCOUNTS = devAccountAddresses();

fn devAccountAddresses() [genesis.DEV_ACCOUNTS.len]primitives.Address {
    var addresses: [genesis.DEV_ACCOUNTS.len]primitives.Address = undefined;
    for (genesis.DEV_ACCOUNTS, 0..) |account, index| {
        addresses[index] = account.address;
    }
    return addresses;
}

/// Default initial balance: 10,000 ETH in wei
pub const DEFAULT_BALANCE: u256 = 10_000 * 1_000_000_000_000_000_000;

/// Default `--history-retention` window in blocks.
pub const DEFAULT_HISTORY_RETENTION: u64 = database.disk_store.default_history_retention;
/// Default chain ID matching Hardhat/Anvil
pub const DEFAULT_CHAIN_ID: u64 = 31337;

/// Default gas price: 2 gwei
pub const DEFAULT_GAS_PRICE: u256 = 2_000_000_000;

/// Default base fee: 1 gwei (EIP-1559)
pub const DEFAULT_BASE_FEE: u256 = 1_000_000_000;

/// Default blob base fee: 1 wei (EIP-4844 minimum)
pub const DEFAULT_BLOB_BASE_FEE: u256 = 1;

/// Default max priority fee: 1 gwei
pub const DEFAULT_MAX_PRIORITY_FEE: u256 = 1_000_000_000;

/// Default block gas limit matching Hardhat/Anvil.
pub const DEFAULT_BLOCK_GAS_LIMIT: u64 = dev_runtime_mod.DEFAULT_BLOCK_GAS_LIMIT;

/// Default trusted-mode dev chain policy: Cancun active from genesis while
/// Prague/Osaka remain inactive unless explicitly configured.
pub const DEFAULT_DEV_HARDFORK_CONFIG = hardfork_schedule.ChainConfig{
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
    .shanghai_timestamp = 0,
    .cancun_timestamp = 0,
    .prague_timestamp = std.math.maxInt(u64),
    .osaka_timestamp = std.math.maxInt(u64),
    .blob_schedule = hardfork_schedule.BlobSchedule.empty,
};

pub fn defaultHardforkConfigForChainId(chain_id: u64) hardfork_schedule.ChainConfig {
    return if (chain_id == 1) hardfork_schedule.MAINNET_CHAIN_CONFIG else DEFAULT_DEV_HARDFORK_CONFIG;
}

pub const Mode = enum { trusted, light };

pub const StorageEngine = enum { legacy_disk, flat_lsm };

pub const LightNetwork = enum {
    mainnet,
    sepolia,
    holesky,
    hoodi,

    pub fn fromString(value: []const u8) !LightNetwork {
        if (std.mem.eql(u8, value, "mainnet")) return .mainnet;
        if (std.mem.eql(u8, value, "sepolia")) return .sepolia;
        if (std.mem.eql(u8, value, "holesky")) return .holesky;
        if (std.mem.eql(u8, value, "hoodi")) return .hoodi;
        return error.InvalidLightNetwork;
    }

    pub fn name(self: LightNetwork) []const u8 {
        return switch (self) {
            .mainnet => "mainnet",
            .sepolia => "sepolia",
            .holesky => "holesky",
            .hoodi => "hoodi",
        };
    }

    pub fn networkConfig(self: LightNetwork, consensus_rpc_url: []const u8) consensus_sync.NetworkConfig {
        return switch (self) {
            .mainnet => consensus_sync.NetworkConfig.mainnet(consensus_rpc_url),
            .sepolia => consensus_sync.NetworkConfig.sepolia(consensus_rpc_url),
            .holesky => consensus_sync.NetworkConfig.holesky(consensus_rpc_url),
            .hoodi => consensus_sync.NetworkConfig.hoodi(consensus_rpc_url),
        };
    }

    pub fn executionConfig(self: LightNetwork) hardfork_schedule.ChainConfig {
        // Post-Merge testnet activation times from go-ethereum
        // v1.16.7 params/config.go. Trusted devnets use their own schedule.
        return switch (self) {
            .mainnet => hardfork_schedule.MAINNET_CHAIN_CONFIG,
            .sepolia => lightTestnetExecutionConfig(.{
                1_677_557_088, 1_706_655_072, 1_741_159_776, 1_760_427_360, 1_761_017_184, 1_761_607_008,
            }),
            .holesky => lightTestnetExecutionConfig(.{
                1_696_000_704, 1_707_305_664, 1_740_434_112, 1_759_308_480, 1_759_800_000, 1_760_389_824,
            }),
            .hoodi => lightTestnetExecutionConfig(.{
                0, 0, 1_742_999_832, 1_761_677_592, 1_762_365_720, 1_762_955_544,
            }),
        };
    }
};

fn lightTestnetExecutionConfig(comptime times: [6]u64) hardfork_schedule.ChainConfig {
    var config = hardfork_schedule.DEVNET_OSAKA_CHAIN_CONFIG;
    config.shanghai_timestamp = times[0];
    config.cancun_timestamp = times[1];
    config.prague_timestamp = times[2];
    config.osaka_timestamp = times[3];
    config.blob_schedule = comptime blk: {
        var first = hardfork_schedule.MAINNET_BPO1;
        var second = hardfork_schedule.MAINNET_BPO2;
        first.timestamp = times[4];
        second.timestamp = times[5];
        break :blk hardfork_schedule.BlobSchedule.init(&.{ first, second }) catch
            @compileError("invalid light testnet blob schedule");
    };
    return config;
}

pub const CheckpointSource = enum {
    explicit,
    persisted,
    default,

    pub fn name(self: CheckpointSource) []const u8 {
        return switch (self) {
            .explicit => "explicit",
            .persisted => "persisted",
            .default => "default",
        };
    }
};

pub const LightConfig = struct {
    network: LightNetwork = .mainnet,
    consensus_rpc_url: []const u8 = "",
    proof_rpc_url: ?[]const u8 = null,
    proof_resolver: ?light_proof.RpcResolver = null,
    advance_on_request: bool = true,
    checkpoint: ?[32]u8 = null,
    checkpoint_dir: ?[]const u8 = null,
    checkpoint_source: ?CheckpointSource = null,
    max_checkpoint_age_seconds: ?u64 = null,
    strict_checkpoint_age: bool = false,
};

pub const ForkConfig = struct {
    follow: bool = false,
    url: []const u8,
    block_number: ?u64 = null,
    /// Opt into strict replay of this block, even if it has since been displaced.
    block_hash: ?[32]u8 = null,
    /// Directory for the persistent fork read cache. Requires a height or hash.
    cache_dir: ?[]const u8 = null,
};

pub const ForkRpcRequest = platform_mod.RpcRequest;

pub const ForkRpcResolver = fork_disk_cache.Resolver;

pub const ResetForkMode = union(enum) {
    keep_current,
    disable,
    replace: ForkConfig,
};

/// Small batches cost more to submit than to run on the CPU.
pub const DEFAULT_GPU_MIN_CALLS = 256;

pub const NodeConfig = struct {
    /// Compare mining and local payload previews with Guillotine Metal. Only the CPU commits state.
    gpu_shadow: bool = false,
    /// Use Metal results for eligible local blocks. Mutually exclusive with gpu_shadow.
    gpu_execute: bool = false,
    gpu_min_calls: u32 = DEFAULT_GPU_MIN_CALLS,
    fork_follow: bool = false,
    mode: Mode = .trusted,
    chain_id: u64 = DEFAULT_CHAIN_ID,
    coinbase_index: u8 = 0,
    initial_balance: u256 = DEFAULT_BALANCE,
    gas_price: u256 = DEFAULT_GAS_PRICE,
    base_fee: u256 = DEFAULT_BASE_FEE,
    blob_base_fee: u256 = DEFAULT_BLOB_BASE_FEE,
    max_priority_fee: u256 = DEFAULT_MAX_PRIORITY_FEE,
    block_gas_limit: u64 = DEFAULT_BLOCK_GAS_LIMIT,
    mining_config: mining.MiningConfig = mining.MiningConfig.default(),
    hardfork_config: ?hardfork_schedule.ChainConfig = null,
    /// Opt-in EIP-8141 and post-quantum precompile flags (`post_quantum.zig`).
    post_quantum: post_quantum.PostQuantumConfig = .{},
    fork_url: ?[]const u8 = null,
    fork_block_number: ?u64 = null,
    fork_block_hash: ?[32]u8 = null,
    /// Persistent cache directory for pinned fork reads (`forking.cacheDir`).
    fork_cache_dir: ?[]const u8 = null,
    fork_rpc_resolver: ?ForkRpcResolver = null,
    engine_sync_fallback_url: ?[]const u8 = null,
    genesis_alloc_path: ?[]const u8 = null,
    /// Network presets pin the genesis block hash; startup fails with
    /// `error.GenesisHashMismatch` when the built genesis differs.
    expected_genesis_hash: ?[32]u8 = null,
    chain_rlp_path: ?[]const u8 = null,
    /// `--datadir`: persist state and the canonical chain under this directory.
    /// Null keeps the node purely in-memory.
    datadir: ?[]const u8 = null,
    /// `--history-retention`: blocks of reverse changesets a `--datadir` keeps
    /// behind the head for historical reads. Null keeps all; zero keeps none.
    history_retention: ?u64 = DEFAULT_HISTORY_RETENTION,
    light: LightConfig = .{},
    /// Injected platform capabilities (clock, HTTP transport, scheduler,
    /// checkpoint/artifact stores, crypto verifiers, log sink, entropy).
    /// When null, resolves target-appropriate defaults at the platform boundary.
    platform: ?platform_mod.PlatformServices = null,
    /// Pluggable EVM execution backend (defaults to Guillotine on 64-bit native).
    evm_backend: evm_backend.Backend = evm_backend.default_backend,
    /// Optional per-transaction EVM execution inspector.
    inspector: ?guillotine_mini.Inspector = null,
    /// Optional block-level live tracing hooks (`guillotine_mini.BlockHooks`).
    block_hooks: ?guillotine_mini.BlockHooks = null,
    /// Optional per-node execution-apis fixture cache.
    fixture_cache: ?*const execution_fixture_rpc.Cache = null,
    /// Persistent storage engine used when `datadir != null` (omitted from `light_only_wasm`).
    storage_engine: if (zevm_build_options.light_only_wasm) void else StorageEngine =
        if (zevm_build_options.light_only_wasm) {} else .legacy_disk,
    /// `--cache-mb`: bounded RAM cache budget (MiB) for `.flat_lsm` full-node storage.
    cache_mb: if (zevm_build_options.light_only_wasm) void else u32 =
        if (zevm_build_options.light_only_wasm) {} else 2048,
    /// `--era1-dir`: optional directory of pre-Merge `.era1` archives to import on startup.
    era1_dir: if (zevm_build_options.light_only_wasm) void else ?[]const u8 =
        if (zevm_build_options.light_only_wasm) {} else null,
};

pub const LIGHT_RETAINED_HISTORY_BACKTRACK: u64 = 8190;

pub const LightReadHead = struct {
    state_root: [32]u8,
    block_number: u64,
    execution: ?primitives.LightClientHeader.LightClientHeader.ExecutionPayloadHeaderFields = null,

    pub fn fromExecution(
        execution: primitives.LightClientHeader.LightClientHeader.ExecutionPayloadHeaderFields,
    ) LightReadHead {
        return .{
            .state_root = execution.state_root,
            .block_number = execution.block_number,
            .execution = execution,
        };
    }

    fn matchesHash(self: LightReadHead, hash: [32]u8) bool {
        const execution = self.execution orelse return false;
        return !std.mem.allEqual(u8, &hash, 0) and std.mem.eql(u8, &execution.block_hash, &hash);
    }
};

pub const LightModeState = struct {
    network: LightNetwork,
    checkpoint_source: CheckpointSource,
    startup_checkpoint: [32]u8,
    engine: consensus_sync.ConsensusSyncEngine,
    safe_slot: u64,
    safe_head: LightReadHead,
    retained_heads: std.ArrayList(LightReadHead),
    proof_source: light_proof.ProofSource,
    advance_on_request: bool,
    /// Owned copy of `LightConfig.checkpoint_dir`; new finalized checkpoints
    /// are persisted here so restarts resume from the latest verified root.
    checkpoint_dir: ?[]u8 = null,
    /// Injected checkpoint persistence store (filesystem on native, KV/IndexedDB
    /// on browser/Workers, memory in tests).
    checkpoint_store: ?platform_mod.CheckpointStore = null,
    /// Last checkpoint written to (or loaded from) `checkpoint_dir`.
    persisted_checkpoint: ?[32]u8 = null,
    /// Bounded backoff between automatic re-syncs after `status = "error"`.
    recovery: light_endpoints.Backoff = .{},

    pub fn deinit(self: *LightModeState, allocator: std.mem.Allocator) void {
        if (self.checkpoint_dir) |dir| allocator.free(dir);
        self.checkpoint_dir = null;
        self.retained_heads.deinit(allocator);
        allocator.free(self.engine.config.consensus_rpc);
        allocator.free(self.proof_source.url);
    }

    /// Writes the engine's latest finalized checkpoint to `checkpoint_dir`
    /// when it changed. Persistence failures are logged, never fatal: the
    /// verified in-memory store stays authoritative.
    pub fn persistLatestCheckpoint(self: *LightModeState, allocator: std.mem.Allocator) void {
        const dir = self.checkpoint_dir orelse return;
        const store = self.checkpoint_store orelse return;
        const latest = self.engine.lastCheckpoint() orelse return;
        if (self.persisted_checkpoint) |saved| {
            if (std.mem.eql(u8, &saved, &latest)) return;
        }
        store.save(allocator, dir, latest) catch |err| {
            log.warn(.consensus_sync, "light_checkpoint_save_failed error={s}", .{@errorName(err)});
            return;
        };
        self.persisted_checkpoint = latest;
    }

    pub fn effectiveStatus(self: *const LightModeState) consensus_sync.SyncStatus {
        if (self.engine.status == .synced and !self.slotCoherent()) {
            return .err;
        }
        return self.engine.status;
    }

    pub fn ready(self: *const LightModeState) bool {
        return self.effectiveStatus() == .synced;
    }

    pub fn optimisticSlot(self: *const LightModeState) u64 {
        return self.engine.store.optimistic_header.beacon.slot;
    }

    pub fn finalizedSlot(self: *const LightModeState) u64 {
        if (self.engine.has_verified_store) return self.engine.verifiedFinalizedSlot();
        return self.engine.finalizedSlot();
    }

    pub fn slotCoherent(self: *const LightModeState) bool {
        return self.finalizedSlot() <= self.safe_slot and self.safe_slot <= self.optimisticSlot();
    }

    pub fn optimisticHead(self: *const LightModeState) LightReadHead {
        return .fromExecution(self.engine.store.optimistic_header.execution);
    }

    pub fn finalizedHead(self: *const LightModeState) LightReadHead {
        if (self.engine.has_verified_store) {
            return .fromExecution(self.engine.verified_finalized_header.execution);
        }
        return .fromExecution(self.engine.store.finalized_header.execution);
    }

    pub fn findRetainedHead(self: *const LightModeState, block_number: u64) ?LightReadHead {
        for (self.retained_heads.items) |head| {
            if (head.block_number == block_number) return head;
        }
        return null;
    }

    pub fn recordCurrentHeads(self: *LightModeState, allocator: std.mem.Allocator) !void {
        self.refreshSafeHeadFromSlots();
        const current_head_number = self.optimisticHead().block_number;
        const finalized = self.finalizedHead();
        // Drop any previously retained unfinalized entries so optimistic Beacon
        // reorgs cannot leave orphaned fork blocks cached across future reads.
        var index: usize = 0;
        while (index < self.retained_heads.items.len) {
            const block_number = self.retained_heads.items[index].block_number;
            if (block_number != 0 and block_number > finalized.block_number) {
                _ = self.retained_heads.orderedRemove(index);
                continue;
            }
            index += 1;
        }
        try self.recordRetainedHead(allocator, finalized, current_head_number);
        if (self.safe_head.block_number <= finalized.block_number) {
            try self.recordRetainedHead(allocator, self.safe_head, current_head_number);
        }
    }

    pub fn recordRetainedHead(self: *LightModeState, allocator: std.mem.Allocator, head: LightReadHead, current_head_number: u64) !void {
        const prune_head_number = @max(current_head_number, head.block_number);
        for (self.retained_heads.items) |*retained| {
            if (retained.block_number == head.block_number) {
                retained.* = head;
                self.pruneRetainedHeads(prune_head_number);
                return;
            }
        }

        try self.retained_heads.append(allocator, head);
        self.pruneRetainedHeads(prune_head_number);
    }

    fn refreshSafeHeadFromSlots(self: *LightModeState) void {
        const optimistic = self.optimisticHead();
        const finalized = self.finalizedHead();
        if (self.safe_slot == self.optimisticSlot()) {
            self.safe_head = optimistic;
            return;
        }
        if (self.safe_slot == self.finalizedSlot()) {
            self.safe_head = finalized;
            return;
        }
        if (self.safe_head.block_number < finalized.block_number or self.safe_head.block_number > optimistic.block_number) {
            self.safe_head = finalized;
        }
    }

    fn pruneRetainedHeads(self: *LightModeState, current_head_number: u64) void {
        const low = if (current_head_number > LIGHT_RETAINED_HISTORY_BACKTRACK)
            current_head_number - LIGHT_RETAINED_HISTORY_BACKTRACK
        else
            1;

        var index: usize = 0;
        while (index < self.retained_heads.items.len) {
            const block_number = self.retained_heads.items[index].block_number;
            if (block_number != 0 and (block_number < low or block_number > current_head_number)) {
                _ = self.retained_heads.orderedRemove(index);
                continue;
            }
            index += 1;
        }
    }
};

pub const LightReadSelector = union(enum) {
    latest,
    safe,
    finalized,
    earliest,
    number: u64,
};

pub const EnginePayloadImportStatus = enum {
    valid,
    invalid,
    invalid_block_hash,
    syncing,
};

pub const EnginePayloadImportResult = struct {
    status: EnginePayloadImportStatus,
    latest_valid_hash: ?[32]u8 = null,
    validation_error: ?[]const u8 = null,
};

const EngineInvalidPayloadRecord = struct {
    latest_valid_hash: ?[32]u8 = null,
    validation_error: ?[]const u8 = null,
};

const ENGINE_SYNC_FALLBACK_MAX_ANCESTORS: usize = 8192;

/// Runtime table caps. RPC callers can create these entries at will, so each
/// table is bounded to keep a public node's memory flat.
pub const MAX_RPC_FILTERS: usize = 256;
pub const MAX_SNAPSHOTS: usize = 64;
pub const MAX_ENGINE_PAYLOAD_JOBS: usize = 32;
pub const MAX_ENGINE_INVALID_PAYLOADS: usize = 256;
pub const MAX_PENDING_TRANSACTION_FILTER_EVENTS: usize = 4096;
/// Largest fork-upstream JSON-RPC response body accepted.
pub const MAX_FORK_RPC_RESPONSE_BYTES: usize = 32 * 1024 * 1024;

/// Bounded exponential backoff for the background light-client startup sync.
pub const LIGHT_STARTUP_RETRY_MIN_MS: u64 = 1_000;
pub const LIGHT_STARTUP_RETRY_MAX_MS: u64 = 30_000;
const LIGHT_STARTUP_RETRY_POLL_MS: u64 = 100;

/// Errors that prove the payload itself violates consensus rules. Only these
/// are cached as INVALID; every other error (allocation, EVM setup, state
/// backend, RPC, or an error added later) is treated as a local fault so a
/// valid block is never permanently poisoned.
pub fn isDeterministicPayloadError(err: anyerror) bool {
    return switch (err) {
        // Block size, header, and body validation (block_builder, chain_import).
        error.BlockRlpSizeExceeded,
        error.BlockGasLimitExceeded,
        error.BaseFeeBeforeLondon,
        error.BaseFeeOverflow,
        error.BeaconRootBeforeCancun,
        error.BlobFieldsBeforeCancun,
        error.BlobGasBeforeCancun,
        error.BlobGasLimitExceeded,
        error.BlobGasOverflow,
        error.BalanceOverflow,
        error.ExtraDataTooLarge,
        error.GasOverflow,
        error.HeaderGasUsedExceedsLimit,
        error.InvalidBaseFeePerGas,
        error.InvalidBlobGasUsed,
        error.InvalidBlockNumber,
        error.InvalidDepositEventLayout,
        error.InvalidExcessBlobGas,
        error.InvalidGasLimit,
        error.InvalidGasLimitDelta,
        error.InvalidGasUsed,
        error.InvalidLogsBloom,
        error.InvalidOmmerReward,
        error.InvalidOmmersHash,
        error.InvalidParentHash,
        error.InvalidPostParisDifficulty,
        error.InvalidPostParisNonce,
        error.InvalidPostParisOmmersHash,
        error.InvalidReceipt,
        error.InvalidReceiptsRoot,
        error.InvalidRequestsHash,
        error.InvalidStateRoot,
        error.InvalidTimestamp,
        error.InvalidTransactionsRoot,
        error.InvalidWithdrawalsRoot,
        error.MissingBaseFeePerGas,
        error.MissingBlobGasUsed,
        error.MissingExcessBlobGas,
        error.MissingParentBeaconBlockRoot,
        error.MissingWithdrawals,
        error.MissingWithdrawalsRoot,
        error.SystemContractCallFailed,
        error.SystemContractMissingCode,
        error.TooManyTransactions,
        error.TransactionReceiptCountMismatch,
        error.TransactionSizeCountMismatch,
        error.WithdrawalAmountOverflow,
        error.WithdrawalsBeforeShanghai,
        error.WithdrawalsRootBeforeShanghai,
        // Transaction validity (tx_processor.TxError minus local faults).
        error.TooManyBlobs,
        error.InsufficientBalance,
        error.NonceMismatch,
        error.SenderNotEOA,
        error.UnsupportedTransactionType,
        error.TransactionGasLimitExceeded,
        error.IntrinsicGasExceedsLimit,
        error.GasPriceBelowBaseFee,
        error.TipExceedsFeeCap,
        error.InitcodeTooLarge,
        error.EmptyBlobHashes,
        error.InvalidBlobVersionedHash,
        error.EmptyAuthorizationList,
        error.ContractCreationNotAllowed,
        error.InvalidTransactionChainId,
        // Transaction envelope decoding (RLP) and signature recovery.
        error.InputTooShort,
        error.InputTooLong,
        error.LeadingZeros,
        error.NonCanonicalSize,
        error.NonCanonicalInteger,
        error.InvalidLength,
        error.UnexpectedInput,
        error.InvalidRemainder,
        error.ExtraZeros,
        error.RecursionDepthExceeded,
        error.RlpPayloadTooLarge,
        error.Overflow,
        error.InvalidTransactionType,
        error.UnsupportedBlobWrapperVersion,
        error.InvalidSignature,
        error.InvalidSignatureV,
        error.InvalidRecoveryId,
        error.InvalidPublicKey,
        error.RecoveryFailed,
        => true,
        else => false,
    };
}

/// Optional peer-to-peer source for ancestors that `engine_newPayload` /
/// `engine_forkchoiceUpdated` reference but the node does not have. Installed
/// by the P2P service; called with `runtime_mutex` held.
pub const EngineAncestorSource = struct {
    ctx: *anyopaque,
    /// Block RLP for `hash` allocated with `allocator`, or null when no peer served it.
    fetch: *const fn (ctx: *anyopaque, allocator: std.mem.Allocator, hash: [32]u8) anyerror!?[]u8,
};

const FetchedEngineFallbackBlock = struct {
    block: primitives.Block.Block,
    owned_body: chain_import.OwnedBlockBody,
    requests_hash: ?[32]u8,

    fn deinit(self: *FetchedEngineFallbackBlock, allocator: std.mem.Allocator) void {
        self.owned_body.deinit(allocator);
    }
};

pub const EnginePayloadAttributes = struct {
    timestamp: u64,
    prev_randao: [32]u8,
    fee_recipient: primitives.Address,
    withdrawals: []const primitives.BlockBody.Withdrawal = &.{},
    has_withdrawals: bool = false,
    parent_beacon_block_root: ?[32]u8 = null,
    payload_version: u8 = 1,

    pub fn deinit(self: *EnginePayloadAttributes, allocator: std.mem.Allocator) void {
        if (self.withdrawals.len > 0) allocator.free(self.withdrawals);
        self.withdrawals = &.{};
    }
};

pub const EnginePayloadJob = struct {
    parent_hash: [32]u8,
    attrs: EnginePayloadAttributes,

    pub fn deinit(self: *EnginePayloadJob, allocator: std.mem.Allocator) void {
        self.attrs.deinit(allocator);
    }
};

/// Two immutable replay checkpoints retain both sides of an alternating fork.
/// Only in-memory Engine API imports use these. No observers, borrowed code,
/// receipt indexes or mutable state escape from a retained checkpoint.
const EngineParents = struct {
    const Entry = struct {
        hash: [32]u8,
        generation: u64,
        state: state_manager.StateManager,
    };
    entries: [2]?Entry = .{ null, null },
    generation: u64 = 0,
    genesis_digest: ?[32]u8 = null,
    hits: u64 = 0,
    replayed_blocks: u64 = 0,

    fn clear(self: *EngineParents) void {
        for (&self.entries) |*slot| {
            if (slot.*) |*entry| entry.state.deinit();
            slot.* = null;
        }
        self.generation +%= 1;
        self.genesis_digest = null;
    }

    fn checkGenesis(self: *EngineParents, bytes: []const u8) void {
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
        if (self.genesis_digest) |previous| {
            if (!std.mem.eql(u8, &digest, &previous)) self.clear();
        }
        self.genesis_digest = digest;
    }

    fn find(self: *EngineParents, hash: [32]u8) ?*state_manager.StateManager {
        for (&self.entries, 0..) |*slot, i| {
            const entry = &(slot.* orelse continue);
            if (entry.generation != self.generation or !std.mem.eql(u8, &hash, &entry.hash)) continue;
            if (i != 0) std.mem.swap(?Entry, &self.entries[0], slot);
            self.hits +|= 1;
            return &self.entries[0].?.state;
        }
        return null;
    }

    /// Estimated size of a fresh overlay copy, allowing for hash table slack,
    /// nested slot maps and code bytes. Never retain oversized parents.
    fn fits(state: *state_manager.StateManager) bool {
        const journal = &state.journaled_state;
        const limit = 48 * 1024 * 1024;
        var bytes: usize = @as(usize, journal.account_cache.cache.count()) *| 384;
        bytes +|= @as(usize, journal.cleared_storage_accounts.map.count()) *| 64;
        if (comptime state_manager.state_backend_enabled) {
            bytes +|= @as(usize, journal.deleted_accounts.map.count()) *| 64;
        }
        var code = journal.contract_cache.cache.valueIterator();
        while (code.next()) |value| bytes +|= value.len +| 256;
        var storage = journal.storage_cache.cache.valueIterator();
        while (storage.next()) |slots| bytes +|= 1024 +| @as(usize, slots.count()) *| 192;
        return bytes <= limit;
    }

    fn remember(
        self: *EngineParents,
        allocator: std.mem.Allocator,
        hash: [32]u8,
        state: *state_manager.StateManager,
    ) void {
        std.debug.assert(state.journaled_state.fork_backend == null);
        std.debug.assert(state.journaled_state.storage_cache.observer == null);
        if (!fits(state)) return;
        if (self.entries[1]) |*old| old.state.deinit();
        self.entries[1] = null;
        const copy = NodeRuntime.copyOverlay(allocator, state) catch return;
        self.entries[1] = self.entries[0];
        self.entries[0] = .{ .hash = hash, .generation = self.generation, .state = copy };
    }
};

const QueryIndexSnapshot = struct {
    blockchain: blockchain_mod.Blockchain,
    owned_block_bodies: std.ArrayList(chain_import.OwnedBlockBody),
    receipt_index: receipt_index_mod.ReceiptIndex,
    log_index: log_index_mod.LogIndex,

    fn deinit(self: *QueryIndexSnapshot, allocator: std.mem.Allocator) void {
        self.log_index.deinit(allocator);
        self.receipt_index.deinit(allocator);
        self.blockchain.deinit();
        clearOwnedBlockBodyList(allocator, &self.owned_block_bodies);
        self.owned_block_bodies.deinit(allocator);
    }
};

const CanonicalMaterialization = struct {
    state: state_manager.StateManager,
    receipt_index: receipt_index_mod.ReceiptIndex,
    log_index: log_index_mod.LogIndex,

    fn deinit(self: *CanonicalMaterialization, allocator: std.mem.Allocator) void {
        self.state.deinit();
        self.receipt_index.deinit(allocator);
        self.log_index.deinit(allocator);
    }
};

const SnapshotEntry = struct {
    local_tx_count: usize = 0,
    state_snapshot_id: u64,
    head_block_number: u64,
    canonical_head_hash: ?[32]u8,
    head_block_timestamp: u64,
    engine_safe_hash: ?[32]u8,
    engine_finalized_hash: ?[32]u8,
    coinbase: primitives.Address,
    gas_price: u256,
    base_fee: u256,
    blob_base_fee: u256,
    max_priority_fee: u256,
    mining_config: mining.MiningConfig,
    pool: txpool.TransactionPool,
    time_offset: i128,
    next_block_timestamp: ?u64,
    block_timestamp_interval: ?u64,
    dev_config: dev_runtime_mod.NodeDevConfig,
    fork_config: ?ForkConfig,
    query_indexes: QueryIndexSnapshot,
    impersonated_accounts: std.AutoHashMap(primitives.Address, bool),
    auto_impersonate_account: bool,
};

pub const RpcFilter = union(enum) {
    block: BlockFilterState,
    pending_transaction: PendingTransactionFilterState,
    log: LogFilterState,

    pub fn deinit(self: *RpcFilter, allocator: std.mem.Allocator) void {
        switch (self.*) {
            .block, .pending_transaction => {},
            .log => |*state| {
                log_index_mod.deinitLogFilter(allocator, &state.filter);
            },
        }
    }
};

pub const BlockFilterState = struct {
    last_block_number: u64,
};

pub const PendingTransactionFilterState = struct {
    next_event_index: usize,
};

pub const LogFilterState = struct {
    filter: log_index_mod.LogFilter,
    next_block_number: u64,
    to_block_omitted: bool,
    block_hash_polled: bool = false,
};

pub const RebaseSummary = struct {
    old_fork_block: u64,
    new_fork_block: u64,
    replayed_count: usize = 0,
    skipped_reexecution_count: usize = 0,
    dropped_count: usize = 0,
};

// Collect dynamic dependencies at the EVM host boundary. The transaction
// processor still receives its normal HostAdapter for error propagation.
const RebaseAccessObserver = struct {
    allocator: std.mem.Allocator,
    access: *rebase_fork.TxAccessSet,
    host: guillotine_mini.HostInterface = undefined,
    failed: bool = false,
    fn execute(context: ?*anyopaque, a: std.mem.Allocator, request: evm_backend.ExecutionRequest) evm_backend.ExecuteError!evm_backend.ExecutionResult {
        const self: *RebaseAccessObserver = @ptrCast(@alignCast(context.?));
        self.host = request.host;
        var traced = request;
        traced.host = .{ .ptr = self, .vtable = &vtable };
        for (request.warm_addresses) |address| try self.access.recordAccountRead(self.allocator, address.bytes);
        var result = try evm_backend.default_backend.execute(a, traced);
        if (self.failed) {
            result.deinit(a);
            return error.OutOfMemory;
        }
        return result;
    }
    fn account(self: *RebaseAccessObserver, address: primitives.Address) void {
        self.access.recordAccountRead(self.allocator, address.bytes) catch {
            self.failed = true;
        };
    }
    const vtable = guillotine_mini.HostInterface.VTable{
        .getBalance = getBalance,
        .setBalance = setBalance,
        .getCode = getCode,
        .setCode = setCode,
        .getNonce = getNonce,
        .setNonce = setNonce,
        .getStorage = getStorage,
        .setStorage = setStorage,
        .accountExists = accountExists,
        .deleteAccount = deleteAccount,
    };
    fn getBalance(ptr: *anyopaque, address: primitives.Address) u256 {
        const self: *RebaseAccessObserver = @ptrCast(@alignCast(ptr));
        self.account(address);
        return self.host.getBalance(address);
    }
    fn setBalance(ptr: *anyopaque, address: primitives.Address, balance: u256) void {
        const self: *RebaseAccessObserver = @ptrCast(@alignCast(ptr));
        self.account(address);
        return self.host.setBalance(address, balance);
    }
    fn getCode(ptr: *anyopaque, address: primitives.Address) []const u8 {
        const self: *RebaseAccessObserver = @ptrCast(@alignCast(ptr));
        self.account(address);
        return self.host.getCode(address);
    }
    fn setCode(ptr: *anyopaque, address: primitives.Address, code: []const u8) void {
        const self: *RebaseAccessObserver = @ptrCast(@alignCast(ptr));
        self.account(address);
        return self.host.setCode(address, code);
    }
    fn getNonce(ptr: *anyopaque, address: primitives.Address) u64 {
        const self: *RebaseAccessObserver = @ptrCast(@alignCast(ptr));
        self.account(address);
        return self.host.getNonce(address);
    }
    fn setNonce(ptr: *anyopaque, address: primitives.Address, nonce: u64) void {
        const self: *RebaseAccessObserver = @ptrCast(@alignCast(ptr));
        self.account(address);
        return self.host.setNonce(address, nonce);
    }
    fn getStorage(ptr: *anyopaque, address: primitives.Address, slot: u256) u256 {
        const self: *RebaseAccessObserver = @ptrCast(@alignCast(ptr));
        self.access.recordStorageRead(self.allocator, address.bytes, slot) catch {
            self.failed = true;
        };
        return self.host.getStorage(address, slot);
    }
    fn setStorage(ptr: *anyopaque, address: primitives.Address, slot: u256, value: u256) void {
        const self: *RebaseAccessObserver = @ptrCast(@alignCast(ptr));
        self.access.recordStorageRead(self.allocator, address.bytes, slot) catch {
            self.failed = true;
        };
        return self.host.setStorage(address, slot, value);
    }
    fn accountExists(ptr: *anyopaque, address: primitives.Address) bool {
        const self: *RebaseAccessObserver = @ptrCast(@alignCast(ptr));
        self.account(address);
        return self.host.accountExists(address);
    }
    fn deleteAccount(ptr: *anyopaque, address: primitives.Address) void {
        const self: *RebaseAccessObserver = @ptrCast(@alignCast(ptr));
        self.account(address);
        return self.host.deleteAccount(address);
    }
};

// RPC handlers hold this lock for a complete dispatch, including handlers
// that modify public runtime fields directly. Observe those changes before
// another request can see them. Nested runtime operations share the snapshot.
const RuntimeMutex = struct {
    const SenderNonce = struct { sender: [20]u8, nonce: u64 };
    const invalid_tid: std.Thread.Id = std.math.maxInt(std.Thread.Id);

    rw: std.Thread.RwLock = .{},
    owner_tid: std.atomic.Value(std.Thread.Id) = .init(invalid_tid),
    lock_count: usize = 0,
    observing: bool = false,
    chain_id: u64 = 0,
    coinbase: [20]u8 = undefined,
    gas_limit: u64 = 0,
    pool_before: std.AutoHashMapUnmanaged(SenderNonce, [32]u8) = .empty,

    pub fn lock(self: *RuntimeMutex) void {
        const tid = std.Thread.getCurrentId();
        if (self.owner_tid.load(.monotonic) == tid) {
            self.lock_count += 1;
            return;
        }
        self.rw.lock();
        self.owner_tid.store(tid, .monotonic);
        self.lock_count = 1;
        self.begin();
    }

    pub fn tryLock(self: *RuntimeMutex) bool {
        const tid = std.Thread.getCurrentId();
        if (self.owner_tid.load(.monotonic) == tid) {
            self.lock_count += 1;
            return true;
        }
        if (!self.rw.tryLock()) return false;
        self.owner_tid.store(tid, .monotonic);
        self.lock_count = 1;
        self.begin();
        return true;
    }

    pub fn lockShared(self: *RuntimeMutex) void {
        if (self.owner_tid.load(.monotonic) == std.Thread.getCurrentId()) {
            self.lock_count += 1;
            return;
        }
        self.rw.lockShared();
    }

    pub fn unlockShared(self: *RuntimeMutex) void {
        if (self.owner_tid.load(.monotonic) == std.Thread.getCurrentId()) {
            self.lock_count -= 1;
            return;
        }
        self.rw.unlockShared();
    }

    fn begin(self: *RuntimeMutex) void {
        const rt: *NodeRuntime = @alignCast(@fieldParentPtr("runtime_mutex", self));
        if (rt.event_hub == null or self.lock_count != 1) return;
        self.observing = true;
        self.chain_id = rt.chain_id;
        self.coinbase = rt.coinbase.bytes;
        self.gas_limit = rt.dev_runtime.config.block_gas_limit;
        for (rt.pool.items()) |tx| self.pool_before.put(rt.allocator, .{ .sender = tx.sender.bytes, .nonce = tx.nonce }, tx.hash) catch break;
    }

    pub fn unlock(self: *RuntimeMutex) void {
        if (self.lock_count > 1) {
            self.lock_count -= 1;
            return;
        }
        if (self.observing) {
            const rt: *NodeRuntime = @alignCast(@fieldParentPtr("runtime_mutex", self));
            self.observing = false;
            if (self.chain_id != rt.chain_id) rt.emitExEx(.{ .chain_id_changed = .{ .old_chain_id = self.chain_id, .new_chain_id = rt.chain_id } });
            if (!std.mem.eql(u8, &self.coinbase, &rt.coinbase.bytes)) rt.emitExEx(.{ .coinbase_changed = .{ .old_coinbase = self.coinbase, .new_coinbase = rt.coinbase.bytes } });
            if (self.gas_limit != rt.dev_runtime.config.block_gas_limit) rt.emitExEx(.{ .block_gas_limit_changed = .{ .old_gas_limit = self.gas_limit, .new_gas_limit = rt.dev_runtime.config.block_gas_limit } });
            var it = self.pool_before.valueIterator();
            while (it.next()) |hash| {
                if (!rt.pool.hash_index.contains(hash.*)) rt.emitExEx(.{ .tx_pool_drop = .{ .tx_hash = hash.*, .reason = .dropped } });
            }
            self.pool_before.clearRetainingCapacity();
        }
        self.lock_count = 0;
        self.owner_tid.store(invalid_tid, .monotonic);
        self.rw.unlock();
    }
};
pub const HistoricalTrace = struct {
    context: *anyopaque,
    first: usize,
    last: usize,
    begin: *const fn (*anyopaque) guillotine_mini.Inspector,
    end: *const fn (
        *anyopaque,
        primitives.Transaction.LegacyTransaction,
        primitives.Receipt.Receipt,
        []const u8,
    ) anyerror!void,
    /// Optional. Receives the replay state before `begin` for each traced
    /// transaction; the pointer stays valid until `end` returns. A tracer that
    /// opens a checkpoint here must close it by the time `end` returns.
    prepare: ?*const fn (*anyopaque, *state_manager.StateManager) anyerror!void = null,
};

pub const NodeRuntime = struct {
    /// The light-only browser reactor build. Trusted-mode code behind
    /// `isLightMode()` is comptime-removed from that binary.
    pub const light_only_build = zevm_build_options.light_only_wasm;
    pub const full_node_enabled = if (light_only_build) false else runtime_full.enabled;

    /// Comptime `true` in the light-only build, so callers' trusted-mode
    /// branches are never analyzed there.
    pub inline fn isLightMode(self: *const NodeRuntime) bool {
        return light_only_build or self.mode == .light;
    }

    gpu_shadow: ?@import("../gpu_shadow.zig").Shadow = null,
    execution_api_timestamps: bool = false,
    event_hub: ?*exex.EventHub = null,
    rebase_tracker: ?*rebase_fork.RebaseTracker = null,
    background_started: bool = false,
    rebase_mutex: std.Thread.Mutex = .{},
    light_last_status: ?consensus_sync.SyncStatus = null,
    light_last_ready: ?bool = null,
    light_last_checkpoint: ?[32]u8 = null,
    light_last_head_slots: ?[3]u64 = null,
    allocator: std.mem.Allocator,
    platform: platform_mod.PlatformServices,
    evm_backend: evm_backend.Backend = evm_backend.default_backend,
    inspector: ?guillotine_mini.Inspector = null,
    block_hooks: ?guillotine_mini.BlockHooks = null,
    fixture_cache: ?*const execution_fixture_rpc.Cache = null,
    mode: Mode,
    light: ?LightModeState,
    chain_id: u64,
    initial_balance: u256,
    managed_accounts: [genesis.DEV_ACCOUNTS.len]genesis.DevAccount,
    default_coinbase: primitives.Address,
    default_gas_price: u256,
    default_base_fee: u256,
    default_blob_base_fee: u256,
    default_max_priority_fee: u256,
    default_mining_config: mining.MiningConfig,
    hardfork_config: hardfork_schedule.ChainConfig,
    post_quantum: post_quantum.PostQuantumConfig,
    blob_verifier: blob_kzg.Verifier = .{},
    coinbase: primitives.Address,
    head_block_number: u64,
    head_block_timestamp: u64,
    gas_price: u256,
    base_fee: u256,
    blob_base_fee: u256,
    max_priority_fee: u256,
    mining_config: mining.MiningConfig,
    pool: txpool.TransactionPool,
    time_offset: i128,
    next_block_timestamp: ?u64,
    block_timestamp_interval: ?u64,
    dev_runtime: dev_runtime_mod.DevRuntime,
    /// Hardhat console.log calldata captured since the last `tevm_drainConsoleLogs`.
    console_logs: console_log.ConsoleLogBuffer,
    state: state_manager.StateManager,
    reusable_evm: evm_backend.ReusableEvm = .{},
    storage_trie_cache: *block_builder.StorageTrieCache,
    /// Incremental account trie for `state`'s root computations.
    account_trie_cache: account_trie_cache.AccountTrieCache,
    blockchain: blockchain_mod.Blockchain,
    owned_block_bodies: std.ArrayList(chain_import.OwnedBlockBody),
    genesis_alloc_path: ?[]u8,
    genesis_extra_data: ?[]u8,
    /// Genesis header overrides loaded at startup. `extra_data` aliases
    /// `genesis_extra_data`; reset rebuilds the same genesis from both.
    genesis_header: genesis_alloc.HeaderConfig,
    /// True when the chain came from a legacy RLP fixture file; replays then
    /// keep inferring the fork from header shape like the startup import did.
    legacy_fixture_chain: bool,
    receipt_index: receipt_index_mod.ReceiptIndex,
    log_index: log_index_mod.LogIndex,
    fork_config: ?ForkConfig,
    fork_backend: ?*state_manager.ForkBackend,
    fork_rpc_resolver: ?ForkRpcResolver,
    /// Latched after the fork upstream fails `eth_getProof` but answers the
    /// scalar read methods, so later reads skip the failing call. Cleared
    /// whenever the fork upstream changes.
    fork_proof_unavailable: bool = false,
    /// A failed strict read may surface as a generic error through the EVM
    /// host ABI. Preserve its cause for the current locked RPC dispatch.
    fork_read_unavailable: bool = false,
    /// Height of the local root block. A fork pinned at upstream block `N`
    /// roots the local chain at `N`; non-forked chains root at genesis `0`.
    chain_base_number: u64 = 0,
    /// Upstream header adopted by the fork root once hydrated.
    fork_header_status: fork_header.Status = .none,
    engine_sync_fallback_url: ?[]u8,
    snapshots: std.AutoHashMap(u64, SnapshotEntry),
    next_snapshot_id: u64,
    rpc_subscriptions: subscriptions.SubscriptionManager = .{},
    rpc_filters: std.AutoHashMap(u64, RpcFilter),
    next_rpc_filter_id: u64,
    engine_payload_jobs: std.AutoHashMap(u64, EnginePayloadJob),
    next_engine_payload_id: u64,
    engine_safe_hash: ?[32]u8,
    engine_finalized_hash: ?[32]u8,
    engine_import_state: ?state_manager.StateManager,
    engine_import_state_hash: ?[32]u8,
    /// Storage trie cache observing `engine_import_state`'s storage writes.
    engine_storage_trie_cache: *block_builder.StorageTrieCache,
    /// Incremental account trie for `engine_import_state`'s root computations.
    engine_account_trie_cache: account_trie_cache.AccountTrieCache,
    /// Payloads executed on `engine_import_state` that forkchoice has not made
    /// canonical yet, with the receipts and state diffs that let forkchoice
    /// skip re-execution.
    engine_pending: engine_pending.PendingChain = .{},
    /// Blocks forkchoice made canonical by replaying captured diffs.
    engine_fcu_fast_path_blocks: u64 = 0,
    /// Blocks forkchoice made canonical by re-executing them.
    engine_fcu_replayed_blocks: u64 = 0,
    /// Payload imports that rebuilt the parent state by re-executing the chain
    /// from genesis because neither the engine import state nor the canonical
    /// head state was at the parent.
    engine_import_genesis_replays: u64 = 0,
    engine_parents: EngineParents = .{},
    // Dev state overrides are outside the transaction stream. Retain the
    // pre-block state at each override boundary so tracing can replay it.
    historical_prestate_dirty: bool = false,
    /// `flat_lsm` only: a locally mined block is in memory alone.
    flat_block_unsaved: bool = false,
    /// `flat_lsm` only: a dev override at the head is in memory alone.
    flat_overrides_unsaved: bool = false,
    /// `flat_lsm` only: the datadir has a head override record, perhaps a stale one.
    flat_override_record: bool = false,
    historical_prestates: std.AutoArrayHashMapUnmanaged([32]u8, state_manager.StateManager) = .{},
    replay_state_cache: ?state_manager.StateManager,
    replay_state_cache_number: ?u64,
    replay_state_cache_hash: ?[32]u8,
    engine_invalid_payloads: std.AutoHashMap([32]u8, EngineInvalidPayloadRecord),
    pending_transaction_filter_events: std.ArrayList([32]u8),
    impersonated_accounts: std.AutoHashMap(primitives.Address, bool),
    auto_impersonate_account: bool,
    runtime_mutex: RuntimeMutex,
    interval_task: ?platform_mod.scheduler.TaskHandle,
    interval_stop_requested: std.atomic.Value(bool),
    light_sync_task: ?platform_mod.scheduler.TaskHandle,
    light_sync_stop_requested: std.atomic.Value(bool),
    /// Crash-safe `--datadir` store; null for the default in-memory node.
    disk: ?*database.DiskStore = null,
    /// Ownership of `--datadir` for either storage engine, held from before the
    /// engine opens until after it closes.
    datadir_lock: datadir_lock.DatadirLock = .{},
    /// Live peer count reported by an attached P2P service (`net_peerCount`).
    p2p_peer_count: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    /// Live `snap/1`-capable peer count reported by an attached P2P service.
    p2p_snap_peer_count: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    /// Set while an attached P2P service is downloading missing blocks.
    p2p_syncing: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    /// Highest block number advertised by a P2P peer (for `eth_syncing`),
    /// saturated to u32 because wasm32 has no 64-bit atomics.
    p2p_highest_block: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    /// `enode://` URL of an attached P2P service, borrowed from it (`admin_nodeInfo`).
    p2p_enode: ?[]const u8 = null,
    /// Peers that can backfill unknown Engine API ancestors (see `EngineAncestorSource`).
    engine_ancestor_source: ?EngineAncestorSource = null,
    /// True once `engine_forkchoiceUpdated` has run: a consensus client owns
    /// the canonical head, so peer sync must not move it.
    engine_forkchoice_seen: bool = false,
    /// Latest consensus-layer forkchoice target when the local chain is behind.
    cl_sync_head_hash: [32]u8 = [_]u8{0} ** 32,
    cl_sync_safe_hash: ?[32]u8 = null,
    cl_sync_finalized_hash: ?[32]u8 = null,
    cl_sync_target_active: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    /// Current snap-sync phase (0=idle, 1=waiting_peers, 2=accounts, 3=storage_and_code,
    /// 4=trie_build, 5=healing, 6=adopting, 7=synced, 8=error).
    snap_phase: std.atomic.Value(u8) = std.atomic.Value(u8).init(0),
    /// Live snap-sync counters (omitted from wasm32 builds which lack 64-bit atomics).
    snap_stats: if (full_node_enabled) SnapSyncStats else void = if (full_node_enabled) .{} else {},
    /// Bounded cache of serialized JSON for immutable blocks keyed by
    /// `(block_hash, requests_hash, full_txs, execution_api_timestamps)`.
    block_json_cache_mutex: std.Thread.Mutex = .{},
    block_json_cache: BlockJsonCache = .{},
    /// Disk-backed mainnet full-node engine (`FlatDb` + `PathTrie` + `NativeFlatKv`),
    /// comptime-omitted from `zevm-light.wasm`.
    full: if (light_only_build) void else ?*runtime_full.FullNodeHost = if (light_only_build) {} else null,
    /// Stable storage for the `FlatStateBackend` attached to `replay_state_cache`
    /// during O(log N) historical reads (`eth_call`, `debug_traceCall`, etc.).
    replay_flat_backend: if (full_node_enabled) ?runtime_full.state_backend.FlatStateBackend else void = if (full_node_enabled) null else {},

    pub const SnapPhase = enum(u8) {
        idle = 0,
        waiting_peers = 1,
        accounts = 2,
        storage_and_code = 3,
        trie_build = 4,
        healing = 5,
        adopting = 6,
        synced = 7,
        err = 8,

        pub fn name(raw: u8) []const u8 {
            return switch (raw) {
                0 => "idle",
                1 => "waiting_peers",
                2 => "accounts",
                3 => "storage_and_code",
                4 => "trie_build",
                5 => "healing",
                6 => "adopting",
                7 => "synced",
                8 => "error",
                else => "unknown",
            };
        }
    };

    pub const ClSyncTarget = struct {
        head_hash: [32]u8,
        safe_hash: ?[32]u8,
        finalized_hash: ?[32]u8,
    };

    pub const SnapSyncStats = struct {
        pivot_number: portable_atomic.Value(u64) = portable_atomic.Value(u64).init(0),
        accounts_synced: portable_atomic.Value(u64) = portable_atomic.Value(u64).init(0),
        storage_slots_synced: portable_atomic.Value(u64) = portable_atomic.Value(u64).init(0),
        bytecodes_synced: portable_atomic.Value(u64) = portable_atomic.Value(u64).init(0),
        heal_nodes: portable_atomic.Value(u64) = portable_atomic.Value(u64).init(0),
        repivots: portable_atomic.Value(u64) = portable_atomic.Value(u64).init(0),
    };

    pub fn recordClSyncTarget(
        self: *NodeRuntime,
        head_hash: [32]u8,
        safe_hash: ?[32]u8,
        finalized_hash: ?[32]u8,
    ) void {
        self.cl_sync_head_hash = head_hash;
        self.cl_sync_safe_hash = safe_hash;
        self.cl_sync_finalized_hash = finalized_hash;
        self.cl_sync_target_active.store(true, .seq_cst);
    }

    pub fn clSyncTarget(self: *NodeRuntime) ?ClSyncTarget {
        if (!self.cl_sync_target_active.load(.seq_cst)) return null;
        return .{
            .head_hash = self.cl_sync_head_hash,
            .safe_hash = self.cl_sync_safe_hash,
            .finalized_hash = self.cl_sync_finalized_hash,
        };
    }

    pub const BlockJsonCache = struct {
        pub const capacity: usize = 8;

        pub const Entry = struct {
            block_hash: [32]u8 = [_]u8{0} ** 32,
            requests_hash: ?[32]u8 = null,
            full_txs: bool = false,
            execution_api_timestamps: bool = false,
            json: ?[]u8 = null,
        };

        entries: [capacity]Entry = [_]Entry{.{}} ** capacity,
        next_slot: usize = 0,

        pub fn clear(self: *BlockJsonCache, allocator: std.mem.Allocator) void {
            for (&self.entries) |*entry| {
                if (entry.json) |buf| allocator.free(buf);
                entry.* = .{};
            }
            self.next_slot = 0;
        }

        pub fn get(
            self: *const BlockJsonCache,
            block_hash: [32]u8,
            requests_hash: ?[32]u8,
            full_txs: bool,
            execution_api_timestamps: bool,
        ) ?[]const u8 {
            for (self.entries) |entry| {
                const json = entry.json orelse continue;
                if (entry.full_txs == full_txs and
                    entry.execution_api_timestamps == execution_api_timestamps and
                    std.mem.eql(u8, &entry.block_hash, &block_hash) and
                    optHashEqual(entry.requests_hash, requests_hash))
                {
                    return json;
                }
            }
            return null;
        }

        pub fn put(
            self: *BlockJsonCache,
            allocator: std.mem.Allocator,
            block_hash: [32]u8,
            requests_hash: ?[32]u8,
            full_txs: bool,
            execution_api_timestamps: bool,
            json_bytes: []const u8,
        ) !void {
            const copy = try allocator.dupe(u8, json_bytes);
            const slot = &self.entries[self.next_slot];
            self.next_slot = (self.next_slot + 1) % capacity;
            if (slot.json) |old| allocator.free(old);
            slot.* = .{
                .block_hash = block_hash,
                .requests_hash = requests_hash,
                .full_txs = full_txs,
                .execution_api_timestamps = execution_api_timestamps,
                .json = copy,
            };
        }

        fn optHashEqual(a: ?[32]u8, b: ?[32]u8) bool {
            if (a == null and b == null) return true;
            if (a != null and b != null) return std.mem.eql(u8, &a.?, &b.?);
            return false;
        }
    };

    pub fn init(allocator: std.mem.Allocator, config_opt: ?NodeConfig) !NodeRuntime {
        const config = config_opt orelse NodeConfig{};
        if (config.gpu_shadow and config.gpu_execute) return error.ConflictingGpuModes;
        if (config.gpu_execute and (config.gpu_min_calls == 0 or config.gpu_min_calls > 65536))
            return error.InvalidGpuMinimum;
        if (config.gpu_shadow or config.gpu_execute) {
            if (!zevm_build_options.gpu_metal) return error.GpuMetalNotBuilt;
            if (config.mode != .trusted or config.datadir != null or config.fork_url != null or
                config.evm_backend == .external or config.post_quantum.enable_pq_precompiles)
                return error.GpuRequiresLocalState;
        }
        if (config.fork_cache_dir) |dir| {
            if (!isValidForkCacheDir(dir)) return error.InvalidForkCacheDir;
        }
        if (config.datadir != null and (config.mode != .trusted or config.fork_url != null)) {
            return error.DataDirUnsupportedMode;
        }
        var rt = try initInMemory(allocator, config);
        if (config.datadir) |path| {
            errdefer rt.deinit();
            rt.datadir_lock = try datadir_lock.DatadirLock.acquire(path);
            if (comptime !light_only_build) {
                if (config.storage_engine == .flat_lsm) {
                    try runtime_full.attach(&rt, path, .{
                        .cache_mb = config.cache_mb,
                        .history_retention = config.history_retention,
                        .era1_dir = config.era1_dir,
                    });
                    if (comptime full_node_enabled) {
                        runtime_full.rewind.recoverFinalizedLayers(&rt) catch |err| {
                            // Never flush partially recovered state on the error path.
                            rt.full.?.flush_on_close = false;
                            return err;
                        };
                        try runtime_full.overrides.restoreHead(&rt);
                    }
                } else {
                    try runtime_disk.attach(&rt, path, .{ .history_retention = config.history_retention });
                }
            } else {
                try runtime_disk.attach(&rt, path, .{ .history_retention = config.history_retention });
            }
        }
        return rt;
    }

    /// Persists every state mutation and canonical block since the last call
    /// as one crash-safe batch. No-op without `--datadir`. Callers hold the
    /// runtime mutex (RPC dispatch, interval mining, P2P import).
    pub fn persistToDisk(self: *NodeRuntime) !void {
        if (comptime full_node_enabled) runtime_full.persistLocalHead(self) catch |err| {
            log.err(.startup, "datadir_persist_failed error={s}", .{@errorName(err)});
            return err;
        };
        const store = self.disk orelse return;
        runtime_disk.sync(self, store) catch |err| {
            log.err(.startup, "datadir_persist_failed error={s}", .{@errorName(err)});
            return err;
        };
    }

    /// Forces the next `--datadir` sync to perform a full account scan rather
    /// than relying on incremental Engine FCU diff tracking.
    pub fn invalidateDiskAccountTracking(self: *NodeRuntime) void {
        runtime_disk.invalidateAccounts(self);
    }

    fn initInMemory(allocator: std.mem.Allocator, config: NodeConfig) !NodeRuntime {
        const services = config.platform orelse platform_mod.native.defaultServices();
        // The light-only build serves light mode alone: comptime-null trusted
        // inputs so genesis files, chain import, and forking are never analyzed.
        if (comptime light_only_build) {
            if (config.mode != .light or config.fork_url != null or config.genesis_alloc_path != null or
                config.chain_rlp_path != null)
            {
                return error.ModeUnsupported;
            }
        }
        const fork_url: ?[]const u8 = if (comptime light_only_build) null else config.fork_url;
        const genesis_alloc_path: ?[]const u8 = if (comptime light_only_build) null else config.genesis_alloc_path;
        const chain_rlp_path: ?[]const u8 = if (comptime light_only_build) null else config.chain_rlp_path;

        if (config.mode == .light and !services.hasHttp() and config.light.proof_resolver == null) {
            return error.ModeUnsupported;
        }
        if (fork_url != null and !services.hasHttp() and config.fork_rpc_resolver == null) {
            return error.ModeUnsupported;
        }
        if ((config.fork_block_number != null or config.fork_block_hash != null) and fork_url == null) {
            return error.InvalidForkConfig;
        }
        if (config.coinbase_index >= DEFAULT_DEV_ACCOUNTS.len) {
            return error.InvalidCoinbaseIndex;
        }

        const owned_genesis_alloc_path = if (genesis_alloc_path) |path|
            try allocator.dupe(u8, path)
        else
            null;
        errdefer if (owned_genesis_alloc_path) |path| allocator.free(path);

        var light_state: ?LightModeState = if (config.mode == .light)
            try initLightModeState(allocator, config.light, services)
        else
            null;
        errdefer if (light_state) |*state| state.deinit(allocator);

        const runtime_chain_id = if (light_state) |state| state.engine.config.chain_id else config.chain_id;
        const default_hardfork_config = if (config.mode == .light)
            config.light.network.executionConfig()
        else
            defaultHardforkConfigForChainId(runtime_chain_id);
        var runtime_hardfork_config = config.hardfork_config orelse default_hardfork_config;
        // An out-of-order schedule silently resolves the wrong fork for some
        // blocks; reject it before any state is built.
        try hardfork_schedule.validateForkOrder(runtime_hardfork_config);

        const initial_fork_config: ?ForkConfig = if (comptime light_only_build) null else try allocForkConfig(allocator, if (config.mode == .trusted and fork_url != null) .{
            .url = fork_url.?,
            .block_number = config.fork_block_number,
            .block_hash = config.fork_block_hash,
            .follow = config.fork_follow,
            .cache_dir = config.fork_cache_dir,
        } else null);
        const chain_base_number: u64 = if (initial_fork_config) |fork| fork.block_number orelse 0 else 0;
        errdefer freeForkConfig(allocator, initial_fork_config);

        const owned_engine_sync_fallback_url = if (config.engine_sync_fallback_url) |url|
            try allocator.dupe(u8, url)
        else
            null;
        errdefer if (owned_engine_sync_fallback_url) |url| allocator.free(url);

        const fork_backend: ?*state_manager.ForkBackend = if (comptime light_only_build)
            null
        else
            try createForkBackend(allocator, initial_fork_config);
        errdefer destroyForkBackend(allocator, fork_backend);

        const storage_trie_cache = try allocator.create(block_builder.StorageTrieCache);
        storage_trie_cache.* = block_builder.StorageTrieCache.init(allocator);
        errdefer {
            storage_trie_cache.deinit();
            allocator.destroy(storage_trie_cache);
        }

        const engine_storage_trie_cache = try allocator.create(block_builder.StorageTrieCache);
        engine_storage_trie_cache.* = block_builder.StorageTrieCache.init(allocator);
        errdefer {
            engine_storage_trie_cache.deinit();
            allocator.destroy(engine_storage_trie_cache);
        }

        var state = try state_manager.StateManager.init(allocator, fork_backend);
        errdefer state.deinit();
        state.journaled_state.storage_cache.observer = storage_trie_cache.observer();

        const managed_accounts = genesis.DEV_ACCOUNTS;
        const default_coinbase = managed_accounts[config.coinbase_index].address;

        var genesis_header = genesis_alloc.HeaderConfig{};
        var genesis_extra_data: ?[]u8 = null;
        errdefer if (genesis_extra_data) |bytes| allocator.free(bytes);

        const genesis_account_count = if (genesis_alloc_path) |path| blk: {
            const loaded = try genesis_alloc.loadGenesisFile(allocator, &state, path);
            genesis_header = loaded.header;
            genesis_extra_data = genesis_header.extra_data;
            if (runtime_hardfork_config.deposit_contract_address == null) {
                runtime_hardfork_config.deposit_contract_address = loaded.deposit_contract_address;
            }
            break :blk loaded.account_count;
        } else blk: {
            // Seed deterministic dev accounts as the local writable overlay,
            // plus the canonical Cancun/Prague system contracts on a non-forked chain.
            try genesis.seedDevGenesisState(&state, &managed_accounts, config.initial_balance, fork_backend != null);
            break :blk managed_accounts.len;
        };
        // The first mined block needs this trie. Building it here instead of a
        // throwaway one hashes the dev accounts once. Every later round diffs all
        // accounts against it, so a changed account is still rehashed.
        var genesis_trie = account_trie_cache.AccountTrieCache.init(allocator);
        errdefer genesis_trie.deinit();
        // The light-only build never mines, so it leaves the incremental trie out.
        const seed_trie = !zevm_build_options.light_only_wasm and config.mode == .trusted and fork_backend == null and genesis_alloc_path == null and chain_rlp_path == null;
        const genesis_state_root = if (seed_trie)
            try block_builder.computeStateRootWithCaches(allocator, &state, .{ .account_trie_cache = &genesis_trie })
        else
            try block_builder.computeStateRoot(allocator, &state);
        if (genesis_alloc_path) |path| {
            const genesis_state_root_hex = std.fmt.bytesToHex(genesis_state_root, .lower);
            log.info(.startup, "genesis_allocation_loaded path={s} account_count={} state_root=0x{s}", .{
                path,
                genesis_account_count,
                &genesis_state_root_hex,
            });
        }
        const genesis_gas_limit = genesis_header.gas_limit orelse config.block_gas_limit;
        const genesis_fallback_coinbase = if (genesis_alloc_path != null)
            primitives.Address.ZERO_ADDRESS
        else
            default_coinbase;
        var owned_block_bodies = std.ArrayList(chain_import.OwnedBlockBody){};
        errdefer {
            clearOwnedBlockBodyList(allocator, &owned_block_bodies);
            owned_block_bodies.deinit(allocator);
        }

        var blockchain = try initBlockchainWithGenesis(
            allocator,
            runtime_chain_id,
            genesis_state_root,
            genesis_fallback_coinbase,
            genesis_gas_limit,
            genesis_header,
            runtime_hardfork_config,
            &owned_block_bodies,
            .{ .number = chain_base_number },
        );
        errdefer blockchain.deinit();
        if (config.expected_genesis_hash) |expected| {
            const built = blockchain.getCanonicalHash(0) orelse return error.GenesisHashMismatch;
            if (!std.mem.eql(u8, &built, &expected)) return error.GenesisHashMismatch;
        }

        var receipt_index = receipt_index_mod.ReceiptIndex.init(allocator);
        errdefer receipt_index.deinit(allocator);

        var log_index = log_index_mod.LogIndex.init();
        errdefer log_index.deinit(allocator);

        var startup_head_block_number: u64 = chain_base_number;
        var startup_head_block_timestamp: u64 = genesis_header.timestamp;
        var startup_base_fee = config.base_fee;
        const genesis_blob_fee = if (genesis_header.excess_blob_gas) |excess|
            blob_fee.blobBaseFeeAt(runtime_hardfork_config, 0, genesis_header.timestamp, excess)
        else
            config.blob_base_fee;
        var startup_blob_fee = genesis_blob_fee;
        if (chain_rlp_path) |path| {
            const stats = try chain_import.importChainFileWithOptions(allocator, &blockchain, &owned_block_bodies, path, .{
                .hardfork_config = runtime_hardfork_config,
            });
            const imported_head = (try blockchain.getBlockByNumber(stats.head_block_number)) orelse return error.ImportedChainHeadMissing;
            startup_head_block_number = imported_head.header.number;
            startup_head_block_timestamp = imported_head.header.timestamp;
            if (imported_head.header.base_fee_per_gas != null) {
                const child_fork = hardfork_schedule.resolveHardforkWithConfig(
                    runtime_hardfork_config,
                    imported_head.header.number + 1,
                    imported_head.header.timestamp + 1,
                );
                if (child_fork.isAtLeast(.LONDON)) {
                    startup_base_fee = block_builder.expectedBaseFeePerGas(&imported_head.header) catch imported_head.header.base_fee_per_gas.?;
                } else {
                    startup_base_fee = imported_head.header.base_fee_per_gas.?;
                }
            }
            if (imported_head.header.excess_blob_gas) |excess| {
                startup_blob_fee = blob_fee.blobBaseFeeAt(
                    runtime_hardfork_config,
                    imported_head.header.number,
                    imported_head.header.timestamp,
                    excess,
                );
            }
            const head_hash_hex = std.fmt.bytesToHex(stats.head_hash, .lower);
            const materialized = try materializeImportedChain(
                allocator,
                &state,
                &blockchain,
                &receipt_index,
                &log_index,
                runtime_chain_id,
                runtime_hardfork_config,
                config.blob_base_fee,
                stats.head_block_number,
            );
            if (materialized.stopped_block_number) |stopped_block_number| {
                const last_materialized = if (stopped_block_number > 0) stopped_block_number - 1 else 0;
                startup_head_block_number = last_materialized;
                if (last_materialized > 0) {
                    const last_block = (try blockchain.getBlockByNumber(last_materialized)) orelse return error.ImportedChainHeadMissing;
                    startup_head_block_timestamp = last_block.header.timestamp;
                    if (last_block.header.base_fee_per_gas != null) {
                        const partial_child_fork = hardfork_schedule.resolveHardforkWithConfig(
                            runtime_hardfork_config,
                            last_block.header.number + 1,
                            last_block.header.timestamp + 1,
                        );
                        if (partial_child_fork.isAtLeast(.LONDON)) {
                            startup_base_fee = block_builder.expectedBaseFeePerGas(&last_block.header) catch last_block.header.base_fee_per_gas.?;
                        } else {
                            startup_base_fee = last_block.header.base_fee_per_gas.?;
                        }
                    }
                    if (last_block.header.excess_blob_gas) |excess| {
                        startup_blob_fee = blob_fee.blobBaseFeeAt(
                            runtime_hardfork_config,
                            last_block.header.number,
                            last_block.header.timestamp,
                            excess,
                        );
                    }
                } else {
                    startup_head_block_timestamp = genesis_header.timestamp;
                    startup_base_fee = config.base_fee;
                    startup_blob_fee = genesis_blob_fee;
                }
                pruneCanonicalChainAboveStatic(&blockchain, last_materialized, stats.head_block_number);
                log.warn(.startup, "chain_rlp_imported path={s} block_count={} tx_count={} head_block_number={} head_hash=0x{s} state_materialized=partial materialized_blocks={} materialized_txs={} receipts_indexed={} logs_indexed={} stopped_block_number={} receipt_root_mismatches={} logs_bloom_mismatches={} state_root_mismatches={}", .{
                    path,
                    stats.block_count,
                    stats.transaction_count,
                    stats.head_block_number,
                    &head_hash_hex,
                    materialized.block_count,
                    materialized.transaction_count,
                    materialized.receipt_count,
                    materialized.log_count,
                    stopped_block_number,
                    materialized.receipt_root_mismatch_count,
                    materialized.logs_bloom_mismatch_count,
                    materialized.state_root_mismatch_count,
                });
            } else if (materialized.state_root_mismatch_count > 0) {
                return error.ChainRlpStateRootMismatch;
            } else {
                log.warn(.startup, "chain_rlp_imported path={s} block_count={} tx_count={} head_block_number={} head_hash=0x{s} state_materialized=true materialized_blocks={} materialized_txs={} receipts_indexed={} logs_indexed={} receipt_root_mismatches={} logs_bloom_mismatches={} state_root_mismatches={}", .{
                    path,
                    stats.block_count,
                    stats.transaction_count,
                    stats.head_block_number,
                    &head_hash_hex,
                    materialized.block_count,
                    materialized.transaction_count,
                    materialized.receipt_count,
                    materialized.log_count,
                    materialized.receipt_root_mismatch_count,
                    materialized.logs_bloom_mismatch_count,
                    materialized.state_root_mismatch_count,
                });
            }
        }

        var snapshots = std.AutoHashMap(u64, SnapshotEntry).init(allocator);
        errdefer snapshots.deinit();

        var rpc_filters = std.AutoHashMap(u64, RpcFilter).init(allocator);
        errdefer rpc_filters.deinit();

        var engine_payload_jobs = std.AutoHashMap(u64, EnginePayloadJob).init(allocator);
        errdefer engine_payload_jobs.deinit();

        var engine_invalid_payloads = std.AutoHashMap([32]u8, EngineInvalidPayloadRecord).init(allocator);
        errdefer engine_invalid_payloads.deinit();

        var impersonated_accounts = std.AutoHashMap(primitives.Address, bool).init(allocator);
        errdefer impersonated_accounts.deinit();

        const resolver: ?ForkRpcResolver = if (initial_fork_config != null) blk: {
            if (config.fork_rpc_resolver) |custom| {
                break :blk custom;
            }
            break :blk ForkRpcResolver{
                .context = null,
                .resolve = &resolveForkRpcViaHttp,
            };
        } else null;

        return .{
            .allocator = allocator,
            .platform = services,
            .gpu_shadow = if (config.gpu_execute)
                .{ .mode = .execute, .min_calls = config.gpu_min_calls }
            else if (config.gpu_shadow)
                .{}
            else
                null,
            .evm_backend = config.evm_backend,
            .inspector = config.inspector,
            .block_hooks = config.block_hooks,
            .fixture_cache = config.fixture_cache,
            .mode = config.mode,
            .light = light_state,
            .chain_id = runtime_chain_id,
            .initial_balance = config.initial_balance,
            .managed_accounts = managed_accounts,
            .default_coinbase = default_coinbase,
            .default_gas_price = config.gas_price,
            .default_base_fee = config.base_fee,
            .default_blob_base_fee = genesis_blob_fee,
            .default_max_priority_fee = config.max_priority_fee,
            .default_mining_config = config.mining_config,
            .hardfork_config = runtime_hardfork_config,
            .post_quantum = config.post_quantum,
            .coinbase = default_coinbase,
            .head_block_number = startup_head_block_number,
            .head_block_timestamp = startup_head_block_timestamp,
            .gas_price = config.gas_price,
            .base_fee = startup_base_fee,
            .blob_base_fee = startup_blob_fee,
            .max_priority_fee = config.max_priority_fee,
            .mining_config = config.mining_config,
            .pool = txpool.TransactionPool.init(allocator),
            .time_offset = 0,
            .next_block_timestamp = null,
            .block_timestamp_interval = null,
            .dev_runtime = dev_runtime_mod.DevRuntime.initWithCoinbaseAndBlockGasLimit(
                default_coinbase,
                genesis_gas_limit,
            ),
            .console_logs = console_log.ConsoleLogBuffer.init(allocator),
            .state = state,
            .reusable_evm = .{},
            .storage_trie_cache = storage_trie_cache,
            .account_trie_cache = genesis_trie,
            .blockchain = blockchain,
            .owned_block_bodies = owned_block_bodies,
            .genesis_alloc_path = owned_genesis_alloc_path,
            .genesis_extra_data = genesis_extra_data,
            .genesis_header = genesis_header,
            .legacy_fixture_chain = chain_rlp_path != null,
            .receipt_index = receipt_index,
            .log_index = log_index,
            .fork_config = initial_fork_config,
            .rebase_tracker = if (comptime light_only_build) null else try createTracker(allocator, initial_fork_config),
            .fork_backend = fork_backend,
            .fork_rpc_resolver = resolver,
            .chain_base_number = chain_base_number,
            .fork_header_status = if (initial_fork_config != null) .pending else .none,
            .engine_sync_fallback_url = owned_engine_sync_fallback_url,
            .snapshots = snapshots,
            .next_snapshot_id = 1,
            .rpc_filters = rpc_filters,
            .next_rpc_filter_id = 1,
            .engine_payload_jobs = engine_payload_jobs,
            .next_engine_payload_id = 1,
            .engine_safe_hash = null,
            .engine_finalized_hash = null,
            .engine_import_state = null,
            .engine_import_state_hash = null,
            .engine_storage_trie_cache = engine_storage_trie_cache,
            .engine_account_trie_cache = account_trie_cache.AccountTrieCache.init(allocator),
            .replay_state_cache = null,
            .replay_state_cache_number = null,
            .replay_state_cache_hash = null,
            .engine_invalid_payloads = engine_invalid_payloads,
            .pending_transaction_filter_events = .{},
            .impersonated_accounts = impersonated_accounts,
            .auto_impersonate_account = false,
            .runtime_mutex = .{},
            .interval_task = null,
            .interval_stop_requested = std.atomic.Value(bool).init(false),
            .light_sync_task = null,
            .light_sync_stop_requested = std.atomic.Value(bool).init(false),
        };
    }

    fn createTracker(allocator: std.mem.Allocator, fork: ?ForkConfig) !?*rebase_fork.RebaseTracker {
        const cfg = fork orelse return null;
        if (!cfg.follow) return null;
        const tracker = try allocator.create(rebase_fork.RebaseTracker);
        errdefer allocator.destroy(tracker);
        tracker.* = try rebase_fork.RebaseTracker.init(allocator, cfg.url, cfg.block_number orelse 0, true);
        return tracker;
    }
    fn destroyTracker(self: *NodeRuntime) void {
        if (self.rebase_tracker) |t| {
            t.deinit();
            self.allocator.destroy(t);
            self.rebase_tracker = null;
        }
    }
    fn emitForkChanged(self: *NodeRuntime) void {
        const cfg = self.fork_config;
        self.emitExEx(.{ .fork_changed = .{ .enabled = cfg != null, .url = if (cfg) |v| @constCast(v.url) else null, .block_number = if (cfg) |v| v.block_number else null, .follow = if (cfg) |v| v.follow else false } });
    }
    pub fn setChainId(self: *NodeRuntime, id: u64) void {
        const old = self.chain_id;
        self.chain_id = id;
        if (self.runtime_mutex.observing) self.runtime_mutex.chain_id = id;
        self.emitExEx(.{ .chain_id_changed = .{ .old_chain_id = old, .new_chain_id = id } });
    }
    pub fn setCoinbase(self: *NodeRuntime, address: primitives.Address) void {
        const old = self.coinbase;
        self.coinbase = address;
        self.dev_runtime.config.coinbase = address;
        if (self.runtime_mutex.observing) self.runtime_mutex.coinbase = address.bytes;
        self.emitExEx(.{ .coinbase_changed = .{ .old_coinbase = old.bytes, .new_coinbase = address.bytes } });
    }
    pub fn setBlockGasLimit(self: *NodeRuntime, limit: u64) void {
        const old = self.dev_runtime.config.block_gas_limit;
        self.dev_runtime.config.block_gas_limit = limit;
        self.dev_runtime.config.block_gas_limit_overridden = true;
        if (self.runtime_mutex.observing) self.runtime_mutex.gas_limit = limit;
        self.emitExEx(.{ .block_gas_limit_changed = .{ .old_gas_limit = old, .new_gas_limit = limit } });
    }
    pub fn dropTransaction(self: *NodeRuntime, hash: [32]u8) bool {
        if (self.runtime_mutex.observing) {
            if (self.pool.hash_index.get(hash)) |index| {
                const tx = self.pool.items()[index];
                _ = self.runtime_mutex.pool_before.remove(.{ .sender = tx.sender.bytes, .nonce = tx.nonce });
            }
        }
        if (!self.pool.removeByHash(hash)) return false;
        self.emitExEx(.{ .tx_pool_drop = .{ .tx_hash = hash, .reason = .dropped } });
        return true;
    }
    pub fn dropAllTransactions(self: *NodeRuntime) void {
        self.runtime_mutex.pool_before.clearRetainingCapacity();
        if (self.event_hub != null) for (self.pool.items()) |tx| self.emitExEx(.{ .tx_pool_drop = .{ .tx_hash = tx.hash, .reason = .dropped } });
        self.pool.clear();
    }
    pub fn emitExEx(self: *NodeRuntime, event: exex.Event) void {
        if (self.event_hub) |hub| hub.emit(event);
    }
    pub fn notifyNodeStarted(self: *NodeRuntime, host: []const u8, port: u16) void {
        self.emitExEx(.{ .node_started = .{ .mode = exex.ModeTag.from(self.mode), .chain_id = self.chain_id, .host = host, .port = port } });
    }
    pub fn notifyNodeStopping(self: *NodeRuntime) void {
        self.emitExEx(.{ .node_stopping = .{ .mode = exex.ModeTag.from(self.mode) } });
    }
    fn emitLightModeTransitions(self: *NodeRuntime) void {
        if (self.mode != .light or self.event_hub == null) return;
        const light = if (self.light) |*light| light else return;
        const status = light.effectiveStatus();
        const ready = light.ready();
        const previous = self.light_last_status orelse .syncing;
        if (previous != status) self.emitExEx(.{ .sync_status_changed = .{ .old_status = exex.SyncStatusTag.from(previous), .new_status = exex.SyncStatusTag.from(status), .ready = ready } });
        if (self.light_last_ready != ready) self.emitExEx(.{ .readiness_changed = .{ .ready = ready } });
        const accepted_checkpoint = if (light.engine.has_verified_store or ready) light.engine.lastCheckpoint() else null;
        if (accepted_checkpoint) |hash| {
            if (self.light_last_checkpoint == null or !std.mem.eql(u8, &self.light_last_checkpoint.?, &hash)) self.emitExEx(.{ .checkpoint_accepted = .{ .checkpoint = hash } });
        }
        const slots = [3]u64{ light.optimisticSlot(), light.safe_slot, light.finalizedSlot() };
        if (self.light_last_head_slots == null or !std.mem.eql(u64, &slots, &self.light_last_head_slots.?)) self.emitExEx(.{ .head_updated = .{ .optimistic_slot = slots[0], .safe_slot = slots[1], .finalized_slot = slots[2] } });
        self.light_last_head_slots = slots;
        self.light_last_checkpoint = accepted_checkpoint;
        self.light_last_ready = ready;
        self.light_last_status = status;
    }

    pub fn startBackgroundServices(self: *NodeRuntime) !void {
        self.background_started = true;
        if (self.rebase_tracker) |tracker| {
            if (tracker.follow and tracker.worker_thread == null) try tracker.startPolling(self, pollRebaseCallback);
        }
        self.emitLightModeTransitions();
        switch (self.mode) {
            .trusted => {
                if (self.interval_task != null) return;
                switch (self.mining_config) {
                    .interval => |interval| try self.startIntervalMiningTimer(interval.block_time),
                    .auto, .manual => {},
                }
            },
            .light => try self.startLightSyncThread(),
        }
    }

    /// Verifies EIP-4844/7594 blob sidecars through the injected `KzgVerifier`
    /// service when supplied, falling back to the node's native verifier.
    pub fn verifyBlobSidecars(
        self: *NodeRuntime,
        allocator: std.mem.Allocator,
        sidecars: []const tx_encoding.BlobSidecar,
    ) !void {
        if (self.platform.kzg_verifier) |verifier| {
            return verifier.verifyBlobSidecars(allocator, sidecars);
        }
        return self.blob_verifier.verify(allocator, sidecars);
    }

    pub fn setMiningConfig(self: *NodeRuntime, config: mining.MiningConfig) !void {
        const previous = self.mining_config;
        defer if (!std.meta.eql(previous, self.mining_config)) self.emitExEx(.{ .mining_mode_changed = .{ .mode = exex.MiningModeTag.from(self.mining_config), .interval_seconds = switch (self.mining_config) {
            .interval => |v| v.block_time,
            else => 0,
        } } });
        switch (config) {
            .interval => |interval| {
                if (interval.block_time == 0) {
                    self.stopIntervalMiningTimer();
                    self.mining_config = .manual;
                    return;
                }
                if (!self.platform.hasBackgroundExecution()) return error.ModeUnsupported;
                self.stopIntervalMiningTimer();
                self.mining_config = config;
                if (self.mode == .trusted) try self.startIntervalMiningTimer(interval.block_time);
            },
            .auto, .manual => {
                self.stopIntervalMiningTimer();
                self.mining_config = config;
            },
        }
    }

    fn startIntervalMiningTimer(self: *NodeRuntime, block_time: u64) !void {
        const scheduler = self.platform.scheduler orelse return error.ModeUnsupported;
        if (block_time == 0 or self.interval_task != null) return;
        self.interval_stop_requested.store(false, .seq_cst);
        const interval_ms = std.math.mul(u64, block_time, 1000) catch std.math.maxInt(u64);
        self.interval_task = scheduler.spawnPeriodic(interval_ms, self, intervalMiningTickCallback) catch return error.ModeUnsupported;
        log.info(.mining, "interval_mining_started block_time_seconds={}", .{block_time});
    }

    fn stopIntervalMiningTimer(self: *NodeRuntime) void {
        const handle = self.interval_task orelse return;
        self.interval_stop_requested.store(true, .seq_cst);
        if (self.platform.scheduler) |scheduler| {
            scheduler.cancel(handle);
        }
        self.interval_task = null;
        log.info(.mining, "interval_mining_stopped", .{});
    }

    fn intervalMiningTickCallback(ctx: ?*anyopaque) void {
        const self: *NodeRuntime = @ptrCast(@alignCast(ctx orelse return));
        if (!self.lockRuntimeUntilIntervalStop()) return;
        defer self.runtime_mutex.unlock();

        if (self.interval_stop_requested.load(.seq_cst)) return;
        const block_time: u64 = switch (self.mining_config) {
            .interval => |interval| interval.block_time,
            .auto, .manual => return,
        };
        if (block_time == 0) return;

        self.mineIntervalTick(block_time) catch |err| {
            log.err(.mining, "interval_mining_tick_failed block_time_seconds={} error={s}", .{ block_time, @errorName(err) });
            return;
        };
        self.invalidateDiskAccountTracking();
        // persistToDisk logs its own failure; the in-memory node keeps mining.
        self.persistToDisk() catch return;
    }

    fn lockRuntimeUntilIntervalStop(self: *NodeRuntime) bool {
        while (!self.interval_stop_requested.load(.seq_cst)) {
            if (self.runtime_mutex.tryLock()) return true;
            if (self.platform.scheduler) |scheduler| {
                scheduler.sleepMs(1);
            } else {
                return false;
            }
        }
        return false;
    }

    fn mineIntervalTick(self: *NodeRuntime, block_time: u64) !void {
        try self.requireStrictForkHeader();
        if (self.block_timestamp_interval != null) {
            return self.mineBlocksWithTimestampInterval(1, null);
        }

        const had_next_block_timestamp = self.next_block_timestamp != null;
        if (!had_next_block_timestamp) {
            const step = @max(block_time, 1);
            const next_timestamp = std.math.add(u64, self.head_block_timestamp, step) catch return error.InvalidParams;
            self.setNextBlockTimestamp(next_timestamp);
        }

        self.mineBlocks(1, block_time) catch |err| {
            if (!had_next_block_timestamp) {
                self.next_block_timestamp = null;
                self.dev_runtime.config.next_block_timestamp = null;
            }
            return err;
        };
    }

    fn startLightSyncThread(self: *NodeRuntime) !void {
        const scheduler = self.platform.scheduler orelse return error.ModeUnsupported;
        if (self.mode != .light) return error.NotLightMode;
        if (self.light_sync_task != null) return;

        self.light_sync_stop_requested.store(false, .seq_cst);
        self.light_sync_task = scheduler.spawnOnce(self, lightSyncTaskCallback) catch return error.ModeUnsupported;
        log.info(.consensus_sync, "light_sync_background_started", .{});
    }

    fn stopLightSyncThread(self: *NodeRuntime) void {
        const handle = self.light_sync_task orelse return;
        // Request cancellation before joining so the background startup-sync loop
        // short-circuits at the next step boundary instead of starting further
        // blocking network work, mirroring stopIntervalMiningTimer's stop flag.
        self.light_sync_stop_requested.store(true, .seq_cst);
        if (self.platform.scheduler) |scheduler| {
            scheduler.cancel(handle);
        }
        self.light_sync_task = null;
        log.info(.consensus_sync, "light_sync_background_stopped", .{});
    }

    fn lightSyncTaskCallback(ctx: ?*anyopaque) void {
        const self: *NodeRuntime = @ptrCast(@alignCast(ctx orelse return));
        self.lightSyncStartupLoop();
    }

    fn lightSyncStartupLoop(self: *NodeRuntime) void {
        self.runLightStartupSyncDetached() catch |err| {
            self.runtime_mutex.lock();
            if (self.light) |*light| {
                light.engine.status = .err;
                self.emitLightModeTransitions();
            }
            self.runtime_mutex.unlock();
            log.err(.consensus_sync, "light_sync_background_failed error={s}", .{@errorName(err)});
        };
        // Follows the verified head and recovers from `error` until stopped.
        light_follow.run(self);
    }

    fn runLightStartupSyncDetached(self: *NodeRuntime) !void {
        const StartupSnapshot = struct {
            engine: consensus_sync.ConsensusSyncEngine,
            startup_checkpoint: [32]u8,
            checkpoint_source: CheckpointSource,
        };

        if (self.light_sync_stop_requested.load(.seq_cst)) return error.Canceled;

        const startup_snapshot: StartupSnapshot = blk: {
            self.runtime_mutex.lock();
            defer self.runtime_mutex.unlock();
            const light = if (self.light) |*state| state else return error.NotLightMode;
            break :blk .{
                .engine = light.engine,
                .startup_checkpoint = light.startup_checkpoint,
                .checkpoint_source = light.checkpoint_source,
            };
        };

        var engine = startup_snapshot.engine;
        var backoff_ms: u64 = LIGHT_STARTUP_RETRY_MIN_MS;
        var attempt: u32 = 1;
        while (true) : (attempt += 1) {
            engine = startup_snapshot.engine;
            if (engine.sync(self.allocator, startup_snapshot.startup_checkpoint, .{
                .source = startup_snapshot.checkpoint_source.name(),
            })) |_| break else |err| {
                if (err == error.OutOfMemory) return err;
                log.warn(.consensus_sync, "light_sync_startup_retry attempt={} backoff_ms={} error={s}", .{
                    attempt,
                    backoff_ms,
                    @errorName(err),
                });
                if (!self.sleepUnlessLightSyncStopped(backoff_ms)) return error.Canceled;
                backoff_ms = @min(backoff_ms * 2, LIGHT_STARTUP_RETRY_MAX_MS);
            }
        }

        // Cancellation may have been requested while the blocking sync above ran;
        // skip committing the result so deinit can join promptly.
        if (self.light_sync_stop_requested.load(.seq_cst)) return error.Canceled;

        const safe_slot = engine.verifiedFinalizedSlot();
        const head_block_number = engine.store.optimistic_header.execution.block_number;

        self.runtime_mutex.lock();
        defer self.runtime_mutex.unlock();

        const light = if (self.light) |*state| state else return error.NotLightMode;
        defer self.emitLightModeTransitions();
        light.engine = engine;
        light.safe_slot = safe_slot;
        self.head_block_number = head_block_number;
        try light.recordCurrentHeads(self.allocator);
        light.persistLatestCheckpoint(self.allocator);
        log.info(.consensus_sync, "light_sync_background_completed head_block_number={} safe_slot={}", .{
            head_block_number,
            safe_slot,
        });
    }

    /// Sleeps `total_ms` in short slices so a stop request is honored within
    /// LIGHT_STARTUP_RETRY_POLL_MS. Returns false once a stop is requested.
    fn sleepUnlessLightSyncStopped(self: *NodeRuntime, total_ms: u64) bool {
        var remaining = total_ms;
        while (remaining > 0) {
            if (self.light_sync_stop_requested.load(.seq_cst)) return false;
            const slice: u64 = @min(remaining, LIGHT_STARTUP_RETRY_POLL_MS);
            if (self.platform.scheduler) |scheduler| {
                scheduler.sleepMs(slice);
            }
            remaining -= slice;
        }
        return !self.light_sync_stop_requested.load(.seq_cst);
    }

    pub fn isLightReady(self: *const NodeRuntime) bool {
        const light = self.light orelse return false;
        return light.ready();
    }

    pub fn lightStatus(self: *const NodeRuntime) consensus_sync.SyncStatus {
        const light = self.light orelse return .err;
        return light.effectiveStatus();
    }

    pub fn lightCheckpointSource(self: *const NodeRuntime) ?CheckpointSource {
        const light = self.light orelse return null;
        return light.checkpoint_source;
    }

    pub fn lightNetwork(self: *const NodeRuntime) ?LightNetwork {
        const light = self.light orelse return null;
        return light.network;
    }

    pub fn lightLastCheckpoint(self: *const NodeRuntime) ?[32]u8 {
        const light = self.light orelse return null;
        return light.engine.lastCheckpoint();
    }

    pub fn lightOptimisticSlot(self: *const NodeRuntime) u64 {
        const light = self.light orelse return 0;
        return light.optimisticSlot();
    }

    pub fn lightSafeSlot(self: *const NodeRuntime) u64 {
        const light = self.light orelse return 0;
        return light.safe_slot;
    }

    pub fn lightFinalizedSlot(self: *const NodeRuntime) u64 {
        const light = self.light orelse return 0;
        return light.finalizedSlot();
    }

    pub fn startLightSync(self: *NodeRuntime) !void {
        defer self.emitLightModeTransitions();
        const light = if (self.light) |*state| state else return error.NotLightMode;
        try light.engine.sync(self.allocator, light.startup_checkpoint, .{
            .source = light.checkpoint_source.name(),
        });
        light.safe_slot = light.finalizedSlot();
        self.head_block_number = light.engine.store.optimistic_header.execution.block_number;
        try light.recordCurrentHeads(self.allocator);
        light.persistLatestCheckpoint(self.allocator);
    }

    pub fn advanceLightSync(self: *NodeRuntime) !void {
        defer self.emitLightModeTransitions();
        const light = if (self.light) |*state| state else return error.NotLightMode;
        const previous_head = light.optimisticHead();
        // Publish consensus, safe slot, and retained heads together. An
        // endpoint can fail after the engine has applied a finality update.
        var engine = light.engine;
        engine.advance(self.allocator) catch |err| {
            light.engine.active_endpoint = engine.active_endpoint;
            light.engine.consecutive_advance_failures = engine.consecutive_advance_failures;
            return err;
        };
        try light.retained_heads.ensureUnusedCapacity(self.allocator, 2);
        light.engine = engine;
        light.safe_slot = light.finalizedSlot();
        self.head_block_number = light.engine.store.optimistic_header.execution.block_number;
        try light.recordCurrentHeads(self.allocator);
        light.persistLatestCheckpoint(self.allocator);
        if (comptime !light_only_build) light_subscriptions.publishAdvance(self, previous_head);
    }

    pub fn refreshLightSyncForRequest(self: *NodeRuntime) !void {
        if (comptime light_only_build) return;
        defer self.emitLightModeTransitions();
        const light = if (self.light) |*state| state else return error.NotLightMode;
        if (!light.advance_on_request) return;
        _ = light_follow.recoverIfDue(self);
        if (!light.ready()) return;
        // A verified store already exists: a failed advance (beacon API
        // timeout, transient HTTP error) must not take reads offline. Serve
        // from the last verified heads and retry on the next request.
        self.advanceLightSync() catch |err| {
            if (err == error.OutOfMemory) return err;
            log.warn(.consensus_sync, "light_sync_refresh_failed_serving_verified_store error={s}", .{@errorName(err)});
        };
    }

    pub fn refreshLightSyncForStatus(self: *NodeRuntime) void {
        if (comptime light_only_build) return;
        defer self.emitLightModeTransitions();
        const light = if (self.light) |*state| state else return;
        if (!light.advance_on_request) return;
        _ = light_follow.recoverIfDue(self);
        if (!light.ready()) return;
        self.advanceLightSync() catch |err| {
            log.debug(.consensus_sync, "light_sync_status_refresh_failed error={s}", .{@errorName(err)});
        };
    }

    pub fn resolveLightReadHead(self: *const NodeRuntime, selector: LightReadSelector) !LightReadHead {
        const light = if (self.light) |*state| state else return error.NotLightMode;
        return switch (selector) {
            .latest => light.optimisticHead(),
            .safe => light.safe_head,
            .finalized => light.finalizedHead(),
            .earliest => light.findRetainedHead(0) orelse error.ProofVerifyFailed,
            .number => |block_number| blk: {
                if (block_number == 0) {
                    if (light.findRetainedHead(0)) |head| break :blk head;
                    break :blk error.ProofVerifyFailed;
                }
                const optimistic = light.optimisticHead();
                if (block_number == optimistic.block_number) break :blk optimistic;
                if (block_number == light.safe_head.block_number) break :blk light.safe_head;
                const finalized = light.finalizedHead();
                if (block_number == finalized.block_number) break :blk finalized;
                if (light.findRetainedHead(block_number)) |head| break :blk head;
                const execution = optimistic.execution orelse return error.ProofVerifyFailed;
                break :blk .fromExecution(try light_history.resolve(
                    self.allocator,
                    light.proof_source,
                    &execution,
                    self.hardforkAt(execution.block_number, execution.timestamp),
                    block_number,
                    LIGHT_RETAINED_HISTORY_BACKTRACK,
                ));
            },
        };
    }

    pub fn resolveLightReadHeadByHash(self: *const NodeRuntime, hash: [32]u8) ?LightReadHead {
        const light = if (self.light) |*state| state else return null;
        const optimistic = light.optimisticHead();
        if (optimistic.matchesHash(hash)) return optimistic;
        if (light.safe_head.matchesHash(hash)) return light.safe_head;
        const finalized = light.finalizedHead();
        if (finalized.matchesHash(hash)) return finalized;
        for (light.retained_heads.items) |head| {
            if (head.matchesHash(hash)) return head;
        }
        return null;
    }

    pub fn resolveLightBlockHash(self: *const NodeRuntime, hash: [32]u8) !LightReadHead {
        if (self.resolveLightReadHeadByHash(hash)) |head| return head;
        const light = if (self.light) |*state| state else return error.NotLightMode;
        const anchor = light.engine.store.optimistic_header.execution;
        return .fromExecution(try light_history.resolveByHash(
            self.allocator,
            light.proof_source,
            &anchor,
            self.hardforkAt(anchor.block_number, anchor.timestamp),
            hash,
            LIGHT_RETAINED_HISTORY_BACKTRACK,
        ));
    }

    pub fn lightGetBalance(self: *NodeRuntime, selector: LightReadSelector, address: primitives.Address) !u256 {
        const light = if (self.light) |*state| state else return error.NotLightMode;
        const head = try self.resolveLightReadHead(selector);
        const block_tag = try std.fmt.allocPrint(self.allocator, "0x{x}", .{head.block_number});
        defer self.allocator.free(block_tag);
        return light_proof.readBalance(self.allocator, light.proof_source, head.state_root, address, block_tag);
    }

    pub fn lightGetNonce(self: *NodeRuntime, selector: LightReadSelector, address: primitives.Address) !u64 {
        const light = if (self.light) |*state| state else return error.NotLightMode;
        const head = try self.resolveLightReadHead(selector);
        const block_tag = try std.fmt.allocPrint(self.allocator, "0x{x}", .{head.block_number});
        defer self.allocator.free(block_tag);
        return light_proof.readTransactionCount(self.allocator, light.proof_source, head.state_root, address, block_tag);
    }

    pub fn lightGetCode(self: *NodeRuntime, selector: LightReadSelector, address: primitives.Address) ![]u8 {
        const light = if (self.light) |*state| state else return error.NotLightMode;
        const head = try self.resolveLightReadHead(selector);
        const block_tag = try std.fmt.allocPrint(self.allocator, "0x{x}", .{head.block_number});
        defer self.allocator.free(block_tag);
        return light_proof.readCode(self.allocator, light.proof_source, head.state_root, address, block_tag);
    }

    pub fn lightGetStorage(self: *NodeRuntime, selector: LightReadSelector, address: primitives.Address, slot: u256) !u256 {
        const light = if (self.light) |*state| state else return error.NotLightMode;
        const head = try self.resolveLightReadHead(selector);
        const block_tag = try std.fmt.allocPrint(self.allocator, "0x{x}", .{head.block_number});
        defer self.allocator.free(block_tag);
        return light_proof.readStorage(self.allocator, light.proof_source, head.state_root, address, slot, block_tag);
    }

    pub fn setLightSyncProgress(
        self: *NodeRuntime,
        status: consensus_sync.SyncStatus,
        optimistic_slot: u64,
        safe_slot: u64,
        finalized_slot: u64,
        latest_block_number: u64,
    ) !void {
        defer self.emitLightModeTransitions();
        const light = if (self.light) |*state| state else return error.NotLightMode;
        light.engine.status = status;
        light.engine.store.optimistic_header.beacon.slot = optimistic_slot;
        light.engine.store.finalized_header.beacon.slot = finalized_slot;
        light.safe_slot = safe_slot;
        light.engine.store.optimistic_header.execution.block_number = latest_block_number;
        self.head_block_number = latest_block_number;
        try light.recordCurrentHeads(self.allocator);
    }

    pub fn recordLightReadHead(self: *NodeRuntime, head: LightReadHead) !void {
        const light = if (self.light) |*state| state else return error.NotLightMode;
        try light.recordRetainedHead(self.allocator, head, self.head_block_number);
    }

    pub fn setLightSafeReadHead(self: *NodeRuntime, head: LightReadHead) !void {
        defer self.emitLightModeTransitions();
        const light = if (self.light) |*state| state else return error.NotLightMode;
        light.safe_head = head;
        try light.recordRetainedHead(self.allocator, head, self.head_block_number);
    }

    pub fn effectiveCurrentTime(self: *const NodeRuntime) u64 {
        const effective = @as(i128, self.platform.clock.nowUnixSeconds()) + self.time_offset;
        if (effective <= 0) return 0;
        if (effective > std.math.maxInt(u64)) return std.math.maxInt(u64);
        return @intCast(effective);
    }

    pub fn hardforkAt(self: *const NodeRuntime, block_number: u64, timestamp: u64) guillotine_mini.Hardfork {
        return hardfork_schedule.resolveHardforkWithConfig(self.hardfork_config, block_number, timestamp);
    }

    pub fn hardforkForBlockContext(self: *const NodeRuntime, block_ctx: guillotine_mini.BlockContext) guillotine_mini.Hardfork {
        return self.hardforkAt(block_ctx.block_number, block_ctx.block_timestamp);
    }

    pub fn pendingHardfork(self: *const NodeRuntime) guillotine_mini.Hardfork {
        const block_number = self.head_block_number +| 1;
        const timestamp = self.pendingBlockTimestamp();
        return self.hardforkAt(block_number, timestamp);
    }

    pub fn pendingBlockTimestamp(self: *const NodeRuntime) u64 {
        const minimum = self.head_block_timestamp +| 1;
        if (self.next_block_timestamp) |timestamp| {
            return @max(minimum, timestamp);
        }
        if (self.block_timestamp_interval) |interval| {
            return self.head_block_timestamp +| @max(interval, 1);
        }
        return @max(minimum, self.effectiveCurrentTime());
    }

    pub fn increaseTime(self: *NodeRuntime, seconds: u64) !u64 {
        const next_offset = std.math.add(i128, self.time_offset, @as(i128, seconds)) catch return error.InvalidParams;
        if (next_offset > std.math.maxInt(u64)) return error.InvalidParams;
        self.time_offset = next_offset;
        self.emitTimeAdjusted(std.math.cast(i64, seconds));
        if (next_offset < 0) return 0;
        return @intCast(next_offset);
    }

    pub fn setTime(self: *NodeRuntime, timestamp: u64) !u64 {
        const old_offset = self.time_offset;
        self.time_offset = @as(i128, timestamp) - @as(i128, self.platform.clock.nowUnixSeconds());
        self.emitTimeAdjusted(std.math.cast(i64, self.time_offset - old_offset));
        return timestamp;
    }

    pub fn setNextBlockTimestamp(self: *NodeRuntime, timestamp: u64) void {
        self.next_block_timestamp = timestamp;
        self.dev_runtime.config.next_block_timestamp = timestamp;
        self.emitTimeAdjusted(null);
    }

    pub fn setBlockTimestampInterval(self: *NodeRuntime, seconds: u64) void {
        self.block_timestamp_interval = seconds;
        self.emitTimeAdjusted(null);
    }

    pub fn removeBlockTimestampInterval(self: *NodeRuntime) void {
        self.block_timestamp_interval = null;
        self.emitTimeAdjusted(null);
    }

    fn emitTimeAdjusted(self: *NodeRuntime, delta: ?i64) void {
        self.emitExEx(.{ .time_adjusted = .{ .next_timestamp = self.next_block_timestamp, .interval_seconds = self.block_timestamp_interval, .delta_seconds = delta } });
    }
    pub fn nextBlockTimestamp(self: *NodeRuntime, parent_timestamp: u64) !u64 {
        const minimum = std.math.add(u64, parent_timestamp, 1) catch return error.InvalidParams;
        if (self.next_block_timestamp) |timestamp| {
            if (timestamp < minimum) return error.InvalidParams;
            self.next_block_timestamp = null;
            self.dev_runtime.config.next_block_timestamp = null;
            return timestamp;
        }
        return @max(minimum, self.effectiveCurrentTime());
    }

    pub fn setAutomine(self: *NodeRuntime, enabled: bool) !void {
        try self.setMiningConfig(if (enabled) .auto else .manual);
    }

    pub fn setIntervalMining(self: *NodeRuntime, seconds: u64) !void {
        var coordinator = miningCoordinatorFromConfig(self.mining_config);
        defer coordinator.deinit(self.allocator);

        coordinator.setIntervalMining(seconds);
        try self.setMiningConfig(miningConfigFromCoordinator(coordinator));
    }

    // Keep independent bytecode and storage maps. Fork misses in either view
    // resolve through the same pinned backend as the original block.
    fn copyOverlay(allocator: std.mem.Allocator, state: *state_manager.StateManager) !state_manager.StateManager {
        const journal = &state.journaled_state;
        var copy = try state_manager.StateManager.init(allocator, journal.fork_backend);
        errdefer copy.deinit();
        const target = &copy.journaled_state;
        try target.account_cache.cache.ensureTotalCapacity(journal.account_cache.cache.count());
        try target.contract_cache.cache.ensureTotalCapacity(journal.contract_cache.cache.count());
        var cleared = state.clearedStorageAccounts();
        while (cleared.next()) |address| try target.cleared_storage_accounts.mark(address.*);
        if (comptime state_manager.state_backend_enabled) {
            var deleted = state.deletedAccounts();
            while (deleted.next()) |address| try target.deleted_accounts.mark(address.*);
        }
        var accounts = state.accountIterator();
        while (accounts.next()) |account| try copy.journaled_state.putAccount(account.key_ptr.*, account.value_ptr.*);
        var code = journal.contract_cache.cache.iterator();
        while (code.next()) |item| {
            try copy.setCode(item.key_ptr.*, item.value_ptr.*);
            if (journal.contract_cache.cached_code_hashes.get(item.key_ptr.*)) |hash| {
                try target.contract_cache.cached_code_hashes.put(item.key_ptr.*, hash);
            }
        }
        var storage = journal.storage_cache.cache.iterator();
        while (storage.next()) |item| {
            // An empty storage map still contributes a leaf to the account trie.
            const empty = std.AutoHashMap(u256, u256).init(allocator);
            try target.storage_cache.cache.put(item.key_ptr.*, empty);
            try target.storage_cache.cache.getPtr(item.key_ptr.*).?.ensureTotalCapacity(item.value_ptr.count());
            var slots = item.value_ptr.iterator();
            while (slots.next()) |slot| try copy.setStorage(item.key_ptr.*, slot.key_ptr.*, slot.value_ptr.*);
        }
        return copy;
    }
    fn collectChanges(allocator: std.mem.Allocator, before: *state_manager.StateManager, after: *state_manager.StateManager) ![]exex.StateChangeEvent {
        var addresses = std.AutoHashMap(primitives.Address, void).init(allocator);
        defer addresses.deinit();
        var slots = std.AutoHashMap(rebase_fork.StorageSlotKey, void).init(allocator);
        defer slots.deinit();
        for ([_]*state_manager.StateManager{ before, after }) |state| {
            const journal = &state.journaled_state;
            var accounts = journal.account_cache.cache.keyIterator();
            while (accounts.next()) |addr| try addresses.put(addr.*, {});
            var codes = journal.contract_cache.cache.keyIterator();
            while (codes.next()) |addr| try addresses.put(addr.*, {});
            var storage = journal.storage_cache.cache.iterator();
            while (storage.next()) |item| {
                var keys = item.value_ptr.keyIterator();
                while (keys.next()) |key| try slots.put(.{ .address = item.key_ptr.bytes, .slot = key.* }, {});
            }
        }
        var changes: std.ArrayList(exex.StateChangeEvent) = .empty;
        var it = addresses.keyIterator();
        while (it.next()) |addr| {
            const old = try before.journaled_state.getAccount(addr.*);
            const new = try after.journaled_state.getAccount(addr.*);
            if (old.balance != new.balance) try changes.append(allocator, .{ .address = addr.bytes, .field = .balance, .old_u256 = old.balance, .new_u256 = new.balance });
            if (old.nonce != new.nonce) try changes.append(allocator, .{ .address = addr.bytes, .field = .nonce, .old_u256 = old.nonce, .new_u256 = new.nonce });
            if (before.journaled_state.contract_cache.get(addr.*) != null or after.journaled_state.contract_cache.get(addr.*) != null) {
                const old_code = try before.getCode(addr.*);
                const new_code = try after.getCode(addr.*);
                if (!std.mem.eql(u8, old_code, new_code)) try changes.append(allocator, .{ .address = addr.bytes, .field = .code, .old_bytes = @constCast(old_code), .new_bytes = @constCast(new_code) });
            }
        }
        var keys = slots.keyIterator();
        while (keys.next()) |key| {
            const address = primitives.Address{ .bytes = key.address };
            const old = try before.getStorage(address, key.slot);
            const new = try after.getStorage(address, key.slot);
            if (old != new) try changes.append(allocator, .{ .address = key.address, .field = .storage, .storage_slot = key.slot, .old_u256 = old, .new_u256 = new });
        }
        return changes.items;
    }

    fn executeRecordedTx(
        self: *NodeRuntime,
        arena: std.mem.Allocator,
        state: *state_manager.StateManager,
        pooled: txpool.PooledTransaction,
        ctx: guillotine_mini.BlockContext,
        access: *rebase_fork.TxAccessSet,
    ) !primitives.Receipt.Receipt {
        const tx = try executionTransactionFromPooled(arena, pooled);
        var logs = console_log.ConsoleLogBuffer.init(arena);
        defer logs.deinit();
        var adapter = host_adapter.HostAdapter{ .state = state, .console_logs = &logs };
        var observer = RebaseAccessObserver{ .access = access, .allocator = arena };
        for (tx.access_list orelse &.{}) |item| {
            try access.recordAccountRead(arena, item.address.bytes);
            for (item.storage_keys) |key| try access.recordStorageRead(arena, item.address.bytes, std.mem.readInt(u256, &key, .big));
        }
        return tx_processor.processTransactionWithOptions(self.allocator, state, adapter.hostInterface(), tx.caller, tx.tx, ctx, .{
            .backend = .{ .external = .{ .context = &observer, .execute = RebaseAccessObserver.execute } },
            .access_list = tx.access_list,
            .authorization_list = tx.authorization_list,
            .receipt_type = tx.receipt_type,
            .max_fee_per_gas = tx.max_fee_per_gas,
            .max_priority_fee_per_gas = tx.max_priority_fee_per_gas,
            .blob_gas_used = tx.blob_gas_used,
            .blob_gas_price = if (tx.blob_gas_used != null) ctx.blob_base_fee else null,
            .max_fee_per_blob_gas = tx.max_fee_per_blob_gas,
            .blob_versioned_hashes = tx.blob_versioned_hashes,
            .hardfork_override = self.hardforkForBlockContext(ctx),
            .canonical_tx_hash = pooled.hash,
            .pq_precompiles = self.post_quantum.enable_pq_precompiles,
        });
    }
    fn captureEntry(
        self: *NodeRuntime,
        arena: std.mem.Allocator,
        before: *state_manager.StateManager,
        after: *state_manager.StateManager,
        pooled: txpool.PooledTransaction,
        receipt: primitives.Receipt.Receipt,
        ctx: guillotine_mini.BlockContext,
        access: *const rebase_fork.TxAccessSet,
    ) !rebase_fork.LocalTxEntry {
        const a = self.allocator;
        var entry = rebase_fork.LocalTxEntry{
            .tx_hash = pooled.hash,
            .caller = pooled.sender,
            .raw_tx = if (pooled.raw.len != 0) try a.dupe(u8, pooled.raw) else try tx_encoding.encodeLegacyTransactionEnvelope(a, executionTransactionBaseFromPooled(pooled).tx),
            .access_set = .{},
            .cached_gas_used = @intCast(receipt.gas_used),
            .cached_status = if (receipt.status) |status| status.success else true,
            .original_block_number = ctx.block_number,
        };
        errdefer entry.deinit(a);
        entry.access_set = try access.clone(a);
        const set = &entry.access_set;
        try set.recordAccountRead(a, pooled.sender.bytes);
        try set.recordAccountWrite(a, pooled.sender.bytes);
        if (pooled.to orelse receipt.contract_address) |to| {
            try set.recordAccountRead(a, to.bytes);
            try set.recordAccountWrite(a, to.bytes);
        }
        try set.recordAccountWrite(a, ctx.block_coinbase.bytes);
        const changes = try collectChanges(arena, before, after);
        for (changes) |change| {
            try set.recordAccountWrite(a, change.address);
            if (change.storage_slot) |slot| {
                try set.recordStorageWrite(a, change.address, slot);
                try entry.cached_storage_deltas.append(a, .{ .address = change.address, .slot = slot, .value = change.new_u256.? });
            }
        }
        for (set.accounts_written.items) |bytes| {
            const addr = primitives.Address{ .bytes = bytes };
            const account = try after.journaled_state.getAccount(addr);
            try entry.cached_account_deltas.ensureUnusedCapacity(a, 1);
            entry.cached_account_deltas.appendAssumeCapacity(.{ .address = bytes, .balance = account.balance, .nonce = account.nonce, .code = try a.dupe(u8, try after.getCode(addr)) });
        }
        return entry;
    }

    /// Base fee of the block `coordinator` mines next, including the
    /// `setNextBlockBaseFeePerGas` override, so pool selection ranks
    /// transactions by the tip they pay in that block.
    fn nextMinedBlockBaseFee(self: *NodeRuntime, coordinator: *const mining_coordinator.MiningCoordinator) u256 {
        const options = mining_coordinator.MiningBlockOptions{ .dev_runtime = &self.dev_runtime };
        return block_builder.blockContextWithEnvironmentOverrides(
            &self.dev_runtime,
            coordinator.blockContext(options),
        ).block_base_fee;
    }

    pub fn mineBlocks(self: *NodeRuntime, count: u64, interval: u64) !void {
        self.runtime_mutex.lock();
        defer self.runtime_mutex.unlock();
        if (count == 0) return;
        try self.requireStrictForkHeader();

        const had_next_block_timestamp = self.next_block_timestamp != null;
        const first_timestamp = try self.nextBlockTimestamp(self.head_block_timestamp);
        errdefer {
            if (had_next_block_timestamp) {
                self.next_block_timestamp = first_timestamp;
                self.dev_runtime.config.next_block_timestamp = first_timestamp;
            }
        }

        // Validate the last timestamp before committing any block in the batch.
        const span = std.math.mul(u64, count - 1, @max(interval, 1)) catch return error.InvalidParams;
        _ = std.math.add(u64, first_timestamp, span) catch return error.InvalidParams;

        var coordinator = miningCoordinatorFromRuntime(self);
        defer coordinator.deinit(self.allocator);
        coordinator.current_timestamp = first_timestamp;

        var adapter = host_adapter.HostAdapter{ .state = &self.state, .console_logs = &self.console_logs };
        var i: u64 = 0;
        while (i < count) : (i += 1) {
            if (i > 0 and interval > 0) {
                coordinator.current_timestamp = std.math.add(u64, coordinator.current_timestamp, interval - 1) catch return error.InvalidParams;
            }

            const ready = try self.pool.getReadyAtBaseFee(self.allocator, self.nextMinedBlockBaseFee(&coordinator));
            defer self.allocator.free(ready);

            // Decoded access/authorization lists live until this block is built;
            // the coordinator clears pending_txs inside mineBlockWithOptions.
            var tx_arena = std.heap.ArenaAllocator.init(self.allocator);
            defer tx_arena.deinit();
            errdefer coordinator.pending_txs.clearRetainingCapacity();
            for (ready) |pooled| {
                try coordinator.pending_txs.append(
                    self.allocator,
                    try NodeRuntime.executionTransactionFromPooled(tx_arena.allocator(), pooled),
                );
            }

            var block_options = mining_coordinator.MiningBlockOptions{
                .gpu_shadow = if (self.gpu_shadow) |*shadow| shadow else null,
                .prevrandao = coordinator.next_prevrandao,
                .dev_runtime = &self.dev_runtime,
                .skip_invalid_transactions = true,
                .require_system_contracts = self.genesis_alloc_path != null,
                .backend = self.evm_backend,
                .inspector = self.inspector,
                .block_hooks = self.block_hooks,
                .reusable_evm = &self.reusable_evm,
                .storage_trie_cache = self.storage_trie_cache,
                .account_trie_cache = &self.account_trie_cache,
            };
            const parent_hash = self.blockchain.getCanonicalHash(self.head_block_number) orelse return error.MissingParentBlock;
            const parent_block = self.blockchain.getBlockLocal(parent_hash) orelse return error.MissingParentBlock;
            var mine_full_hook_ctx: if (full_node_enabled) runtime_full.PreviewRootHookCtx else void = undefined;
            if (comptime full_node_enabled) {
                if (self.full) |host| {
                    const mine_fork = self.hardforkAt(parent_block.header.number + 1, coordinator.current_timestamp);
                    mine_full_hook_ctx = .{
                        .host = host,
                        .parent_hash = parent_hash,
                        .prune_empty = mine_fork.isAtLeast(.SPURIOUS_DRAGON),
                    };
                    block_options.state_root_hook = mine_full_hook_ctx.hook();
                }
            }
            const parent_fork = self.hardforkAt(parent_block.header.number, parent_block.header.timestamp);
            coordinator.parent_blob_fees = if (parent_fork.isAtLeast(.CANCUN)) .{
                .excess = parent_block.header.excess_blob_gas orelse 0,
                .used = parent_block.header.blob_gas_used orelse 0,
                .base_fee = parent_block.header.base_fee_per_gas orelse 0,
            } else .{
                .excess = 0,
                .used = 0,
                .base_fee = parent_block.header.base_fee_per_gas orelse 0,
            };
            var block_ctx = block_builder.blockContextWithEnvironmentOverrides(
                &self.dev_runtime,
                coordinator.blockContext(block_options),
            );
            var recent_block_hashes: [256][32]u8 = undefined;
            block_ctx.block_hashes = try self.recentBlockHashesForExecution(block_ctx.block_number, &recent_block_hashes);
            block_options.block_hashes = block_ctx.block_hashes;
            block_options.parent_hash = parent_hash;
            const block_excess_blob_gas = coordinator.excessAt(block_ctx.block_number, block_ctx.block_timestamp);

            // Pre-populate system contract code through the fork resolver so
            // Cancun/Prague system calls inside buildBlock never hit RpcPending.
            if (self.fork_backend != null) {
                const block_fork = self.hardforkAt(block_ctx.block_number, block_ctx.block_timestamp);
                if (block_fork.isAtLeast(.CANCUN)) {
                    _ = try self.getCode(block_builder.BEACON_ROOTS_ADDRESS);
                }
                if (block_fork.isAtLeast(.PRAGUE)) {
                    _ = try self.getCode(block_builder.HISTORY_STORAGE_ADDRESS);
                    _ = try self.getCode(block_builder.WITHDRAWAL_REQUESTS_ADDRESS);
                    _ = try self.getCode(block_builder.CONSOLIDATION_REQUESTS_ADDRESS);
                }
            }

            var historical_prestate = try self.captureHistoricalPrestate();
            defer if (historical_prestate) |*state| state.deinit();
            const arena = tx_arena.allocator();
            if (self.event_hub != null or self.rebase_tracker != null) self.enableSynchronousForkReads();
            var before = if (self.event_hub != null or self.rebase_tracker != null) try copyOverlay(arena, &self.state) else null;
            defer if (before) |*state| state.deinit();
            var pending_checkpoint = before != null or historical_prestate != null;
            if (pending_checkpoint) try self.state.checkpoint();
            errdefer if (pending_checkpoint) self.state.revert();
            var result = try coordinator.mineBlockWithOptions(
                self.allocator,
                &self.state,
                adapter.hostInterface(),
                block_options,
            );
            // mineBlockWithOptions returns a caller-owned BlockResult; the
            // coordinator keeps an independent clone in mined_blocks. persistMinedBlock
            // and the receipt/log indexes copy what they retain, so this runtime owns
            // the returned value and must free it to avoid leaking its receipts/logs.
            defer result.deinit(self.allocator);

            const changes = if (self.event_hub != null) try collectChanges(arena, &before.?, &self.state) else &.{};
            var entries: std.ArrayList(rebase_fork.LocalTxEntry) = .empty;
            defer for (entries.items) |*entry| entry.deinit(self.allocator);
            if (self.rebase_tracker != null) {
                try entries.ensureUnusedCapacity(arena, result.receipts.len);

                if (result.receipts.len > 0) {
                    // The builder returns a whole block. Reconstruct intermediate
                    // poststates on a private overlay for same-block dependencies.
                    var shadow = try copyOverlay(arena, &before.?);
                    defer shadow.deinit();
                    var observer = host_adapter.HostAdapter{ .state = &shadow };
                    const fork = self.hardforkForBlockContext(block_ctx);
                    if (fork.isAtLeast(.CANCUN)) try block_builder.applyBeaconRootsSystemCallWithContext(arena, &shadow, observer.hostInterface(), block_ctx, fork, primitives.Hash.ZERO);
                    if (fork.isAtLeast(.PRAGUE)) try block_builder.applyHistoricalBlockHashSystemCallWithContext(arena, &shadow, observer.hostInterface(), block_ctx, fork, parent_hash);
                    for (result.receipts, result.included_tx_indexes) |receipt, index| {
                        var observation_arena = std.heap.ArenaAllocator.init(self.allocator);
                        defer observation_arena.deinit();
                        const observation = observation_arena.allocator();
                        var prior = try copyOverlay(observation, &shadow);
                        defer prior.deinit();
                        var access = rebase_fork.TxAccessSet{};
                        const observed = try self.executeRecordedTx(observation, &shadow, ready[index], block_ctx, &access);
                        defer observed.deinit(self.allocator);
                        entries.appendAssumeCapacity(try self.captureEntry(observation, &prior, &shadow, ready[index], receipt, block_ctx, &access));
                    }
                }
            }
            const mined_hashes = try self.minedHashesFromResult(result, ready);
            defer self.allocator.free(mined_hashes);
            const block_hash = blk: {
                if (self.rebase_tracker) |tracker| tracker.mutex.lock();
                defer if (self.rebase_tracker) |tracker| tracker.mutex.unlock();
                if (self.rebase_tracker) |tracker| try tracker.local_txs.ensureUnusedCapacity(self.allocator, entries.items.len);
                const hash = try self.persistMinedBlock(block_ctx, block_excess_blob_gas, &result, ready);
                if (self.rebase_tracker) |tracker| {
                    tracker.local_txs.appendSliceAssumeCapacity(entries.items);
                    entries.clearRetainingCapacity();
                }
                break :blk hash;
            };
            const saves_overrides = if (comptime full_node_enabled) self.full != null else false;
            if (historical_prestate) |*state| {
                if (saves_overrides) {
                    // A failed write must still revert the state below.
                    try runtime_full.overrides.saveBlock(self, block_ctx.block_number, block_hash, state);
                } else {
                    if (self.historical_prestates.getPtr(block_hash)) |old| old.deinit();
                    self.historical_prestates.putAssumeCapacity(block_hash, state.*);
                    historical_prestate = null;
                    self.historical_prestate_dirty = false;
                }
            }
            if (pending_checkpoint) {
                self.state.commit();
                pending_checkpoint = false;
            }
            const included_tx_count = mined_hashes.len;
            if (self.runtime_mutex.observing) for (result.included_tx_indexes) |index| {
                const tx = ready[index];
                _ = self.runtime_mutex.pool_before.remove(.{ .sender = tx.sender.bytes, .nonce = tx.nonce });
            };
            self.pool.removeMined(mined_hashes);
            self.revalidatePoolNonces();

            const block = (try self.blockchain.getBlockByHash(block_hash)) orelse return error.MinedBlockMissing;
            if (comptime !light_only_build) {
                if (self.full != null) {
                    const mined_fork = self.hardforkForBlockContext(block_ctx);
                    try runtime_full.commitMinedBlock(
                        self,
                        block,
                        parent_hash,
                        result.receipts,
                        mined_fork.isAtLeast(.SPURIOUS_DRAGON),
                    );
                }
            }
            self.head_block_number = block.header.number;
            self.head_block_timestamp = block.header.timestamp;
            self.blob_base_fee = block_ctx.blob_base_fee;
            if (coordinator.current_base_fee_per_gas) |base_fee| {
                self.base_fee = base_fee;
            }
            self.rpc_subscriptions.publishBlock(self, block, true);
            if (self.event_hub != null) {
                for (changes) |change| self.emitExEx(.{ .state_change = change });
                for (mined_hashes) |hash| self.emitExEx(.{ .tx_pool_drop = .{ .tx_hash = hash, .reason = .mined } });
                self.emitExEx(.{ .block_committed = .{
                    .block_number = block.header.number,
                    .block_hash = block.hash,
                    .parent_hash = parent_hash,
                    .timestamp = block.header.timestamp,
                    .gas_used = block.header.gas_used,
                    .tx_count = mined_hashes.len,
                    .tx_hashes = mined_hashes,
                    .receipt_count = result.receipts.len,
                    .state_diff_count = changes.len,
                } });
            }
            if (log.shouldLog(.info)) {
                const block_hash_hex = std.fmt.bytesToHex(block.hash, .lower);
                log.info(
                    .mining,
                    "block_mined number={} hash=0x{s} tx_count={} gas_used={} pool_pending={} pool_queued={} mode={s}",
                    .{
                        block.header.number,
                        &block_hash_hex,
                        included_tx_count,
                        block.header.gas_used,
                        self.pool.pendingCount(),
                        self.pool.queuedCount(),
                        miningConfigName(self.mining_config),
                    },
                );
            }
        }
    }

    pub fn mineBlocksWithTimestampInterval(self: *NodeRuntime, count: u64, explicit_interval: ?u64) !void {
        const interval = explicit_interval orelse self.block_timestamp_interval orelse return self.mineBlocks(count, 0);
        if (count == 0) return;
        try self.requireStrictForkHeader();

        const had_next_block_timestamp = self.next_block_timestamp != null;
        if (!had_next_block_timestamp) {
            const step = @max(interval, 1);
            const next_timestamp = std.math.add(u64, self.head_block_timestamp, step) catch return error.InvalidParams;
            self.setNextBlockTimestamp(next_timestamp);
        }

        self.mineBlocks(count, interval) catch |err| {
            if (!had_next_block_timestamp) {
                self.next_block_timestamp = null;
                self.dev_runtime.config.next_block_timestamp = null;
            }
            return err;
        };
    }

    /// Builds the execution input for a pooled transaction. When the pool kept
    /// the canonical EIP-2718 envelope, decode it so typed fields the pool
    /// entry does not carry (access list, authorization list) reach the EVM,
    /// and forward the envelope and its hash for canonical roots and receipts.
    /// `arena` owns the decoded lists and must outlive block building.
    fn executionTransactionFromPooled(arena: std.mem.Allocator, pooled: txpool.PooledTransaction) !tx_processor.ExecutionTx {
        var execution_tx = executionTransactionBaseFromPooled(pooled);
        if (pooled.raw.len == 0) return execution_tx;

        const decoded = tx_encoding.decodeEnvelope(arena, pooled.raw) catch |err| switch (err) {
            error.InvalidSignatureV => {
                // Unsigned impersonated dev transactions carry v=r=s=0 in raw bytes.
                execution_tx.raw = pooled.raw;
                execution_tx.tx_hash = pooled.hash;
                return execution_tx;
            },
            else => return err,
        };
        if (decoded != .legacy) {
            execution_tx.access_list = try processorAccessListFromEnvelope(arena, tx_encoding.envelopeAccessList(decoded));
        }
        if (decoded == .eip7702) {
            execution_tx.authorization_list = tx_encoding.envelopeAuthorizationList(decoded);
        }
        execution_tx.raw = pooled.raw;
        execution_tx.tx_hash = pooled.hash;
        return execution_tx;
    }

    fn executionTransactionBaseFromPooled(pooled: txpool.PooledTransaction) tx_processor.ExecutionTx {
        const blob_gas_used: ?u256 = if (pooled.receipt_type == .eip4844)
            @as(u256, pooled.blob_versioned_hashes.len) * @as(u256, primitives.Blob.BLOB_GAS_PER_BLOB)
        else
            null;
        return .{
            .caller = pooled.sender,
            .tx = .{
                .nonce = pooled.nonce,
                .gas_price = pooled.max_fee_per_gas,
                .gas_limit = pooled.gas_limit,
                .to = pooled.to,
                .value = pooled.value,
                .data = pooled.input,
                .v = pooled.v,
                .r = pooled.r,
                .s = pooled.s,
            },
            .receipt_type = pooled.receipt_type,
            .max_fee_per_gas = pooled.max_fee_per_gas,
            .max_priority_fee_per_gas = pooled.max_priority_fee_per_gas,
            .blob_gas_used = blob_gas_used,
            .max_fee_per_blob_gas = pooled.max_fee_per_blob_gas,
            .blob_versioned_hashes = if (pooled.blob_versioned_hashes.len == 0) null else pooled.blob_versioned_hashes,
        };
    }

    pub fn isForkingEnabled(self: *const NodeRuntime) bool {
        return self.fork_config != null;
    }

    pub fn impersonateAccount(self: *NodeRuntime, address: primitives.Address) !void {
        try self.impersonated_accounts.put(address, true);
        self.emitExEx(.{ .impersonation_changed = .{ .address = address.bytes, .impersonating = true, .auto_impersonate = self.auto_impersonate_account } });
    }

    pub fn stopImpersonatingAccount(self: *NodeRuntime, address: primitives.Address) void {
        _ = self.impersonated_accounts.remove(address);
        self.emitExEx(.{ .impersonation_changed = .{ .address = address.bytes, .impersonating = false, .auto_impersonate = self.auto_impersonate_account } });
    }

    pub fn setAutoImpersonateAccount(self: *NodeRuntime, enabled: bool) void {
        self.auto_impersonate_account = enabled;
        self.emitExEx(.{ .impersonation_changed = .{ .address = null, .impersonating = enabled, .auto_impersonate = self.auto_impersonate_account } });
    }

    pub fn createBlockFilter(self: *NodeRuntime) !u64 {
        if (self.rpc_filters.count() >= MAX_RPC_FILTERS) return error.TooManyFilters;
        const id = self.allocateRpcFilterId();
        try self.rpc_filters.put(id, .{ .block = .{
            .last_block_number = self.head_block_number,
        } });
        return id;
    }

    pub fn createPendingTransactionFilter(self: *NodeRuntime) !u64 {
        if (self.rpc_filters.count() >= MAX_RPC_FILTERS) return error.TooManyFilters;
        const id = self.allocateRpcFilterId();
        try self.rpc_filters.put(id, .{ .pending_transaction = .{
            .next_event_index = self.pending_transaction_filter_events.items.len,
        } });
        return id;
    }

    pub fn createLogFilterOwned(
        self: *NodeRuntime,
        filter: log_index_mod.LogFilter,
        next_block_number: u64,
        to_block_omitted: bool,
    ) !u64 {
        if (self.rpc_filters.count() >= MAX_RPC_FILTERS) return error.TooManyFilters;
        const id = self.allocateRpcFilterId();
        try self.rpc_filters.put(id, .{ .log = .{
            .filter = filter,
            .next_block_number = next_block_number,
            .to_block_omitted = to_block_omitted,
        } });
        return id;
    }

    pub fn rpcFilter(self: *NodeRuntime, id: u64) ?*RpcFilter {
        return self.rpc_filters.getPtr(id);
    }

    pub fn removeRpcFilter(self: *NodeRuntime, id: u64) bool {
        if (self.rpc_filters.fetchRemove(id)) |removed| {
            var filter = removed.value;
            filter.deinit(self.allocator);
            return true;
        }
        return false;
    }

    pub fn recordPendingTransactionFilterEvent(self: *NodeRuntime, hash: [32]u8) !void {
        try self.appendPendingFilterHash(hash);
        const index = self.pool.hash_index.get(hash) orelse return;
        const tx = self.pool.items()[index];
        self.rpc_subscriptions.publishPending(self, tx);
        if (self.event_hub == null) return;
        if (self.runtime_mutex.pool_before.fetchRemove(.{ .sender = tx.sender.bytes, .nonce = tx.nonce })) |old| {
            if (std.mem.eql(u8, &old.value, &hash)) return;
            self.emitExEx(.{ .tx_pool_drop = .{ .tx_hash = old.value, .reason = .replaced } });
        }
        self.emitExEx(.{ .tx_pool_add = .{ .tx_hash = hash, .sender = tx.sender.bytes, .nonce = tx.nonce } });
    }

    fn appendPendingFilterHash(self: *NodeRuntime, hash: [32]u8) !void {
        // Events exist only for pending-transaction filters to poll.
        var min_next_index: ?usize = null;
        var filter_it = self.rpc_filters.valueIterator();
        while (filter_it.next()) |filter| {
            switch (filter.*) {
                .pending_transaction => |state| min_next_index = @min(min_next_index orelse state.next_event_index, state.next_event_index),
                else => {},
            }
        }
        const oldest_unread = min_next_index orelse {
            self.pending_transaction_filter_events.clearRetainingCapacity();
            return;
        };

        for (self.pending_transaction_filter_events.items) |seen| {
            if (std.mem.eql(u8, &seen, &hash)) return;
        }

        // Drop events every filter already consumed, then the oldest unread
        // ones if the buffer is still full.
        const events = &self.pending_transaction_filter_events;
        var drop = @min(oldest_unread, events.items.len);
        if (events.items.len - drop >= MAX_PENDING_TRANSACTION_FILTER_EVENTS) {
            drop = events.items.len - MAX_PENDING_TRANSACTION_FILTER_EVENTS + 1;
        }
        if (drop > 0) {
            const remaining = events.items.len - drop;
            std.mem.copyForwards([32]u8, events.items[0..remaining], events.items[drop..]);
            events.shrinkRetainingCapacity(remaining);
            var shift_it = self.rpc_filters.valueIterator();
            while (shift_it.next()) |filter| {
                switch (filter.*) {
                    .pending_transaction => |*state| state.next_event_index -|= drop,
                    else => {},
                }
            }
        }
        try events.append(self.allocator, hash);
    }

    pub fn pendingTransactionFilterEventsSince(self: *const NodeRuntime, index: usize) []const [32]u8 {
        if (index >= self.pending_transaction_filter_events.items.len) return self.pending_transaction_filter_events.items[self.pending_transaction_filter_events.items.len..];
        return self.pending_transaction_filter_events.items[index..];
    }

    fn allocateRpcFilterId(self: *NodeRuntime) u64 {
        // Wrap instead of saturating so ids never stick at maxInt; 0 is
        // reserved as "no filter" and live ids are skipped after a wrap.
        var id = self.next_rpc_filter_id;
        while (id == 0 or self.rpc_filters.contains(id)) id +%= 1;
        self.next_rpc_filter_id = id +% 1;
        if (self.next_rpc_filter_id == 0) self.next_rpc_filter_id = 1;
        return id;
    }

    fn clearRpcFilters(self: *NodeRuntime) void {
        var it = self.rpc_filters.valueIterator();
        while (it.next()) |filter| filter.deinit(self.allocator);
        self.rpc_filters.clearRetainingCapacity();
        self.next_rpc_filter_id = 1;
        self.pending_transaction_filter_events.clearRetainingCapacity();
    }

    pub fn createEnginePayloadJob(
        self: *NodeRuntime,
        parent_hash: [32]u8,
        attrs: EnginePayloadAttributes,
    ) !u64 {
        var owned_attrs = try cloneEnginePayloadAttributes(self.allocator, attrs);
        errdefer owned_attrs.deinit(self.allocator);

        // Consensus clients only fetch recent payloads; evict the oldest job.
        if (self.engine_payload_jobs.count() >= MAX_ENGINE_PAYLOAD_JOBS) {
            if (minKey(u64, EnginePayloadJob, &self.engine_payload_jobs)) |oldest| {
                var removed = self.engine_payload_jobs.fetchRemove(oldest).?.value;
                removed.deinit(self.allocator);
            }
        }

        const id = self.next_engine_payload_id;
        self.next_engine_payload_id +|= 1;
        if (self.next_engine_payload_id == 0) self.next_engine_payload_id = 1;
        try self.engine_payload_jobs.put(id, .{
            .parent_hash = parent_hash,
            .attrs = owned_attrs,
        });
        return id;
    }

    pub fn enginePayloadJob(self: *NodeRuntime, id: u64) ?EnginePayloadJob {
        return self.engine_payload_jobs.get(id);
    }

    fn clearEnginePayloadJobs(self: *NodeRuntime) void {
        var it = self.engine_payload_jobs.valueIterator();
        while (it.next()) |job| job.deinit(self.allocator);
        self.engine_payload_jobs.clearRetainingCapacity();
        self.next_engine_payload_id = 1;
    }

    fn clearEngineImportState(self: *NodeRuntime) void {
        self.engine_parents.clear();
        self.releaseEngineImportState();
        self.engine_storage_trie_cache.invalidateAll();
        self.engine_account_trie_cache.invalidate();
    }

    fn releaseEngineImportState(self: *NodeRuntime) void {
        if (self.engine_import_state) |*state| {
            state.journaled_state.storage_cache.observer = null;
            state.deinit();
        }
        self.engine_import_state = null;
        self.engine_import_state_hash = null;
        self.engine_pending.reset(self.allocator, null);
    }

    /// Adopt `import_state` (already at `head_hash`) as the engine import
    /// state. `attachEngineTrieCaches` attached the engine trie caches before
    /// it executed the block, so they already describe it and stay warm.
    fn adoptEngineImportState(self: *NodeRuntime, import_state: state_manager.StateManager, head_hash: [32]u8) void {
        const observer = import_state.journaled_state.storage_cache.observer;
        std.debug.assert(observer != null);
        std.debug.assert(observer.?.ctx == @as(*anyopaque, @ptrCast(self.engine_storage_trie_cache)));
        self.releaseEngineImportState();
        self.engine_import_state = import_state;
        self.engine_import_state_hash = head_hash;
    }

    /// Make the engine trie caches follow `state`, a fresh copy or replay that
    /// becomes the engine import state if its payload is valid, so its block
    /// builds the caches the next payload reuses. The storage trie cache
    /// follows one state through its observer, so entries for the previous
    /// import state go first. Seed the account trie from the new state before
    /// allowing subsequent blocks to apply journal deltas.
    fn attachEngineTrieCaches(
        self: *NodeRuntime,
        state: *state_manager.StateManager,
        caches: *block_builder.StateRootCaches,
    ) void {
        std.debug.assert(state.journaled_state.storage_cache.observer == null);
        self.engine_storage_trie_cache.invalidateAll();
        self.engine_account_trie_cache.invalidate();
        state.journaled_state.storage_cache.observer = self.engine_storage_trie_cache.observer();
        caches.storage_trie_cache = self.engine_storage_trie_cache;
    }

    /// Free a fresh import state whose payload was not adopted. Storage trie
    /// entries it built describe a discarded state and must not reach the
    /// engine import state that shares the cache.
    fn discardFreshEngineState(self: *NodeRuntime, state: *state_manager.StateManager) void {
        if (state.journaled_state.storage_cache.observer != null) {
            state.journaled_state.storage_cache.observer = null;
            self.engine_storage_trie_cache.invalidateAll();
            self.engine_account_trie_cache.invalidate();
        }
        state.deinit();
    }

    fn clearReplayStateCache(self: *NodeRuntime) void {
        if (self.replay_state_cache) |*state| {
            state.detachBackend();
            state.deinit();
        }
        self.replay_state_cache = null;
        self.replay_state_cache_number = null;
        self.replay_state_cache_hash = null;
        if (comptime full_node_enabled) {
            self.replay_flat_backend = null;
        }
    }

    fn clearEngineInvalidPayloads(self: *NodeRuntime) void {
        self.engine_invalid_payloads.clearRetainingCapacity();
    }

    fn rememberInvalidEnginePayload(
        self: *NodeRuntime,
        hash: [32]u8,
        latest_valid_hash: ?[32]u8,
        validation_error: ?[]const u8,
    ) !void {
        if (!self.engine_invalid_payloads.contains(hash) and
            self.engine_invalid_payloads.count() >= MAX_ENGINE_INVALID_PAYLOADS)
        {
            // Any entry may go: a forgotten invalid payload is re-validated.
            var it = self.engine_invalid_payloads.keyIterator();
            if (it.next()) |evict| _ = self.engine_invalid_payloads.remove(evict.*);
        }
        try self.engine_invalid_payloads.put(hash, .{
            .latest_valid_hash = latest_valid_hash,
            .validation_error = validation_error,
        });
    }

    pub fn engineInvalidPayloadResult(self: *NodeRuntime, hash: [32]u8) ?EnginePayloadImportResult {
        const record = self.engine_invalid_payloads.get(hash) orelse return null;
        return .{
            .status = .invalid,
            .latest_valid_hash = record.latest_valid_hash,
            .validation_error = record.validation_error,
        };
    }

    pub const ForkchoiceRewindSession = struct {
        snapshot: if (full_node_enabled) ?runtime_full.PersistedRewindSnapshot else void = if (full_node_enabled) null else {},
        committed: bool = false,
        /// `safeBlockHash` of the forkchoice state being prepared. A deep
        /// backfill checkpoints canonical head only when this and the finalized
        /// hash are already known to be consistent with the requested head.
        fcu_safe_hash: ?[32]u8 = null,

        pub fn commit(self: *ForkchoiceRewindSession) void {
            self.committed = true;
            if (comptime full_node_enabled) {
                if (self.snapshot) |*snap| {
                    snap.active = false;
                    snap.deinit();
                    self.snapshot = null;
                }
            }
        }

        pub fn deinitAndRollbackIfUncommitted(self: *ForkchoiceRewindSession, rt: *NodeRuntime) void {
            if (comptime full_node_enabled) {
                if (self.snapshot) |*snap| {
                    if (!self.committed and snap.active) {
                        runtime_full.rewind.restoreOrResync(rt, snap);
                    }
                    snap.deinit();
                    self.snapshot = null;
                }
            }
        }
    };

    fn hasExecutableState(self: *const NodeRuntime, block: primitives.Block.Block) bool {
        if (comptime full_node_enabled) {
            if (self.full) |host| {
                if (host.node.chain.finalized) |fin| {
                    if (block.header.number < fin.number) return false;
                    if (block.header.number == fin.number and !std.mem.eql(u8, &block.hash, &fin.hash)) return false;
                }
                return host.node.flat.layers.contains(block.hash);
            }
        }
        return true;
    }

    fn persistedFinalityFloor(self: *NodeRuntime, fcu_finalized_hash: ?[32]u8) !u64 {
        var floor: u64 = 0;
        if (comptime full_node_enabled) {
            if (self.full) |host| {
                if (host.node.chain.finalized) |fin| {
                    floor = @max(floor, fin.number);
                }
            }
        }
        if (self.engineFinalizedBlockNumber()) |fin_num| {
            floor = @max(floor, fin_num);
        }
        if (fcu_finalized_hash) |fh| {
            if (self.blockchain.getBlockLocal(fh)) |blk| {
                floor = @max(floor, blk.header.number);
            } else if (comptime !light_only_build) {
                if (try runtime_full.ensureLocalBlock(self, fh)) |blk| {
                    floor = @max(floor, blk.header.number);
                }
            }
        }
        return floor;
    }

    fn canRewindPersistedTo(self: *NodeRuntime, block: primitives.Block.Block, min_allowed_number: u64) !bool {
        if (comptime full_node_enabled) {
            if (self.full) |host| {
                const persisted = host.node.flat.persistedMarker();
                if (block.header.number >= persisted.number) return false;
                if (block.header.number < min_allowed_number) return false;
                if (host.node.chain.finalized) |fin| {
                    if (block.header.number < fin.number) return false;
                }
                if (!host.node.flat.historyCovers(block.header.number)) return false;
                const canon = (try host.node.chain.getCanonicalHash(block.header.number)) orelse return false;
                return std.mem.eql(u8, &canon, &block.hash);
            }
        }
        return false;
    }

    fn isCanonicalBlockOnDisk(self: *NodeRuntime, block: primitives.Block.Block) !bool {
        if (comptime full_node_enabled) {
            if (self.full) |host| {
                const canon = (try host.node.chain.getCanonicalHash(block.header.number)) orelse return false;
                return std.mem.eql(u8, &canon, &block.hash);
            }
        }
        return false;
    }

    /// Re-executes a known historical canonical block directly onto `FlatDb`'s
    /// active layer tree without mutating `DiskChainStore`, used when rolling
    /// back a failed FCU persisted rewind.
    pub fn replayBlockIntoFlatLayer(
        self: *NodeRuntime,
        block: primitives.Block.Block,
        requests_hash: ?[32]u8,
    ) !void {
        if (comptime !full_node_enabled) return;
        const host = self.full orelse return;
        var replay_sm = try state_manager.StateManager.init(self.allocator, null);
        defer replay_sm.deinit();
        host.node.attachStateManager(&replay_sm, block.header.parent_hash);
        defer host.node.attachStateManager(&self.state, host.node.head_hash);

        const fork_at_block = hardfork_schedule.resolveHardforkWithConfig(
            self.hardfork_config,
            block.header.number,
            block.header.timestamp,
        );
        var hook_ctx = runtime_full.PreviewRootHookCtx{
            .host = host,
            .parent_hash = block.header.parent_hash,
            .prune_empty = fork_at_block.isAtLeast(.SPURIOUS_DRAGON),
            .capture_layer = true,
            .block_number = block.header.number,
            .block_hash = block.hash,
        };
        defer hook_ctx.deinit();

        var recent_hashes: [256][32]u8 = undefined;
        const precomputed_recent_hashes: ?[]const [32]u8 = if (block.header.number > 0)
            try self.recentBlockHashesFromTip(block.header.parent_hash, &recent_hashes)
        else
            null;

        var temp_receipt_index = receipt_index_mod.ReceiptIndex.init(self.allocator);
        defer temp_receipt_index.deinit(self.allocator);
        var temp_log_index = log_index_mod.LogIndex.init();
        defer temp_log_index.deinit(self.allocator);

        _ = try materializeImportedBlock(
            self.allocator,
            &replay_sm,
            &self.blockchain,
            &temp_receipt_index,
            &temp_log_index,
            self.chain_id,
            self.hardfork_config,
            self.blob_base_fee,
            block,
            .{
                .backend = self.evm_backend,
                .strict = true,
                .validate_tx_chain_id = true,
                .requests_hash = requests_hash,
                .require_system_contracts = self.genesis_alloc_path != null,
                .reusable_evm = &self.reusable_evm,
                .pq_precompiles = self.post_quantum.enable_pq_precompiles,
                .precomputed_recent_hashes = precomputed_recent_hashes,
                .state_root_hook = hook_ctx.hook(),
            },
        );
        var layer = hook_ctx.takeLayer() orelse return error.InvalidStateRoot;
        errdefer layer.deinit();
        if (!std.mem.eql(u8, &layer.state_root, &block.header.state_root)) {
            return error.InvalidStateRoot;
        }
        try host.node.flat.pushLayer(layer);
    }

    /// Resolves `head_hash` for an Engine API `forkchoiceUpdated` call, performing
    /// an FCU-authorized atomic persisted rewind (bounded by finality) when
    /// switching onto a branch rooted below `FlatDb.persistedMarker()`. Canonical
    /// pointers in `DiskChainStore` remain untouched until candidate validation
    /// and forkchoice ancestry succeed; any failure rolls `FlatDb` back cleanly.
    pub fn prepareEngineForkchoiceHead(
        self: *NodeRuntime,
        head_hash: [32]u8,
        fcu_finalized_hash: ?[32]u8,
        session: *ForkchoiceRewindSession,
    ) !?primitives.Block.Block {
        const local = self.blockchain.getBlockLocal(head_hash) orelse
            (if (comptime !light_only_build) try runtime_full.ensureLocalBlock(self, head_hash) else null);
        if (local) |blk| {
            const current_head_hash = self.blockchain.getCanonicalHash(self.head_block_number);
            const already_current = if (current_head_hash) |h| std.mem.eql(u8, &h, &head_hash) else false;
            if (already_current or self.hasExecutableState(blk)) return blk;
        }

        const finality_floor = try self.persistedFinalityFloor(fcu_finalized_hash);
        if (local) |blk| {
            if (try self.canRewindPersistedTo(blk, finality_floor)) {
                if (comptime full_node_enabled) {
                    session.snapshot = try runtime_full.beginPersistedRewind(self, blk.header.number, blk.hash, finality_floor);
                    return blk;
                }
            }
        }

        const imported = try self.importEngineMissingAncestors(head_hash, .{
            .is_forkchoice = true,
            .finality_floor = finality_floor,
            .safe_hash = session.fcu_safe_hash,
            .finalized_hash = fcu_finalized_hash,
        }, session);
        if (!imported) return null;
        const resolved = self.blockchain.getBlockLocal(head_hash) orelse
            (if (comptime !light_only_build) try runtime_full.ensureLocalBlock(self, head_hash) else null) orelse
            return null;
        if (!self.hasExecutableState(resolved)) return null;
        return resolved;
    }

    const AncestorImport = struct {
        /// True only for `forkchoiceUpdated`. `newPayload` validation never
        /// rewinds persisted state and never moves canonical head.
        is_forkchoice: bool = false,
        finality_floor: u64 = 0,
        safe_hash: ?[32]u8 = null,
        finalized_hash: ?[32]u8 = null,
    };

    /// True when `block` sits above the `FlatDb` persisted marker. Its state is
    /// then rebuilt by executing forward from a block that has state; no
    /// persisted rewind is involved. This is how canonical blocks whose layers
    /// were lost to an unclean shutdown or a failed rollback are recovered.
    fn isAbovePersistedMarker(self: *const NodeRuntime, block: primitives.Block.Block) bool {
        if (comptime full_node_enabled) {
            if (self.full) |host| return block.header.number > host.node.flat.persistedMarker().number;
        }
        return false;
    }

    fn canonicalHeadHash(self: *const NodeRuntime) ?[32]u8 {
        if (comptime full_node_enabled) {
            if (self.full) |host| return host.node.head_hash;
        }
        return @constCast(&self.blockchain).getCanonicalHash(self.head_block_number);
    }

    fn fetchedContains(fetched: []const FetchedEngineFallbackBlock, hash: [32]u8) ?u64 {
        for (fetched) |item| {
            if (std.mem.eql(u8, &item.block.hash, &hash)) return item.block.header.number;
        }
        return null;
    }

    /// Height of a forkchoice target on the chain `anchor ++ fetched`, or null
    /// when the target is not on that chain.
    fn backfillTargetNumber(
        self: *NodeRuntime,
        anchor_hash: [32]u8,
        fetched: []const FetchedEngineFallbackBlock,
        target: [32]u8,
    ) ?u64 {
        if (fetchedContains(fetched, target)) |number| return number;
        if (!self.localBlockIsAncestorOf(target, anchor_hash)) return null;
        const blk = self.blockchain.getBlockLocal(target) orelse return null;
        return blk.header.number;
    }

    const BackfillCheckpoints = struct {
        const interval = 64;
        restore_head: ?u64 = null,

        fn due(self: BackfillCheckpoints, number: u64, imported: usize, remaining: usize) bool {
            // Never truncate the on-disk canonical chain during catch-up.
            // Reattach its tip first so retention can make progress.
            if (self.restore_head) |saved| {
                if (number <= saved) return number == saved;
                // Align recovered checkpoints from the tip so at most one
                // 64-block window remains after the last checkpoint.
                return imported >= interval and remaining > 0 and remaining % interval == 0;
            }
            return remaining >= interval and imported % interval == 0;
        }
    };

    /// A deep backfill may checkpoint canonical head only when all of these
    /// hold, so a checkpoint can never promote a block that the finished
    /// `forkchoiceUpdated` would not also have made canonical:
    ///   - the call is `forkchoiceUpdated`, not `newPayload`;
    ///   - no persisted rewind is in flight;
    ///   - the branch extends the current canonical head and any saved
    ///     head ahead of the state marker after restart;
    ///   - safe and finalized, when given, lie on that chain with
    ///     `finalized <= safe`.
    /// A pending reorg or newPayload can stage more than a retention
    /// window. Neither may make a partial branch canonical to free RAM.
    fn backfillCheckpoints(
        self: *NodeRuntime,
        opts: AncestorImport,
        anchor_hash: [32]u8,
        rewound: bool,
        fetched: []const FetchedEngineFallbackBlock,
    ) ?BackfillCheckpoints {
        if (!opts.is_forkchoice or rewound) return null;
        const head_hash = self.canonicalHeadHash() orelse return null;
        if (!std.mem.eql(u8, &head_hash, &anchor_hash)) return null;
        var plan = BackfillCheckpoints{};
        if (comptime full_node_enabled) {
            if (self.full) |host| {
                if (host.node.chain.head) |saved| {
                    // The persisted state can lag the canonical index after
                    // restart. A branch off that state may still be a reorg.
                    if (saved.number > self.head_block_number) {
                        if (fetched.len < 2 * BackfillCheckpoints.interval) return null;
                        if (fetchedContains(fetched, saved.hash) != saved.number) return null;
                        plan.restore_head = saved.number;
                    }
                }
            }
        }
        var safe_number: ?u64 = null;
        if (opts.safe_hash) |hash| {
            safe_number = self.backfillTargetNumber(anchor_hash, fetched, hash) orelse return null;
        }
        if (opts.finalized_hash) |hash| {
            const fin_number = self.backfillTargetNumber(anchor_hash, fetched, hash) orelse return null;
            if (safe_number) |sn| {
                if (fin_number > sn) return null;
            }
        }
        return plan;
    }

    fn importEngineMissingAncestors(
        self: *NodeRuntime,
        missing_hash: [32]u8,
        opts: AncestorImport,
        maybe_session: ?*ForkchoiceRewindSession,
    ) anyerror!bool {
        const has_remote_source = self.engine_sync_fallback_url != null or self.engine_ancestor_source != null;
        var fetched = std.ArrayList(FetchedEngineFallbackBlock){};
        defer {
            for (fetched.items) |*item| item.deinit(self.allocator);
            fetched.deinit(self.allocator);
        }

        var rewind_target: ?primitives.Block.Block = null;
        var cursor = missing_hash;
        var depth: usize = 0;
        while (true) {
            const existing_local = self.blockchain.getBlockLocal(cursor) orelse
                (if (comptime !light_only_build) try runtime_full.ensureLocalBlock(self, cursor) else null);
            if (existing_local) |blk| {
                if (self.hasExecutableState(blk)) break;
                if (opts.is_forkchoice and try self.canRewindPersistedTo(blk, opts.finality_floor)) {
                    rewind_target = blk;
                    break;
                }
                if (!self.isAbovePersistedMarker(blk)) {
                    // At or below the persisted marker a block's state exists
                    // only through a persisted rewind, which this block is not
                    // eligible for (newPayload, or at/below finality). Stop
                    // with SYNCING. A non-canonical side-branch block during
                    // FCU falls through: keep walking to its canonical ancestor.
                    if (!opts.is_forkchoice or try self.isCanonicalBlockOnDisk(blk)) return false;
                }
                // The block is on disk without a state layer: queue it for
                // re-execution and continue walking toward a block with state.
                if (depth >= ENGINE_SYNC_FALLBACK_MAX_ANCESTORS) return false;
                var cloned_blk = blk;
                var owned_body = try chain_import.cloneBlockBody(self.allocator, &cloned_blk);
                errdefer owned_body.deinit(self.allocator);
                const req_hash = blk.header.requests_hash;
                owned_body.requests_hash = req_hash;
                cursor = cloned_blk.header.parent_hash;
                try fetched.append(self.allocator, .{
                    .block = cloned_blk,
                    .owned_body = owned_body,
                    .requests_hash = req_hash,
                });
                depth += 1;
                continue;
            }
            if (self.engine_invalid_payloads.contains(cursor)) return true;
            if (!has_remote_source) return false;
            if (depth >= ENGINE_SYNC_FALLBACK_MAX_ANCESTORS) {
                const cursor_hex = std.fmt.bytesToHex(cursor, .lower);
                log.warn(.rpc, "engine_sync_fallback_depth_exceeded missing_hash=0x{s} depth={}", .{ cursor_hex[0..], depth });
                return false;
            }

            var fetched_block = self.fetchEngineAncestor(cursor) catch |err| switch (err) {
                error.OutOfMemory => return err,
                else => {
                    const cursor_hex = std.fmt.bytesToHex(cursor, .lower);
                    log.warn(.rpc, "engine_sync_fallback_fetch_failed hash=0x{s} error={s}", .{ cursor_hex[0..], @errorName(err) });
                    return false;
                },
            };
            if (!std.mem.eql(u8, &fetched_block.block.hash, &cursor)) {
                const expected_hex = std.fmt.bytesToHex(cursor, .lower);
                const actual_hex = std.fmt.bytesToHex(fetched_block.block.hash, .lower);
                fetched_block.deinit(self.allocator);
                log.warn(.rpc, "engine_sync_fallback_hash_mismatch expected=0x{s} actual=0x{s}", .{ expected_hex[0..], actual_hex[0..] });
                return false;
            }

            cursor = fetched_block.block.header.parent_hash;
            fetched.append(self.allocator, fetched_block) catch |err| {
                fetched_block.deinit(self.allocator);
                return err;
            };
            depth += 1;
            if (depth % 25 == 0) {
                log.info(.rpc, "engine_ancestor_fetch_progress fetched={} block_number={}", .{
                    depth,
                    fetched.items[fetched.items.len - 1].block.header.number,
                });
            }
        }

        if (rewind_target) |target| {
            std.debug.assert(opts.is_forkchoice);
            if (comptime full_node_enabled) {
                const session = maybe_session orelse return false;
                session.snapshot = try runtime_full.beginPersistedRewind(
                    self,
                    target.header.number,
                    target.hash,
                    opts.finality_floor,
                );
            }
        }
        const checkpoints = self.backfillCheckpoints(opts, cursor, rewind_target != null, fetched.items);
        return self.importFetchedAncestors(missing_hash, fetched.items, checkpoints, maybe_session);
    }

    /// Executes `fetched` oldest-first. Blocks are staged as non-canonical
    /// layers; canonical head moves only at a checkpoint, and only when
    /// allowed by `backfillCheckpoints`.
    fn importFetchedAncestors(
        self: *NodeRuntime,
        missing_hash: [32]u8,
        fetched: []FetchedEngineFallbackBlock,
        checkpoints: ?BackfillCheckpoints,
        maybe_session: ?*ForkchoiceRewindSession,
    ) anyerror!bool {
        const total_to_import = fetched.len;
        if (total_to_import > 0) {
            log.info(.rpc, "engine_ancestor_backfill_start blocks={} from={} to={} checkpoint={}", .{
                total_to_import,
                fetched[total_to_import - 1].block.header.number,
                fetched[0].block.header.number,
                checkpoints != null,
            });
        }
        var imported_count: usize = 0;
        var index = fetched.len;
        while (index > 0) {
            index -= 1;
            const item = &fetched[index];
            const imported = try self.importEnginePayloadBlock(item.block, item.requests_hash);
            if (imported.status != .valid) {
                // Candidate branch failed validation: roll FlatDb back to its
                // pre-rewind state so head, finality, and canonical indices
                // remain 100% preserved (including across cold reopen).
                if (maybe_session) |session| {
                    session.deinitAndRollbackIfUncommitted(self);
                }
                return switch (imported.status) {
                    .invalid, .invalid_block_hash => true,
                    .syncing, .valid => false,
                };
            }
            imported_count += 1;
            // Checkpoint a deep catch-up every 64 blocks (while >= 64 blocks
            // remain) so `FlatDb` can flush and RAM stays bounded. Reorgs and
            // newPayload backfills never checkpoint: they validate the whole
            // branch before any canonical pointer moves.
            if (comptime full_node_enabled) {
                if (checkpoints) |plan| {
                    if (self.full != null and plan.due(item.block.header.number, imported_count, index)) {
                        _ = try self.setEngineCanonicalHeadDirect(item.block.hash);
                    }
                }
            }
            if (imported_count % 25 == 0 or imported_count == total_to_import) {
                log.info(.rpc, "engine_ancestor_backfill_progress imported={}/{} block_number={}", .{
                    imported_count,
                    total_to_import,
                    item.block.header.number,
                });
            }
        }

        return self.blockchain.getBlockLocal(missing_hash) != null or self.engine_invalid_payloads.contains(missing_hash);
    }

    /// Fetches one missing ancestor: connected peers first, then the HTTP fallback.
    fn fetchEngineAncestor(self: *NodeRuntime, block_hash: [32]u8) anyerror!FetchedEngineFallbackBlock {
        if (self.engine_ancestor_source) |source| {
            if (try source.fetch(source.ctx, self.allocator, block_hash)) |raw| {
                defer self.allocator.free(raw);
                var decoded = try chain_import.decodeNextBlock(self.allocator, raw);
                errdefer decoded.owned_body.deinit(self.allocator);
                return .{
                    .block = decoded.block,
                    .owned_body = decoded.owned_body,
                    .requests_hash = decoded.owned_body.requests_hash,
                };
            }
        }
        const fallback_url = self.engine_sync_fallback_url orelse return error.EngineSyncFallbackBlockMissing;
        return self.fetchEngineFallbackBlock(fallback_url, block_hash);
    }

    fn fetchEngineFallbackBlock(
        self: *NodeRuntime,
        fallback_url: []const u8,
        block_hash: [32]u8,
    ) anyerror!FetchedEngineFallbackBlock {
        const hash_hex = std.fmt.bytesToHex(block_hash, .lower);
        const params_json = try std.fmt.allocPrint(self.allocator, "[\"0x{s}\"]", .{hash_hex[0..]});
        defer self.allocator.free(params_json);

        const result_json = try self.fetchEngineFallbackRawBlock(fallback_url, params_json);
        defer self.allocator.free(result_json);

        const parsed = try std.json.parseFromSlice(std.json.Value, self.allocator, result_json, .{
            .allocate = .alloc_always,
        });
        defer parsed.deinit();
        if (parsed.value == .null) return error.EngineSyncFallbackBlockMissing;

        const raw = try rpc_parse.parseHexDataBytes(self.allocator, parsed.value);
        defer self.allocator.free(raw);

        var decoded = try chain_import.decodeNextBlock(self.allocator, raw);
        errdefer decoded.owned_body.deinit(self.allocator);
        return .{
            .block = decoded.block,
            .owned_body = decoded.owned_body,
            .requests_hash = decoded.owned_body.requests_hash,
        };
    }

    fn fetchEngineFallbackRawBlock(
        self: *NodeRuntime,
        fallback_url: []const u8,
        params_json: []const u8,
    ) anyerror![]u8 {
        const http_ctx: ?*anyopaque = if (self.platform.http) |*transport| @ptrCast(@constCast(transport)) else null;
        return resolveForkRpcViaHttp(http_ctx, self.allocator, .{
            .url = fallback_url,
            .method = "debug_getRawBlockFromPeer",
            .params_json = params_json,
        }) catch |peer_err| switch (peer_err) {
            error.OutOfMemory => return peer_err,
            else => return resolveForkRpcViaHttp(http_ctx, self.allocator, .{
                .url = fallback_url,
                .method = "debug_getRawBlock",
                .params_json = params_json,
            }),
        };
    }

    pub fn isImpersonatingAccount(self: *const NodeRuntime, address: primitives.Address) bool {
        return self.impersonated_accounts.get(address) orelse false;
    }

    pub fn canSignForAccount(self: *const NodeRuntime, address: primitives.Address) bool {
        return self.isManagedAccount(address) or
            self.auto_impersonate_account or
            self.isImpersonatingAccount(address);
    }

    pub fn managedAccountCount(self: *const NodeRuntime) usize {
        _ = self;
        return genesis.DEV_ACCOUNTS.len;
    }

    pub fn managedAccountAddress(self: *const NodeRuntime, index: usize) primitives.Address {
        return self.managed_accounts[index].address;
    }

    pub fn managedPrivateKey(self: *const NodeRuntime, address: primitives.Address) ?[32]u8 {
        for (&self.managed_accounts) |account| {
            if (std.mem.eql(u8, &account.address.bytes, &address.bytes)) return account.private_key;
        }
        return null;
    }

    pub fn isManagedAccount(self: *const NodeRuntime, address: primitives.Address) bool {
        return self.managedPrivateKey(address) != null;
    }

    pub fn getBalance(self: *NodeRuntime, address: primitives.Address) !u256 {
        while (true) {
            return self.state.getBalance(address) catch |err| switch (err) {
                error.RpcPending => {
                    try self.serviceForkRequests();
                    continue;
                },
                else => return err,
            };
        }
    }

    pub fn getNonce(self: *NodeRuntime, address: primitives.Address) !u64 {
        while (true) {
            return self.state.getNonce(address) catch |err| switch (err) {
                error.RpcPending => {
                    try self.serviceForkRequests();
                    continue;
                },
                else => return err,
            };
        }
    }

    pub fn getCode(self: *NodeRuntime, address: primitives.Address) ![]const u8 {
        while (true) {
            return self.state.getCode(address) catch |err| switch (err) {
                error.RpcPending => {
                    try self.serviceForkRequests();
                    continue;
                },
                else => return err,
            };
        }
    }

    pub fn getStorage(self: *NodeRuntime, address: primitives.Address, slot: u256) !u256 {
        while (true) {
            return self.state.getStorage(address, slot) catch |err| switch (err) {
                error.RpcPending => {
                    try self.serviceForkRequests();
                    continue;
                },
                else => return err,
            };
        }
    }

    pub fn recentBlockHashesForExecution(
        self: *NodeRuntime,
        execution_block_number: u64,
        out: *[256][32]u8,
    ) ![]const [32]u8 {
        if (execution_block_number <= self.chain_base_number) return out[0..0];
        if (comptime !light_only_build) {
            if (try runtime_full.fillRecentBlockHashes(self, execution_block_number, out)) |hashes| {
                return hashes;
            }
        }
        const tip_number = execution_block_number - 1;
        const tip_hash = self.blockchain.getCanonicalHash(tip_number) orelse return error.MissingParentBlock;
        return try recentLocalBlockHashes(&self.blockchain, tip_hash, out);
    }

    pub fn recentBlockHashesFromTip(
        self: *NodeRuntime,
        tip_hash: [32]u8,
        out: *[256][32]u8,
    ) ![]const [32]u8 {
        if (comptime !light_only_build) {
            if (try runtime_full.fillRecentBlockHashesFromTip(self, tip_hash, out)) |hashes| {
                return hashes;
            }
        }
        return try recentLocalBlockHashes(&self.blockchain, tip_hash, out);
    }

    /// A dev edit (including loading an empty dump) breaks the continuity of
    /// states derived from the block stream.
    pub fn noteDevStateOverride(self: *NodeRuntime) void {
        self.historical_prestate_dirty = true;
        self.flat_overrides_unsaved = true;
        self.invalidateDiskAccountTracking();
        self.clearEngineImportState();
    }

    pub fn setBalance(self: *NodeRuntime, address: primitives.Address, balance: u256) !void {
        const old = if (self.event_hub != null) try self.getBalance(address) else null;
        while (true) {
            self.state.setBalance(address, balance) catch |err| switch (err) {
                error.RpcPending => {
                    try self.serviceForkRequests();
                    continue;
                },
                else => return err,
            };
            self.noteDevStateOverride();
            if (old) |before| {
                if (before != balance) self.emitExEx(.{ .state_change = .{ .address = address.bytes, .field = .balance, .old_u256 = before, .new_u256 = balance } });
            }
            return;
        }
    }

    pub fn setNonce(self: *NodeRuntime, address: primitives.Address, nonce: u64) !void {
        const old = if (self.event_hub != null) try self.getNonce(address) else null;
        while (true) {
            self.state.setNonce(address, nonce) catch |err| switch (err) {
                error.RpcPending => {
                    try self.serviceForkRequests();
                    continue;
                },
                else => return err,
            };
            self.noteDevStateOverride();
            if (old) |before| {
                if (before != nonce) self.emitExEx(.{ .state_change = .{ .address = address.bytes, .field = .nonce, .old_u256 = before, .new_u256 = nonce } });
            }
            return;
        }
    }

    pub fn setCode(self: *NodeRuntime, address: primitives.Address, code: []const u8) !void {
        const old = if (self.event_hub != null) try self.allocator.dupe(u8, try self.getCode(address)) else null;
        defer if (old) |before| self.allocator.free(before);
        try self.state.setCode(address, code);
        self.noteDevStateOverride();
        if (old) |before| {
            const current = try self.getCode(address);
            if (!std.mem.eql(u8, before, current)) self.emitExEx(.{ .state_change = .{ .address = address.bytes, .field = .code, .old_bytes = before, .new_bytes = @constCast(current) } });
        }
    }

    pub fn setStorage(self: *NodeRuntime, address: primitives.Address, slot: u256, value: u256) !void {
        const old = if (self.event_hub != null) try self.getStorage(address, slot) else null;
        try self.state.setStorage(address, slot, value);
        self.noteDevStateOverride();
        if (old) |before| {
            if (before != value) self.emitExEx(.{ .state_change = .{ .address = address.bytes, .field = .storage, .old_u256 = before, .new_u256 = value, .storage_slot = slot } });
        }
    }

    /// A rollback point for re-running a request whose upstream fork reads
    /// are still in flight (`embedded_node.zig`). Taking one never evicts a
    /// caller snapshot, and rolling back restores caller-visible snapshot ids.
    pub const ProbeSnapshot = struct { id: u64, next_snapshot_id: u64 };

    pub fn takeProbeSnapshot(self: *NodeRuntime) !ProbeSnapshot {
        if (self.snapshots.count() >= MAX_SNAPSHOTS) return error.TooManySnapshots;
        const next_snapshot_id = self.next_snapshot_id;
        const id = try self.snapshot();
        std.debug.assert(id == next_snapshot_id);
        return .{ .id = id, .next_snapshot_id = next_snapshot_id };
    }

    pub fn rollbackProbeSnapshot(self: *NodeRuntime, probe: ProbeSnapshot) !void {
        if (!try self.revertToSnapshot(probe.id)) return error.InvalidSnapshot;
        self.next_snapshot_id = probe.next_snapshot_id;
    }

    pub fn snapshot(self: *NodeRuntime) !u64 {
        self.runtime_mutex.lock();
        defer self.runtime_mutex.unlock();
        // A strict snapshot must capture the verified root, not the temporary
        // chain indexes installed before a hash-only fork learns its height.
        try self.requireStrictForkHeader();
        // The full node discards its overlay on each committed block. Its
        // canonical disk indexes cannot be restored by a dev checkpoint.
        if (comptime full_node_enabled) {
            if (self.full != null) return error.ModeUnsupported;
        }
        const state_snapshot_id = try self.state.snapshot();
        // Reverting to a snapshot taken just now only pops its checkpoint.
        errdefer self.state.revertToSnapshot(state_snapshot_id) catch |revert_err| {
            log.warn(.startup, "snapshot_rollback_failed id={} error={s}", .{
                state_snapshot_id,
                @errorName(revert_err),
            });
        };
        const fork_copy = try allocForkConfig(self.allocator, self.fork_config);
        errdefer freeForkConfig(self.allocator, fork_copy);
        var pool_copy = try self.pool.clone(self.allocator);
        errdefer pool_copy.deinit();
        var impersonated_copy = try self.impersonated_accounts.clone();
        errdefer impersonated_copy.deinit();
        var query_indexes = try self.cloneQueryIndexes();
        errdefer query_indexes.deinit(self.allocator);

        // Reserve the map slot before evicting so a failure anywhere above
        // leaves the existing snapshots (including the oldest) intact.
        try self.snapshots.ensureUnusedCapacity(1);

        // Each snapshot clones the block store and indexes; drop the oldest.
        if (self.snapshots.count() >= MAX_SNAPSHOTS) {
            if (minKey(u64, SnapshotEntry, &self.snapshots)) |oldest| {
                // Retire the bottom journal checkpoint before dropping its
                // handle. An enclosing checkpoint may prevent retirement.
                const state_id = self.snapshots.getPtr(oldest).?.state_snapshot_id;
                if (!self.state.retireOldestSnapshot(state_id)) return error.TooManySnapshots;
                var removed = self.snapshots.fetchRemove(oldest).?.value;
                deinitSnapshotEntry(self.allocator, &removed);
            }
        }
        const snapshot_id = self.next_snapshot_id;
        self.next_snapshot_id += 1;

        self.snapshots.putAssumeCapacityNoClobber(snapshot_id, .{
            .local_tx_count = if (self.rebase_tracker) |tracker| tracker.local_txs.items.len else 0,
            .state_snapshot_id = state_snapshot_id,
            .head_block_number = self.head_block_number,
            .canonical_head_hash = self.blockchain.getCanonicalHash(self.head_block_number),
            .head_block_timestamp = self.head_block_timestamp,
            .engine_safe_hash = self.engine_safe_hash,
            .engine_finalized_hash = self.engine_finalized_hash,
            .coinbase = self.coinbase,
            .gas_price = self.gas_price,
            .base_fee = self.base_fee,
            .blob_base_fee = self.blob_base_fee,
            .max_priority_fee = self.max_priority_fee,
            .mining_config = self.mining_config,
            .pool = pool_copy,
            .time_offset = self.time_offset,
            .next_block_timestamp = self.next_block_timestamp,
            .block_timestamp_interval = self.block_timestamp_interval,
            .dev_config = self.dev_runtime.config,
            .fork_config = fork_copy,
            .query_indexes = query_indexes,
            .impersonated_accounts = impersonated_copy,
            .auto_impersonate_account = self.auto_impersonate_account,
        });

        self.engine_parents.clear();
        self.emitExEx(.{ .snapshot_created = .{ .snapshot_id = snapshot_id, .block_number = self.head_block_number } });
        return snapshot_id;
    }

    pub fn revertToSnapshot(self: *NodeRuntime, snapshot_id: u64) !bool {
        self.runtime_mutex.lock();
        defer self.runtime_mutex.unlock();
        const previous_head = self.head_block_number;
        var restored = false;
        defer self.emitExEx(.{ .snapshot_reverted = .{ .snapshot_id = snapshot_id, .success = restored, .new_head_number = self.head_block_number } });
        if (!self.snapshots.contains(snapshot_id)) return false;

        // Fetch-remove and transfer ownership directly from the snapshot entry instead
        // of deep-cloning pool, impersonated_accounts, and full query indexes just to
        // immediately free the original snapshot entry.
        // Collect newer snapshot ids before mutating anything: an OOM here
        // must leave state, indexes, and snapshots untouched.
        var to_remove = std.ArrayList(u64){};
        defer to_remove.deinit(self.allocator);
        try to_remove.ensureTotalCapacity(self.allocator, self.snapshots.count());
        var newer_it = self.snapshots.keyIterator();
        while (newer_it.next()) |id| {
            if (id.* > snapshot_id) to_remove.appendAssumeCapacity(id.*);
        }

        const entry_peek = self.snapshots.get(snapshot_id).?;
        self.state.revertToSnapshot(entry_peek.state_snapshot_id) catch |err| {
            if (err == error.OutOfMemory) return err;
            return false;
        };
        self.stopIntervalMiningTimer();

        const removed_entry = self.snapshots.fetchRemove(snapshot_id).?.value;
        defer freeForkConfig(self.allocator, removed_entry.fork_config);

        self.head_block_number = removed_entry.head_block_number;
        self.head_block_timestamp = removed_entry.head_block_timestamp;
        self.engine_safe_hash = removed_entry.engine_safe_hash;
        self.engine_finalized_hash = removed_entry.engine_finalized_hash;
        self.clearEngineImportState();
        self.clearReplayStateCache();
        self.clearEngineInvalidPayloads();
        self.coinbase = removed_entry.coinbase;
        self.gas_price = removed_entry.gas_price;
        self.base_fee = removed_entry.base_fee;
        self.blob_base_fee = removed_entry.blob_base_fee;
        self.max_priority_fee = removed_entry.max_priority_fee;
        self.mining_config = removed_entry.mining_config;

        self.pool.deinit();
        self.pool = removed_entry.pool;
        self.replaceQueryIndexes(removed_entry.query_indexes);
        if (removed_entry.canonical_head_hash) |head_hash| {
            const restored_max = self.blockchain.getHeadBlockNumber() orelse removed_entry.head_block_number;
            self.blockchain.setCanonicalHead(head_hash) catch |err| {
                log.warn(.startup, "snapshot_canonical_head_restore_failed error={s}", .{@errorName(err)});
            };
            self.pruneCanonicalChainAbove(removed_entry.head_block_number, restored_max);
        }
        self.time_offset = removed_entry.time_offset;
        self.next_block_timestamp = removed_entry.next_block_timestamp;
        self.block_timestamp_interval = removed_entry.block_timestamp_interval;
        self.dev_runtime.config = removed_entry.dev_config;

        self.impersonated_accounts.deinit();
        self.impersonated_accounts = removed_entry.impersonated_accounts;
        self.auto_impersonate_account = removed_entry.auto_impersonate_account;

        for (to_remove.items) |id| {
            if (self.snapshots.fetchRemove(id)) |removed| {
                var removed_value = removed.value;
                deinitSnapshotEntry(self.allocator, &removed_value);
            }
        }

        self.restoreForkStateFromSnapshot(removed_entry.fork_config) catch |err| {
            log.err(.startup, "snapshot_fork_restore_failed error={s}", .{@errorName(err)});
        };

        if (self.rebase_tracker) |tracker| {
            tracker.mutex.lock();
            defer tracker.mutex.unlock();
            while (tracker.local_txs.items.len > removed_entry.local_tx_count) {
                var entry = tracker.local_txs.pop().?;
                entry.deinit(self.allocator);
            }
        }
        restored = true;
        self.pruneHistoricalPrestates();
        self.historical_prestate_dirty = true;
        self.flat_overrides_unsaved = true;
        if (self.event_hub != null and previous_head > self.head_block_number) {
            const hash = self.blockchain.getCanonicalHash(self.head_block_number) orelse return error.MissingParentBlock;
            var number = previous_head;
            while (number > self.head_block_number) : (number -= 1) self.emitExEx(.{ .block_reverted = .{ .reverted_block_number = number, .new_head_number = self.head_block_number, .new_head_hash = hash } });
        }
        if (self.background_started or self.mining_config == .interval) try self.startBackgroundServices();
        return true;
    }

    fn rpcResolver(ctx: ?*anyopaque) ForkRpcResolver {
        const rt: *NodeRuntime = @ptrCast(@alignCast(ctx.?));
        return rt.fork_rpc_resolver.?;
    }
    fn fetchRebaseHead(ctx: ?*anyopaque, a: std.mem.Allocator, url: []const u8) !u64 {
        return forkScalarQuantity(u64, a, rpcResolver(ctx), url, "eth_blockNumber", "[]");
    }
    fn pooledFromEntry(a: std.mem.Allocator, entry: rebase_fork.LocalTxEntry) !txpool.PooledTransaction {
        const decoded = tx_encoding.decodeEnvelope(a, entry.raw_tx) catch |err| switch (err) {
            error.InvalidSignatureV => tx_encoding.DecodedEnvelope{ .legacy = try tx_encoding.decodeLegacyEnvelopeAllowInvalidSignature(entry.raw_tx) },
            else => return err,
        };
        const tx = tx_encoding.envelopeToLegacyLikeTx(decoded);
        return .{
            .sender = entry.caller,
            .hash = entry.tx_hash,
            .nonce = tx.nonce,
            .to = tx.to,
            .value = tx.value,
            .raw = entry.raw_tx,
            .input = tx.data,
            .gas_limit = tx.gas_limit,
            .max_fee_per_gas = tx_encoding.envelopeMaxFeePerGas(decoded) orelse tx.gas_price,
            .max_priority_fee_per_gas = tx_encoding.envelopeMaxPriorityFeePerGas(decoded) orelse tx.gas_price,
            .receipt_type = tx_encoding.envelopeReceiptType(decoded),
            .max_fee_per_blob_gas = tx_encoding.envelopeMaxFeePerBlobGas(decoded),
            .blob_versioned_hashes = (try tx_encoding.envelopeBlobVersionedHashBytes(a, decoded)) orelse &.{},
            .r = tx.r,
            .s = tx.s,
            .v = tx.v,
        };
    }
    fn pollRebaseCallback(ctx: ?*anyopaque) void {
        const self: *NodeRuntime = @ptrCast(@alignCast(ctx.?));
        // Reset joins this worker while holding the RPC lock. Never wait on it.
        if (!self.runtime_mutex.tryLock()) return;
        const tracker = self.rebase_tracker orelse {
            self.runtime_mutex.unlock();
            return;
        };
        const resolver = self.fork_rpc_resolver.?;
        const url = tracker.getUrlAlloc(self.allocator) catch {
            self.runtime_mutex.unlock();
            return;
        };
        self.runtime_mutex.unlock();
        defer self.allocator.free(url);
        const head = forkScalarQuantity(u64, self.allocator, resolver, url, "eth_blockNumber", "[]") catch return;
        if (!self.runtime_mutex.tryLock()) return;
        defer self.runtime_mutex.unlock();
        if (tracker.stop_flag.load(.acquire) or !std.mem.eql(u8, self.fork_config.?.url, url)) return;
        _ = self.rebaseToUpstreamBlock(head) catch |err| {
            log.warn(.fork, "rebase failed head={} error={s}", .{ head, @errorName(err) });
            return;
        };
    }
    pub fn pollUpstreamAndRebase(self: *NodeRuntime) !?RebaseSummary {
        self.runtime_mutex.lock();
        defer self.runtime_mutex.unlock();
        const tracker = self.rebase_tracker orelse return error.ForkFollowDisabled;
        const url = try tracker.getUrlAlloc(self.allocator);
        defer self.allocator.free(url);
        const head = try fetchRebaseHead(self, self.allocator, url);
        if (head <= tracker.current_fork_block) return null;
        return try self.rebaseToUpstreamBlock(head);
    }

    pub fn rebaseToUpstreamBlock(self: *NodeRuntime, new_upstream_head: u64) !RebaseSummary {
        self.runtime_mutex.lock();
        defer self.runtime_mutex.unlock();
        self.rebase_mutex.lock();
        defer self.rebase_mutex.unlock();
        const cfg = self.fork_config orelse return error.ForkNotEnabled;
        const tracker = self.rebase_tracker orelse return error.ForkFollowDisabled;
        const old = tracker.current_fork_block;
        var summary = RebaseSummary{ .old_fork_block = old, .new_fork_block = old };
        if (new_upstream_head <= old) return summary;
        self.emitExEx(.{ .rebase_started = .{ .old_fork_block = old, .new_upstream_head = new_upstream_head } });
        const a = self.allocator;
        // The access sets track state reads but omit block context. Advancing
        // the fork changes NUMBER, and may also change fees and timestamps.
        // Re-execute every transaction against the new chain.
        const local_txs = tracker.local_txs.items;

        // Build and index a private chain. Allocation, upstream and pool errors
        // can abandon the candidate without invalidating the live snapshots.
        var coinbase_index: u8 = 0;
        for (self.managed_accounts, 0..) |account, index| {
            if (std.mem.eql(u8, &account.address.bytes, &self.default_coinbase.bytes)) {
                coinbase_index = @intCast(index);
                break;
            }
        }
        var stage = try NodeRuntime.init(a, .{
            .coinbase_index = coinbase_index,
            .fork_url = cfg.url,
            .fork_block_number = new_upstream_head,
            .fork_cache_dir = cfg.cache_dir,
            .fork_rpc_resolver = self.fork_rpc_resolver,
            .chain_id = self.chain_id,
            .initial_balance = self.initial_balance,
            .hardfork_config = self.hardfork_config,
            .post_quantum = self.post_quantum,
            .genesis_alloc_path = self.genesis_alloc_path,
            .block_gas_limit = self.dev_runtime.default_block_gas_limit,
            .base_fee = self.default_base_fee,
            .blob_base_fee = self.default_blob_base_fee,
        });
        defer stage.deinit();
        stage.enableSynchronousForkReads();
        stage.coinbase = self.coinbase;
        stage.dev_runtime.config = self.dev_runtime.config;
        if (!stage.dev_runtime.config.block_gas_limit_overridden) {
            stage.dev_runtime.config.block_gas_limit = stage.dev_runtime.default_block_gas_limit;
        }
        stage.hydrateForkHeader();
        var pending = try self.pool.clone(a);
        defer pending.deinit();
        var scratch = std.heap.ArenaAllocator.init(a);
        defer scratch.deinit();
        const arena = scratch.allocator();
        const outcomes = try arena.alloc(exex.Event, local_txs.len);
        const replacements = try arena.alloc(?rebase_fork.LocalTxEntry, local_txs.len);
        @memset(replacements, null);
        defer for (replacements) |*replacement| {
            if (replacement.*) |*entry| entry.deinit(a);
        };
        for (local_txs, 0..) |entry, index| {
            var replay_arena = std.heap.ArenaAllocator.init(a);
            defer replay_arena.deinit();
            const temporary = replay_arena.allocator();
            const pooled = try pooledFromEntry(temporary, entry);
            var coordinator = miningCoordinatorFromRuntime(&stage);
            defer coordinator.deinit(a);
            const parent_hash = stage.blockchain.getCanonicalHash(stage.head_block_number) orelse return error.MissingParentBlock;
            const parent = stage.blockchain.getBlockLocal(parent_hash) orelse return error.MissingParentBlock;
            coordinator.parent_blob_fees = .{
                .excess = parent.header.excess_blob_gas orelse 0,
                .used = parent.header.blob_gas_used orelse 0,
                .base_fee = parent.header.base_fee_per_gas orelse 0,
            };
            var ctx = block_builder.blockContextWithEnvironmentOverrides(&stage.dev_runtime, coordinator.blockContext(.{}));
            var hashes: [256][32]u8 = undefined;
            ctx.block_hashes = try stage.recentBlockHashesForExecution(ctx.block_number, &hashes);
            const fork = stage.hardforkForBlockContext(ctx);
            try stage.state.checkpoint();
            var block_adapter = host_adapter.HostAdapter{ .state = &stage.state };
            var preserved_empty = if (fork.isAtLeast(.SPURIOUS_DRAGON)) try block_builder.collectEmptyAccounts(temporary, &stage.state) else null;
            if (fork.isAtLeast(.CANCUN)) try block_builder.applyBeaconRootsSystemCallWithContext(temporary, &stage.state, block_adapter.hostInterface(), ctx, fork, primitives.Hash.ZERO);
            if (fork.isAtLeast(.PRAGUE)) try block_builder.applyHistoricalBlockHashSystemCallWithContext(temporary, &stage.state, block_adapter.hostInterface(), ctx, fork, parent_hash);
            var prior = try copyOverlay(temporary, &stage.state);
            defer prior.deinit();
            var access = rebase_fork.TxAccessSet{};
            var receipt = stage.executeRecordedTx(temporary, &stage.state, pooled, ctx, &access) catch |err| {
                stage.state.revert();
                switch (err) {
                    error.OutOfMemory, error.StateError, error.EvmInitError, error.UnsupportedChainInspector => return err,
                    else => {},
                }
                try pending.addWithBaseNonce(pooled, pooled.nonce);
                outcomes[index] = .{ .rebase_tx_dropped = .{ .tx_hash = entry.tx_hash, .reason = @constCast(@errorName(err)) } };
                summary.dropped_count += 1;
                continue;
            };
            defer receipt.deinit(a);
            replacements[index] = try stage.captureEntry(temporary, &prior, &stage.state, pooled, receipt, ctx, &access);
            receipt.cumulative_gas_used = receipt.gas_used;
            var receipts = [_]primitives.Receipt.Receipt{receipt};
            var indexes = [_]usize{0};
            const builder_fork = block_builder.hardforkFromEvm(fork);
            const requests_hash = if (fork.isAtLeast(.PRAGUE)) blk: {
                const requests = try block_builder.collectBlockExecutionRequestsWithOptions(temporary, &stage.state, &receipts, builder_fork, ctx, .{
                    .deposit_contract_address = stage.hardfork_config.deposit_contract_address orelse block_builder.DEPOSIT_CONTRACT_ADDRESS,
                    .require_system_contracts = stage.genesis_alloc_path != null,
                });
                break :blk try block_builder.computeRequestsHashFromRawRequests(temporary, requests);
            } else null;
            if (preserved_empty) |*preserved| {
                var touched = std.AutoHashMap(primitives.Address, void).init(temporary);
                for (access.accounts_written.items) |address| try touched.put(.{ .bytes = address }, {});
                try block_builder.pruneEmptyAccounts(temporary, &stage.state, preserved, &touched);
            }
            if (!fork.isAtLeast(.BYZANTIUM)) {
                receipts[0].status = null;
                receipts[0].root = try block_builder.computeStateRootForFork(temporary, &stage.state, builder_fork);
            }
            if (!fork.isAtLeast(.MERGE)) try block_builder.applyMinerReward(&stage.state, ctx.block_coinbase, builder_fork);
            var result = block_builder.BlockResult{
                .receipts = &receipts,
                .included_tx_indexes = &indexes,
                .total_gas_used = @intCast(receipt.gas_used),
                .block_number = ctx.block_number,
                .transactions_root = undefined,
                .receipts_root = undefined,
                .state_root = try block_builder.computeStateRootForFork(a, &stage.state, block_builder.hardforkFromEvm(fork)),
                .logs_bloom = receipt.logs_bloom,
                .withdrawals_root = null,
                .blob_gas_used = @intCast(receipt.blob_gas_used orelse 0),
                .requests_hash = requests_hash,
            };

            result.receipts_root = try block_builder.computeReceiptsRoot(a, result.receipts);
            _ = try stage.persistMinedBlock(ctx, coordinator.excessAt(ctx.block_number, ctx.block_timestamp), &result, &.{pooled});
            stage.state.commit();
            stage.blob_base_fee = ctx.blob_base_fee;
            if (fork.isAtLeast(.LONDON)) stage.base_fee = mining_coordinator.calculateNextBaseFee(ctx.block_base_fee, result.total_gas_used, ctx.block_gas_limit);
            stage.dev_runtime.config.next_block_timestamp = null;
            stage.head_block_number = ctx.block_number;
            stage.head_block_timestamp = ctx.block_timestamp;
            outcomes[index] = .{ .rebase_tx_replayed = .{ .tx_hash = entry.tx_hash, .new_block_number = ctx.block_number, .skipped_execution = false } };
            summary.replayed_count += 1;
        }
        const next_snapshot = self.next_snapshot_id;
        self.clearSnapshots();
        self.next_snapshot_id = next_snapshot;
        self.clearReplayStateCache();
        self.clearEngineImportState();
        self.clearEnginePayloadJobs();
        self.clearEngineInvalidPayloads();
        self.engine_safe_hash = null;
        self.engine_finalized_hash = null;
        inline for (.{
            "state",                "fork_backend",   "fork_config",        "blockchain",
            "owned_block_bodies",   "receipt_index",  "log_index",          "head_block_number",
            "head_block_timestamp", "genesis_header", "genesis_extra_data", "fork_proof_unavailable",
            "base_fee",             "blob_base_fee",  "chain_base_number",  "fork_header_status",
        }) |field|
            std.mem.swap(@FieldType(NodeRuntime, field), &@field(self, field), &@field(stage, field));
        // Rebind storage_cache observers immediately after swapping `state` so
        // `self.state` never retains a dangling pointer to `stage.storage_trie_cache`
        // once `stage.deinit()` runs.
        stage.state.journaled_state.storage_cache.observer = null;
        self.storage_trie_cache.invalidateAll();
        self.account_trie_cache.invalidate();
        self.state.journaled_state.storage_cache.observer = self.storage_trie_cache.observer();
        self.clearHistoricalPrestates();
        self.fork_backend.?.sync_resolver = null;
        self.enableSynchronousForkReads();
        self.dev_runtime.config.block_gas_limit = stage.dev_runtime.config.block_gas_limit;
        std.mem.swap(txpool.TransactionPool, &self.pool, &pending);
        tracker.mutex.lock();
        var retained: usize = 0;
        for (outcomes, replacements, 0..) |outcome, *replacement, index| {
            var entry = &tracker.local_txs.items[index];
            if (outcome == .rebase_tx_dropped) {
                entry.deinit(a);
                continue;
            }
            if (replacement.*) |fresh| {
                entry.deinit(a);
                entry.* = fresh;
                replacement.* = null;
            }
            entry.original_block_number = outcome.rebase_tx_replayed.new_block_number;
            tracker.local_txs.items[retained] = entry.*;
            retained += 1;
        }
        tracker.local_txs.shrinkRetainingCapacity(retained);
        tracker.current_fork_block = new_upstream_head;
        tracker.mutex.unlock();
        for (outcomes) |event| {
            if (self.event_hub != null and event == .rebase_tx_dropped) {
                const hash = event.rebase_tx_dropped.tx_hash;
                if (self.pool.hash_index.get(hash)) |index| {
                    const tx = self.pool.items()[index];
                    self.emitExEx(.{ .tx_pool_add = .{ .tx_hash = hash, .sender = tx.sender.bytes, .nonce = tx.nonce } });
                }
            }
            self.emitExEx(event);
        }
        summary.new_fork_block = new_upstream_head;
        if (self.rpc_subscriptions.hasClients()) {
            var number: u64 = self.chain_base_number + 1;
            while (number <= self.head_block_number) : (number += 1) {
                if (self.blockchain.getBlockByNumberLocal(number)) |block| {
                    self.rpc_subscriptions.publishBlock(self, block, true);
                }
            }
        }
        self.emitExEx(.{ .rebase_completed = .{ .new_fork_block = new_upstream_head, .replayed_count = summary.replayed_count, .dropped_count = summary.dropped_count } });
        return summary;
    }

    pub fn reset(self: *NodeRuntime, mode: ResetForkMode) !void {
        if (mode == .replace and self.gpu_shadow != null) return error.GpuRequiresLocalState;
        self.runtime_mutex.lock();
        defer self.runtime_mutex.unlock();
        if (mode == .replace) {
            // Match startup validation before stopping mining or rebuilding
            // anything that could subsequently be persisted to the datadir.
            if (self.disk != null) return error.DataDirUnsupportedMode;
            if (comptime full_node_enabled) {
                if (self.full != null) return error.DataDirUnsupportedMode;
            }
            if (!self.platform.hasHttp() and self.fork_rpc_resolver == null) return error.ModeUnsupported;
        }
        const restart_interval_on_error = self.interval_task != null;
        self.stopIntervalMiningTimer();
        errdefer if (restart_interval_on_error) {
            self.startBackgroundServices() catch |err| {
                log.err(.mining, "interval_mining_restart_failed_after_reset_error error={s}", .{@errorName(err)});
            };
        };

        const target_fork: ?ForkConfig = switch (mode) {
            .keep_current => self.fork_config,
            .disable => null,
            .replace => |fork| fork,
        };

        if (target_fork) |fork| {
            try validateForkUrl(fork.url);
        }

        const replacement = try createTracker(self.allocator, target_fork);
        self.rebuildState(target_fork) catch |err| {
            if (replacement) |t| {
                t.deinit();
                self.allocator.destroy(t);
            }
            return err;
        };
        self.destroyTracker();
        self.rebase_tracker = replacement;
        self.coinbase = self.default_coinbase;
        self.head_block_number = self.chain_base_number;
        self.head_block_timestamp = self.genesis_header.timestamp;
        self.engine_safe_hash = null;
        self.engine_finalized_hash = null;
        self.clearEngineImportState();
        self.clearReplayStateCache();
        self.clearEngineInvalidPayloads();
        self.gas_price = self.default_gas_price;
        self.base_fee = self.default_base_fee;
        self.blob_base_fee = self.default_blob_base_fee;
        self.max_priority_fee = self.default_max_priority_fee;
        self.mining_config = self.default_mining_config;
        self.pool.clear();
        self.clearRpcFilters();
        self.clearEnginePayloadJobs();
        self.time_offset = 0;
        self.next_block_timestamp = null;
        self.block_timestamp_interval = null;
        self.dev_runtime.resetConfig(self.default_coinbase);
        self.impersonated_accounts.clearRetainingCapacity();
        self.auto_impersonate_account = false;
        try self.resetQueryIndexes(null);
        self.clearSnapshots();
        self.emitForkChanged();
        if (self.background_started or self.mining_config == .interval) try self.startBackgroundServices();
    }

    pub fn setRpcUrl(self: *NodeRuntime, new_url: []const u8) !void {
        self.runtime_mutex.lock();
        defer self.runtime_mutex.unlock();
        try validateForkUrl(new_url);
        if (!self.platform.hasHttp() and self.fork_rpc_resolver == null) return error.ModeUnsupported;

        var fork_cfg = self.fork_config orelse return error.ForkNotEnabled;
        const new_url_owned = try self.allocator.dupe(u8, new_url);
        errdefer self.allocator.free(new_url_owned);
        if (self.rebase_tracker) |tracker| try tracker.setRpcUrl(new_url);
        self.allocator.free(fork_cfg.url);
        fork_cfg.url = new_url_owned;
        self.fork_config = fork_cfg;

        // Upstream changed; clear only remote cache while preserving local overlays.
        if (fork_cfg.block_hash != null and self.fork_header_status == .failed) self.fork_header_status = .pending;
        self.fork_proof_unavailable = false;
        self.state.clearForkCache();
        self.emitForkChanged();
    }

    pub fn stopBackgroundServices(self: *NodeRuntime) void {
        self.stopLightSyncThread();
        self.stopIntervalMiningTimer();
        if (self.rebase_tracker) |tracker| tracker.stopPolling();
        self.background_started = false;
    }

    pub fn deinit(self: *NodeRuntime) void {
        self.stopBackgroundServices();
        if (self.gpu_shadow) |*shadow| shadow.deinit();
        if (comptime !light_only_build) runtime_full.detach(self);
        runtime_disk.detach(self);
        self.datadir_lock.release();
        self.destroyTracker();
        self.runtime_mutex.pool_before.deinit(self.allocator);
        self.blob_verifier.deinit();
        if (self.light) |*light| {
            light.deinit(self.allocator);
            self.light = null;
        }
        self.clearSnapshots();
        self.block_json_cache.clear(self.allocator);
        self.clearRpcFilters();
        self.clearEnginePayloadJobs();
        self.clearEngineImportState();
        self.clearReplayStateCache();
        self.clearEngineInvalidPayloads();
        self.pool.deinit();
        self.dev_runtime.deinit(self.allocator);
        self.console_logs.deinit();
        self.snapshots.deinit();
        self.rpc_filters.deinit();
        self.engine_payload_jobs.deinit();
        self.engine_invalid_payloads.deinit();
        self.pending_transaction_filter_events.deinit(self.allocator);
        self.impersonated_accounts.deinit();
        self.log_index.deinit(self.allocator);
        self.receipt_index.deinit(self.allocator);
        self.blockchain.deinit();
        if (self.genesis_alloc_path) |path| {
            self.allocator.free(path);
            self.genesis_alloc_path = null;
        }
        if (self.genesis_extra_data) |bytes| {
            self.allocator.free(bytes);
            self.genesis_extra_data = null;
        }
        self.clearOwnedBlockBodies();
        self.owned_block_bodies.deinit(self.allocator);
        self.reusable_evm.deinit();
        self.state.journaled_state.storage_cache.observer = null;
        self.clearHistoricalPrestates();
        self.block_json_cache.clear(self.allocator);
        self.state.deinit();
        self.storage_trie_cache.deinit();
        self.allocator.destroy(self.storage_trie_cache);
        self.account_trie_cache.deinit();
        self.engine_pending.deinit(self.allocator);
        self.engine_storage_trie_cache.deinit();
        self.allocator.destroy(self.engine_storage_trie_cache);
        self.engine_account_trie_cache.deinit();
        destroyForkBackend(self.allocator, self.fork_backend);
        freeForkConfig(self.allocator, self.fork_config);
        if (self.engine_sync_fallback_url) |url| {
            self.allocator.free(url);
            self.engine_sync_fallback_url = null;
        }
        self.fork_backend = null;
        self.fork_config = null;
    }

    /// Options shared by every replay of blocks this node already accepted.
    fn replayMaterializeOptions(self: *NodeRuntime) MaterializeImportedBlockOptions {
        return .{
            .infer_legacy_hardfork = self.legacy_fixture_chain,
            .allow_impersonated_legacy = self.genesis_alloc_path == null,
            .source_receipts = &self.receipt_index,
            .reusable_evm = &self.reusable_evm,
            .pq_precompiles = self.post_quantum.enable_pq_precompiles,
        };
    }

    pub fn replayStateToBlock(self: *NodeRuntime, block_number: u64) !state_manager.StateManager {
        if (self.fork_backend != null) return error.HistoricalStateUnavailable;
        if (block_number > self.head_block_number) return error.InvalidParams;
        // Reverse changesets rebuild the state without executing any block.
        if (try history_index.materialize(self, block_number)) |state| return state;

        const target_hash = self.blockchain.getCanonicalHash(block_number) orelse return error.ImportedBlockMissing;
        return self.replayBlockPath(target_hash, .read, null);
    }

    pub fn readStateAtBlock(self: *NodeRuntime, block_number: u64) !*state_manager.StateManager {
        if (block_number > self.head_block_number) return error.InvalidParams;
        if (block_number == self.head_block_number) return &self.state;
        if (self.fork_backend != null) return error.HistoricalStateUnavailable;
        if (comptime full_node_enabled) {
            if (self.full) |host| {
                if (!host.node.flat.historyCovers(block_number)) return error.HistoricalStatePruned;
                const target_hash = (try host.node.chain.getCanonicalHash(block_number)) orelse
                    return error.ImportedBlockMissing;
                self.clearReplayStateCache();
                var sm = try state_manager.StateManager.init(self.allocator, null);
                errdefer sm.deinit();
                self.replay_flat_backend = runtime_full.state_backend.FlatStateBackend.initAtBlock(
                    &host.node.flat,
                    host.node.head_hash,
                    block_number,
                );
                sm.attachBackend(self.replay_flat_backend.?.backend());
                self.replay_state_cache = sm;
                self.replay_state_cache_number = block_number;
                self.replay_state_cache_hash = target_hash;
                return &self.replay_state_cache.?;
            }
        }
        return self.cachedReplayStateToBlock(block_number);
    }

    fn cachedReplayStateToBlock(self: *NodeRuntime, block_number: u64) !*state_manager.StateManager {
        const target_hash = self.blockchain.getCanonicalHash(block_number) orelse return error.ImportedBlockMissing;

        if (self.replay_state_cache != null) {
            const cached_number = self.replay_state_cache_number.?;
            const cached_hash = self.replay_state_cache_hash.?;
            const canonical_cached_hash = self.blockchain.getCanonicalHash(cached_number);
            const cache_still_canonical = if (canonical_cached_hash) |hash|
                std.mem.eql(u8, &hash, &cached_hash)
            else
                false;

            if (cache_still_canonical) {
                if (cached_number == block_number) return &self.replay_state_cache.?;
                // Extend by replay only where history cannot answer, so one
                // block is never served from both sources.
                if (cached_number < block_number and !(try history_index.covers(self, block_number))) {
                    try self.extendReplayStateCache(cached_number + 1, block_number);
                    self.replay_state_cache_number = block_number;
                    self.replay_state_cache_hash = target_hash;
                    return &self.replay_state_cache.?;
                }
            }

            self.clearReplayStateCache();
        }

        if (try history_index.materialize(self, block_number)) |state| {
            self.replay_state_cache = state;
            self.replay_state_cache_number = block_number;
            self.replay_state_cache_hash = target_hash;
            return &self.replay_state_cache.?;
        }
        self.replay_state_cache = try self.replayBlockPath(target_hash, .read, null);
        self.replay_state_cache_number = block_number;
        self.replay_state_cache_hash = target_hash;
        return &self.replay_state_cache.?;
    }

    fn extendReplayStateCache(self: *NodeRuntime, from_block_number: u64, to_block_number: u64) !void {
        if (from_block_number > to_block_number) return;
        // A failure part-way leaves the cache advanced past its recorded block
        // number; drop it so a half-advanced state is never served.
        errdefer self.clearReplayStateCache();

        var temp_receipt_index = receipt_index_mod.ReceiptIndex.init(self.allocator);
        defer temp_receipt_index.deinit(self.allocator);
        var temp_log_index = log_index_mod.LogIndex.init();
        defer temp_log_index.deinit(self.allocator);

        // Match cold replay. An older block may lack its impersonation receipts
        // while a later saved prestate already includes all of its effects.
        var number = from_block_number;
        if (self.historical_prestates.count() != 0 or self.disk != null) {
            var cursor = to_block_number;
            while (true) {
                const hash = self.blockchain.getCanonicalHash(cursor) orelse return error.ImportedBlockMissing;
                const saved: ?state_manager.StateManager = if (self.historical_prestates.getPtr(hash)) |prestate|
                    try copyOverlay(self.allocator, prestate)
                else
                    try history_index.materialize(self, cursor - 1);
                if (saved) |resumed| {
                    self.replay_state_cache.?.deinit();
                    self.replay_state_cache = resumed;
                    number = cursor;
                    break;
                }
                if (cursor == from_block_number) break;
                cursor -= 1;
            }
        }
        while (number <= to_block_number) : (number += 1) {
            const block = self.blockchain.getBlockByNumberLocal(number) orelse return error.ImportedBlockMissing;
            _ = try materializeImportedBlock(
                self.allocator,
                &self.replay_state_cache.?,
                &self.blockchain,
                &temp_receipt_index,
                &temp_log_index,
                self.chain_id,
                self.hardfork_config,
                self.blob_base_fee,
                block,
                self.replayMaterializeOptions(),
            );
        }
    }

    /// A copy of the canonical head state when `block_hash` is the canonical
    /// head, or null when the caller must replay. Dev state overrides move
    /// `state` off the transaction stream, so any recorded override, like a
    /// fork backend, forces the replay path.
    fn copyCanonicalHeadState(self: *NodeRuntime, block_hash: [32]u8) !?state_manager.StateManager {
        if (self.fork_backend != null) return null;
        if (self.historical_prestate_dirty or self.historical_prestates.count() != 0) return null;
        const head_hash = self.blockchain.getCanonicalHash(self.head_block_number) orelse return null;
        if (!std.mem.eql(u8, &head_hash, &block_hash)) return null;
        std.debug.assert(self.blockchain.getBlockLocal(block_hash) != null);
        return try copyOverlay(self.allocator, &self.state);
    }

    pub fn replayStateToBlockHash(self: *NodeRuntime, block_hash: [32]u8) !state_manager.StateManager {
        if (self.fork_backend != null) return error.HistoricalStateUnavailable;
        return self.replayBlockPath(block_hash, .read, null);
    }

    fn replayEngineParent(self: *NodeRuntime, hash: [32]u8) !state_manager.StateManager {
        if (self.fork_backend != null) return error.HistoricalStateUnavailable;
        // Compare the very bytes parsed on a miss. Edits of equal size and
        // file I/O errors must remain observable on repeated engine replays.
        const bytes = if (self.genesis_alloc_path) |path|
            try std.fs.cwd().readFileAlloc(self.allocator, path, genesis_alloc.max_file_bytes)
        else
            null;
        defer if (bytes) |data| self.allocator.free(data);
        if (bytes) |data| self.engine_parents.checkGenesis(data);
        return self.replayBlockPath(hash, .engine, bytes);
    }

    /// The state `block` was mined on, dev overrides included, from the datadir
    /// history. Unlike `historical_prestates` it survives a restart. Null when
    /// `block` is not canonical or history does not cover its parent.
    fn recordedParentState(self: *NodeRuntime, block: primitives.Block.Block) !?state_manager.StateManager {
        if (block.header.number == 0) return null;
        const canonical = self.blockchain.getCanonicalHash(block.header.number) orelse return null;
        if (!std.mem.eql(u8, &canonical, &block.hash)) return null;
        return history_index.materialize(self, block.header.number - 1);
    }

    /// Rebuilds the state at the end of `block_hash`. Reads and traces start from
    /// the nearest state saved before a block that a dev override preceded,
    /// because no transaction carries the override. The datadir history serves
    /// the same purpose after a restart. Otherwise replay starts from genesis, or
    /// for `.engine` from a remembered parent.
    fn replayBlockPath(
        self: *NodeRuntime,
        block_hash: [32]u8,
        mode: enum { read, trace, engine },
        genesis_bytes: ?[]const u8,
    ) !state_manager.StateManager {
        const for_trace = mode == .trace;
        var path = std.ArrayList(primitives.Block.Block){};
        defer path.deinit(self.allocator);

        var checkpoint_state: ?*state_manager.StateManager = null;
        var recorded: ?state_manager.StateManager = null;
        var cursor = self.blockchain.getBlockLocal(block_hash) orelse return error.ImportedBlockMissing;
        while (true) {
            if (mode == .engine) {
                checkpoint_state = self.engine_parents.find(cursor.hash);
                if (checkpoint_state != null) break;
            }
            if (cursor.header.number <= self.chain_base_number) break;
            try path.append(self.allocator, cursor);
            if (mode != .engine) {
                checkpoint_state = self.historical_prestates.getPtr(cursor.hash);
                if (checkpoint_state != null) break;
                recorded = try self.recordedParentState(cursor);
                if (recorded != null) break;
            }
            cursor = self.blockchain.getBlockLocal(cursor.header.parent_hash) orelse return error.MissingParentBlock;
        }

        if (mode == .engine and checkpoint_state == null) self.engine_import_genesis_replays +|= 1;
        var historical = if (recorded) |state|
            state
        else if (checkpoint_state) |state|
            try copyOverlay(self.allocator, state)
        else if (genesis_bytes) |bytes| seed: {
            var seed_state = try state_manager.StateManager.init(self.allocator, null);
            errdefer seed_state.deinit();
            var loaded = try genesis_alloc.loadGenesisJson(self.allocator, &seed_state, bytes);
            loaded.deinit(self.allocator);
            break :seed seed_state;
        } else try self.initReplayStateWithBackend(if (for_trace) self.fork_backend else null);
        errdefer historical.deinit();

        var receipt_index = receipt_index_mod.ReceiptIndex.init(self.allocator);
        defer receipt_index.deinit(self.allocator);
        var log_index = log_index_mod.LogIndex.init();
        defer log_index.deinit(self.allocator);

        var options = self.replayMaterializeOptions();
        // Parent reconstruction needs post-state only. The actual candidate
        // still undergoes strict receipt, bloom and state-root validation.
        if (mode == .engine) options.replay_only = true;
        if (for_trace) {
            options.replay_only = true;
            options.backend = self.evm_backend;
        }
        var index = path.items.len;
        while (index > 0) {
            index -= 1;
            _ = try materializeImportedBlock(
                self.allocator,
                &historical,
                &self.blockchain,
                &receipt_index,
                &log_index,
                self.chain_id,
                self.hardfork_config,
                self.blob_base_fee,
                path.items[index],
                options,
            );
            if (mode == .engine) self.engine_parents.replayed_blocks +|= 1;
        }
        if (mode == .engine and (checkpoint_state == null or path.items.len != 0)) {
            self.engine_parents.remember(self.allocator, block_hash, &historical);
        }

        return historical;
    }

    pub fn traceHistoricalBlock(
        self: *NodeRuntime,
        block: primitives.Block.Block,
        trace: HistoricalTrace,
    ) !void {
        std.debug.assert(trace.first <= trace.last);
        std.debug.assert(trace.last < block.body.transactions.len);
        var flat_trace_backend: if (full_node_enabled) runtime_full.state_backend.FlatStateBackend else void = undefined;
        var recent_hashes_buf: [256][32]u8 = undefined;
        var precomputed_recent_hashes: ?[]const [32]u8 = null;

        var historical = if (self.historical_prestates.getPtr(block.hash)) |state|
            try copyOverlay(self.allocator, state)
        else if (comptime full_node_enabled) blk: {
            if (self.full) |host| {
                if (block.header.number > 0 and host.node.flat.historyCovers(block.header.number - 1)) {
                    var sm = try state_manager.StateManager.init(self.allocator, null);
                    errdefer sm.deinit();
                    flat_trace_backend = runtime_full.state_backend.FlatStateBackend.initAtBlock(
                        &host.node.flat,
                        host.node.head_hash,
                        block.header.number - 1,
                    );
                    sm.attachBackend(flat_trace_backend.backend());
                    precomputed_recent_hashes = try runtime_full.queries.fillRecentCanonicalHashes(
                        &host.node.chain,
                        block.header.number,
                        &recent_hashes_buf,
                    );
                    try runtime_full.overrides.applyBlock(self, block.header.number, block.hash, &sm);
                    break :blk sm;
                }
            }
            break :blk (try self.recordedParentState(block)) orelse try self.replayBlockPath(block.header.parent_hash, .trace, null);
        } else (try self.recordedParentState(block)) orelse try self.replayBlockPath(block.header.parent_hash, .trace, null);
        defer {
            historical.detachBackend();
            historical.deinit();
        }

        var receipts = receipt_index_mod.ReceiptIndex.init(self.allocator);
        defer receipts.deinit(self.allocator);
        var logs = log_index_mod.LogIndex.init();
        defer logs.deinit(self.allocator);
        var options = self.replayMaterializeOptions();
        options.trace = trace;
        options.backend = self.evm_backend;
        options.precomputed_recent_hashes = precomputed_recent_hashes;
        _ = try materializeImportedBlock(
            self.allocator,
            &historical,
            &self.blockchain,
            &receipts,
            &logs,
            self.chain_id,
            self.hardfork_config,
            self.blob_base_fee,
            block,
            options,
        );
    }

    fn captureHistoricalPrestate(self: *NodeRuntime) !?state_manager.StateManager {
        if (!self.historical_prestate_dirty) return null;
        try self.historical_prestates.ensureUnusedCapacity(self.allocator, 1);
        return try copyOverlay(self.allocator, &self.state);
    }

    fn pruneHistoricalPrestates(self: *NodeRuntime) void {
        var index: usize = 0;
        while (index < self.historical_prestates.count()) {
            const hash = self.historical_prestates.keys()[index];
            if (self.blockchain.getBlockLocal(hash) != null) {
                index += 1;
                continue;
            }
            self.historical_prestates.values()[index].deinit();
            self.historical_prestates.swapRemoveAt(index);
        }
    }

    fn clearHistoricalPrestates(self: *NodeRuntime) void {
        for (self.historical_prestates.values()) |*state| state.deinit();
        self.historical_prestates.deinit(self.allocator);
        self.historical_prestates = .{};
        self.historical_prestate_dirty = false;
    }

    fn initReplayState(self: *NodeRuntime) !state_manager.StateManager {
        return self.initReplayStateWithBackend(null);
    }

    fn initReplayStateWithBackend(
        self: *NodeRuntime,
        backend: ?*state_manager.ForkBackend,
    ) !state_manager.StateManager {
        var historical = try state_manager.StateManager.init(self.allocator, backend);
        errdefer historical.deinit();

        if (self.genesis_alloc_path) |path| {
            var loaded = try genesis_alloc.loadGenesisFile(self.allocator, &historical, path);
            defer loaded.deinit(self.allocator);
        } else {
            // Replay starts from the same genesis allocation `init` built.
            try genesis.seedDevGenesisState(&historical, &self.managed_accounts, self.initial_balance, self.fork_backend != null);
        }

        return historical;
    }

    fn materializeCanonicalStateAndIndexes(self: *NodeRuntime, block_number: u64) !CanonicalMaterialization {
        var historical = try self.initReplayState();
        errdefer historical.deinit();

        var receipt_index = receipt_index_mod.ReceiptIndex.init(self.allocator);
        errdefer receipt_index.deinit(self.allocator);
        var log_index = log_index_mod.LogIndex.init();
        errdefer log_index.deinit(self.allocator);

        var number: u64 = self.chain_base_number + 1;
        while (number <= block_number) : (number += 1) {
            const block = (try self.blockchain.getBlockByNumber(number)) orelse return error.ImportedBlockMissing;
            // A canonical rebuild still needs every earlier receipt and log.
            // Restore each override at its boundary without discarding indexes.
            if (self.historical_prestates.getPtr(block.hash)) |prestate| {
                const resumed = try copyOverlay(self.allocator, prestate);
                historical.deinit();
                historical = resumed;
            }
            _ = try materializeImportedBlock(
                self.allocator,
                &historical,
                &self.blockchain,
                &receipt_index,
                &log_index,
                self.chain_id,
                self.hardfork_config,
                self.blob_base_fee,
                block,
                self.replayMaterializeOptions(),
            );
        }

        return .{
            .state = historical,
            .receipt_index = receipt_index,
            .log_index = log_index,
        };
    }

    fn materializeCanonicalExtension(self: *NodeRuntime, from_block_number: u64, to_block_number: u64) !void {
        if (to_block_number <= from_block_number) return;

        var receipt_backup = try self.receipt_index.clone(self.allocator);
        var receipt_backup_live = true;

        // The shared restore/free defer below is not registered yet, so a
        // failed log clone must release the receipt backup itself.
        var log_backup = self.log_index.clone(self.allocator) catch |err| {
            receipt_backup.deinit(self.allocator);
            return err;
        };
        var log_backup_live = true;
        var indexes_committed = false;
        defer {
            if (!indexes_committed) {
                self.receipt_index.deinit(self.allocator);
                self.log_index.deinit(self.allocator);
                self.receipt_index = receipt_backup;
                self.log_index = log_backup;
                receipt_backup_live = false;
                log_backup_live = false;
            }
            if (receipt_backup_live) receipt_backup.deinit(self.allocator);
            if (log_backup_live) log_backup.deinit(self.allocator);
        }

        try self.state.checkpoint();
        var state_committed = false;
        defer if (!state_committed) self.state.revert();

        var options = self.replayMaterializeOptions();
        // Rebuilding a block may replace its entry in the destination index.
        options.source_receipts = &receipt_backup;
        options.state_root_caches = .{
            .storage_trie_cache = self.storage_trie_cache,
            .account_trie_cache = &self.account_trie_cache,
        };
        var number = from_block_number + 1;
        while (number <= to_block_number) : (number += 1) {
            const block = (try self.blockchain.getBlockByNumber(number)) orelse return error.ImportedBlockMissing;
            _ = try materializeImportedBlock(
                self.allocator,
                &self.state,
                &self.blockchain,
                &self.receipt_index,
                &self.log_index,
                self.chain_id,
                self.hardfork_config,
                self.blob_base_fee,
                block,
                options,
            );
            // The first block seeded the trie from this extension's state.
            // No unrelated mutation is possible until this loop finishes.
            options.continuous_account_trie = true;
        }

        self.state.commit();
        state_committed = true;
        indexes_committed = true;
        receipt_backup.deinit(self.allocator);
        receipt_backup_live = false;
        log_backup.deinit(self.allocator);
        log_backup_live = false;
    }

    /// One record per block this process executed and validated. It is never
    /// written for a block already held or for a forkchoice head selection,
    /// so the Mainnet proof can attribute executed heights to a process
    /// (`bench/cross-client/mainnet_proof_execution.mjs`).
    fn logEnginePayloadExecuted(block: primitives.Block.Block) void {
        log.info(.rpc, "engine_payload_executed block_number={} block_hash=0x{x} gas_used={} txs={}", .{
            block.header.number,
            block.hash,
            block.header.gas_used,
            block.body.transactions.len,
        });
    }

    pub fn importEnginePayloadBlock(
        self: *NodeRuntime,
        payload_block: primitives.Block.Block,
        requests_hash: ?[32]u8,
    ) anyerror!EnginePayloadImportResult {
        return self.importEnginePayloadBlockWithOptions(payload_block, requests_hash, null, null, null);
    }

    /// Like `importEnginePayloadBlock`, for callers (such as Engine API JSON-RPC
    /// `parseEngineNewPayload`) that just derived `payload_block.header.transactions_root`
    /// directly from `payload_block.body.transactions`, avoiding a duplicate tx-trie pass.
    pub fn importEnginePayloadBlockTrustedTxsRoot(
        self: *NodeRuntime,
        payload_block: primitives.Block.Block,
        requests_hash: ?[32]u8,
    ) anyerror!EnginePayloadImportResult {
        return self.importEnginePayloadBlockWithOptions(
            payload_block,
            requests_hash,
            payload_block.header.transactions_root,
            null,
            null,
        );
    }

    pub fn importEnginePayloadBlockTrustedTxsRootWithDecoded(
        self: *NodeRuntime,
        payload_block: primitives.Block.Block,
        requests_hash: ?[32]u8,
        predecoded_inputs: ?[]const sender_recovery.Input,
        precomputed_tx_hashes: ?[]const [32]u8,
    ) anyerror!EnginePayloadImportResult {
        return self.importEnginePayloadBlockWithOptions(
            payload_block,
            requests_hash,
            payload_block.header.transactions_root,
            predecoded_inputs,
            precomputed_tx_hashes,
        );
    }

    fn importEnginePayloadBlockWithOptions(
        self: *NodeRuntime,
        payload_block: primitives.Block.Block,
        requests_hash: ?[32]u8,
        precomputed_transactions_root: ?[32]u8,
        predecoded_inputs: ?[]const sender_recovery.Input,
        precomputed_tx_hashes: ?[]const [32]u8,
    ) anyerror!EnginePayloadImportResult {
        var block = payload_block;
        var block_scope = telemetry.BlockScope.begin(.engine_new_payload, block.header.number);
        block_scope.attach();
        defer block_scope.cancel();
        const prof = telemetry.currentBlockProfile();
        const t_hdr = if (prof != null) telemetry.nowNs() else 0;
        const computed_hash = block_builder.computeHeaderHashWithRequestsHash(self.allocator, &block.header, requests_hash) catch |err| {
            block_scope.cancel();
            if (err == error.OutOfMemory) return err;
            return .{ .status = .invalid_block_hash, .validation_error = "invalid block hash" };
        };
        if (prof) |p| p.header_check_ns +|= telemetry.elapsedNs(t_hdr);
        if (!std.mem.eql(u8, &computed_hash, &block.hash)) {
            block_scope.cancel();
            return .{ .status = .invalid_block_hash, .validation_error = "blockHash does not match payload header" };
        }

        if (self.engine_invalid_payloads.get(block.hash)) |record| {
            block_scope.cancel();
            return .{
                .status = .invalid,
                .latest_valid_hash = record.latest_valid_hash,
                .validation_error = record.validation_error,
            };
        }

        const existing_block = self.blockchain.getBlockLocal(block.hash) orelse
            (if (comptime !light_only_build) try runtime_full.ensureLocalBlock(self, block.hash) else null);
        if (existing_block) |existing| {
            const already_staged = if (comptime full_node_enabled) blk: {
                if (self.full) |host| {
                    const canon_hash = self.blockchain.getCanonicalHash(existing.header.number) orelse
                        (try host.node.chain.getCanonicalHash(existing.header.number));
                    const is_canonical_persisted = if (canon_hash) |ch|
                        std.mem.eql(u8, &ch, &block.hash) and existing.header.number <= self.head_block_number
                    else
                        false;
                    break :blk is_canonical_persisted or host.node.flat.layers.contains(block.hash);
                }
                break :blk existing.header.number <= self.head_block_number;
            } else existing.header.number <= self.head_block_number;
            if (already_staged) {
                block_scope.cancel();
                return .{ .status = .valid, .latest_valid_hash = block.hash };
            }
        }

        const candidate_parent = self.blockchain.getBlockLocal(block.header.parent_hash) orelse
            (if (comptime !light_only_build) try runtime_full.ensureLocalBlock(self, block.header.parent_hash) else null);
        const local_parent: ?primitives.Block.Block = if (candidate_parent) |p|
            (if (self.hasExecutableState(p)) p else null)
        else
            null;
        const parent = local_parent orelse parent: {
            if (self.engine_invalid_payloads.get(block.header.parent_hash)) |record| {
                try self.rememberInvalidEnginePayload(
                    block.hash,
                    record.latest_valid_hash,
                    record.validation_error orelse "invalid ancestor",
                );
                return .{
                    .status = .invalid,
                    .latest_valid_hash = record.latest_valid_hash,
                    .validation_error = record.validation_error orelse "invalid ancestor",
                };
            }
            // Avoid blocking the runtime mutex trying to backfill hundreds of blocks
            // when the node is far behind (e.g. during initial mainnet snap sync).
            if (block.header.number > self.head_block_number +| ENGINE_SYNC_FALLBACK_MAX_ANCESTORS) {
                self.recordClSyncTarget(block.hash, self.cl_sync_safe_hash, self.cl_sync_finalized_hash);
                return .{ .status = .syncing };
            }
            // Payload validation NEVER triggers persisted state rewinds; only
            // forward ancestor catch-up from an executable FlatDb layer is allowed.
            if (try self.importEngineMissingAncestors(block.header.parent_hash, .{}, null)) {
                if (self.engine_invalid_payloads.get(block.header.parent_hash)) |record| {
                    try self.rememberInvalidEnginePayload(
                        block.hash,
                        record.latest_valid_hash,
                        record.validation_error orelse "invalid ancestor",
                    );
                    return .{
                        .status = .invalid,
                        .latest_valid_hash = record.latest_valid_hash,
                        .validation_error = record.validation_error orelse "invalid ancestor",
                    };
                }
                if (self.blockchain.getBlockLocal(block.header.parent_hash)) |resolved_parent| {
                    if (self.hasExecutableState(resolved_parent)) break :parent resolved_parent;
                }
            }
            return .{ .status = .syncing };
        };

        var replayed_state: ?state_manager.StateManager = null;
        defer if (replayed_state) |*state| self.discardFreshEngineState(state);
        var checkpointed_import_state = false;
        defer if (checkpointed_import_state) {
            self.engine_import_state.?.revert();
            // A rejected payload may already have computed its post-state root.
            self.engine_account_trie_cache.invalidate();
        };
        var temp_receipt_index = receipt_index_mod.ReceiptIndex.init(self.allocator);
        defer temp_receipt_index.deinit(self.allocator);
        var temp_log_index = log_index_mod.LogIndex.init();
        defer temp_log_index.deinit(self.allocator);
        var receipt_log_arena = std.heap.ArenaAllocator.init(self.allocator);
        defer receipt_log_arena.deinit();
        var receipt_logs_in_arena = false;
        var captured = engine_pending.CapturedBlock{};
        var captured_owned = true;
        defer if (captured_owned) {
            if (receipt_logs_in_arena) {
                self.allocator.free(captured.receipts);
                if (captured.diff) |*diff| diff.deinit(self.allocator);
                captured = .{};
            } else {
                captured.deinit(self.allocator);
            }
        };

        var full_sm_ptr: if (light_only_build) void else ?*state_manager.StateManager = if (light_only_build) {} else null;
        defer if (comptime !light_only_build) {
            if (full_sm_ptr) |s| {
                s.resetOverlay();
                s.detachBackend();
            }
        };
        var full_hook_ctx: if (full_node_enabled) runtime_full.PreviewRootHookCtx else void = undefined;
        var full_hook_initialized = false;
        defer if (comptime full_node_enabled) {
            if (full_hook_initialized) full_hook_ctx.deinit();
        };
        var prewarm_hints: if (light_only_build) void else prewarmer_mod.OwnedBlockHints =
            if (light_only_build) {} else .{};
        defer if (comptime !light_only_build) prewarm_hints.deinit(self.allocator);
        const using_full = if (comptime full_node_enabled) self.full != null else false;

        const t_replay = if (prof != null) telemetry.nowNs() else 0;
        var state_root_caches = block_builder.StateRootCaches{ .account_trie_cache = &self.engine_account_trie_cache };
        const sm = blk: {
            if (comptime full_node_enabled) {
                if (self.full) |host| {
                    const reused_sm = try host.acquireImportStateManager();
                    full_sm_ptr = reused_sm;
                    host.node.attachStateManager(reused_sm, parent.hash);
                    const fork_at_block = hardfork_schedule.resolveHardforkWithConfig(
                        self.hardfork_config,
                        block.header.number,
                        block.header.timestamp,
                    );
                    full_hook_ctx = .{
                        .host = host,
                        .parent_hash = parent.hash,
                        .prune_empty = fork_at_block.isAtLeast(.SPURIOUS_DRAGON),
                        .capture_layer = true,
                        .block_number = block.header.number,
                        .block_hash = block.hash,
                    };
                    full_hook_initialized = true;
                    break :blk reused_sm;
                }
            }
            if (self.engine_import_state_hash) |cached_hash| {
                if (self.engine_import_state != null and std.mem.eql(u8, &cached_hash, &parent.hash)) {
                    try self.engine_import_state.?.checkpoint();
                    checkpointed_import_state = true;
                    state_root_caches.storage_trie_cache = self.engine_storage_trie_cache;
                    break :blk &self.engine_import_state.?;
                }
            }

            // After a restart, a snapshot revert, or on the first payload,
            // the parent is usually the canonical head `state` already holds.
            replayed_state = try self.copyCanonicalHeadState(parent.hash);
            if (replayed_state == null) {
                replayed_state = try self.replayEngineParent(parent.hash);
            }
            self.attachEngineTrieCaches(&replayed_state.?, &state_root_caches);
            break :blk &replayed_state.?;
        };
        defer if (comptime !light_only_build) {
            if (using_full) {
                runtime_full.stopPrewarm(self);
                if (comptime full_node_enabled) {
                    if (self.full) |host| host.node.attachStateManager(&self.state, host.node.head_hash);
                }
            }
        };
        if (prof) |p| p.state_replay_ns +|= telemetry.elapsedNs(t_replay);

        var engine_recent_hashes: [256][32]u8 = undefined;
        const precomputed_recent_hashes: ?[]const [32]u8 = if (using_full and block.header.number > 0)
            try self.recentBlockHashesFromTip(parent.hash, &engine_recent_hashes)
        else
            null;

        var prewarm_target = if (comptime !light_only_build)
            PrewarmTarget{ .rt = self, .hints = &prewarm_hints }
        else {};

        var pre_encoded = if (comptime full_node_enabled) runtime_full.PreEncodedStageBytes{} else {};
        defer if (comptime full_node_enabled) pre_encoded.deinit(self.allocator);

        _ = materializeImportedBlock(
            self.allocator,
            sm,
            &self.blockchain,
            &temp_receipt_index,
            &temp_log_index,
            self.chain_id,
            self.hardfork_config,
            self.blob_base_fee,
            block,
            .{
                .backend = self.evm_backend,
                .strict = true,
                .validate_tx_chain_id = true,
                .requests_hash = requests_hash,
                .require_system_contracts = self.genesis_alloc_path != null,
                .reusable_evm = &self.reusable_evm,
                .pq_precompiles = self.post_quantum.enable_pq_precompiles,
                .state_root_caches = state_root_caches,
                .continuous_account_trie = checkpointed_import_state,
                .skip_block_checkpoint = using_full,
                .capture = if (using_full)
                    .{ .staged = &captured.receipts }
                else
                    .{ .pending = &captured },
                .pre_encoded_stage = if (comptime light_only_build or !full_node_enabled) {} else if (using_full)
                    &pre_encoded
                else
                    null,
                .precomputed_transactions_root = precomputed_transactions_root,
                .predecoded_inputs = predecoded_inputs,
                .precomputed_tx_hashes = precomputed_tx_hashes,
                .precomputed_recent_hashes = precomputed_recent_hashes,
                .receipt_logs_arena = if (using_full) &receipt_log_arena else null,
                .receipt_logs_in_arena = if (using_full) &receipt_logs_in_arena else null,
                .prewarm_target = if (comptime light_only_build) {} else if (using_full) &prewarm_target else null,
                .state_root_hook = if (comptime light_only_build) {} else if (comptime !full_node_enabled)
                    null
                else if (using_full)
                    full_hook_ctx.hook()
                else
                    null,
            },
        ) catch |err| {
            block_scope.cancel();
            // Local faults (allocation, EVM setup, state backend) say nothing
            // about the payload; caching them would make a valid block
            // permanently INVALID. Surface them as internal errors instead.
            if (!isDeterministicPayloadError(err)) return err;
            log.warn(.rpc, "engine_new_payload_invalid block_number={} error={s}", .{ block.header.number, @errorName(err) });
            try self.rememberInvalidEnginePayload(block.hash, parent.hash, @errorName(err));
            return .{ .status = .invalid, .latest_valid_hash = parent.hash, .validation_error = @errorName(err) };
        };

        const t_persist = if (prof != null) telemetry.nowNs() else 0;
        var owned_body = try chain_import.cloneBlockBody(self.allocator, &block);
        owned_body.requests_hash = requests_hash;
        var owned = false;
        errdefer if (!owned) owned_body.deinit(self.allocator);
        // Reserve the body slot first: an append failure after putBlock would
        // free owned_body while the blockchain still borrows its slices.
        try self.owned_block_bodies.ensureUnusedCapacity(self.allocator, 1);
        try self.blockchain.putBlock(block);
        self.owned_block_bodies.appendAssumeCapacity(owned_body);
        owned = true;

        if (comptime !light_only_build) {
            if (using_full) {
                try runtime_full.stageEngineBlock(
                    self,
                    full_sm_ptr.?,
                    block,
                    parent.hash,
                    captured.receipts,
                    full_hook_ctx.prune_empty,
                    if (comptime full_node_enabled) full_hook_ctx.takeLayer() else {},
                    if (comptime full_node_enabled) &pre_encoded else null,
                );
                // Re-anchor `host.node.state_adapter` to canonical head for RPC reads.
                // Receipts and logs are stored durably in `DiskChainStore` keyed by
                // block hash (with canonical `tx_index` and `log_blooms` updated
                // atomically on forkchoice promotion), so we never duplicate them into
                // unbounded in-RAM `receipt_index`/`log_index` (preventing both sibling
                // log corruption and unbounded RSS growth).
                if (comptime full_node_enabled) {
                    if (self.full) |host| host.node.attachStateManager(&self.state, host.node.head_hash);
                }
                if (prof) |p| p.persist_ns +|= telemetry.elapsedNs(t_persist);
                logEnginePayloadExecuted(block);
                block_scope.end(block.body.transactions.len, block.header.gas_used);
                return .{ .status = .valid, .latest_valid_hash = block.hash };
            }
        }
        if (checkpointed_import_state) {
            self.engine_import_state.?.commit();
            checkpointed_import_state = false;
            self.engine_import_state_hash = block.hash;
        } else {
            const import_state = replayed_state orelse return error.ImportedBlockMissing;
            replayed_state = null;
            self.clearReplayStateCache();
            self.adoptEngineImportState(import_state, block.hash);
            self.engine_pending.reset(self.allocator, parent.hash);
        }
        captured_owned = false;
        self.engine_pending.append(self.allocator, .{
            .hash = block.hash,
            .parent_hash = parent.hash,
            .number = block.header.number,
            .captured = captured,
        });
        if (prof) |p| p.persist_ns +|= telemetry.elapsedNs(t_persist);
        logEnginePayloadExecuted(block);
        block_scope.end(block.body.transactions.len, block.header.gas_used);

        return .{ .status = .valid, .latest_valid_hash = block.hash };
    }

    pub fn setEngineCanonicalHead(self: *NodeRuntime, head_hash: [32]u8) !EnginePayloadImportResult {
        var session = ForkchoiceRewindSession{};
        defer session.deinitAndRollbackIfUncommitted(self);
        _ = (try self.prepareEngineForkchoiceHead(head_hash, null, &session)) orelse {
            if (self.engineInvalidPayloadResult(head_hash)) |invalid| {
                return .{
                    .status = .invalid,
                    .latest_valid_hash = invalid.latest_valid_hash,
                    .validation_error = invalid.validation_error,
                };
            }
            return .{ .status = .syncing };
        };
        const result = try self.setEngineCanonicalHeadDirect(head_hash);
        if (result.status == .valid) session.commit();
        return result;
    }

    /// Promotes an already-prepared `head_hash` (whose state layer is present in
    /// `FlatDb.layers` or already canonical) to canonical head without triggering
    /// nested ancestor resolution. Callers using `ForkchoiceRewindSession` must
    /// call `session.commit()` only after this returns `.valid`.
    pub fn setEngineCanonicalHeadDirect(self: *NodeRuntime, head_hash: [32]u8) !EnginePayloadImportResult {
        return self.setEngineCanonicalHeadImpl(head_hash, .{});
    }

    pub fn setEngineCanonicalHeadWithFinality(
        self: *NodeRuntime,
        head_hash: [32]u8,
        safe_hash: ?[32]u8,
        finalized_hash: ?[32]u8,
    ) !EnginePayloadImportResult {
        const fin = self.ratchetFinalized(finalized_hash);
        const safe = self.clampSafeToFinalized(safe_hash, fin);
        return self.setEngineCanonicalHeadImpl(head_hash, if (comptime !light_only_build) .{
            .apply = true,
            .safe_hash = safe,
            .finalized_hash = fin,
        } else .{});
    }

    fn setEngineCanonicalHeadImpl(
        self: *NodeRuntime,
        head_hash: [32]u8,
        finality: if (light_only_build) struct {} else runtime_full.PromoteFinality,
    ) !EnginePayloadImportResult {
        const head_block = self.blockchain.getBlockLocal(head_hash) orelse
            (if (comptime !light_only_build) try runtime_full.ensureLocalBlock(self, head_hash) else null) orelse {
            return .{ .status = .syncing };
        };
        const current_head_hash = self.blockchain.getCanonicalHash(self.head_block_number) orelse
            (if (comptime full_node_enabled)
                (if (self.full) |host| try host.node.chain.getCanonicalHash(self.head_block_number) else null)
            else
                null);
        const already_current = if (current_head_hash) |hash| std.mem.eql(u8, &hash, &head_hash) else false;
        if (!already_current and !self.hasExecutableState(head_block)) {
            return .{ .status = .syncing };
        }
        // Capture the canonical tip before setCanonicalHead moves it; afterwards
        // the store reports the new head and stale heights would survive.
        const previous_canonical_max = self.blockchain.getHeadBlockNumber() orelse self.head_block_number;

        // Collect canonical-branch tx hashes BEFORE mutating state/blockchain
        // so an OOM here never leaves new state installed under the old head.
        // Skip the walk completely when both mempool and subscription clients are empty.
        var pre_collected_mined_hashes = std.ArrayList([32]u8){};
        defer pre_collected_mined_hashes.deinit(self.allocator);
        var first_new_canonical: ?u64 = null;
        const need_pool_eviction = self.pool.pendingCount() + self.pool.queuedCount() > 0;
        const need_sub_publish = self.rpc_subscriptions.hasClients();
        if (!already_current and (need_pool_eviction or need_sub_publish)) {
            var cursor = self.blockchain.getBlockLocal(head_hash) orelse return error.ImportedBlockMissing;
            while (true) {
                if (current_head_hash) |hash| {
                    if (std.mem.eql(u8, &cursor.hash, &hash)) break;
                }
                const old_canonical = self.blockchain.getCanonicalHash(cursor.header.number) orelse
                    (if (comptime full_node_enabled)
                        (if (self.full) |host| try host.node.chain.getCanonicalHash(cursor.header.number) else null)
                    else
                        null);
                if (old_canonical) |canon| {
                    if (std.mem.eql(u8, &canon, &cursor.hash)) break;
                }
                first_new_canonical = cursor.header.number;
                if (need_pool_eviction) {
                    for (cursor.body.transactions) |tx| {
                        try pre_collected_mined_hashes.append(self.allocator, tx_encoding.transactionHash(tx.raw));
                    }
                }
                if (cursor.header.number == 0) break;
                cursor = self.blockchain.getBlockLocal(cursor.header.parent_hash) orelse
                    (if (comptime !light_only_build) try runtime_full.ensureLocalBlock(self, cursor.header.parent_hash) else null) orelse
                    return error.ImportedBlockMissing;
            }
        }

        var post_commit_error: ?anyerror = null;
        if (comptime full_node_enabled) {
            if (already_current) try runtime_full.prepareCurrentFinality(self, finality);
        }
        if (!already_current) {
            const previous_head_hash = current_head_hash;
            const previous_head_number = self.head_block_number;
            const can_extend_current = if (previous_head_hash) |hash|
                head_block.header.number >= previous_head_number and self.localBlockIsAncestorOf(hash, head_hash)
            else
                false;

            try self.blockchain.setCanonicalHead(head_hash);
            const full_promoted = if (comptime !light_only_build) blk: {
                if (self.full != null) {
                    runtime_full.promoteEngineHead(
                        self,
                        head_hash,
                        head_block.header.number,
                        previous_head_hash,
                        previous_head_number,
                        finality,
                    ) catch |err| {
                        // Disk promotion succeeded but a later state or finality batch failed.
                        // Publish the same head in RAM before returning the write error.
                        if (std.mem.eql(u8, &self.full.?.node.head_hash, &head_hash)) {
                            post_commit_error = err;
                            break :blk true;
                        }
                        if (previous_head_hash) |hash| {
                            self.blockchain.setCanonicalHead(hash) catch |rollback_err| {
                                log.warn(.startup, "canonical_head_rollback_failed error={s}", .{@errorName(rollback_err)});
                            };
                            self.pruneCanonicalChainAbove(previous_head_number, @max(previous_canonical_max, head_block.header.number));
                        }
                        return err;
                    };
                    break :blk true;
                }
                break :blk false;
            } else false;
            if (full_promoted) {} else if (can_extend_current) {
                self.extendCanonicalHead(previous_head_hash.?, previous_head_number, head_block) catch |err| {
                    if (previous_head_hash) |hash| {
                        self.blockchain.setCanonicalHead(hash) catch |rollback_err| {
                            log.warn(.startup, "canonical_head_rollback_failed error={s}", .{@errorName(rollback_err)});
                        };
                        self.pruneCanonicalChainAbove(previous_head_number, @max(previous_canonical_max, head_block.header.number));
                    }
                    return err;
                };
            } else {
                var materialized = self.materializeCanonicalStateAndIndexes(head_block.header.number) catch |err| {
                    if (previous_head_hash) |hash| {
                        self.blockchain.setCanonicalHead(hash) catch |rollback_err| {
                            log.warn(.startup, "canonical_head_rollback_failed error={s}", .{@errorName(rollback_err)});
                        };
                        self.pruneCanonicalChainAbove(previous_head_number, @max(previous_canonical_max, head_block.header.number));
                    }
                    return err;
                };
                var materialized_assigned = false;
                defer if (!materialized_assigned) materialized.deinit(self.allocator);
                self.engine_fcu_replayed_blocks += head_block.header.number;
                self.clearSnapshots();
                self.state.deinit();
                self.receipt_index.deinit(self.allocator);
                self.log_index.deinit(self.allocator);
                self.state = materialized.state;
                self.storage_trie_cache.invalidateAll();
                self.state.journaled_state.storage_cache.observer = self.storage_trie_cache.observer();
                self.invalidateDiskAccountTracking();
                self.receipt_index = materialized.receipt_index;
                self.log_index = materialized.log_index;
                materialized_assigned = true;
            }
        }
        self.pruneCanonicalChainAbove(head_block.header.number, @max(previous_canonical_max, self.head_block_number));

        self.pool.removeMined(pre_collected_mined_hashes.items);
        self.revalidatePoolNonces();

        self.head_block_number = head_block.header.number;
        self.head_block_timestamp = head_block.header.timestamp;
        if (!self.dev_runtime.config.block_gas_limit_overridden and head_block.header.gas_limit > 0) {
            self.dev_runtime.config.block_gas_limit = head_block.header.gas_limit;
        }
        if (head_block.header.base_fee_per_gas != null) {
            const child_fork = self.hardforkAt(head_block.header.number + 1, head_block.header.timestamp + 1);
            if (child_fork.isAtLeast(.LONDON)) {
                self.base_fee = block_builder.expectedBaseFeePerGas(&head_block.header) catch head_block.header.base_fee_per_gas.?;
            } else {
                self.base_fee = head_block.header.base_fee_per_gas.?;
            }
        }
        if (head_block.header.excess_blob_gas) |excess| {
            self.blob_base_fee = blob_fee.blobBaseFeeAt(
                self.hardfork_config,
                head_block.header.number,
                head_block.header.timestamp,
                excess,
            );
        }
        if (!already_current and self.rpc_subscriptions.hasClients()) {
            if (first_new_canonical) |first| {
                var number = first;
                while (true) : (number += 1) {
                    if (self.blockchain.getBlockByNumberLocal(number)) |block| {
                        self.rpc_subscriptions.publishBlock(self, block, true);
                    }
                    if (number == head_block.header.number) break;
                }
            } else {
                self.rpc_subscriptions.publishBlock(self, head_block, false);
            }
        }
        if (post_commit_error) |err| return err;
        return .{ .status = .valid, .latest_valid_hash = head_hash };
    }

    /// Advance `state` and the indexes from the canonical head
    /// (`previous_head_hash`) to its descendant `head_block`. Replays the diffs
    /// `engine_newPayload` captured when they cover the whole path, and
    /// re-executes the blocks otherwise.
    fn extendCanonicalHead(
        self: *NodeRuntime,
        previous_head_hash: [32]u8,
        previous_head_number: u64,
        head_block: primitives.Block.Block,
    ) !void {
        std.debug.assert(head_block.header.number >= previous_head_number);
        self.engine_pending.trimTo(self.allocator, previous_head_hash);
        if (self.engine_pending.prefixLength(previous_head_hash, head_block.hash)) |count| {
            std.debug.assert(count == head_block.header.number - previous_head_number);
            try self.promoteEnginePendingBlocks(previous_head_number, count);
            return;
        }
        try self.materializeCanonicalExtension(previous_head_number, head_block.header.number);
        self.invalidateDiskAccountTracking();
        self.engine_fcu_replayed_blocks += head_block.header.number - previous_head_number;
        self.engine_pending.trimTo(self.allocator, head_block.hash);
        // Re-execution brought `state` level with the engine import state, so
        // later payloads on top of it can take the fast path again.
        if (self.engine_import_state_hash) |hash| {
            if (std.mem.eql(u8, &hash, &head_block.hash)) self.engine_pending.reset(self.allocator, hash);
        }
    }

    /// Make the first `count` pending engine blocks canonical: replay their
    /// state diffs onto `state` and index their receipts and logs, with no
    /// transaction execution and no state root computation. All-or-nothing.
    fn promoteEnginePendingBlocks(self: *NodeRuntime, previous_head_number: u64, count: usize) !void {
        const blocks = self.engine_pending.blocks.items[0..count];
        try self.state.checkpoint();
        var committed = false;
        defer if (!committed) self.state.revert();
        var indexed: usize = 0;
        errdefer {
            for (blocks[0..indexed]) |block| self.receipt_index.removeBlockReceipts(self.allocator, block.hash);
            self.log_index.removeBlocksAbove(previous_head_number);
        }

        for (blocks, 0..) |*block, index| {
            std.debug.assert(block.number == previous_head_number + index + 1);
            try state_diff.apply(&block.captured.diff.?, &self.state);
            try self.receipt_index.putBlockReceipts(self.allocator, block.hash, block.captured.receipts);
            indexed += 1;
            try self.log_index.appendBlockLogs(self.allocator, block.number, block.hash, block.captured.receipts);
        }

        self.state.commit();
        committed = true;
        for (blocks) |*block| runtime_disk.recordDiffAccounts(self, &block.captured.diff.?);
        self.engine_pending.dropPrefix(self.allocator, count);
        self.engine_fcu_fast_path_blocks += count;
    }

    fn pruneCanonicalChainAbove(self: *NodeRuntime, head_number: u64, previous_max_number: u64) void {
        // Logs are indexed by canonical height, so a reorg to a lower head must
        // drop them even when the block store had nothing left to prune.
        self.log_index.removeBlocksAbove(head_number);
        if (previous_max_number <= head_number) return;

        var number = head_number + 1;
        while (true) {
            _ = self.blockchain.block_store.canonical_chain.remove(number);
            if (number == previous_max_number) break;
            number += 1;
        }
    }

    fn removeCanonicalBranchTransactionsFromPool(
        self: *NodeRuntime,
        head_hash: [32]u8,
        stop_hash: ?[32]u8,
    ) !void {
        if (self.pool.items().len == 0) return;
        var mined_hashes = std.ArrayList([32]u8){};
        defer mined_hashes.deinit(self.allocator);

        var cursor = self.blockchain.getBlockLocal(head_hash) orelse return error.ImportedBlockMissing;
        while (true) {
            if (stop_hash) |hash| {
                if (std.mem.eql(u8, &cursor.hash, &hash)) break;
            }

            for (cursor.body.transactions) |tx| {
                try mined_hashes.append(self.allocator, tx_encoding.transactionHash(tx.raw));
            }

            if (cursor.header.number == 0) break;
            cursor = self.blockchain.getBlockLocal(cursor.header.parent_hash) orelse return error.ImportedBlockMissing;
        }

        self.pool.removeMined(mined_hashes.items);
    }

    fn revalidatePoolNonces(self: *NodeRuntime) void {
        var senders = std.ArrayList(primitives.Address){};
        defer senders.deinit(self.allocator);
        var nonces = std.ArrayList(u64){};
        defer nonces.deinit(self.allocator);
        var bn_it = self.pool.base_nonces.iterator();
        while (bn_it.next()) |entry| {
            const sender = primitives.Address{ .bytes = entry.key_ptr.* };
            const state_nonce = self.state.getNonce(sender) catch continue;
            if (state_nonce != entry.value_ptr.nonce) {
                senders.append(self.allocator, sender) catch continue;
                nonces.append(self.allocator, state_nonce) catch {
                    _ = senders.pop();
                    continue;
                };
            }
        }
        self.pool.revalidateAgainstState(senders.items, nonces.items);
    }

    pub fn setEngineFinalityHeads(
        self: *NodeRuntime,
        safe_hash: ?[32]u8,
        finalized_hash: ?[32]u8,
    ) void {
        const finalized = self.ratchetFinalized(finalized_hash);
        const safe = self.clampSafeToFinalized(safe_hash, finalized);
        self.engine_safe_hash = safe;
        self.engine_finalized_hash = finalized;
        self.engine_forkchoice_seen = true;
        if (comptime !light_only_build) {
            runtime_full.syncFinalityHeads(self, safe, finalized);
        }
    }

    /// A finalized block is safe by definition. When the ratchet keeps a
    /// finalized block that the incoming safe block does not descend from
    /// (a stale forkchoice state), safe becomes the finalized block, so
    /// `finalized` is always an ancestor of `safe`.
    fn clampSafeToFinalized(self: *NodeRuntime, safe_hash: ?[32]u8, finalized: ?[32]u8) ?[32]u8 {
        const safe = safe_hash orelse return null;
        const fin = finalized orelse return safe;
        return if (self.localBlockIsAncestorOf(fin, safe)) safe else fin;
    }

    /// Finality is monotonic: once a block is finalized, no later forkchoice
    /// state lowers or clears it. The finalized block is the floor for
    /// persisted rewinds and reorgs, so accepting an older one would let a
    /// later `forkchoiceUpdated` reorg below real finality. An incoming
    /// finalized block that is older than the stored one, absent (zero hash),
    /// or of unknown height keeps the stored one.
    fn ratchetFinalized(self: *NodeRuntime, incoming: ?[32]u8) ?[32]u8 {
        const current = self.engine_finalized_hash orelse return incoming;
        const next = incoming orelse return current;
        if (std.mem.eql(u8, &current, &next)) return current;
        const current_number = self.engineFinalizedBlockNumber() orelse return next;
        const next_number = self.localBlockNumber(next) orelse return current;
        if (next_number > current_number) return next;
        log.warn(.rpc, "engine_finalized_regression_ignored current={} incoming={}", .{ current_number, next_number });
        return current;
    }

    fn localBlockNumber(self: *NodeRuntime, hash: [32]u8) ?u64 {
        if (self.blockchain.getBlockLocal(hash)) |block| return block.header.number;
        if (comptime full_node_enabled) {
            if (self.full) |host| return host.node.chain.getBlockNumberByHash(hash) catch null;
        }
        return null;
    }

    pub fn engineSafeBlockNumber(self: *const NodeRuntime) ?u64 {
        const hash = self.engine_safe_hash orelse return null;
        if (@constCast(&self.blockchain).getBlockLocal(hash)) |block| return block.header.number;
        if (comptime full_node_enabled) {
            if (self.full) |host| {
                if (host.node.chain.safe) |s| {
                    if (std.mem.eql(u8, &s.hash, &hash)) return s.number;
                }
                return host.node.chain.getBlockNumberByHash(hash) catch null;
            }
        }
        return null;
    }

    pub fn engineFinalizedBlockNumber(self: *const NodeRuntime) ?u64 {
        const hash = self.engine_finalized_hash orelse return null;
        if (@constCast(&self.blockchain).getBlockLocal(hash)) |block| return block.header.number;
        if (comptime full_node_enabled) {
            if (self.full) |host| {
                if (host.node.chain.finalized) |f| {
                    if (std.mem.eql(u8, &f.hash, &hash)) return f.number;
                }
                return host.node.chain.getBlockNumberByHash(hash) catch null;
            }
        }
        return null;
    }

    pub fn localBlockIsAncestorOf(
        self: *const NodeRuntime,
        ancestor_hash: [32]u8,
        descendant_hash: [32]u8,
    ) bool {
        const mut_self = @constCast(self);
        const ancestor_number = mut_self.localBlockNumber(ancestor_hash) orelse return false;
        var number = mut_self.localBlockNumber(descendant_hash) orelse return false;
        var cursor = descendant_hash;
        var header: std.ArrayList(u8) = .empty;
        defer header.deinit(self.allocator);
        while (number > ancestor_number) : (number -= 1) {
            if (mut_self.blockchain.getBlockLocal(cursor)) |block| {
                if (block.header.number != number) return false;
                cursor = block.header.parent_hash;
                continue;
            }
            // Snap ancestors may have authenticated headers without bodies.
            if (comptime !full_node_enabled) return false;
            const host = self.full orelse return false;
            if (!(host.node.chain.getHeader(number, cursor, &header, self.allocator) catch return false)) return false;
            cursor = runtime_full.queries.extractHeaderParentHash(header.items) catch return false;
        }
        return number == ancestor_number and std.mem.eql(u8, &cursor, &ancestor_hash);
    }

    fn rebuildState(self: *NodeRuntime, target_fork: ?ForkConfig) !void {
        const new_fork_config = try allocForkConfig(self.allocator, target_fork);
        errdefer freeForkConfig(self.allocator, new_fork_config);

        const new_backend = try createForkBackend(self.allocator, new_fork_config);
        errdefer destroyForkBackend(self.allocator, new_backend);

        var new_state = try state_manager.StateManager.init(self.allocator, new_backend);
        errdefer new_state.deinit();

        // Seed the same genesis as init/initReplayState so reset does not
        // silently swap a --genesis-alloc chain for the dev accounts.
        if (self.genesis_alloc_path) |path| {
            var loaded = try genesis_alloc.loadGenesisFile(self.allocator, &new_state, path);
            loaded.deinit(self.allocator);
        } else {
            try genesis.seedDevGenesisState(&new_state, &self.managed_accounts, self.initial_balance, new_backend != null);
        }

        self.clearHistoricalPrestates();
        self.block_json_cache.clear(self.allocator);
        self.state.deinit();
        destroyForkBackend(self.allocator, self.fork_backend);
        freeForkConfig(self.allocator, self.fork_config);

        self.state = new_state;
        self.storage_trie_cache.invalidateAll();
        self.state.journaled_state.storage_cache.observer = self.storage_trie_cache.observer();
        self.invalidateDiskAccountTracking();
        self.fork_backend = new_backend;
        self.fork_config = new_fork_config;
        self.fork_proof_unavailable = false;
        self.chain_base_number = if (new_fork_config) |fork| fork.block_number orelse 0 else 0;
        self.fork_header_status = if (new_fork_config != null) .pending else .none;
        self.enableSynchronousForkReads();
        if (new_fork_config != null and self.fork_rpc_resolver == null) {
            self.fork_rpc_resolver = .{
                .context = null,
                .resolve = &resolveForkRpcViaHttp,
            };
        }
    }

    fn restoreForkStateFromSnapshot(self: *NodeRuntime, snapshot_fork: ?ForkConfig) !void {
        if (self.fork_config == null and snapshot_fork == null) {
            return;
        }
        if (self.fork_config == null or snapshot_fork == null) {
            return error.ForkSnapshotMismatch;
        }

        var current = self.fork_config.?;
        const target = snapshot_fork.?;
        if (current.block_number != target.block_number or !std.meta.eql(current.block_hash, target.block_hash) or
            !std.mem.eql(u8, current.url, target.url))
        {
            // The backend pins reads to its own block tag copy; keep it in
            // step with the restored fork block.
            const block_tag: ?[]u8 = if (self.fork_backend) |backend|
                if (if (self.rebase_tracker) |tracker| @as(?u64, tracker.current_fork_block) else target.block_number) |block_number|
                    try std.fmt.allocPrint(backend.allocator, "0x{x}", .{block_number})
                else
                    try backend.allocator.dupe(u8, "latest")
            else
                null;
            errdefer if (block_tag) |tag| self.fork_backend.?.allocator.free(tag);
            const updated_url = try self.allocator.dupe(u8, target.url);
            errdefer self.allocator.free(updated_url);
            if (self.rebase_tracker) |tracker| try tracker.setRpcUrl(target.url);
            self.allocator.free(current.url);
            current.url = updated_url;
            current.block_number = target.block_number;
            current.block_hash = target.block_hash;
            self.fork_config = current;
            self.fork_proof_unavailable = false;
            if (block_tag) |tag| {
                const backend = self.fork_backend.?;
                backend.allocator.free(backend.block_tag);
                backend.block_tag = tag;
            }
            self.state.clearForkCache();
        }
    }

    /// Attach only after NodeRuntime reaches its final address; this callback
    /// allows state reads inside RPC handlers and the interpreter to complete.
    pub fn enableSynchronousForkReads(self: *NodeRuntime) void {
        // The light-only build never creates a fork backend.
        if (comptime light_only_build) return;
        if (self.fork_backend) |backend| {
            if (backend.sync_resolver == null) backend.sync_resolver = .{
                .context = self,
                .resolve = resolvePendingForkReads,
            };
        }
    }

    fn resolvePendingForkReads(context: ?*anyopaque) !void {
        const self: *NodeRuntime = @ptrCast(@alignCast(context.?));
        try self.serviceForkRequests();
    }

    /// The upstream resolver for fork reads, before the disk cache layer.
    fn upstreamForkResolver(self: *NodeRuntime) !ForkRpcResolver {
        if (self.fork_rpc_resolver) |configured| {
            if (configured.context == null and configured.resolve == &resolveForkRpcViaHttp) {
                if (self.platform.http) |*transport| {
                    return .{ .context = @ptrCast(@constCast(transport)), .resolve = &resolveForkRpcViaHttp };
                }
            }
            return configured;
        }
        if (self.platform.http) |*transport| {
            return .{ .context = @ptrCast(@constCast(transport)), .resolve = &resolveForkRpcViaHttp };
        }
        return error.ForkResolverUnavailable;
    }

    /// Wraps `upstream` with the persistent disk cache when the active fork
    /// is pinned to a block and names a cache directory. `cache` must outlive
    /// the returned resolver.
    fn cachedForkResolver(
        self: *NodeRuntime,
        upstream: ForkRpcResolver,
        cache: *fork_disk_cache.CachingResolver,
    ) ForkRpcResolver {
        const fork_cfg = self.fork_config orelse return upstream;
        const dir = fork_cfg.cache_dir orelse "";
        // Strict reads also use this layer to validate responses in memory.
        if (fork_cfg.block_hash == null and (dir.len == 0 or fork_cfg.block_number == null)) return upstream;
        cache.* = .{ .inner = upstream, .dir = dir, .url = fork_cfg.url, .block_number = fork_cfg.block_number };
        return cache.resolver();
    }

    /// Number-only forks permit a synthetic root offline. A caller that
    /// pinned a hash must never observe that root or read state on top of it.
    pub fn requireForkHeader(self: *NodeRuntime) !void {
        self.hydrateForkHeader();
        const cfg = self.fork_config orelse return;
        if (cfg.block_hash != null and self.fork_header_status != .hydrated) return error.ForkBlockUnavailable;
    }

    /// Direct runtime calls and interval mining can bypass RPC dispatch.
    /// Leave number-only forks lazy for callers using the offline dev root.
    fn requireStrictForkHeader(self: *NodeRuntime) !void {
        const cfg = self.fork_config orelse return;
        if (cfg.block_hash != null) try self.requireForkHeader();
    }

    /// Fetches the upstream fork block header once per fork activation and
    /// re-roots the still-empty local chain on it, so the root block carries
    /// the upstream number, timestamp, gas limit, base fee, and hash. A failed
    /// fetch keeps the dev-genesis fields and is not retried until reset.
    /// Callers hold `runtime_mutex`.
    pub fn hydrateForkHeader(self: *NodeRuntime) void {
        if (comptime light_only_build) return;
        if (self.fork_header_status != .pending) return;
        if (self.head_block_number != self.chain_base_number) {
            self.fork_header_status = .none;
            return;
        }
        self.fork_header_status = .failed;
        self.applyForkHeader() catch |err| {
            log.warn(.fork, "fork_header_unavailable error={s}", .{@errorName(err)});
            return;
        };
        self.fork_header_status = .hydrated;
    }

    fn applyForkHeader(self: *NodeRuntime) !void {
        const fork_cfg = self.fork_config orelse return error.ForkNotEnabled;
        var cache: fork_disk_cache.CachingResolver = undefined;
        const resolver = self.cachedForkResolver(try self.upstreamForkResolver(), &cache);
        var params_buffer: [80]u8 = undefined;
        const params = if (fork_cfg.block_hash) |hash|
            try fork_header.byHashParams(&params_buffer, hash)
        else
            try fork_header.requestParams(&params_buffer, fork_cfg.block_number);
        const payload = try resolver.resolve(resolver.context, self.allocator, .{
            .url = fork_cfg.url,
            .method = if (fork_cfg.block_hash != null) "eth_getBlockByHash" else "eth_getBlockByNumber",
            .params_json = params,
        });
        defer self.allocator.free(payload);
        const header = try fork_header.parseBlockJson(self.allocator, payload);
        defer header.deinit(self.allocator);
        if (fork_cfg.block_hash) |hash| {
            if (!std.mem.eql(u8, &hash, &header.hash)) return error.InvalidForkHeader;
        }
        const backend = self.fork_backend orelse return error.ForkNotEnabled;
        const tag = if (fork_cfg.block_number) |pinned| blk: {
            if (pinned != header.block.number) return error.InvalidForkHeader;
            break :blk null;
        } else try std.fmt.allocPrint(backend.allocator, "0x{x}", .{header.block.number});
        errdefer if (tag) |bytes| backend.allocator.free(bytes);
        try self.resetQueryIndexes(header);
        if (tag) |bytes| self.pinForkBlock(backend, header.block.number, bytes);
        self.chain_base_number = header.block.number;
        std.debug.assert(self.blockchain.getCanonicalHash(header.block.number) != null);
        self.adoptForkRootHead(header.block);
    }

    /// Pins a `latest` fork to the resolved upstream height so every later
    /// read, snapshot, and reset observes one consistent upstream block.
    fn pinForkBlock(self: *NodeRuntime, backend: *state_manager.ForkBackend, block_number: u64, tag: []u8) void {
        backend.allocator.free(backend.block_tag);
        backend.block_tag = tag;
        self.fork_config.?.block_number = block_number;
        if (self.rebase_tracker) |tracker| {
            if (tracker.current_fork_block == 0) tracker.current_fork_block = block_number;
        }
        self.state.clearForkCache();
    }

    fn adoptForkRootHead(self: *NodeRuntime, header: primitives.BlockHeader.BlockHeader) void {
        self.head_block_number = header.number;
        self.head_block_timestamp = header.timestamp;
        self.block_json_cache.clear(self.allocator);
        self.base_fee = if (header.base_fee_per_gas) |parent_base|
            block_builder.expectedBaseFeePerGas(&header) catch parent_base
        else
            0;
        if (!self.dev_runtime.config.block_gas_limit_overridden) {
            self.dev_runtime.config.block_gas_limit = header.gas_limit;
        }
    }

    fn serviceForkRequests(self: *NodeRuntime) !void {
        const fork_cfg = self.fork_config orelse return error.ForkNotEnabled;
        try self.requireStrictForkHeader();
        var cache: fork_disk_cache.CachingResolver = undefined;
        const resolver = self.cachedForkResolver(try self.upstreamForkResolver(), &cache);
        const backend = self.fork_backend orelse return error.ForkNotEnabled;
        var selector_buffer: [128]u8 = undefined;
        const selector = if (fork_cfg.block_hash) |hash|
            try fork_header.hashSelector(&selector_buffer, hash)
        else
            try std.fmt.bufPrint(&selector_buffer, "\"{s}\"", .{backend.block_tag});

        while (backend.nextRequest()) |request| {
            if (fork_cfg.block_hash != null) cache.expected = .{
                .address = request.address.bytes,
                .slot = if (request.kind == .storage_proof) request.slot else null,
            };
            const response_payload = self.resolveForkRequest(resolver, fork_cfg, request, selector) catch |err| {
                // Release the backend's pending entry. Otherwise the request is
                // never re-queued and every later read of this key fails.
                backend.continueRequest(request.id, "null") catch |release_err| {
                    log.debug(.fork, "fork_request_release_failed kind={s} error={s}", .{
                        @tagName(request.kind),
                        @errorName(release_err),
                    });
                };
                return self.forkReadError(fork_cfg, err);
            };
            defer self.allocator.free(response_payload);

            backend.continueRequest(request.id, response_payload) catch |err| {
                log.warn(.fork, "fork upstream response rejected kind={s} error={s}", .{ @tagName(request.kind), @errorName(err) });
                return self.forkReadError(fork_cfg, err);
            };
        }
    }

    fn forkReadError(self: *NodeRuntime, cfg: ForkConfig, err: anyerror) anyerror {
        // ModeUnsupported also signals a pending browser fetch.
        if (cfg.block_hash == null or err == error.ModeUnsupported or err == error.OutOfMemory) return err;
        self.fork_read_unavailable = true;
        return error.ForkBlockUnavailable;
    }

    /// Resolve one fork backend request to the JSON payload the backend expects.
    /// Account and storage reads use `eth_getProof`; when the upstream cannot
    /// serve it, they fall back to the scalar read methods.
    fn resolveForkRequest(
        self: *NodeRuntime,
        resolver: ForkRpcResolver,
        fork: ForkConfig,
        request: anytype,
        selector: []const u8,
    ) ![]u8 {
        const method_name: []const u8 = switch (request.kind) {
            .code => "eth_getCode",
            .account_proof, .storage_proof => "eth_getProof",
        };
        const is_proof = request.kind != .code;

        if (!(is_proof and self.fork_proof_unavailable)) {
            var params_buffer: [256]u8 = undefined;
            const params = if (fork.block_hash != null)
                try fork_header.hashReadParams(&params_buffer, request, selector)
            else
                request.params_json;
            if (resolver.resolve(resolver.context, self.allocator, .{
                .url = fork.url,
                .method = method_name,
                .params_json = params,
            })) |payload| {
                return payload;
            } else |err| {
                // `ModeUnsupported`: no transport, or a browser replay paused
                // for the host to fetch. The scalar fallback would fail too.
                if (err == error.ModeUnsupported) {
                    log.debug(.fork, "fork upstream request deferred method={s}", .{method_name});
                    return err;
                }
                log.warn(.fork, "fork upstream request failed method={s} error={s}", .{ method_name, @errorName(err) });
                if (!is_proof or err == error.OutOfMemory or err == error.InvalidForkPayload) return err;
            }
        }

        const payload = forkProofFromScalarReads(self.allocator, resolver, fork.url, request, selector) catch |err| {
            if (err == error.ModeUnsupported) {
                log.debug(.fork, "fork upstream scalar fallback deferred", .{});
            } else {
                log.warn(.fork, "fork upstream scalar fallback failed error={s}", .{@errorName(err)});
            }
            return err;
        };
        if (!self.fork_proof_unavailable) {
            self.fork_proof_unavailable = true;
            log.warn(.fork, "fork upstream lacks eth_getProof; using eth_getBalance/eth_getTransactionCount/eth_getCode/eth_getStorageAt", .{});
        }
        return payload;
    }

    fn cloneQueryIndexes(self: *const NodeRuntime) !QueryIndexSnapshot {
        return cloneQueryIndexSnapshot(
            self.allocator,
            &self.blockchain,
            self.owned_block_bodies.items,
            &self.receipt_index,
            &self.log_index,
        );
    }

    fn replaceQueryIndexes(self: *NodeRuntime, query_indexes: QueryIndexSnapshot) void {
        self.log_index.deinit(self.allocator);
        self.receipt_index.deinit(self.allocator);
        self.blockchain.deinit();
        self.clearOwnedBlockBodies();
        self.owned_block_bodies.deinit(self.allocator);

        self.blockchain = query_indexes.blockchain;
        self.owned_block_bodies = query_indexes.owned_block_bodies;
        self.receipt_index = query_indexes.receipt_index;
        self.log_index = query_indexes.log_index;
    }

    fn clearSnapshots(self: *NodeRuntime) void {
        var it = self.snapshots.valueIterator();
        while (it.next()) |entry| {
            deinitSnapshotEntry(self.allocator, entry);
        }
        self.snapshots.clearRetainingCapacity();
        self.next_snapshot_id = 1;
        self.block_json_cache.clear(self.allocator);
    }

    fn resetQueryIndexes(self: *NodeRuntime, upstream: ?fork_header.Header) !void {
        const state_root = if (upstream) |header|
            header.block.state_root
        else
            try block_builder.computeStateRoot(self.allocator, &self.state);
        var new_owned_block_bodies = std.ArrayList(chain_import.OwnedBlockBody){};
        errdefer {
            clearOwnedBlockBodyList(self.allocator, &new_owned_block_bodies);
            new_owned_block_bodies.deinit(self.allocator);
        }
        var new_blockchain = try initBlockchainWithGenesis(
            self.allocator,
            self.chain_id,
            state_root,
            if (self.genesis_alloc_path != null) primitives.Address.ZERO_ADDRESS else self.default_coinbase,
            self.genesis_header.gas_limit orelse self.dev_runtime.default_block_gas_limit,
            self.genesis_header,
            self.hardfork_config,
            &new_owned_block_bodies,
            .{ .number = if (upstream) |header| header.block.number else self.chain_base_number, .upstream = upstream },
        );
        errdefer new_blockchain.deinit();

        var new_receipt_index = receipt_index_mod.ReceiptIndex.init(self.allocator);
        errdefer new_receipt_index.deinit(self.allocator);

        var new_log_index = log_index_mod.LogIndex.init();
        errdefer new_log_index.deinit(self.allocator);

        self.log_index.deinit(self.allocator);
        self.receipt_index.deinit(self.allocator);
        self.blockchain.deinit();
        self.clearOwnedBlockBodies();
        self.owned_block_bodies.deinit(self.allocator);

        self.blockchain = new_blockchain;
        self.owned_block_bodies = new_owned_block_bodies;
        self.receipt_index = new_receipt_index;
        self.log_index = new_log_index;
    }

    fn persistMinedBlock(
        self: *NodeRuntime,
        block_ctx: guillotine_mini.BlockContext,
        block_excess_blob_gas: u64,
        result: *block_builder.BlockResult,
        ready: []const txpool.PooledTransaction,
    ) ![32]u8 {
        const transactions = try self.cloneIncludedBlockTransactions(result, ready);
        var transactions_owned_by_runtime = false;
        errdefer if (!transactions_owned_by_runtime) freeBlockTransactions(self.allocator, transactions);

        const parent = (try self.blockchain.getBlockByNumber(self.head_block_number)) orelse return error.MissingParentBlock;
        const hardfork = self.hardforkForBlockContext(block_ctx);
        const transactions_root = try block_builder.computeRawTransactionsRoot(self.allocator, transactions);

        const header = primitives.BlockHeader.BlockHeader{
            .parent_hash = parent.hash,
            .ommers_hash = primitives.BlockHeader.EMPTY_OMMERS_HASH,
            .beneficiary = block_ctx.block_coinbase,
            .state_root = result.state_root,
            .transactions_root = transactions_root,
            .receipts_root = result.receipts_root,
            .logs_bloom = result.logs_bloom,
            .difficulty = 0,
            .number = block_ctx.block_number,
            .gas_limit = block_ctx.block_gas_limit,
            .gas_used = result.total_gas_used,
            .timestamp = block_ctx.block_timestamp,
            .mix_hash = u256ToHash(block_ctx.block_prevrandao),
            .base_fee_per_gas = if (hardfork.isAtLeast(.LONDON)) block_ctx.block_base_fee else null,
            .withdrawals_root = if (hardfork.isAtLeast(.SHANGHAI))
                (result.withdrawals_root orelse primitives.BlockHeader.EMPTY_WITHDRAWALS_ROOT)
            else
                null,
            .blob_gas_used = if (hardfork.isAtLeast(.CANCUN)) result.blob_gas_used else null,
            .excess_blob_gas = if (hardfork.isAtLeast(.CANCUN)) block_excess_blob_gas else null,
            .parent_beacon_block_root = if (hardfork.isAtLeast(.CANCUN)) primitives.Hash.ZERO else null,
            .requests_hash = result.requests_hash,
        };

        const empty_withdrawals: []const primitives.BlockBody.Withdrawal = &.{};
        const body = primitives.BlockBody.BlockBody{
            .transactions = transactions,
            .ommers = &.{},
            .withdrawals = if (header.withdrawals_root != null) empty_withdrawals else null,
        };

        const block = try primitives.Block.from(&header, &body, self.allocator);
        try finalizeReceiptsForBlock(result, ready, block.hash, block.header.number);

        // Reserve the body slot before putBlock and transfer ownership
        // immediately after putBlock succeeds, before any further fallible
        // calls (such as setCanonicalHead), so an OOM cannot free transactions
        // that the stored block already borrows.
        try self.owned_block_bodies.ensureUnusedCapacity(self.allocator, 1);
        try self.blockchain.putBlock(block);
        self.owned_block_bodies.appendAssumeCapacity(.{
            .block_hash = block.hash,
            .transactions = transactions,
            .requests_hash = result.requests_hash,
        });
        transactions_owned_by_runtime = true;
        try self.blockchain.setCanonicalHead(block.hash);

        try self.receipt_index.putBlockReceipts(self.allocator, block.hash, result.receipts);
        // Keep the two query indexes in step: a block has receipts iff it has logs.
        errdefer self.receipt_index.removeBlockReceipts(self.allocator, block.hash);
        try self.log_index.appendBlockLogs(self.allocator, block.header.number, block.hash, result.receipts);

        return block.hash;
    }

    fn cloneIncludedBlockTransactions(
        self: *NodeRuntime,
        result: *const block_builder.BlockResult,
        ready: []const txpool.PooledTransaction,
    ) ![]primitives.BlockBody.TransactionData {
        const transactions = try self.allocator.alloc(primitives.BlockBody.TransactionData, result.included_tx_indexes.len);
        var initialized: usize = 0;
        errdefer {
            var i: usize = 0;
            while (i < initialized) : (i += 1) {
                self.allocator.free(transactions[i].raw);
            }
            self.allocator.free(transactions);
        }

        for (result.included_tx_indexes, 0..) |ready_index, out_index| {
            if (ready_index >= ready.len) return error.InvalidIncludedTransactionIndex;
            const pooled = ready[ready_index];
            const raw = if (pooled.raw.len > 0)
                try self.allocator.dupe(u8, pooled.raw)
            else
                try tx_encoding.encodeLegacyTransactionEnvelope(
                    self.allocator,
                    NodeRuntime.executionTransactionBaseFromPooled(pooled).tx,
                );
            transactions[out_index] = .{ .raw = raw };
            initialized += 1;
        }

        return transactions;
    }

    fn minedHashesFromResult(
        self: *NodeRuntime,
        result: block_builder.BlockResult,
        ready: []const txpool.PooledTransaction,
    ) ![][32]u8 {
        const hashes = try self.allocator.alloc([32]u8, result.included_tx_indexes.len);
        for (result.included_tx_indexes, 0..) |ready_index, i| {
            if (ready_index >= ready.len) return error.InvalidIncludedTransactionIndex;
            hashes[i] = ready[ready_index].hash;
        }
        return hashes;
    }

    fn clearOwnedBlockBodies(self: *NodeRuntime) void {
        clearOwnedBlockBodyList(self.allocator, &self.owned_block_bodies);
    }
};

fn minKey(comptime K: type, comptime V: type, map: *const std.AutoHashMap(K, V)) ?K {
    var min: ?K = null;
    var it = map.keyIterator();
    while (it.next()) |key| min = if (min) |current| @min(current, key.*) else key.*;
    return min;
}

fn deinitSnapshotEntry(allocator: std.mem.Allocator, entry: *SnapshotEntry) void {
    freeForkConfig(allocator, entry.fork_config);
    entry.query_indexes.deinit(allocator);
    entry.pool.deinit();
    entry.impersonated_accounts.deinit();
}

fn cloneEnginePayloadAttributes(
    allocator: std.mem.Allocator,
    attrs: EnginePayloadAttributes,
) !EnginePayloadAttributes {
    return .{
        .timestamp = attrs.timestamp,
        .prev_randao = attrs.prev_randao,
        .fee_recipient = attrs.fee_recipient,
        .withdrawals = if (attrs.withdrawals.len == 0) &.{} else try allocator.dupe(primitives.BlockBody.Withdrawal, attrs.withdrawals),
        .has_withdrawals = attrs.has_withdrawals,
        .parent_beacon_block_root = attrs.parent_beacon_block_root,
        .payload_version = attrs.payload_version,
    };
}

fn cloneQueryIndexSnapshot(
    allocator: std.mem.Allocator,
    source_blockchain: *const blockchain_mod.Blockchain,
    source_owned_block_bodies: []const chain_import.OwnedBlockBody,
    source_receipt_index: *const receipt_index_mod.ReceiptIndex,
    source_log_index: *const log_index_mod.LogIndex,
) !QueryIndexSnapshot {
    var blockchain = try blockchain_mod.Blockchain.init(allocator, null);
    errdefer blockchain.deinit();

    var owned_block_bodies = std.ArrayList(chain_import.OwnedBlockBody){};
    errdefer {
        clearOwnedBlockBodyList(allocator, &owned_block_bodies);
        owned_block_bodies.deinit(allocator);
    }

    try cloneBlockStore(
        allocator,
        &source_blockchain.block_store,
        source_owned_block_bodies,
        &blockchain.block_store,
        &owned_block_bodies,
    );

    var receipt_index = try source_receipt_index.clone(allocator);
    errdefer receipt_index.deinit(allocator);

    var log_index = try source_log_index.clone(allocator);
    errdefer log_index.deinit(allocator);

    return .{
        .blockchain = blockchain,
        .owned_block_bodies = owned_block_bodies,
        .receipt_index = receipt_index,
        .log_index = log_index,
    };
}

fn cloneBlockStore(
    allocator: std.mem.Allocator,
    source: anytype,
    source_owned_block_bodies: []const chain_import.OwnedBlockBody,
    target: anytype,
    owned_block_bodies: *std.ArrayList(chain_import.OwnedBlockBody),
) !void {
    // The EIP-7685 requests hash lives beside the block, not in its header;
    // carry it over so restored Prague blocks keep their commitment.
    var requests_hashes = std.AutoHashMap([32]u8, [32]u8).init(allocator);
    defer requests_hashes.deinit();
    for (source_owned_block_bodies) |body| {
        if (body.requests_hash) |hash| try requests_hashes.put(body.block_hash, hash);
    }

    var block_it = source.blocks.iterator();
    while (block_it.next()) |entry| {
        var block = entry.value_ptr.*;
        var owned_body = try chain_import.cloneBlockBody(allocator, &block);
        owned_body.requests_hash = requests_hashes.get(block.hash);
        var owned = false;
        errdefer if (!owned) owned_body.deinit(allocator);
        try owned_block_bodies.append(allocator, owned_body);
        owned = true;
        try target.blocks.put(entry.key_ptr.*, block);
    }

    var canonical_it = source.canonical_chain.iterator();
    while (canonical_it.next()) |entry| {
        try target.canonical_chain.put(entry.key_ptr.*, entry.value_ptr.*);
    }

    var orphan_it = source.orphans.iterator();
    while (orphan_it.next()) |entry| {
        try target.orphans.put(entry.key_ptr.*, entry.value_ptr.*);
    }
}

fn clearOwnedBlockBodyList(
    allocator: std.mem.Allocator,
    owned_block_bodies: *std.ArrayList(chain_import.OwnedBlockBody),
) void {
    for (owned_block_bodies.items) |*entry| {
        entry.deinit(allocator);
    }
    owned_block_bodies.clearRetainingCapacity();
}

const ImportedMaterializationStats = struct {
    block_count: usize = 0,
    transaction_count: usize = 0,
    receipt_count: usize = 0,
    log_count: usize = 0,
    receipt_root_mismatch_count: usize = 0,
    logs_bloom_mismatch_count: usize = 0,
    state_root_mismatch_count: usize = 0,
    stopped_block_number: ?u64 = null,
};

const ImportedBlockStats = struct {
    transaction_count: usize = 0,
    receipt_count: usize = 0,
    log_count: usize = 0,
    receipt_root_mismatch: bool = false,
    logs_bloom_mismatch: bool = false,
    state_root_mismatch: bool = false,
};

const PrewarmTarget = if (zevm_build_options.light_only_wasm) void else struct {
    rt: *NodeRuntime,
    hints: *prewarmer_mod.OwnedBlockHints,
};

const MaterializeImportedBlockOptions = struct {
    trace: ?HistoricalTrace = null,
    /// Runs the opt-in post-quantum precompiles, matching how the node mined
    /// the block (`post_quantum.enable_pq_precompiles`).
    pq_precompiles: bool = false,
    replay_only: bool = false,
    /// Receipts recorded when the block was mined. They are the only record of
    /// who sent an unsigned impersonated transaction.
    source_receipts: ?*const receipt_index_mod.ReceiptIndex = null,
    backend: evm_backend.Backend = .guillotine_mini,
    strict: bool = false,
    validate_tx_chain_id: bool = false,
    requests_hash: ?[32]u8 = null,
    /// Legacy RLP fixture chains (ethereum-tests BlockchainTests) run under the
    /// default dev schedule and carry their fork only in header shape. Engine
    /// payloads and replays of locally accepted blocks must use the configured
    /// schedule, so inference is opt-in.
    infer_legacy_hardfork: bool = false,
    /// When true, a legacy transaction with an invalid signature v value is
    /// decoded with `decodeLegacyEnvelopeAllowInvalidSignature` and its sender
    /// is read from `source_receipts`. A transaction without a recorded sender
    /// fails with `HistoricalStateUnavailable`. MUST remain false on Engine API
    /// payloads, external genesis imports, and any path where `strict == true`
    /// or `validate_tx_chain_id == true`.
    allow_impersonated_legacy: bool = false,
    /// When true, an EIP-7002 or EIP-7251 predeploy without code returns
    /// `error.SystemContractMissingCode`. False keeps the no-op that dev
    /// chains without the predeploys rely on.
    require_system_contracts: bool = false,
    /// When true, a state/receipt/bloom commitment mismatch reverts the block
    /// before indexing or committing so a partial import never exposes a
    /// mismatching block as head.
    reject_commitment_mismatch: bool = false,
    /// EVM instance reused across the block's transactions (and blocks).
    reusable_evm: ?*evm_backend.ReusableEvm = null,
    /// Incremental trie caches for `sm`. The storage trie cache must be the
    /// observer attached to `sm`'s storage cache.
    state_root_caches: block_builder.StateRootCaches = .{},
    /// Caller guarantees this trie covers the exact pre-block state and
    /// will invalidate it if execution or a later persistence step fails.
    continuous_account_trie: bool = false,
    receipt_logs_arena: ?*std.heap.ArenaAllocator = null,
    receipt_logs_in_arena: ?*bool = null,
    /// Transfer execution output to the caller and leave the receipt and log indexes untouched.
    capture: ?engine_pending.CaptureTarget = null,
    /// Optional pre-encoded stage bundle populated concurrently with state-root merkleization.
    pre_encoded_stage: if (zevm_build_options.light_only_wasm or !NodeRuntime.full_node_enabled) void else ?*runtime_full.PreEncodedStageBytes = if (zevm_build_options.light_only_wasm or !NodeRuntime.full_node_enabled) {} else null,
    /// Skip block-level StateManager checkpoint/undo-log when caller owns a scratch SM and does not capture a state diff.
    skip_block_checkpoint: bool = false,
    /// Optional precomputed transactions root (from Engine payload reconstruction).
    precomputed_transactions_root: ?[32]u8 = null,
    predecoded_inputs: ?[]const sender_recovery.Input = null,
    precomputed_tx_hashes: ?[]const [32]u8 = null,
    /// Optional pre-resolved 256 ancestor hashes (oldest-to-newest) from `DiskChainStore`.
    precomputed_recent_hashes: ?[]const [32]u8 = null,
    /// Optional advisory prewarmer target fired once txs are decoded & senders recovered.
    prewarm_target: if (zevm_build_options.light_only_wasm) void else ?*PrewarmTarget = if (zevm_build_options.light_only_wasm) {} else null,
    /// Optional O(diff) state-root hook used by disk-backed `FullNode`.
    state_root_hook: if (zevm_build_options.light_only_wasm) void else ?block_builder.StateRootHook = if (zevm_build_options.light_only_wasm) {} else null,
};

fn materializeImportedChain(
    allocator: std.mem.Allocator,
    sm: *state_manager.StateManager,
    blockchain: *blockchain_mod.Blockchain,
    receipt_index: *receipt_index_mod.ReceiptIndex,
    log_index: *log_index_mod.LogIndex,
    chain_id: u64,
    hardfork_config: hardfork_schedule.ChainConfig,
    blob_base_fee: u256,
    head_block_number: u64,
) !ImportedMaterializationStats {
    var stats = ImportedMaterializationStats{};
    var block_number: u64 = 1;
    while (block_number <= head_block_number) : (block_number += 1) {
        const block = (try blockchain.getBlockByNumber(block_number)) orelse return error.ImportedBlockMissing;
        const block_stats = materializeImportedBlock(
            allocator,
            sm,
            blockchain,
            receipt_index,
            log_index,
            chain_id,
            hardfork_config,
            blob_base_fee,
            block,
            .{ .infer_legacy_hardfork = true, .reject_commitment_mismatch = true },
        ) catch |err| {
            if (err == error.OutOfMemory) return err;
            if (err == error.ChainRlpStateRootMismatch) stats.state_root_mismatch_count += 1;
            stats.stopped_block_number = block_number;
            log.warn(.startup, "chain_rlp_materialization_stopped block_number={} error={s}", .{
                block_number,
                @errorName(err),
            });
            break;
        };

        stats.block_count += 1;
        stats.transaction_count += block_stats.transaction_count;
        stats.receipt_count += block_stats.receipt_count;
        stats.log_count += block_stats.log_count;
        if (block_stats.receipt_root_mismatch) stats.receipt_root_mismatch_count += 1;
        if (block_stats.logs_bloom_mismatch) stats.logs_bloom_mismatch_count += 1;
        if (block_stats.state_root_mismatch) stats.state_root_mismatch_count += 1;
    }
    return stats;
}

/// Receipts are immutable once transaction execution has finished. Only the
/// calling thread touches the state manager and its allocator. A worker owns
/// its scratch allocations until computeReceiptsRoot frees its temporary arena.
const ReceiptCommitment = struct {
    const threaded = !@import("builtin").single_threaded and !@import("builtin").target.cpu.arch.isWasm();
    const Pool = platform_mod.native.executor.NativeExecutor;
    const Result = struct { root: [32]u8, bloom: [256]u8 };
    receipts: []const primitives.Receipt.Receipt,
    worker_allocator: std.mem.Allocator = undefined,
    join: if (threaded) Pool.Join else void = if (threaded) .{} else {},
    result: anyerror!Result = undefined,

    fn compute(self: *const ReceiptCommitment, allocator: std.mem.Allocator) !Result {
        return .{
            .root = try block_builder.computeReceiptsRoot(allocator, self.receipts),
            .bloom = block_builder.aggregateLogsBloom(self.receipts),
        };
    }

    fn worker(ctx: *anyopaque) void {
        const self: *ReceiptCommitment = @ptrCast(@alignCast(ctx));
        self.result = self.compute(self.worker_allocator);
    }

    fn start(self: *ReceiptCommitment, pool: ?*Pool, allocator: std.mem.Allocator) !void {
        if (comptime threaded) {
            if (pool) |exec| {
                // Use the thread-safe host allocator shared by trie workers.
                // The caller may be using a single-threaded request arena.
                self.worker_allocator = exec.allocator;
                if (self.receipts.len >= 64 and exec.spawnJoined(&self.join, .{ .ctx = self, .run = worker })) return;
            }
        }
        self.result = try self.compute(allocator);
    }

    fn wait(self: *ReceiptCommitment) void {
        if (comptime threaded) self.join.wait();
    }

    fn finish(self: *ReceiptCommitment) !Result {
        self.wait();
        return self.result;
    }
};

fn materializeImportedBlock(
    allocator: std.mem.Allocator,
    sm: *state_manager.StateManager,
    blockchain: *blockchain_mod.Blockchain,
    receipt_index: *receipt_index_mod.ReceiptIndex,
    log_index: *log_index_mod.LogIndex,
    chain_id: u64,
    hardfork_config: hardfork_schedule.ChainConfig,
    blob_base_fee: u256,
    block: primitives.Block.Block,
    options: MaterializeImportedBlockOptions,
) !ImportedBlockStats {
    const prof = telemetry.currentBlockProfile();
    var local_scope = if (prof == null)
        telemetry.BlockScope.begin(.engine_fcu_replay, block.header.number)
    else
        telemetry.BlockScope{ .active = false, .prev = null, .profile = .{}, .start_ns = 0 };
    local_scope.attach();
    defer local_scope.cancel();
    const active_prof = telemetry.currentBlockProfile();

    const use_block_checkpoint = !options.skip_block_checkpoint or options.trace != null or (if (options.capture) |c| c == .pending else false);
    if (use_block_checkpoint) try sm.checkpoint();
    var committed = false;
    errdefer if (use_block_checkpoint and !committed) sm.revert();
    const journal_marks = state_diff.JournalMarks.current(sm);

    var adapter = host_adapter.HostAdapter{ .state = sm };
    var recent_hashes: [256][32]u8 = undefined;
    var block_ctx = try importedBlockContext(
        blockchain,
        chain_id,
        blob_base_fee,
        block,
        &recent_hashes,
        options.precomputed_recent_hashes,
    );
    const hardfork = if (options.infer_legacy_hardfork)
        inferImportedBlockHardfork(hardfork_config, block_ctx, block)
    else
        tx_processor.resolveHardforkWithConfig(hardfork_config, block_ctx);
    if (block.header.excess_blob_gas) |excess| {
        const params = blob_fee.blobParamsForFork(hardfork_config, hardfork, block.header.timestamp);
        if (params.base_fee_update_fraction != 0) {
            block_ctx.blob_base_fee = blob_fee.calcBlobBaseFee(excess, params.base_fee_update_fraction);
        }
    }
    // EIP-7934: every imported or engine-supplied block passes through here
    // with its resolved fork, so the Osaka size cap is enforced once.
    try chain_import.validateBlockRlpSize(block.size, hardfork);

    // EIP-161: snapshot pre-existing empty accounts before any block-level
    // mutation so system calls, transactions, withdrawals, and rewards that
    // touch new empty accounts are all pruned against the parent state.
    var preserved_empty_accounts = if (hardfork.isAtLeast(.SPURIOUS_DRAGON))
        try block_builder.collectEmptyAccounts(allocator, sm)
    else
        null;
    defer if (preserved_empty_accounts) |*accounts| accounts.deinit();

    var touched_accounts = std.AutoHashMap(primitives.Address, void).init(allocator);
    defer touched_accounts.deinit();
    const track_touched_accounts = preserved_empty_accounts != null and preserved_empty_accounts.?.count() > 0;

    const block_evm = block_builder.BlockEvm{
        .backend = options.backend,
        .reusable = options.reusable_evm,
    };
    const t_sys_pre = if (active_prof != null) telemetry.nowNs() else 0;
    if (hardfork.isAtLeast(.CANCUN)) {
        if (block.header.parent_beacon_block_root) |root| {
            try block_builder.applyBeaconRootsSystemCallWithEvm(
                allocator,
                sm,
                adapter.hostInterface(),
                block_ctx,
                hardfork,
                root,
                block_evm,
            );
        }
    }
    if (hardfork.isAtLeast(.PRAGUE)) {
        try block_builder.applyHistoricalBlockHashSystemCallWithEvm(
            allocator,
            sm,
            adapter.hostInterface(),
            block_ctx,
            hardfork,
            block.header.parent_hash,
            block_evm,
        );
    }
    if (active_prof) |p| p.system_calls_pre_ns +|= telemetry.elapsedNs(t_sys_pre);

    var receipts_use_arena = false;
    var receipts = std.ArrayList(primitives.Receipt.Receipt){};
    defer {
        if (!receipts_use_arena) {
            for (receipts.items) |receipt| receipt.deinit(allocator);
        }
        receipts.deinit(allocator);
    }
    try receipts.ensureTotalCapacity(allocator, block.body.transactions.len);

    const import_pool: ?*ReceiptCommitment.Pool = if (comptime !zevm_build_options.light_only_wasm and NodeRuntime.full_node_enabled)
        if (options.prewarm_target) |pt| (if (pt.rt.full) |host| host.exec else null) else null
    else
        null;
    const recovery_exec = if (comptime !zevm_build_options.light_only_wasm and NodeRuntime.full_node_enabled)
        if (import_pool) |pool| pool.executor() else null
    else
        null;
    var prepared = if (options.predecoded_inputs) |predecoded|
        try PreparedTransactions.fromPredecoded(allocator, predecoded)
    else
        try PreparedTransactions.decodeOnly(
            allocator,
            block,
            options.allow_impersonated_legacy,
        );
    defer prepared.deinit(allocator);

    const will_run_parallel_evm = if (comptime NodeRuntime.full_node_enabled and evm_backend.guillotine_supported) blk: {
        if (options.prewarm_target) |pt| {
            if (pt.rt.full) |host| {
                break :blk prepared.decode_error == null and
                    parallel_exec.canRunParallel(
                        block.body.transactions.len,
                        hardfork,
                        options.backend,
                        options.trace != null,
                        options.pq_precompiles,
                        host.exec.executor(),
                    ) and
                    parallel_exec.hasHeavyDecodedWork(prepared.inputs);
            }
        }
        break :blk false;
    } else false;

    var streaming_opt: ?sender_recovery.StreamingRecovery = null;
    defer if (streaming_opt) |*sr| sr.deinit(allocator);

    const want_overlapped_parallel = will_run_parallel_evm and
        prepared.inputs.len >= 32 and
        recovery_exec != null and
        recovery_exec.?.parallelism() > 1;

    const want_streaming = !will_run_parallel_evm and
        options.trace == null and
        prepared.inputs.len >= sender_recovery.StreamingRecovery.MIN_TXS and
        recovery_exec != null and
        recovery_exec.?.parallelism() > 1;
    if (want_streaming) {
        if (comptime !zevm_build_options.light_only_wasm and NodeRuntime.full_node_enabled) {
            if (options.prewarm_target) |pt| runtime_full.stopPrewarm(pt.rt);
        }
        const warm_kv: ?@import("../platform/kv.zig").KvBackend = if (comptime !zevm_build_options.light_only_wasm and NodeRuntime.full_node_enabled)
            if (options.prewarm_target) |pt| (if (pt.rt.full) |host| host.kv.backend() else null) else null
        else
            null;
        var contract_call_count: usize = 0;
        for (prepared.inputs) |inp| {
            const ltx = tx_encoding.envelopeToLegacyLikeTx(inp.decoded);
            if (ltx.to == null or ltx.data.len > 0) contract_call_count += 1;
        }
        const is_evm_bound_stream = contract_call_count * 2 >= prepared.inputs.len;
        streaming_opt = try sender_recovery.StreamingRecovery.init(
            allocator,
            prepared.inputs,
            block.body.transactions,
            hardfork,
            prepared.senders[0..prepared.inputs.len],
            warm_kv,
            options.precomputed_tx_hashes,
            !is_evm_bound_stream,
        );
        if (!streaming_opt.?.start(recovery_exec.?)) {
            streaming_opt.?.deinit(allocator);
            streaming_opt = null;
        }
    }
    if (streaming_opt == null and !want_overlapped_parallel) {
        prepared.recoverAll(hardfork, recovery_exec);
    }

    const original_receipts = if (options.source_receipts) |source| source.getByBlockHash(block.hash) else null;
    const max_block_blob_gas: ?u64 = if (hardfork.isAtLeast(.CANCUN))
        blob_fee.blobParamsForFork(hardfork_config, hardfork, block.header.timestamp).max_blob_gas
    else
        null;
    var cumulative_gas_used: u64 = 0;
    var cumulative_blob_gas_used: u64 = 0;
    var next_log_index: u32 = 0;

    const StateRootPrepGuard = if (!zevm_build_options.light_only_wasm and NodeRuntime.full_node_enabled) struct {
        host: ?*runtime_full.FullNodeHost = null,

        fn begin(self: *@This(), host: *runtime_full.FullNodeHost, parent_hash: [32]u8) ?*runtime_full.StateRootPrep {
            if (self.host == null) {
                const prep = host.beginStateRootPrep(parent_hash) orelse return null;
                self.host = host;
                return prep;
            }
            return host.activeStateRootPrep();
        }

        fn deinit(self: *@This()) void {
            if (self.host) |host| {
                host.node.prewarmer.cancelAndDrain();
                host.finishStateRootPrep();
                self.host = null;
            }
        }
    } else struct {
        fn deinit(_: *@This()) void {}
    };
    var prep_guard = StateRootPrepGuard{};
    defer prep_guard.deinit();

    var ran_parallel = false;
    var recovered_senders_ready = !want_overlapped_parallel;
    if (comptime NodeRuntime.full_node_enabled and evm_backend.guillotine_supported) {
        if (will_run_parallel_evm and prepared.recovery_failure == null) {
            if (options.prewarm_target) |pt| {
                if (pt.rt.full) |host| {
                    const state_root_prep = if (comptime !zevm_build_options.light_only_wasm)
                        (if (!options.replay_only and options.state_root_hook != null and hardfork.isAtLeast(.BYZANTIUM))
                            prep_guard.begin(host, block.header.parent_hash)
                        else
                            null)
                    else
                        null;
                    const par_cfg = parallel_exec.ParallelConfig{
                        .block_hash = block.hash,
                        .parent_hash = block.header.parent_hash,
                        .block_number = block.header.number,
                        .block_gas_limit = block.header.gas_limit,
                        .max_block_blob_gas = max_block_blob_gas,
                        .chain_id = chain_id,
                        .validate_tx_chain_id = options.validate_tx_chain_id,
                        .hardfork = hardfork,
                        .block_ctx = block_ctx,
                        .backend = options.backend,
                        .reusable_evm = options.reusable_evm,
                        .pq_precompiles = options.pq_precompiles,
                        .record_touched = track_touched_accounts,
                        .state_root_prep = state_root_prep,
                        .precomputed_tx_hashes = options.precomputed_tx_hashes,
                    };
                    if (want_overlapped_parallel) {
                        if (try parallel_exec.executeBlockParallelOverlapped(
                            allocator,
                            sm,
                            &adapter,
                            &host.node.flat,
                            host.exec.executor(),
                            &host.parallel_pool,
                            block.body.transactions,
                            prepared.inputs,
                            prepared.senders[0..prepared.inputs.len],
                            original_receipts,
                            par_cfg,
                            if (track_touched_accounts) &touched_accounts else null,
                            &receipts,
                            &prepared.recovery_failure,
                        )) |par_res| {
                            cumulative_gas_used = par_res.cumulative_gas_used;
                            cumulative_blob_gas_used = par_res.cumulative_blob_gas_used;
                            next_log_index = par_res.next_log_index;
                            ran_parallel = true;
                            recovered_senders_ready = true;
                        } else if (prepared.recovery_failure != null) {
                            recovered_senders_ready = true;
                        }
                    }
                    if (!ran_parallel and prepared.recovery_failure == null) {
                        if (!recovered_senders_ready) {
                            prepared.recoverAll(hardfork, recovery_exec);
                            recovered_senders_ready = true;
                        }
                        if (prepared.recovery_failure == null) {
                            const par_inputs = try allocator.alloc(parallel_exec.TxInput, block.body.transactions.len);
                            defer allocator.free(par_inputs);
                            for (block.body.transactions, 0..) |tx_data, i| {
                                const decoded = prepared.inputs[i].decoded;
                                const imp = !prepared.inputs[i].recover;
                                const sender = if (imp) try recordedSender(original_receipts, i) else prepared.senders[i];
                                par_inputs[i] = .{
                                    .decoded = decoded,
                                    .tx = tx_encoding.envelopeToLegacyLikeTx(decoded),
                                    .sender = sender,
                                    .raw = tx_data.raw,
                                    .impersonated_legacy = imp,
                                };
                            }
                            if (try parallel_exec.executeBlockParallel(
                                allocator,
                                sm,
                                &adapter,
                                &host.node.flat,
                                host.exec.executor(),
                                &host.parallel_pool,
                                par_inputs,
                                par_cfg,
                                if (track_touched_accounts) &touched_accounts else null,
                                &receipts,
                            )) |par_res| {
                                cumulative_gas_used = par_res.cumulative_gas_used;
                                cumulative_blob_gas_used = par_res.cumulative_blob_gas_used;
                                next_log_index = par_res.next_log_index;
                                ran_parallel = true;
                            }
                        }
                    }
                }
            }
        }
    }
    if (!ran_parallel and !recovered_senders_ready) {
        prepared.recoverAll(hardfork, recovery_exec);
    }

    if (!ran_parallel) {
        receipts_use_arena = options.trace == null and options.receipt_logs_arena != null;
        if (receipts_use_arena) {
            if (options.receipt_logs_in_arena) |flag| flag.* = true;
        }
        if (streaming_opt == null) {
            if (comptime !zevm_build_options.light_only_wasm and NodeRuntime.full_node_enabled) {
                if (options.prewarm_target) |pt| {
                    if (prepared.inputs.len > 0) {
                        const envs = allocator.alloc(tx_encoding.DecodedEnvelope, prepared.inputs.len) catch null;
                        if (envs) |slice| {
                            defer allocator.free(slice);
                            for (prepared.inputs, 0..) |inp, i| slice[i] = inp.decoded;
                            const sender_count = if (prepared.recovery_failure) |f| f.index else prepared.inputs.len;
                            pt.hints.* = prewarmer_mod.extractPreparedHints(
                                pt.rt.allocator,
                                &block,
                                slice,
                                prepared.senders[0..sender_count],
                            ) catch .{};
                            runtime_full.prewarmBlock(pt.rt, pt.hints.asHints());
                        }
                    }
                }
            }
        }
        try receipts.ensureTotalCapacity(allocator, block.body.transactions.len);

        var serial_pending_coinbase: u256 = 0;
        var serial_coinbase_touched = false;
        const PrepPtr = if (comptime !zevm_build_options.light_only_wasm and NodeRuntime.full_node_enabled) ?*@import("../fullnode/block_commit.zig").StateRootPrep else void;
        var serial_prep: PrepPtr = if (comptime !zevm_build_options.light_only_wasm and NodeRuntime.full_node_enabled) null else {};
        var serial_prep_started = false;
        const SerialPrepCb = struct {
            fn pushSlot(ctx: ?*anyopaque, addr: [20]u8, slot: u256) void {
                if (comptime !zevm_build_options.light_only_wasm and NodeRuntime.full_node_enabled) {
                    const prep: *@import("../fullnode/block_commit.zig").StateRootPrep = @ptrCast(@alignCast(ctx.?));
                    prep.pushStorage(addr, slot);
                }
            }
        };

        for (block.body.transactions, 0..) |transaction_data, tx_index| {
            // Once StreamingRecovery finishes all signature batches on an EVM-bound
            // serial block (e.g. defi_erc20), worker threads are idle — launch
            // StateRootPrep with zero contention to overlap storage/account trie warming!
            if (comptime !zevm_build_options.light_only_wasm and NodeRuntime.full_node_enabled) {
                if (!serial_prep_started and !options.replay_only and options.state_root_hook != null and
                    hardfork.isAtLeast(.BYZANTIUM) and options.trace == null)
                {
                    if (streaming_opt) |*sr| {
                        if (!sr.main_thread_helps and sr.isRecoveryComplete() and tx_index + 32 < block.body.transactions.len) {
                            serial_prep_started = true;
                            sr.drain();
                            if (options.prewarm_target) |pt| {
                                if (pt.rt.full) |host| {
                                    serial_prep = prep_guard.begin(host, block.header.parent_hash);
                                    if (serial_prep) |prep| {
                                        prep.pushAccount(block_ctx.block_coinbase.bytes);
                                        var acc_it = sm.journaled_state.account_cache.cache.keyIterator();
                                        while (acc_it.next()) |addr| prep.pushAccount(addr.bytes);
                                        var st_it = sm.journaled_state.storage_cache.cache.iterator();
                                        while (st_it.next()) |st_entry| {
                                            var slot_it = st_entry.value_ptr.keyIterator();
                                            while (slot_it.next()) |slot_ptr| prep.pushStorage(st_entry.key_ptr.bytes, slot_ptr.*);
                                        }
                                        prep.wakeWorker();

                                    }
                                }
                            }
                        }
                    }
                }
            }
            const t_dec = if (active_prof != null) telemetry.nowNs() else 0;
            if (prepared.decodeErrorAt(tx_index)) |err| return err;
            const decoded = prepared.inputs[tx_index].decoded;
            const impersonated_legacy = !prepared.inputs[tx_index].recover;
            if (options.validate_tx_chain_id and !impersonated_legacy) {
                if (tx_encoding.envelopeChainId(decoded)) |tx_chain_id| {
                    if (tx_chain_id != chain_id) return error.InvalidTransactionChainId;
                }
            }
            const tx = tx_encoding.envelopeToLegacyLikeTx(decoded);
            if (active_prof) |p| p.tx_decode_ns +|= telemetry.elapsedNs(t_dec);

            if (streaming_opt) |*sr| {
                const t_wait = if (active_prof != null) telemetry.nowNs() else 0;
                try sr.waitForTx(tx_index);
                if (active_prof) |p| p.sig_recovery_ns +|= telemetry.elapsedNs(t_wait);
            } else {
                if (prepared.recoveryErrorAt(tx_index)) |err| return err;
            }
            const sender = if (impersonated_legacy)
                try recordedSender(original_receipts, tx_index)
            else
                prepared.senders[tx_index];

            const t_dec2 = if (active_prof != null) telemetry.nowNs() else 0;
            const access_list = try processorAccessListFromEnvelope(allocator, tx_encoding.envelopeAccessList(decoded));
            defer allocator.free(access_list);
            const blob_versioned_hashes = try tx_encoding.envelopeBlobVersionedHashBytes(allocator, decoded);
            defer if (blob_versioned_hashes) |hashes| allocator.free(hashes);
            const canonical_tx_hash = if (options.precomputed_tx_hashes) |hashes|
                hashes[tx_index]
            else if (streaming_opt) |*sr|
                sr.tx_hashes[tx_index]
            else
                tx_encoding.transactionHash(transaction_data.raw);
            if (active_prof) |p| p.tx_decode_ns +|= telemetry.elapsedNs(t_dec2);
            const remaining_block_gas = std.math.sub(u64, block.header.gas_limit, cumulative_gas_used) catch return error.BlockGasLimitExceeded;
            const remaining_block_blob_gas: ?u64 = if (max_block_blob_gas) |max_blob|
                std.math.sub(u64, max_blob, cumulative_blob_gas_used) catch return error.TooManyBlobs
            else
                null;

            const trace_this = if (options.trace) |trace|
                tx_index >= trace.first and tx_index <= trace.last
            else
                false;
            var output: []u8 = &.{};
            defer allocator.free(output);
            const can_lazy_cb_in_evm = options.backend == .guillotine and options.trace == null and tx.to != null and hardfork.isAtLeast(.SPURIOUS_DRAGON);
            const may_observe_coinbase = trace_this or
                tx.to == null or
                (!can_lazy_cb_in_evm and tx.data.len > 0) or
                sender.equals(block_ctx.block_coinbase) or
                (if (tx.to) |to| to.equals(block_ctx.block_coinbase) else true);
            if (serial_coinbase_touched and may_observe_coinbase) {
                try flushSerialCoinbase(sm, &adapter, block_ctx.block_coinbase, hardfork, &serial_pending_coinbase, &serial_coinbase_touched);
            }
            if (trace_this) if (options.trace.?.prepare) |prepare| try prepare(options.trace.?.context, sm);
            const inspector = if (trace_this) options.trace.?.begin(options.trace.?.context) else null;
            var receipt = try tx_processor.processTransactionWithOptions(
                allocator,
                sm,
                adapter.hostInterface(),
                sender,
                tx,
                block_ctx,
                .{
                    .backend = options.backend,
                    .inspector = inspector,
                    .capture_output = if (trace_this) &output else null,
                    .access_list = access_list,
                    .receipt_type = tx_encoding.envelopeReceiptType(decoded),
                    .max_fee_per_gas = tx_encoding.envelopeMaxFeePerGas(decoded),
                    .max_priority_fee_per_gas = tx_encoding.envelopeMaxPriorityFeePerGas(decoded),
                    .authorization_list = tx_encoding.envelopeAuthorizationList(decoded),
                    .blob_gas_used = tx_encoding.envelopeBlobGasUsed(decoded),
                    .blob_gas_price = if (tx_encoding.envelopeBlobGasUsed(decoded) != null) block_ctx.blob_base_fee else null,
                    .max_fee_per_blob_gas = tx_encoding.envelopeMaxFeePerBlobGas(decoded),
                    .blob_versioned_hashes = blob_versioned_hashes,
                    .hardfork_override = hardfork,
                    .remaining_block_gas = remaining_block_gas,
                    .remaining_block_blob_gas = remaining_block_blob_gas,
                    .canonical_tx_hash = canonical_tx_hash,
                    .touched_accounts = if (track_touched_accounts) &touched_accounts else null,
                    .reusable_evm = options.reusable_evm,
                    .pq_precompiles = options.pq_precompiles,
                    .skip_outer_checkpoint = !trace_this,
                    .pending_coinbase_tip = if (!trace_this and hardfork.isAtLeast(.SPURIOUS_DRAGON)) &serial_pending_coinbase else null,
                    .coinbase_touched = if (!trace_this and hardfork.isAtLeast(.SPURIOUS_DRAGON)) &serial_coinbase_touched else null,
                    .receipt_allocator = if (receipts_use_arena) options.receipt_logs_arena.?.allocator() else null,
                    .dirty_slot_cb_ctx = if (comptime !zevm_build_options.light_only_wasm and NodeRuntime.full_node_enabled) (if (serial_prep) |prep| @ptrCast(prep) else null) else null,
                    .dirty_slot_cb = if (comptime !zevm_build_options.light_only_wasm and NodeRuntime.full_node_enabled) (if (serial_prep != null) SerialPrepCb.pushSlot else null) else null,
                },
            );
            var receipt_owned = true;
            errdefer if (receipt_owned and !receipts_use_arena) receipt.deinit(allocator);

            if (trace_this) {
                const trace = options.trace.?;
                receipt.transaction_hash = canonical_tx_hash;
                try trace.end(trace.context, tx, receipt, output);
                if (tx_index == trace.last) {
                    const used = std.math.cast(u64, receipt.gas_used) orelse return error.GasOverflow;
                    receipt.deinit(allocator);
                    if (use_block_checkpoint) sm.commit();
                    committed = true;
                    local_scope.end(tx_index + 1, cumulative_gas_used +| used);
                    return .{ .transaction_count = tx_index + 1 };
                }
            }

            if (hardfork.isBefore(.BYZANTIUM)) {
                if (preserved_empty_accounts) |*accounts| {
                    try block_builder.pruneEmptyAccounts(allocator, sm, accounts, &touched_accounts);
                }
                receipt.root = if (!zevm_build_options.light_only_wasm and options.state_root_hook != null)
                    try options.state_root_hook.?.compute(options.state_root_hook.?.ctx, allocator, sm)
                else
                    try block_builder.computeStateRootWithCaches(allocator, sm, options.state_root_caches);
                receipt.status = null;
            }

            const gas_used = std.math.cast(u64, receipt.gas_used) orelse return error.GasOverflow;
            cumulative_gas_used = std.math.add(u64, cumulative_gas_used, gas_used) catch return error.GasOverflow;
            if (receipt.blob_gas_used) |tx_blob_gas| {
                const tx_blob_gas_u64 = std.math.cast(u64, tx_blob_gas) orelse return error.TooManyBlobs;
                cumulative_blob_gas_used = std.math.add(u64, cumulative_blob_gas_used, tx_blob_gas_u64) catch return error.TooManyBlobs;
            }
            receipt.transaction_hash = canonical_tx_hash;
            receipt.transaction_index = @intCast(tx_index);
            receipt.block_hash = block.hash;
            receipt.block_number = block.header.number;
            receipt.cumulative_gas_used = @as(u256, cumulative_gas_used);

            const mutable_logs = @constCast(receipt.logs);
            for (mutable_logs) |*event_log| {
                event_log.block_number = block.header.number;
                event_log.transaction_hash = receipt.transaction_hash;
                event_log.transaction_index = receipt.transaction_index;
                event_log.log_index = next_log_index;
                next_log_index += 1;
            }

            receipts.appendAssumeCapacity(receipt);
            receipt_owned = false;
            if (comptime !zevm_build_options.light_only_wasm and NodeRuntime.full_node_enabled) {
                if (serial_prep) |prep| {
                    prep.pushAccount(sender.bytes);
                    if (tx.to) |to| prep.pushAccount(to.bytes);
                    prep.wakeWorker();
                }
            }

        }
        if (serial_coinbase_touched) {
            try flushSerialCoinbase(sm, &adapter, block_ctx.block_coinbase, hardfork, &serial_pending_coinbase, &serial_coinbase_touched);
        }
        if (streaming_opt) |*sr| sr.cancelAndDrain();
    }

    // EIP-4895 withdrawals and pre-Merge rewards settle before the Prague
    // EIP-7002/7251 dequeue system calls, matching execution-specs ordering.
    if (block.body.withdrawals) |withdrawals| {
        try block_builder.applyWithdrawals(sm, withdrawals);
    }
    if (hardfork.isBefore(.MERGE)) {
        try block_builder.applyBlockRewards(
            sm,
            block.header.beneficiary,
            block.body.ommers,
            block.header.number,
            blockBuilderHardfork(hardfork),
        );
    }

    // EIP-7685: Prague+ blocks commit to deposit logs (EIP-6110) plus the
    // EIP-7002/7251 system-call outputs. The system calls mutate state, so they
    // run on every replay; strict imports also compare the commitment.
    var computed_requests_hash: ?[32]u8 = null;
    const t_sys_post = if (active_prof != null) telemetry.nowNs() else 0;
    if (hardfork.isAtLeast(.PRAGUE)) {
        const deposit_addr = if (@hasField(hardfork_schedule.ChainConfig, "deposit_contract_address"))
            hardfork_config.deposit_contract_address orelse block_builder.DEPOSIT_CONTRACT_ADDRESS
        else
            block_builder.DEPOSIT_CONTRACT_ADDRESS;
        const execution_requests = try block_builder.collectBlockExecutionRequestsWithOptions(
            allocator,
            sm,
            receipts.items,
            blockBuilderHardfork(hardfork),
            block_ctx,
            .{
                .evm = block_evm,
                .deposit_contract_address = deposit_addr,
                .require_system_contracts = options.require_system_contracts,
            },
        );
        defer block_builder.freeExecutionRequests(allocator, execution_requests);
        computed_requests_hash = try block_builder.computeRequestsHashFromRawRequests(allocator, execution_requests);
    }
    if (active_prof) |p| p.system_calls_post_ns +|= telemetry.elapsedNs(t_sys_post);

    // EIP-161 pruning runs last so every block-level touch is covered.
    const t_prune = if (active_prof != null) telemetry.nowNs() else 0;
    if (preserved_empty_accounts) |*accounts| {
        try block_builder.pruneEmptyAccounts(allocator, sm, accounts, &touched_accounts);
    }
    if (active_prof) |p| p.prune_empty_ns +|= telemetry.elapsedNs(t_prune);

    var stats = ImportedBlockStats{
        .transaction_count = block.body.transactions.len,
        .receipt_count = receipts.items.len,
        .log_count = next_log_index,
    };

    if (options.replay_only) {
        if (use_block_checkpoint) sm.commit();
        committed = true;
        local_scope.end(block.body.transactions.len, cumulative_gas_used);
        return .{ .transaction_count = block.body.transactions.len };
    }

    // Ensure any streaming recovery / prewarm advisory workers are drained
    // before post-execution tasks reuse the advisory waitgroup.
    if (streaming_opt) |*sr| sr.cancelAndDrain();
    if (comptime !zevm_build_options.light_only_wasm and NodeRuntime.full_node_enabled) {
        if (options.prewarm_target) |pt| runtime_full.stopPrewarm(pt.rt);
    }

    var receipts_root: [32]u8 = undefined;
    var logs_bloom: [256]u8 = undefined;
    var state_root: [32]u8 = undefined;

    const parallel_post_exec = if (comptime !zevm_build_options.light_only_wasm and NodeRuntime.full_node_enabled) blk: {
        if (receipts.items.len >= 32) {
            if (options.prewarm_target) |pt| {
                if (pt.rt.full) |host| {
                    if (host.exec.executor().parallelism() > 1) break :blk host;
                }
            }
        }
        break :blk null;
    } else null;

    if (comptime !zevm_build_options.light_only_wasm and NodeRuntime.full_node_enabled) {
        if (parallel_post_exec) |host| {
            const exec = host.exec.executor();
            // Compute receiptsRoot with full multi-core leaf parallelism (~0.1ms for 1,000 receipts)
            // when the block has >= 128 receipts so thin-stateRoot blocks (e.g. 1,000 EOA transfers)
            // never stall waiting for a single-threaded receipts trie worker.
            // Run receiptsRoot leaf hashing + logsBloom across up to 4 advisory
            // workers concurrently with stateRoot (plus BodyTask encoding header/body/receipts).
            const BodyTask = struct {
                alloc: std.mem.Allocator,
                blk: *const primitives.Block.Block,
                items: []const primitives.Receipt.Receipt,
                header_rlp: ?[]u8 = null,
                body_rlp: ?[]u8 = null,
                receipts_bytes: ?[]u8 = null,
                err: ?anyerror = null,

                fn run(raw: *anyopaque) void {
                    const self: *@This() = @ptrCast(@alignCast(raw));
                    self.header_rlp = primitives.BlockHeader.rlpEncode(&self.blk.header, self.alloc) catch |e| {
                        self.err = e;
                        return;
                    };
                    self.body_rlp = runtime_full.queries.encodeBlockBodyRlp(self.alloc, self.blk) catch |e| {
                        self.err = e;
                        return;
                    };
                    self.receipts_bytes = runtime_full.queries.encodeBlockReceipts(self.alloc, self.items) catch |e| {
                        self.err = e;
                        return;
                    };
                }
            };

            const want_stage = options.pre_encoded_stage != null;
            var rcpt_job = block_builder.AsyncReceiptsJob{};
            var body_task = BodyTask{
                .alloc = host.allocator,
                .blk = &block,
                .items = receipts.items,
            };
            var active_tasks = false;
            defer {
                if (active_tasks) host.exec.executor().drain();
                rcpt_job.deinit(host.allocator);
                if (body_task.receipts_bytes) |b| host.allocator.free(b);
                if (body_task.header_rlp) |b| host.allocator.free(b);
                if (body_task.body_rlp) |b| host.allocator.free(b);
            }

            const spawned_rcpt = try rcpt_job.start(host.allocator, exec, receipts.items);
            const spawned_body = if (want_stage)
                exec.spawnAdvisory(.{ .ctx = @ptrCast(&body_task), .run = BodyTask.run })
            else
                false;
            active_tasks = spawned_rcpt or spawned_body;

            const stor_before = if (active_prof) |p| p.storage_roots_ns else 0;
            const t_sr = if (active_prof != null) telemetry.nowNs() else 0;
            state_root = if (options.state_root_hook != null)
                try options.state_root_hook.?.compute(options.state_root_hook.?.ctx, allocator, sm)
            else if (options.continuous_account_trie)
                try block_builder.computeJournaledStateRoot(allocator, sm, options.state_root_caches, journal_marks)
            else
                try block_builder.computeStateRootWithCaches(allocator, sm, options.state_root_caches);
            if (active_prof) |p| {
                const sr_total = telemetry.elapsedNs(t_sr);
                const stor_delta = p.storage_roots_ns -| stor_before;
                p.state_root_ns +|= sr_total -| stor_delta;
            }

            const t_rcpt_wait = if (active_prof != null) telemetry.nowNs() else 0;
            rcpt_job.runUnspawned();
            if (want_stage and !spawned_body) BodyTask.run(@ptrCast(&body_task));
            if (active_tasks) {
                exec.drain();
                active_tasks = false;
            }
            const rcpt_res = try rcpt_job.finish();
            if (active_prof) |p| p.receipts_root_ns +|= telemetry.elapsedNs(t_rcpt_wait);

            if (body_task.err) |e| return e;
            receipts_root = rcpt_res.root;
            logs_bloom = rcpt_res.bloom;
            if (options.pre_encoded_stage) |stage| {
                stage.header_rlp = body_task.header_rlp;
                body_task.header_rlp = null;
                stage.body_rlp = body_task.body_rlp;
                body_task.body_rlp = null;
                stage.receipts_bytes = body_task.receipts_bytes;
                body_task.receipts_bytes = null;
            }
        } else {
            var receipt_job = ReceiptCommitment{ .receipts = receipts.items };
            const t_rcpt = if (active_prof != null) telemetry.nowNs() else 0;
            try receipt_job.start(import_pool, allocator);
            defer receipt_job.wait();
            if (active_prof) |p| p.receipts_root_ns +|= telemetry.elapsedNs(t_rcpt);

            const stor_before = if (active_prof) |p| p.storage_roots_ns else 0;
            const t_sr = if (active_prof != null) telemetry.nowNs() else 0;
            const state_result = if (options.state_root_hook != null)
                options.state_root_hook.?.compute(options.state_root_hook.?.ctx, allocator, sm)
            else if (options.continuous_account_trie)
                block_builder.computeJournaledStateRoot(allocator, sm, options.state_root_caches, journal_marks)
            else
                block_builder.computeStateRootWithCaches(allocator, sm, options.state_root_caches);
            if (active_prof) |p| {
                const sr_total = telemetry.elapsedNs(t_sr);
                const stor_delta = p.storage_roots_ns -| stor_before;
                p.state_root_ns +|= sr_total -| stor_delta;
            }
            const t_join = if (active_prof != null) telemetry.nowNs() else 0;
            const commitment = try receipt_job.finish();
            receipts_root = commitment.root;
            logs_bloom = commitment.bloom;
            if (active_prof) |p| p.receipts_root_ns +|= telemetry.elapsedNs(t_join);
            state_root = try state_result;
        }
    } else {
        const t_rcpt = if (active_prof != null) telemetry.nowNs() else 0;
        receipts_root = try block_builder.computeReceiptsRoot(allocator, receipts.items);
        logs_bloom = block_builder.aggregateLogsBloom(receipts.items);
        if (active_prof) |p| p.receipts_root_ns +|= telemetry.elapsedNs(t_rcpt);

        const stor_before = if (active_prof) |p| p.storage_roots_ns else 0;
        const t_sr = if (active_prof != null) telemetry.nowNs() else 0;
        state_root = if (!zevm_build_options.light_only_wasm and options.state_root_hook != null)
            try options.state_root_hook.?.compute(options.state_root_hook.?.ctx, allocator, sm)
        else if (options.continuous_account_trie)
            try block_builder.computeJournaledStateRoot(allocator, sm, options.state_root_caches, journal_marks)
        else
            try block_builder.computeStateRootWithCaches(allocator, sm, options.state_root_caches);
        if (active_prof) |p| {
            const sr_total = telemetry.elapsedNs(t_sr);
            const stor_delta = p.storage_roots_ns -| stor_before;
            p.state_root_ns +|= sr_total -| stor_delta;
        }
    }
    stats.receipt_root_mismatch = !std.mem.eql(u8, &receipts_root, &block.header.receipts_root);
    stats.logs_bloom_mismatch = !std.mem.eql(u8, &logs_bloom, &block.header.logs_bloom);
    stats.state_root_mismatch = !std.mem.eql(u8, &state_root, &block.header.state_root);

    const t_val = if (active_prof != null) telemetry.nowNs() else 0;
    if (options.strict) {
        const parent = blockchain.getBlockLocal(block.header.parent_hash) orelse return error.MissingParentBlock;
        _ = block_builder.validateBlock(allocator, .{
            .header = &block.header,
            .parent_header = &parent.header,
            .fork = blockBuilderHardfork(hardfork),
            .hardfork_config = hardfork_config,
            .transaction_envelopes = block.body.transactions,
            .receipts = receipts.items,
            .precomputed_transactions_root = options.precomputed_transactions_root,
            .precomputed_receipts_root = receipts_root,
            .precomputed_logs_bloom = logs_bloom,
            .withdrawals = block.body.withdrawals,
            .state_root = state_root,
            .requests_hash = options.requests_hash,
            .computed_requests_hash = computed_requests_hash,
        }) catch |err| {
            const hash_hex = std.fmt.bytesToHex(block.hash, .lower);
            const exp_rcpt = std.fmt.bytesToHex(block.header.receipts_root, .lower);
            const got_rcpt = std.fmt.bytesToHex(receipts_root, .lower);
            const exp_state = std.fmt.bytesToHex(block.header.state_root, .lower);
            const got_state = std.fmt.bytesToHex(state_root, .lower);
            log.warn(
                .rpc,
                "block_validation_mismatch block_number={} block_hash=0x{s} tx_count={} error={s} expected_gas={} computed_gas={} expected_receipts=0x{s} computed_receipts=0x{s} expected_state=0x{s} computed_state=0x{s}",
                .{
                    block.header.number,
                    hash_hex[0..16],
                    block.body.transactions.len,
                    @errorName(err),
                    block.header.gas_used,
                    cumulative_gas_used,
                    exp_rcpt[0..16],
                    got_rcpt[0..16],
                    exp_state[0..16],
                    got_state[0..16],
                },
            );
            return err;
        };
    }
    if (active_prof) |p| p.txs_root_ns +|= telemetry.elapsedNs(t_val);

    if (options.reject_commitment_mismatch) {
        if (stats.state_root_mismatch) return error.ChainRlpStateRootMismatch;
        if (stats.receipt_root_mismatch or stats.logs_bloom_mismatch) return error.ChainRlpCommitmentMismatch;
    }

    const t_idx = if (active_prof != null) telemetry.nowNs() else 0;
    if (options.capture) |target| {
        try target.take(allocator, sm, journal_marks, &receipts);
    } else {
        try receipt_index.putBlockReceipts(allocator, block.hash, receipts.items);
        errdefer receipt_index.removeBlockReceipts(allocator, block.hash);
        try log_index.appendBlockLogs(allocator, block.header.number, block.hash, receipts.items);
    }

    if (use_block_checkpoint) sm.commit();
    committed = true;
    if (active_prof) |p| p.persist_ns +|= telemetry.elapsedNs(t_idx);
    local_scope.end(block.body.transactions.len, cumulative_gas_used);

    return stats;
}

/// A block's transactions, decoded and sender-recovered before execution.
/// Senders recover in parallel for large blocks (`sender_recovery`). An error
/// is kept with its transaction index and raised only when execution reaches
/// that transaction, so a block fails exactly as sequential decoding would.
const PreparedTransactions = struct {
    /// Decoded envelopes of the leading `inputs.len` transactions.
    /// `recover == false` marks an impersonated legacy transaction.
    inputs: []const sender_recovery.Input,
    senders: []primitives.Address,
    /// Error decoding transaction `inputs.len`, when decoding stopped early.
    decode_error: ?anyerror,
    recovery_failure: ?sender_recovery.Failure,
    owns_inputs: bool = true,

    fn fromPredecoded(
        allocator: std.mem.Allocator,
        predecoded: []const sender_recovery.Input,
    ) !PreparedTransactions {
        const senders = try allocator.alloc(primitives.Address, predecoded.len);
        return .{
            .inputs = predecoded,
            .senders = senders,
            .decode_error = null,
            .recovery_failure = null,
            .owns_inputs = false,
        };
    }

    fn decodeOnly(
        allocator: std.mem.Allocator,
        block: primitives.Block.Block,
        allow_impersonated_legacy: bool,
    ) !PreparedTransactions {
        const transactions = block.body.transactions;
        const inputs = try allocator.alloc(sender_recovery.Input, transactions.len);
        var decoded_count: usize = 0;
        errdefer {
            for (inputs[0..decoded_count]) |*input| input.decoded.deinit(allocator);
            allocator.free(inputs);
        }
        const senders = try allocator.alloc(primitives.Address, transactions.len);
        errdefer allocator.free(senders);

        const prof = telemetry.currentBlockProfile();
        const t_dec = if (prof != null) telemetry.nowNs() else 0;
        var decode_error: ?anyerror = null;
        for (transactions) |transaction_data| {
            const raw = transaction_data.raw;
            inputs[decoded_count] = decodeImportedTransaction(allocator, raw, allow_impersonated_legacy) catch |err| {
                if (err == error.OutOfMemory) return error.OutOfMemory;
                decode_error = err;
                break;
            };
            decoded_count += 1;
        }
        if (prof) |p| p.tx_decode_ns +|= telemetry.elapsedNs(t_dec);

        return .{
            .inputs = inputs[0..decoded_count],
            .senders = senders,
            .decode_error = decode_error,
            .recovery_failure = null,
        };
    }

    fn recoverAll(
        self: *PreparedTransactions,
        hardfork: primitives.Hardfork,
        recovery_exec: ?@import("../platform/executor.zig").Executor,
    ) void {
        const prof = telemetry.currentBlockProfile();
        const t_sig = if (prof != null) telemetry.nowNs() else 0;
        self.recovery_failure = sender_recovery.recoverSendersWithExecutor(
            self.inputs,
            hardfork,
            self.senders[0..self.inputs.len],
            recovery_exec,
        );
        if (prof) |p| p.sig_recovery_ns +|= telemetry.elapsedNs(t_sig);
    }

    fn deinit(self: *PreparedTransactions, allocator: std.mem.Allocator) void {
        if (self.owns_inputs) {
            const capacity = self.senders.len;
            const mutable = @constCast(self.inputs);
            for (mutable) |*input| input.decoded.deinit(allocator);
            allocator.free(mutable.ptr[0..capacity]);
        }
        allocator.free(self.senders);
    }

    fn decodeErrorAt(self: *const PreparedTransactions, index: usize) ?anyerror {
        if (index < self.inputs.len) return null;
        std.debug.assert(index == self.inputs.len);
        return self.decode_error;
    }

    fn recoveryErrorAt(self: *const PreparedTransactions, index: usize) ?anyerror {
        const failure = self.recovery_failure orelse return null;
        std.debug.assert(index <= failure.index);
        return if (failure.index == index) failure.err else null;
    }
};

/// Sender of an unsigned impersonated transaction. Its bytes do not identify
/// one, so guessing would replay the block with the wrong account.
fn recordedSender(receipts: ?[]const primitives.Receipt.Receipt, tx_index: usize) !primitives.Address {
    const recorded = receipts orelse return error.HistoricalStateUnavailable;
    if (tx_index >= recorded.len) return error.HistoricalStateUnavailable;
    return recorded[tx_index].sender;
}

fn decodeImportedTransaction(
    allocator: std.mem.Allocator,
    raw: []const u8,
    allow_impersonated_legacy: bool,
) !sender_recovery.Input {
    const decoded = tx_encoding.decodeEnvelope(allocator, raw) catch |err| switch (err) {
        error.InvalidSignatureV => {
            if (!allow_impersonated_legacy) return err;
            const legacy = tx_encoding.decodeLegacyEnvelopeAllowInvalidSignature(raw) catch return err;
            return .{ .decoded = .{ .legacy = legacy }, .recover = false };
        },
        else => return err,
    };
    return .{ .decoded = decoded };
}

/// Up to 256 ancestor hashes ending at `tip_hash`. A chain rooted at genesis
/// must hold every ancestor; a fork-rooted chain (no local block 0) stops at
/// its root, so `BLOCKHASH` of pre-fork heights reads zero.
fn recentLocalBlockHashes(
    blockchain: *blockchain_mod.Blockchain,
    tip_hash: [32]u8,
    out: *[256][32]u8,
) ![]const [32]u8 {
    if (blockchain.getCanonicalHash(0) != null) return blockchain.last256BlockHashesLocal(tip_hash, out);
    var cursor = blockchain.getBlockLocal(tip_hash) orelse return error.MissingTipBlock;
    var cursor_hash = tip_hash;
    var write_start: usize = out.len;
    while (write_start > 0) {
        write_start -= 1;
        out[write_start] = cursor_hash;
        if (cursor.header.number == 0) break;
        const parent = blockchain.getBlockLocal(cursor.header.parent_hash) orelse break;
        if (parent.header.number + 1 != cursor.header.number) return error.MalformedAncestorBlock;
        cursor_hash = cursor.header.parent_hash;
        cursor = parent;
    }
    return out[write_start..];
}

fn importedBlockContext(
    blockchain: *blockchain_mod.Blockchain,
    chain_id: u64,
    blob_base_fee: u256,
    block: primitives.Block.Block,
    recent_hashes: *[256][32]u8,
    precomputed_recent_hashes: ?[]const [32]u8,
) !guillotine_mini.BlockContext {
    return .{
        .chain_id = chain_id,
        .block_number = block.header.number,
        .block_timestamp = block.header.timestamp,
        .block_difficulty = block.header.difficulty,
        .block_prevrandao = std.mem.readInt(u256, &block.header.mix_hash, .big),
        .block_coinbase = block.header.beneficiary,
        .block_gas_limit = block.header.gas_limit,
        .block_base_fee = block.header.base_fee_per_gas orelse 0,
        // Callers with a resolved hardfork overwrite this from the header's
        // excess blob gas using the fork/BPO update fraction.
        .blob_base_fee = if (block.header.excess_blob_gas) |excess|
            blob_fee.calcBlobBaseFee(excess, hardfork_schedule.MAINNET_CANCUN_BLOB_CONFIG.base_fee_update_fraction)
        else
            blob_base_fee,
        .block_hashes = if (precomputed_recent_hashes) |hashes|
            hashes
        else if (block.header.number == 0)
            recent_hashes[0..0]
        else
            try recentLocalBlockHashes(blockchain, block.header.parent_hash, recent_hashes),
    };
}

fn flushSerialCoinbase(
    sm: *state_manager.StateManager,
    adapter: *host_adapter.HostAdapter,
    coinbase: primitives.Address,
    hardfork: primitives.Hardfork,
    pending_tip: *u256,
    coinbase_touched: *bool,
) !void {
    if (!coinbase_touched.*) return;
    if (pending_tip.* > 0) {
        var cb_acct = try sm.getAccountReadOnly(coinbase);
        cb_acct.balance = std.math.add(u256, cb_acct.balance, pending_tip.*) catch return error.StateError;
        try sm.journaled_state.putAccount(coinbase, cb_acct);
    } else if (hardfork.isAtLeast(.SPURIOUS_DRAGON)) {
        const journal = &sm.journaled_state;
        const present = journal.account_cache.has(coinbase) or
            journal.contract_cache.cache.contains(coinbase) or
            journal.storage_cache.cache.contains(coinbase);
        if (present) {
            const cb_acct = try sm.getAccountReadOnly(coinbase);
            if (cb_acct.nonce == 0 and cb_acct.balance == 0 and (try sm.getCode(coinbase)).len == 0) {
                try adapter.deleteAccount(coinbase);
            }
        }
    }
    pending_tip.* = 0;
    coinbase_touched.* = false;
}

fn processorAccessListFromEnvelope(
    allocator: std.mem.Allocator,
    access_list: []const primitives.Transaction.AccessListItem,
) ![]primitives.AccessList.AccessListEntry {
    if (access_list.len == 0) return &.{};
    const entries = try allocator.alloc(primitives.AccessList.AccessListEntry, access_list.len);
    for (access_list, 0..) |entry, i| {
        entries[i] = .{
            .address = entry.address,
            .storage_keys = entry.storage_keys,
        };
    }
    return entries;
}

fn inferImportedBlockHardfork(
    hardfork_config: hardfork_schedule.ChainConfig,
    block_ctx: guillotine_mini.BlockContext,
    block: primitives.Block.Block,
) guillotine_mini.Hardfork {
    const scheduled = tx_processor.resolveHardforkWithConfig(hardfork_config, block_ctx);
    if (!isDefaultDevHardforkConfig(hardfork_config)) return scheduled;

    if (block.header.parent_beacon_block_root != null) return .CANCUN;
    if (block.header.blob_gas_used != null or block.header.excess_blob_gas != null) return .CANCUN;
    if (block.header.withdrawals_root != null) return .SHANGHAI;
    if (block.header.base_fee_per_gas != null) return .LONDON;

    var has_eip2930 = false;
    for (block.body.transactions) |transaction_data| {
        if (transaction_data.raw.len == 0) continue;
        switch (transaction_data.raw[0]) {
            0x04 => return .PRAGUE,
            0x03 => return .CANCUN,
            0x02 => return .LONDON,
            0x01 => has_eip2930 = true,
            else => {},
        }
    }
    if (has_eip2930) return .BERLIN;
    return .FRONTIER;
}

fn isDefaultDevHardforkConfig(config: hardfork_schedule.ChainConfig) bool {
    return config.homestead_block == DEFAULT_DEV_HARDFORK_CONFIG.homestead_block and
        config.dao_block == DEFAULT_DEV_HARDFORK_CONFIG.dao_block and
        config.tangerine_whistle_block == DEFAULT_DEV_HARDFORK_CONFIG.tangerine_whistle_block and
        config.spurious_dragon_block == DEFAULT_DEV_HARDFORK_CONFIG.spurious_dragon_block and
        config.byzantium_block == DEFAULT_DEV_HARDFORK_CONFIG.byzantium_block and
        config.constantinople_block == DEFAULT_DEV_HARDFORK_CONFIG.constantinople_block and
        config.petersburg_block == DEFAULT_DEV_HARDFORK_CONFIG.petersburg_block and
        config.istanbul_block == DEFAULT_DEV_HARDFORK_CONFIG.istanbul_block and
        config.muir_glacier_block == DEFAULT_DEV_HARDFORK_CONFIG.muir_glacier_block and
        config.berlin_block == DEFAULT_DEV_HARDFORK_CONFIG.berlin_block and
        config.london_block == DEFAULT_DEV_HARDFORK_CONFIG.london_block and
        config.arrow_glacier_block == DEFAULT_DEV_HARDFORK_CONFIG.arrow_glacier_block and
        config.gray_glacier_block == DEFAULT_DEV_HARDFORK_CONFIG.gray_glacier_block and
        config.merge_block == DEFAULT_DEV_HARDFORK_CONFIG.merge_block and
        config.shanghai_timestamp == DEFAULT_DEV_HARDFORK_CONFIG.shanghai_timestamp and
        config.cancun_timestamp == DEFAULT_DEV_HARDFORK_CONFIG.cancun_timestamp and
        config.prague_timestamp == DEFAULT_DEV_HARDFORK_CONFIG.prague_timestamp and
        config.osaka_timestamp == DEFAULT_DEV_HARDFORK_CONFIG.osaka_timestamp and
        config.amsterdam_timestamp == DEFAULT_DEV_HARDFORK_CONFIG.amsterdam_timestamp;
}

fn blockBuilderHardfork(hardfork: guillotine_mini.Hardfork) block_builder.Hardfork {
    return block_builder.hardforkFromEvm(hardfork);
}

fn finalizeReceiptsForBlock(
    result: *block_builder.BlockResult,
    ready: []const txpool.PooledTransaction,
    block_hash: [32]u8,
    block_number: u64,
) !void {
    var log_index: u32 = 0;
    for (result.receipts, 0..) |*receipt, receipt_index| {
        const ready_index = result.included_tx_indexes[receipt_index];
        if (ready_index >= ready.len) return error.InvalidIncludedTransactionIndex;
        receipt.transaction_hash = ready[ready_index].hash;
        receipt.transaction_index = @intCast(receipt_index);
        receipt.block_hash = block_hash;
        receipt.block_number = block_number;

        const logs = @constCast(receipt.logs);
        for (logs) |*event_log| {
            event_log.block_number = block_number;
            event_log.transaction_hash = receipt.transaction_hash;
            event_log.transaction_index = receipt.transaction_index;
            event_log.log_index = log_index;
            log_index += 1;
        }
    }
}

fn freeBlockTransactions(
    allocator: std.mem.Allocator,
    transactions: []const primitives.BlockBody.TransactionData,
) void {
    chain_import.freeTransactions(allocator, transactions);
}

/// SHA-256 of the empty byte string: the EIP-7685 commitment to no requests.
fn emptyRequestsHash() [32]u8 {
    var out: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(&.{}, &out, .{});
    return out;
}

fn u256ToHash(value: u256) [32]u8 {
    var out: [32]u8 = undefined;
    std.mem.writeInt(u256, &out, value, .big);
    return out;
}

/// Placement of the local root block. A fork root sits at the upstream fork
/// height and, once hydrated, carries the upstream block hash.
const RootBlock = struct {
    number: u64 = 0,
    upstream: ?fork_header.Header = null,
};

fn initBlockchainWithGenesis(
    allocator: std.mem.Allocator,
    chain_id: u64,
    state_root: [32]u8,
    coinbase: primitives.Address,
    gas_limit: u64,
    genesis_header: genesis_alloc.HeaderConfig,
    hardfork_config: hardfork_schedule.ChainConfig,
    owned_block_bodies: *std.ArrayList(chain_import.OwnedBlockBody),
    root: RootBlock,
) !blockchain_mod.Blockchain {
    _ = chain_id;
    var blockchain = try blockchain_mod.Blockchain.init(allocator, null);
    errdefer blockchain.deinit();

    const genesis_fork = hardfork_schedule.resolveHardforkWithConfig(hardfork_config, root.number, genesis_header.timestamp);
    const genesis_base_fee = genesis_header.base_fee_per_gas orelse if (genesis_fork.isAtLeast(.LONDON))
        DEFAULT_BASE_FEE
    else
        null;
    var header = if (root.upstream) |upstream| upstream.block else primitives.BlockHeader.BlockHeader{
        .parent_hash = genesis_header.parent_hash,
        .ommers_hash = primitives.BlockHeader.EMPTY_OMMERS_HASH,
        .beneficiary = genesis_header.beneficiary orelse coinbase,
        .state_root = state_root,
        .transactions_root = primitives.BlockHeader.EMPTY_TRANSACTIONS_ROOT,
        .receipts_root = primitives.BlockHeader.EMPTY_RECEIPTS_ROOT,
        .logs_bloom = [_]u8{0} ** primitives.BlockHeader.BLOOM_SIZE,
        .difficulty = genesis_header.difficulty,
        .number = root.number,
        .gas_limit = gas_limit,
        .gas_used = 0,
        .timestamp = genesis_header.timestamp,
        .extra_data = genesis_header.extraData(),
        .mix_hash = genesis_header.mix_hash,
        .nonce = genesis_header.nonce,
        .base_fee_per_gas = genesis_base_fee,
        .withdrawals_root = genesis_header.withdrawals_root orelse if (genesis_fork.isAtLeast(.SHANGHAI))
            primitives.BlockHeader.EMPTY_WITHDRAWALS_ROOT
        else
            null,
        .blob_gas_used = genesis_header.blob_gas_used orelse if (genesis_fork.isAtLeast(.CANCUN)) 0 else null,
        .excess_blob_gas = genesis_header.excess_blob_gas orelse if (genesis_fork.isAtLeast(.CANCUN)) 0 else null,
        .parent_beacon_block_root = genesis_header.parent_beacon_block_root orelse if (genesis_fork.isAtLeast(.CANCUN))
            primitives.Hash.ZERO
        else
            null,
    };
    var owned = chain_import.OwnedBlockBody{};
    errdefer owned.deinit(allocator);
    if (root.upstream != null and header.extra_data.len != 0) {
        owned.header_extra_data = try allocator.dupe(u8, header.extra_data);
        header.extra_data = owned.header_extra_data.?;
    }
    var body = primitives.BlockBody.init();
    // EIP-4895: a Shanghai+ genesis carries an empty withdrawals list so body
    // RPCs and RLP encoding match its EMPTY_WITHDRAWALS_ROOT header field.
    const empty_withdrawals: []const primitives.BlockBody.Withdrawal = &.{};
    if (header.withdrawals_root != null) body.withdrawals = empty_withdrawals;
    var genesis_block = try primitives.Block.from(&header, &body, allocator);
    const encoded = try primitives.Block.rlpEncode(&genesis_block, allocator);
    defer allocator.free(encoded);
    genesis_block.size = @intCast(encoded.len);

    // EIP-7685: a Prague+ genesis commits to an empty requests list unless
    // the genesis JSON explicitly overrides `requestsHash`.
    if (root.upstream) |upstream| {
        genesis_block.hash = upstream.hash;
        owned.requests_hash = header.requests_hash;
    } else {
        owned.requests_hash = genesis_header.requests_hash orelse
            if (genesis_fork.isAtLeast(.PRAGUE)) emptyRequestsHash() else null;
        if (owned.requests_hash) |requests_hash| {
            genesis_block.hash = try block_builder.computeHeaderHashWithRequestsHash(allocator, &header, requests_hash);
        }
    }

    try blockchain.putBlock(genesis_block);
    // A fork root has no local parent; BlockStore files it as an orphan.
    // It is the chain root, so clear that mark before making it canonical.
    if (root.number != 0) _ = blockchain.block_store.orphans.remove(genesis_block.hash);
    try blockchain.setCanonicalHead(genesis_block.hash);
    if (root.upstream != null or owned.requests_hash != null) {
        owned.block_hash = genesis_block.hash;
        try owned_block_bodies.append(allocator, owned);
    }
    return blockchain;
}

test "Hive rpc-compat chain materializes canonical state roots" {
    const allocator = std.testing.allocator;
    const chain_id = 3_503_995_874_084_926;
    const hive_hardfork_config = hardfork_schedule.ChainConfig{
        .homestead_block = 0,
        .dao_block = 0,
        .tangerine_whistle_block = 3,
        .spurious_dragon_block = 6,
        .byzantium_block = 9,
        .constantinople_block = 12,
        .petersburg_block = 15,
        .istanbul_block = 18,
        .muir_glacier_block = 21,
        .berlin_block = 24,
        .london_block = 27,
        .arrow_glacier_block = 30,
        .gray_glacier_block = 33,
        .merge_block = 36,
        .shanghai_timestamp = 390,
        .cancun_timestamp = 420,
        .prague_timestamp = 450,
        .osaka_timestamp = std.math.maxInt(u64),
    };

    var state = try state_manager.StateManager.init(allocator, null);
    defer state.deinit();

    var loaded = try genesis_alloc.loadGenesisFile(allocator, &state, "lib/execution-apis/tests/genesis.json");
    defer loaded.deinit(allocator);

    const genesis_state_root = try block_builder.computeStateRoot(allocator, &state);
    var owned_block_bodies = std.ArrayList(chain_import.OwnedBlockBody){};
    defer {
        clearOwnedBlockBodyList(allocator, &owned_block_bodies);
        owned_block_bodies.deinit(allocator);
    }
    var blockchain = try initBlockchainWithGenesis(
        allocator,
        chain_id,
        genesis_state_root,
        genesis.DEV_ACCOUNTS[0].address,
        loaded.header.gas_limit orelse DEFAULT_BLOCK_GAS_LIMIT,
        loaded.header,
        hive_hardfork_config,
        &owned_block_bodies,
        .{},
    );
    defer blockchain.deinit();
    const import_stats = try chain_import.importChainFile(
        allocator,
        &blockchain,
        &owned_block_bodies,
        "lib/execution-apis/tests/chain.rlp",
    );

    var receipt_index = receipt_index_mod.ReceiptIndex.init(allocator);
    defer receipt_index.deinit(allocator);
    var log_index = log_index_mod.LogIndex.init();
    defer log_index.deinit(allocator);

    var block_number: u64 = 1;
    while (block_number <= import_stats.head_block_number) : (block_number += 1) {
        const block = (try blockchain.getBlockByNumber(block_number)) orelse return error.ImportedBlockMissing;
        const block_stats = try materializeImportedBlock(
            allocator,
            &state,
            &blockchain,
            &receipt_index,
            &log_index,
            chain_id,
            hive_hardfork_config,
            1,
            block,
            .{},
        );

        if (block_stats.state_root_mismatch) {
            var recent_hashes: [256][32]u8 = undefined;
            const block_ctx = try importedBlockContext(&blockchain, chain_id, 1, block, &recent_hashes, null);
            const hardfork = inferImportedBlockHardfork(hive_hardfork_config, block_ctx, block);
            const state_root = try block_builder.computeStateRootForFork(allocator, &state, blockBuilderHardfork(hardfork));
            const got_hex = std.fmt.bytesToHex(state_root, .lower);
            const want_hex = std.fmt.bytesToHex(block.header.state_root, .lower);
            log.err(
                .runtime,
                "state root mismatch block={} hardfork={s} txs={} ommers={} receipt_mismatch={} logs_mismatch={} got=0x{s} want=0x{s}",
                .{
                    block_number,
                    @tagName(hardfork),
                    block.body.transactions.len,
                    block.body.ommers.len,
                    block_stats.receipt_root_mismatch,
                    block_stats.logs_bloom_mismatch,
                    &got_hex,
                    &want_hex,
                },
            );
            try std.testing.expect(false);
        }
        try std.testing.expect(!block_stats.receipt_root_mismatch);
        try std.testing.expect(!block_stats.logs_bloom_mismatch);
    }
}

pub fn isManagedDevAccount(address: primitives.Address) bool {
    for (&DEFAULT_DEV_ACCOUNTS) |managed| {
        if (std.mem.eql(u8, &managed.bytes, &address.bytes)) return true;
    }
    return false;
}

fn miningCoordinatorFromRuntime(rt: *const NodeRuntime) mining_coordinator.MiningCoordinator {
    var coordinator = miningCoordinatorFromConfig(rt.mining_config);
    coordinator.current_block_number = rt.head_block_number + 1;
    coordinator.current_timestamp = rt.pendingBlockTimestamp();
    coordinator.chain_id = rt.chain_id;
    coordinator.chain_config = rt.hardfork_config;
    coordinator.pq_precompiles = rt.post_quantum.enable_pq_precompiles;
    coordinator.coinbase = rt.coinbase;
    coordinator.block_gas_limit = rt.dev_runtime.config.block_gas_limit;
    coordinator.current_base_fee_per_gas = rt.base_fee;
    return coordinator;
}

fn miningCoordinatorFromConfig(config: mining.MiningConfig) mining_coordinator.MiningCoordinator {
    var coordinator = mining_coordinator.MiningCoordinator.init();
    switch (config) {
        .auto => coordinator.setMode(.auto),
        .manual => coordinator.setMode(.manual),
        .interval => |interval| {
            coordinator.mode = .interval;
            coordinator.interval_seconds = interval.block_time;
        },
    }
    return coordinator;
}

fn miningConfigFromCoordinator(coordinator: mining_coordinator.MiningCoordinator) mining.MiningConfig {
    return switch (coordinator.mode) {
        .auto => .auto,
        .manual => .manual,
        .interval => .{ .interval = .{ .block_time = coordinator.interval_seconds } },
    };
}

fn miningConfigName(config: mining.MiningConfig) []const u8 {
    return switch (config) {
        .auto => "auto",
        .manual => "manual",
        .interval => "interval",
    };
}

fn initLightModeState(
    allocator: std.mem.Allocator,
    config: LightConfig,
    services: platform_mod.PlatformServices,
) !LightModeState {
    if (config.consensus_rpc_url.len == 0) return error.MissingConsensusRpcUrl;
    try light_endpoints.validateCount(config.consensus_rpc_url);
    if (config.proof_rpc_url) |list| try light_endpoints.validateCount(list);

    const consensus_rpc_url = try allocator.dupe(u8, config.consensus_rpc_url);
    errdefer allocator.free(consensus_rpc_url);

    const owned_checkpoint_dir = if (config.checkpoint_dir) |dir| try allocator.dupe(u8, dir) else null;
    errdefer if (owned_checkpoint_dir) |dir| allocator.free(dir);

    const proof_rpc_url = try allocator.dupe(u8, config.proof_rpc_url orelse config.consensus_rpc_url);
    errdefer allocator.free(proof_rpc_url);

    var network_config = config.network.networkConfig(consensus_rpc_url);
    if (config.max_checkpoint_age_seconds) |max_age| {
        network_config.max_checkpoint_age = max_age;
    }
    network_config.strict_checkpoint_age = config.strict_checkpoint_age;

    const selected = try selectStartupCheckpoint(allocator, network_config.default_checkpoint, config, services.checkpoint_store);

    var engine = consensus_sync.ConsensusSyncEngine.initWithServices(network_config, services);
    engine.last_checkpoint = selected.checkpoint_hash;
    const finalized_head = LightReadHead.fromExecution(engine.store.finalized_header.execution);

    const checkpoint_hex = std.fmt.bytesToHex(selected.checkpoint_hash, .lower);
    log.info(.startup, "light checkpoint resolved network={s} source={s} checkpoint=0x{s}", .{
        config.network.name(),
        selected.source.name(),
        checkpoint_hex[0..],
    });

    return .{
        .network = config.network,
        .checkpoint_source = selected.source,
        .startup_checkpoint = selected.checkpoint_hash,
        .engine = engine,
        .safe_slot = engine.safeSlot(),
        .safe_head = finalized_head,
        .retained_heads = .{},
        .proof_source = .{
            .url = proof_rpc_url,
            .resolver = config.proof_resolver,
            .http_transport = services.http,
        },
        .advance_on_request = config.advance_on_request,
        .checkpoint_dir = owned_checkpoint_dir,
        .checkpoint_store = services.checkpoint_store,
        .persisted_checkpoint = if (selected.source == .persisted) selected.checkpoint_hash else null,
    };
}

const SelectedCheckpoint = struct {
    checkpoint_hash: [32]u8,
    source: CheckpointSource,
};

fn selectStartupCheckpoint(
    allocator: std.mem.Allocator,
    default_checkpoint: [32]u8,
    config: LightConfig,
    store: ?platform_mod.CheckpointStore,
) !SelectedCheckpoint {
    if (config.checkpoint) |explicit| {
        return .{
            .checkpoint_hash = explicit,
            .source = config.checkpoint_source orelse .explicit,
        };
    }

    if (config.checkpoint_dir) |dir_path| {
        if (store) |cp_store| {
            if (cp_store.exists(dir_path)) {
                if (try cp_store.load(allocator, dir_path)) |loaded| {
                    return .{
                        .checkpoint_hash = loaded,
                        .source = config.checkpoint_source orelse .persisted,
                    };
                }
            }
        }
    }

    return .{
        .checkpoint_hash = default_checkpoint,
        .source = config.checkpoint_source orelse .default,
    };
}

fn validateForkUrl(url: []const u8) !void {
    if (url.len == 0) return error.InvalidForkUrl;

    for (url) |byte| {
        if (byte <= ' ' or byte == 0x7f) return error.InvalidForkUrl;
    }

    const uri = std.Uri.parse(url) catch return error.InvalidForkUrl;
    if (!std.mem.eql(u8, uri.scheme, "http") and !std.mem.eql(u8, uri.scheme, "https")) {
        return error.InvalidForkUrl;
    }

    const host = uri.host orelse return error.InvalidForkUrl;
    if (host.isEmpty()) return error.InvalidForkUrl;
}

pub fn isValidForkCacheDir(dir: []const u8) bool {
    return dir.len != 0 and std.mem.indexOfScalar(u8, dir, 0) == null;
}

fn allocForkConfig(allocator: std.mem.Allocator, fork: ?ForkConfig) !?ForkConfig {
    if (fork) |value| {
        try validateForkUrl(value.url);
        if (value.block_hash != null and value.follow) return error.InvalidForkConfig;
        if (value.cache_dir) |dir| {
            if (!isValidForkCacheDir(dir)) return error.InvalidForkCacheDir;
        }
        const url = try allocator.dupe(u8, value.url);
        errdefer allocator.free(url);
        return .{
            .url = url,
            .block_number = value.block_number,
            .block_hash = value.block_hash,
            .follow = value.follow,
            .cache_dir = if (value.cache_dir) |dir| try allocator.dupe(u8, dir) else null,
        };
    }
    return null;
}

fn freeForkConfig(allocator: std.mem.Allocator, fork: ?ForkConfig) void {
    if (fork) |value| {
        allocator.free(value.url);
        if (value.cache_dir) |dir| allocator.free(dir);
    }
}

fn createForkBackend(
    allocator: std.mem.Allocator,
    fork: ?ForkConfig,
) !?*state_manager.ForkBackend {
    if (fork) |fork_cfg| {
        _ = fork_cfg.url;

        const block_tag = if (fork_cfg.block_number) |block_number|
            try std.fmt.allocPrint(allocator, "0x{x}", .{block_number})
        else
            try allocator.dupe(u8, "latest");
        defer allocator.free(block_tag);

        const backend = try allocator.create(state_manager.ForkBackend);
        errdefer allocator.destroy(backend);
        backend.* = try state_manager.ForkBackend.init(allocator, block_tag, .{});
        return backend;
    }
    return null;
}

fn destroyForkBackend(allocator: std.mem.Allocator, backend: ?*state_manager.ForkBackend) void {
    if (backend) |fork_backend| {
        fork_backend.deinit();
        allocator.destroy(fork_backend);
    }
}

/// Build an `eth_getProof`-shaped account payload from scalar reads, for fork
/// upstreams that do not serve `eth_getProof`. The storage root is unknown
/// without a proof, so `storageHash` is the zero hash.
fn forkProofFromScalarReads(
    allocator: std.mem.Allocator,
    resolver: ForkRpcResolver,
    url: []const u8,
    request: anytype,
    selector: []const u8,
) ![]u8 {
    const address = primitives.Address.toHex(request.address);
    const account_params = try std.fmt.allocPrint(allocator, "[\"{s}\",{s}]", .{ address, selector });
    defer allocator.free(account_params);

    const balance = try forkScalarQuantity(u256, allocator, resolver, url, "eth_getBalance", account_params);
    const nonce = try forkScalarQuantity(u64, allocator, resolver, url, "eth_getTransactionCount", account_params);

    const code_payload = try resolver.resolve(resolver.context, allocator, .{
        .url = url,
        .method = "eth_getCode",
        .params_json = account_params,
    });
    defer allocator.free(code_payload);
    const code_hex = try forkScalarString(code_payload);
    const code = primitives.Hex.hexToBytes(allocator, code_hex) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidUpstreamRpcResponse,
    };
    defer allocator.free(code);
    var code_hash: [32]u8 = undefined;
    std.crypto.hash.sha3.Keccak256.hash(code, &code_hash, .{});
    const code_hash_hex = std.fmt.bytesToHex(code_hash, .lower);

    if (request.kind != .storage_proof) {
        return std.fmt.allocPrint(
            allocator,
            "{{\"nonce\":\"0x{x}\",\"balance\":\"0x{x}\",\"codeHash\":\"0x{s}\",\"storageHash\":\"0x{x:0>64}\",\"storageProof\":[]}}",
            .{ nonce, balance, &code_hash_hex, @as(u256, 0) },
        );
    }

    const storage_params = try std.fmt.allocPrint(allocator, "[\"{s}\",\"0x{x}\",{s}]", .{
        address, request.slot, selector,
    });
    defer allocator.free(storage_params);
    const storage_value = try forkScalarQuantity(u256, allocator, resolver, url, "eth_getStorageAt", storage_params);

    return std.fmt.allocPrint(
        allocator,
        "{{\"nonce\":\"0x{x}\",\"balance\":\"0x{x}\",\"codeHash\":\"0x{s}\",\"storageHash\":\"0x{x:0>64}\",\"storageProof\":[{{\"key\":\"0x{x:0>64}\",\"value\":\"0x{x}\"}}]}}",
        .{ nonce, balance, &code_hash_hex, @as(u256, 0), request.slot, storage_value },
    );
}

/// Call a scalar read method and decode its hex result. Accepts zero-padded
/// values because `eth_getStorageAt` returns 32-byte data, not a quantity.
fn forkScalarQuantity(
    comptime T: type,
    allocator: std.mem.Allocator,
    resolver: ForkRpcResolver,
    url: []const u8,
    method: []const u8,
    params_json: []const u8,
) !T {
    const payload = try resolver.resolve(resolver.context, allocator, .{
        .url = url,
        .method = method,
        .params_json = params_json,
    });
    defer allocator.free(payload);
    const text = try forkScalarString(payload);
    if (text.len < 2 or text[0] != '0' or text[1] != 'x') return error.InvalidUpstreamRpcResponse;
    if (text.len == 2) return 0;
    return std.fmt.parseInt(T, text[2..], 16) catch error.InvalidUpstreamRpcResponse;
}

/// Borrow the contents of a JSON string payload such as `"0x2a"`. Hex results
/// never contain escapes, so no unescaping is needed.
fn forkScalarString(payload: []const u8) ![]const u8 {
    const trimmed = std.mem.trim(u8, payload, " \t\r\n");
    if (trimmed.len < 2 or trimmed[0] != '"' or trimmed[trimmed.len - 1] != '"') return error.InvalidUpstreamRpcResponse;
    const text = trimmed[1 .. trimmed.len - 1];
    if (std.mem.indexOfAny(u8, text, "\"\\") != null) return error.InvalidUpstreamRpcResponse;
    return text;
}

fn resolveForkRpcViaHttp(
    context: ?*anyopaque,
    allocator: std.mem.Allocator,
    request: ForkRpcRequest,
) ![]u8 {
    const transport: platform_mod.HttpTransport = if (context) |ctx|
        (@as(*const platform_mod.HttpTransport, @ptrCast(@alignCast(ctx)))).*
    else
        platform_mod.native.defaultServices().http orelse return error.ModeUnsupported;

    const request_body = try std.fmt.allocPrint(
        allocator,
        "{{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"{s}\",\"params\":{s}}}",
        .{ request.method, request.params_json },
    );
    defer allocator.free(request_body);

    const headers = [_]platform_mod.http.Header{
        .{ .name = "content-type", .value = "application/json" },
    };

    var response = transport.send(allocator, .{
        .method = .POST,
        .url = request.url,
        .headers = &headers,
        .body = request_body,
        .max_response_bytes = MAX_FORK_RPC_RESPONSE_BYTES,
    }) catch |err| return switch (err) {
        error.InvalidUrl => error.InvalidForkUrl,
        error.ResponseTooLarge => error.UpstreamRpcResponseTooLarge,
        error.TransportUnavailable => error.ModeUnsupported,
        error.NetworkFailed, error.InvalidResponse => error.UpstreamRpcFailed,
        else => err,
    };
    defer response.deinit(allocator);
    if (response.status != 200) return error.UpstreamRpcFailed;
    return light_proof.extractJsonRpcResult(allocator, response.body);
}

/// Collects an HTTP response body and fails the write once `limit` bytes
/// would be exceeded, so a hostile upstream cannot exhaust memory.
const BoundedResponseSink = struct {
    allocator: std.mem.Allocator,
    bytes: std.ArrayList(u8),
    limit: usize,
    limit_exceeded: bool,
    writer: std.Io.Writer,

    fn init(allocator: std.mem.Allocator, limit: usize, buffer: []u8) BoundedResponseSink {
        return .{
            .allocator = allocator,
            .bytes = .{},
            .limit = limit,
            .limit_exceeded = false,
            .writer = .{ .vtable = &.{ .drain = drain }, .buffer = buffer },
        };
    }

    fn deinit(self: *BoundedResponseSink) void {
        self.bytes.deinit(self.allocator);
    }

    fn append(self: *BoundedResponseSink, bytes: []const u8) std.Io.Writer.Error!void {
        if (bytes.len > self.limit - self.bytes.items.len) {
            self.limit_exceeded = true;
            return error.WriteFailed;
        }
        self.bytes.appendSlice(self.allocator, bytes) catch return error.WriteFailed;
    }

    fn drain(w: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
        const self: *BoundedResponseSink = @alignCast(@fieldParentPtr("writer", w));
        try self.append(w.buffer[0..w.end]);
        w.end = 0;
        const slice = data[0 .. data.len - 1];
        const pattern = data[slice.len];
        var written: usize = 0;
        for (slice) |bytes| {
            try self.append(bytes);
            written += bytes.len;
        }
        for (0..splat) |_| {
            try self.append(pattern);
            written += pattern.len;
        }
        return written;
    }
};

fn stringifyJsonValue(allocator: std.mem.Allocator, value: std.json.Value) ![]u8 {
    var writer = std.Io.Writer.Allocating.init(allocator);
    defer writer.deinit();
    try std.json.Stringify.value(value, .{}, &writer.writer);
    return writer.toOwnedSlice();
}

fn pruneCanonicalChainAboveStatic(blockchain: *blockchain_mod.Blockchain, head_number: u64, previous_max_number: u64) void {
    if (previous_max_number <= head_number) return;
    var number = head_number + 1;
    while (true) {
        _ = blockchain.block_store.canonical_chain.remove(number);
        if (number == previous_max_number) break;
        number += 1;
    }
}

test "light sync cancellation flag short-circuits startup sync before network work" {
    var rt = try NodeRuntime.init(std.testing.allocator, null);
    defer rt.deinit();

    // Newly initialized runtimes must not have cancellation latched on.
    try std.testing.expect(!rt.light_sync_stop_requested.load(.seq_cst));

    // Requesting a stop must cause the detached startup-sync routine to bail out
    // immediately with error.Canceled, before performing any blocking network I/O,
    // so deinit can join the light-sync thread promptly.
    rt.light_sync_stop_requested.store(true, .seq_cst);
    try std.testing.expectError(error.Canceled, rt.runLightStartupSyncDetached());
}

test "engine parent eviction preserves the recently used overlay and rejects same-size genesis edits" {
    const allocator = std.testing.allocator;
    var state = try state_manager.StateManager.init(allocator, null);
    defer state.deinit();
    var parents = EngineParents{};
    defer parents.clear();
    const a = [_]u8{1} ** 32;
    const b = [_]u8{2} ** 32;
    const c = [_]u8{3} ** 32;
    const address = primitives.Address{ .bytes = [_]u8{1} ** 20 };

    parents.checkGenesis("abc");
    try state.setCode(address, &.{1});
    try state.setStorage(address, 0, 1);
    parents.remember(allocator, a, &state);
    try state.setCode(address, &.{2});
    try state.setStorage(address, 0, 2);
    parents.remember(allocator, b, &state);
    const first = parents.find(a) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualSlices(u8, &.{1}, try first.getCode(address));
    try std.testing.expectEqual(@as(u256, 1), try first.getStorage(address, 0));
    parents.remember(allocator, c, &state);
    try std.testing.expect(parents.find(b) == null);
    parents.checkGenesis("abc");
    try std.testing.expect(parents.find(a) != null);
    parents.checkGenesis("def");
    try std.testing.expect(parents.find(a) == null);
    try std.testing.expect(parents.find(c) == null);
}

test "receipt commitment joins native work and preserves the root, bloom and encoding errors" {
    const allocator = std.testing.allocator;
    var receipts: [129]primitives.Receipt.Receipt = undefined;
    for (&receipts, 0..) |*receipt, i| {
        receipt.* = std.mem.zeroes(primitives.Receipt.Receipt);
        receipt.type = if (i % 2 == 0) .legacy else .eip1559;
        receipt.cumulative_gas_used = 21_000 * (i + 1);
        receipt.status = .{ .success = i % 3 != 0, .gas_used = 21_000 };
        receipt.logs_bloom[i] = 1;
    }
    const expected = try block_builder.computeReceiptsRoot(allocator, &receipts);
    const bloom = block_builder.aggregateLogsBloom(&receipts);
    var serial = ReceiptCommitment{ .receipts = &receipts };
    try serial.start(null, allocator);
    try std.testing.expectEqual(expected, (try serial.finish()).root);
    receipts[128].status = null;
    var invalid = ReceiptCommitment{ .receipts = &receipts };
    try std.testing.expectError(error.InvalidReceipt, invalid.start(null, allocator));
    receipts[128].status = .{ .success = true, .gas_used = 21_000 };

    if (comptime !ReceiptCommitment.threaded) return;
    for ([_]u32{ 1, 2 }) |workers| {
        var pool: ReceiptCommitment.Pool = undefined;
        try pool.init(allocator, workers);
        defer pool.deinit();
        for ([_]usize{ 63, 64, 129, 129 }) |n| {
            var job = ReceiptCommitment{ .receipts = receipts[0..n] };
            try job.start(&pool, allocator);
            defer job.wait();
            try std.testing.expectEqual(workers > 1 and n >= 64, job.join.active);
            const reference = try block_builder.computeReceiptsRoot(allocator, receipts[0..n]);
            const actual = try job.finish();
            try std.testing.expect(!job.join.active);
            try std.testing.expectEqual(reference, actual.root);
            if (n == receipts.len) {
                try std.testing.expectEqual(expected, actual.root);
                try std.testing.expectEqual(bloom, actual.bloom);
            }
        }
        if (workers > 1) {
            receipts[128].status = null;
            try invalid.start(&pool, allocator);
            defer invalid.wait();
            try std.testing.expectError(error.InvalidReceipt, invalid.finish());
            try std.testing.expect(!invalid.join.active);
        }
    }
}

test "StateRootPrep parallel signed imports join and revert before a valid sibling" {
    if (comptime zevm_build_options.light_only_wasm or
        !NodeRuntime.full_node_enabled or !evm_backend.guillotine_supported or
        @import("builtin").single_threaded) return error.SkipZigTest;

    const allocator = std.testing.allocator;
    const expect = std.testing.expect;
    const equal = std.testing.expectEqual;

    // Four independent nonce-zero senders satisfy both parallel gates.
    // Each transfer reads and writes the beneficiary. After the first
    // accepted outcome, pending tips force the next one into serial replay.
    const senders = genesis.DEV_ACCOUNTS[0..4];
    const to = genesis.DEV_ACCOUNTS[8].address;
    var producer = try NodeRuntime.init(allocator, .{});
    defer producer.deinit();
    const rt = &producer;
    const parent = (try producer.blockchain.getBlockByNumber(0)).?;
    producer.base_fee = try block_builder.expectedBaseFeePerGas(&parent.header);
    producer.setCoinbase(to);
    producer.setNextBlockTimestamp(parent.header.timestamp + 12);
    for (senders) |dev_acct| {
        const nonce: u64 = 0;
        const data: []const u8 = &.{0x01};
        const unsigned = primitives.Transaction.LegacyTransaction{
            .nonce = nonce,
            .gas_price = 10_000_000_000,
            .gas_limit = 500_000,
            .to = to,
            .value = 1,
            .data = data,
            .v = 0,
            .r = [_]u8{0} ** 32,
            .s = [_]u8{0} ** 32,
        };
        const signed = try tx_encoding.signLegacyTransaction(allocator, unsigned, dev_acct.private_key, rt.chain_id);
        const raw = try tx_encoding.encodeLegacyTransactionEnvelope(allocator, signed);
        defer allocator.free(raw);
        const tx_hash = tx_encoding.transactionHash(raw);
        try rt.pool.setNonce(dev_acct.address, nonce);
        try rt.pool.add(allocator, .{
            .sender = dev_acct.address,
            .nonce = signed.nonce,
            .gas_limit = signed.gas_limit,
            .max_fee_per_gas = signed.gas_price,
            .max_priority_fee_per_gas = signed.gas_price,
            .hash = tx_hash,
            .to = signed.to,
            .value = signed.value,
            .input = signed.data,
            .raw = &.{},
            .v = signed.v,
            .r = signed.r,
            .s = signed.s,
        });
    }
    try producer.mineBlocks(1, 12);
    const good = (try producer.blockchain.getBlockByNumber(1)).?;
    try equal(@as(usize, 4), good.body.transactions.len);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const datadir = try tmp.dir.realpathAlloc(allocator, ".");
    defer allocator.free(datadir);
    var dst = try NodeRuntime.init(allocator, .{
        .datadir = datadir,
        .storage_engine = .flat_lsm,
        .cache_mb = 16,
        .evm_backend = .guillotine,
    });
    defer dst.deinit();
    const host = dst.full.?;
    const prep = &host.state_root_prep;
    try expect(host.exec.executor().parallelism() > 1);
    try equal(good.header.parent_hash, host.node.head_hash);

    // Observe the real capturing hook on both sides of its production join.
    // Give the native worker a bounded opportunity to consume the first
    // sender hint. Never push hints, wake the worker, or join it here.
    const RootProbe = struct {
        preview: runtime_full.PreviewRootHookCtx,
        enabled: bool,

        fn compute(raw: *anyopaque, a: std.mem.Allocator, state: *state_manager.StateManager) anyerror![32]u8 {
            const self: *@This() = @ptrCast(@alignCast(raw));
            const scratch = &self.preview.host.state_root_prep;
            try std.testing.expectEqual(self.enabled, scratch.active_block);
            if (self.enabled) {
                try std.testing.expect(scratch.worker_spawned);
                var timer = try std.time.Timer.start();
                while (scratch.processedCount() < 2) {
                    if (timer.read() >= 5 * std.time.ns_per_s) return error.StateRootPrepTimeout;
                    std.atomic.spinLoopHint();
                }
            }

            const inner = self.preview.hook();
            const root = try inner.compute(inner.ctx, a, state);
            try std.testing.expect(!self.preview.host.prep_join.active);
            try std.testing.expect(!scratch.worker_spawned);
            try std.testing.expectEqual(self.enabled, scratch.isValidFor(self.preview.parent_hash));
            if (self.enabled) {
                // The initial coinbase hint is followed by the first sender.
                try std.testing.expect(scratch.getAccountHash(scratch.ring[1].address) != null);
            }
            return root;
        }
    };

    const Case = enum { gas, wrong_root, valid };
    // Deny only the initial prep ring allocation for the control pass.
    // Both passes retain parallel execution, root capture and the same host.
    for ([_]bool{ false, true }) |with_prep| {
        var sm = try state_manager.StateManager.init(allocator, null);
        defer sm.deinit();
        host.node.attachStateManager(&sm, good.header.parent_hash);
        defer host.node.attachStateManager(&dst.state, host.node.head_hash);

        for ([_]Case{ .gas, .wrong_root, .valid }) |which| {
            var block = good;
            switch (which) {
                // The first transaction fits exactly by its declared limit.
                // The second has less than 500,000 gas remaining.
                .gas => block.header.gas_limit = 500_000,
                .wrong_root => block.header.state_root[0] ^= 0xff,
                .valid => {},
            }
            if (which != .valid) {
                const header = try primitives.BlockHeader.rlpEncode(&block.header, allocator);
                defer allocator.free(header);
                block.hash = primitives.Hash.keccak256(header);
                try expect(!std.mem.eql(u8, &block.hash, &good.hash));
            }

            var denied = std.testing.FailingAllocator.init(allocator, .{ .fail_index = 0 });
            const original_allocator = prep.allocator;
            if (!with_prep) {
                try equal(@as(usize, 0), prep.ring.len);
                prep.allocator = denied.allocator();
            }
            defer prep.allocator = original_allocator;

            var hints = prewarmer_mod.OwnedBlockHints{};
            defer hints.deinit(allocator);
            var target = PrewarmTarget{ .rt = &dst, .hints = &hints };
            var captured = engine_pending.CapturedBlock{};
            defer captured.deinit(allocator);
            var probe = RootProbe{
                .enabled = with_prep,
                .preview = .{
                    .host = host,
                    .parent_hash = block.header.parent_hash,
                    .prune_empty = true,
                    .capture_layer = true,
                    .block_number = block.header.number,
                    .block_hash = block.hash,
                },
            };
            defer probe.preview.deinit();

            const result = materializeImportedBlock(
                allocator,
                &sm,
                &dst.blockchain,
                &dst.receipt_index,
                &dst.log_index,
                dst.chain_id,
                dst.hardfork_config,
                dst.blob_base_fee,
                block,
                .{
                    .backend = dst.evm_backend,
                    .validate_tx_chain_id = true,
                    .reject_commitment_mismatch = true,
                    .strict = which == .valid,
                    .reusable_evm = &dst.reusable_evm,
                    .prewarm_target = &target,
                    .state_root_hook = .{ .ctx = @ptrCast(&probe), .compute = RootProbe.compute },
                    .capture = .{ .staged = &captured.receipts },
                },
            );

            // Check immediately on return, before any test-owned cleanup.
            try expect(!prep.active_block);
            try expect(!prep.worker_spawned);
            try expect(!host.prep_join.active);
            try expect(prep.db == null and prep.runner == null);
            try expect(host.parallel_pool.evms.len >= 2);
            const tail = prep.tail.load(.acquire);
            if (with_prep) {
                try expect(tail > 1 and tail <= prep.ring.len);
                try expect(prep.worker_exited.load(.acquire));
                try equal(to.bytes, prep.ring[0].address);
                try equal(@as(usize, 0), prep.dropped_items);

                // On the gas failure a fast-path second transaction would
                // fail BEFORE streaming. Its sender hint proves the serial
                // fallback streamed before discovering insufficient gas.
                var hinted: usize = 0;
                for (senders) |account| {
                    var hits: usize = 0;
                    for (prep.ring[0..tail]) |item| {
                        if (std.mem.eql(u8, &item.address, &account.address.bytes)) hits += 1;
                    }
                    if (hits != 0) hinted += 1;
                    if (std.mem.eql(u8, &prep.ring[1].address, &account.address.bytes)) {
                        // First sender plus its accepted account write.
                        try expect(hits >= 2);
                    }
                }
                const expected_hints: usize = if (which == .gas) 2 else senders.len;
                try equal(expected_hints, hinted);
            } else {
                try expect(denied.has_induced_failure);
                try equal(@as(usize, 0), tail);
            }

            switch (which) {
                .gas => {
                    try std.testing.expectError(error.BlockGasLimitExceeded, result);
                    try expect(probe.preview.staged_layer == null);
                },
                .wrong_root => try std.testing.expectError(error.ChainRlpStateRootMismatch, result),
                .valid => {
                    const stats = try result;
                    try equal(senders.len, stats.transaction_count);
                    try equal(senders.len, stats.receipt_count);
                    try expect(!stats.state_root_mismatch);
                    try expect(!stats.receipt_root_mismatch);
                    try expect(!stats.logs_bloom_mismatch);
                },
            }
            if (which != .gas) {
                try expect(probe.preview.staged_layer != null);
                try equal(good.header.state_root, probe.preview.staged_layer.?.state_root);
            }

            // The same overlay must survive both rejected siblings without
            // a test-side revert or reset. Compare all funded dev accounts,
            // including the beneficiary, against the independent producer
            // on success and the untouched canonical parent on failure.
            const reference = if (which == .valid) &producer.state else &dst.state;
            for (genesis.DEV_ACCOUNTS) |account| {
                try equal(try reference.getNonce(account.address), try sm.getNonce(account.address));
                try equal(try reference.getBalance(account.address), try sm.getBalance(account.address));
            }
            try equal(good.header.parent_hash, host.node.head_hash);
            try equal(@as(u64, 0), dst.head_block_number);
        }
    }
}
