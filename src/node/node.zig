//! Guillotine-style comptime-parameterized ZEVM node constructor.
//!
//! `ConfiguredNode(comptime build_config: NodeBuildConfig, comptime Extensions: anytype)`
//! validates pluggable types at compile time (`database.checkStateStore`),
//! strips disabled capabilities with zero `builtin.os.tag` runtime branches,
//! and composes cleanly with `exex.NodeWith` and `platform.PlatformServices`.
const std = @import("std");
const zevm_build_options = @import("zevm_build_options");
const database = @import("../database/root.zig");
const evm_backend = @import("../evm_backend.zig");
const exex = @import("../exex.zig");
const hardfork_schedule = @import("../hardfork_schedule.zig");
const platform = @import("../platform/root.zig");
const node_config = @import("config.zig");
const runtime_mod = @import("runtime.zig");
const chains = if (zevm_build_options.light_only_wasm) struct {
    pub const ChainId = enum { ethereum };
} else @import("../chains.zig");

pub const NodeBuildConfig = node_config.NodeBuildConfig;

pub fn ConfiguredNode(comptime build_config: NodeBuildConfig, comptime Extensions: anytype) type {
    comptime database.checkStateStore(build_config.StateStoreType);
    comptime {
        if (!build_config.enable_trusted and !build_config.enable_light) {
            @compileError("NodeBuildConfig must enable at least one of enable_trusted or enable_light");
        }
    }

    const Inner = exex.NodeWith(runtime_mod.NodeRuntime, Extensions);
    const has_chain_evm = !zevm_build_options.light_only_wasm and build_config.chain != .ethereum;
    const ChainEvmType = if (has_chain_evm) chains.ChainReusableEvm(build_config.chain) else void;

    return struct {
        const Self = @This();

        pub const config = build_config;
        pub const chain = build_config.chain;
        pub const Telemetry = build_config.TelemetryType();
        pub const StateStore = build_config.StateStoreType;
        pub const Evm = build_config.EvmType;
        pub const supports_trusted = build_config.enable_trusted;
        pub const supports_light = build_config.enable_light;
        pub const supports_engine_api = build_config.enable_engine_api;
        pub const supports_forking = build_config.enable_forking;
        pub const supports_kzg = build_config.enable_kzg;
        pub const supports_telemetry = build_config.enable_telemetry;
        pub const supports_console_log = build_config.enable_console_log;

        chain_evm: ChainEvmType = if (has_chain_evm) undefined else {},
        inner: Inner,

        /// Initializes the node in-place using the supplied runtime configuration
        /// and injected `PlatformServices`. Disabled comptime capabilities fail
        /// fast with `error.ModeUnsupported` without touching OS primitives.
        pub fn init(
            self: *Self,
            allocator: std.mem.Allocator,
            rt_config: ?runtime_mod.NodeConfig,
        ) !void {
            var effective = rt_config orelse runtime_mod.NodeConfig{};

            if (comptime !build_config.enable_trusted) {
                if (effective.mode == .trusted) return error.ModeUnsupported;
            }
            if (comptime !build_config.enable_light) {
                if (effective.mode == .light) return error.ModeUnsupported;
            }
            if (comptime !build_config.enable_forking) {
                if (effective.fork_url != null) return error.ModeUnsupported;
            }
            if (comptime !build_config.enable_kzg) {
                var services = effective.platform orelse platform.PlatformServices.freestanding();
                if (services.kzg_verifier == null) {
                    services.kzg_verifier = platform.UnsupportedKzgVerifier.verifier();
                }
                effective.platform = services;
            }
            if (comptime has_chain_evm) {
                const meta = comptime chains.metadata(build_config.chain);
                self.chain_evm = ChainEvmType.init(allocator);
                if (effective.chain_id == runtime_mod.DEFAULT_CHAIN_ID) {
                    effective.chain_id = meta.chain_id;
                }
                if (effective.block_gas_limit == runtime_mod.DEFAULT_BLOCK_GAS_LIMIT) {
                    effective.block_gas_limit = meta.block_gas_limit;
                }
                if (effective.hardfork_config == null) {
                    effective.hardfork_config = hardfork_schedule.chainConfigForHardfork(meta.hardfork);
                }
                if (effective.evm_backend == .guillotine_mini or effective.evm_backend == .guillotine) {
                    effective.evm_backend = self.chain_evm.backend();
                }
            }
            errdefer if (comptime has_chain_evm) self.chain_evm.deinit();

            try self.inner.init(allocator, effective);
        }

        pub fn deinit(self: *Self) void {
            self.inner.deinit();
            if (comptime has_chain_evm) {
                self.chain_evm.deinit();
            }
        }

        pub fn startExtensions(self: *Self) !void {
            try self.inner.startExtensions();
        }

        pub fn runtime(self: *Self) *runtime_mod.NodeRuntime {
            return &self.inner.runtime;
        }

        pub fn constRuntime(self: *const Self) *const runtime_mod.NodeRuntime {
            return &self.inner.runtime;
        }

        pub fn stateStore(self: *Self) database.VoltaireStateStore {
            return database.VoltaireStateStore.init(&self.inner.runtime.state);
        }

        pub fn emit(self: *Self, event: exex.Event) void {
            self.inner.emit(event);
        }
    };
}

pub const DefaultNode = ConfiguredNode(NodeBuildConfig.full, .{});
pub const BrowserNode = ConfiguredNode(NodeBuildConfig.browser, .{});
pub const LightOnlyNode = ConfiguredNode(NodeBuildConfig.light_only, .{});
pub const BrowserLightNode = LightOnlyNode;

/// Comptime-specialized full node for any of Guillotine's 20 chains / 35 networks
/// (e.g. `ChainNode(.base)`, `ChainNode(.polygon)`, `ChainNode(.monad)`, `ChainNode(.hyperevm)`).
pub fn ChainNode(comptime target_chain: chains.ChainId) type {
    return ConfiguredNode(NodeBuildConfig.forChain(target_chain), .{});
}

test "ConfiguredNode enforces comptime build profiles and injects PlatformServices" {
    var clock = platform.ManualClock{ .unix_seconds = 1_750_000_000 };
    var services = platform.PlatformServices.freestanding();
    services.clock = clock.clock();

    // BrowserNode rejects light mode at startup via comptime profile.
    var browser_node: BrowserNode = undefined;
    try std.testing.expectError(
        error.ModeUnsupported,
        browser_node.init(std.testing.allocator, .{
            .mode = .light,
            .platform = services,
        }),
    );

    // BrowserNode initializes trusted local chain with injected ManualClock.
    try browser_node.init(std.testing.allocator, .{
        .chain_id = 31337,
        .platform = services,
    });
    defer browser_node.deinit();

    try std.testing.expect(!BrowserNode.supports_light);
    try std.testing.expect(!BrowserNode.supports_kzg);
    try std.testing.expect(!BrowserNode.supports_telemetry);
    try std.testing.expectEqual(@as(u64, 1_750_000_000), browser_node.runtime().platform.clock.nowUnixSeconds());

    var store = browser_node.stateStore();
    const dev0 = runtime_mod.DEFAULT_DEV_ACCOUNTS[0];
    try std.testing.expectEqual(runtime_mod.DEFAULT_BALANCE, try store.getBalance(dev0));
}

test "ConfiguredNode LightOnlyNode rejects trusted mode and accepts mock HTTP transport" {
    var mock_http = platform.MockHttpTransport{ .entries = &.{} };
    var mem_cp = platform.MemoryCheckpointStore.init(std.testing.allocator);
    defer mem_cp.deinit();
    var clock = platform.ManualClock{ .unix_seconds = 1_750_000_000 };

    var services = platform.PlatformServices.freestanding();
    services.clock = clock.clock();
    services.http = mock_http.transport();
    services.checkpoint_store = mem_cp.store();

    var node: LightOnlyNode = undefined;
    try std.testing.expectError(
        error.ModeUnsupported,
        node.init(std.testing.allocator, .{
            .mode = .trusted,
            .platform = services,
        }),
    );

    try node.init(std.testing.allocator, .{
        .mode = .light,
        .platform = services,
        .light = .{
            .network = .mainnet,
            .consensus_rpc_url = "https://beacon.mock.local",
            .checkpoint_dir = "mainnet",
        },
    });
    defer node.deinit();

    try std.testing.expect(!LightOnlyNode.supports_trusted);
    try std.testing.expect(LightOnlyNode.supports_light);
    try std.testing.expect(node.runtime().light != null);
}

test "ChainNode comptime specialization configures Monad and Polygon with zero-cost backends" {
    if (comptime zevm_build_options.light_only_wasm) return;

    var clock = platform.ManualClock{ .unix_seconds = 1_760_000_000 };
    var services = platform.PlatformServices.freestanding();
    services.clock = clock.clock();

    var monad_node: ChainNode(.monad) = undefined;
    try monad_node.init(std.testing.allocator, .{ .platform = services });
    defer monad_node.deinit();
    try std.testing.expectEqual(@as(u64, 143), monad_node.runtime().chain_id);
    try std.testing.expectEqual(@as(u64, 200_000_000), monad_node.runtime().dev_runtime.config.block_gas_limit);

    var poly_node: ChainNode(.polygon) = undefined;
    try poly_node.init(std.testing.allocator, .{ .platform = services });
    defer poly_node.deinit();
    try std.testing.expectEqual(@as(u64, 137), poly_node.runtime().chain_id);
    try std.testing.expectEqual(@as(u64, 60_000_000), poly_node.runtime().dev_runtime.config.block_gas_limit);

    // Live execution through ChainNode(.op_mainnet) verifies OP Stack P256VERIFY precompile end-to-end.
    var op_node: ChainNode(.op_mainnet) = undefined;
    try op_node.init(std.testing.allocator, .{ .platform = services });
    defer op_node.deinit();
    try std.testing.expectEqual(@as(u64, 10), op_node.runtime().chain_id);
    if (comptime evm_backend.guillotine_supported) {
        const host_adapter = @import("../host_adapter.zig");
        const gm = @import("guillotine_mini");
        const primitives = @import("primitives");
        var adapter = host_adapter.HostAdapter{ .state = &op_node.runtime().state };
        var p256_vec: [160]u8 = undefined;
        _ = try std.fmt.hexToBytes(&p256_vec, "4cee90eb86eaa050036147a12d49004b6b9c72bd725d39d4785011fe190f0b4d" ++
            "a73bd4903f0ce3b639bbbf6e8e80d16931ff4bcf5993d58468e8fb19086e8cac" ++
            "36dbcd03009df8c59286b162af3bd7fcc0450c9aa81be5d10d312af6c66b1d60" ++
            "4aebd3099c618202fcfe16ae7770b0c49ab5eadf74b754204a3bb6060e44eff3" ++
            "7618b065f9832de4ca6ca971a7a1adc826d0f7c00181a5fb2ddf79ae00b4e10e");
        var res = try op_node.runtime().evm_backend.execute(std.testing.allocator, .{
            .host = adapter.hostInterface(),
            .hardfork = .PRAGUE,
            .block_context = gm.BlockContext{
                .chain_id = 10,
                .block_number = 1,
                .block_timestamp = 1_760_000_000,
                .block_difficulty = 0,
                .block_prevrandao = 0,
                .block_coinbase = primitives.Address.fromU256(0x300),
                .block_gas_limit = 40_000_000,
                .block_base_fee = 1,
                .blob_base_fee = 1,
                .block_hashes = &.{},
            },
            .caller = primitives.Address.fromU256(0x1000),
            .to = primitives.Address.fromU256(0x100),
            .value = 0,
            .input = &p256_vec,
            .gas = 3_450,
            .gas_price = 1,
        });
        defer res.deinit(std.testing.allocator);
        try std.testing.expect(res.success);
        try std.testing.expectEqual(@as(u64, 0), res.gas_left);
        try std.testing.expectEqual(@as(usize, 32), res.output.len);
        try std.testing.expectEqual(@as(u8, 1), res.output[31]);
    }
}
