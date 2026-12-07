//! Comptime configuration for `ConfiguredNode(comptime config: NodeBuildConfig)`.
//!
//! Mirrors Guillotine Mini's `EvmConfig`: feature flags and pluggable concrete
//! types (`EvmType`, `StateStoreType`) are resolved at compile time so disabled
//! subsystems (light client, Engine API, KZG, telemetry) compile away cleanly
//! with zero runtime target checks.
const database = @import("../database/root.zig");
const evm_backend = @import("../evm_backend.zig");
const telemetry = @import("../telemetry.zig");
const zevm_build_options = @import("zevm_build_options");
const chains = if (zevm_build_options.light_only_wasm) struct {
    pub const ChainId = enum { ethereum };
} else @import("../chains.zig");

pub const NodeBuildConfig = struct {
    /// Target EVM chain compiled into this node at comptime. Defaults to `.ethereum`;
    /// selecting any other chain (e.g. `.base`, `.op_mainnet`, `.arbitrum_one`,
    /// `.polygon`, `.monad`, `.bsc`, `.hyperevm`, `.tempo`, ...) specializes the
    /// Guillotine EVM at comptime with zero runtime chain checks.
    chain: chains.ChainId = .ethereum,
    /// Include trusted writable local dev-node mode.
    enable_trusted: bool = true,
    /// Include proof-backed consensus light-client mode.
    enable_light: bool = true,
    /// Include Engine API payload building / forkchoice support.
    enable_engine_api: bool = true,
    /// Include upstream RPC forking & rebase tracking.
    enable_forking: bool = true,
    /// Include EIP-4844/7594 KZG blob sidecar verification.
    enable_kzg: bool = true,
    /// Include execution & RPC stage telemetry (when false, compiles to `NoopTelemetry`).
    enable_telemetry: bool = true,
    /// Include Hardhat `console.log` capture.
    enable_console_log: bool = true,
    /// Pluggable lightweight/WASM EVM type (`guillotine-mini`); native 64-bit
    /// full nodes default at runtime to `evmts/guillotine` via `evm_backend.default_backend`.
    EvmType: type = evm_backend.GuillotineMiniEvm,
    /// Pluggable world-state store verified at comptime via `database.checkStateStore`.
    StateStoreType: type = database.VoltaireStateStore,

    /// Full native node profile (all modes and capabilities enabled).
    pub const full: NodeBuildConfig = .{};

    /// Zero-cost comptime-specialized full-node profile for any of Guillotine's
    /// 20 chains / 35 networks.
    pub fn forChain(comptime target_chain: chains.ChainId) NodeBuildConfig {
        return .{ .chain = target_chain };
    }

    /// Trusted local-chain profile for browser and Cloudflare Worker hosts.
    pub const browser: NodeBuildConfig = .{
        .enable_trusted = true,
        .enable_light = false,
        .enable_engine_api = false,
        .enable_forking = true,
        .enable_kzg = false,
        .enable_telemetry = false,
        .enable_console_log = true,
    };

    /// Light-client profile shared by native and browser hosts.
    pub const light_only: NodeBuildConfig = .{
        .enable_trusted = false,
        .enable_light = true,
        .enable_engine_api = false,
        .enable_forking = false,
        .enable_kzg = false,
        .enable_telemetry = false,
        .enable_console_log = false,
    };

    /// Resolves the comptime telemetry implementation for this profile.
    pub fn TelemetryType(comptime self: NodeBuildConfig) type {
        return if (self.enable_telemetry) telemetry else telemetry.NoopTelemetry;
    }
};

test "NodeBuildConfig profiles enforce mode boundaries and comptime telemetry selection" {
    const std = @import("std");
    try std.testing.expect(NodeBuildConfig.full.enable_trusted);
    try std.testing.expect(NodeBuildConfig.full.enable_light);
    try std.testing.expect(NodeBuildConfig.full.enable_engine_api);
    try std.testing.expect(NodeBuildConfig.full.TelemetryType() == telemetry);

    try std.testing.expect(NodeBuildConfig.browser.enable_trusted);
    try std.testing.expect(!NodeBuildConfig.browser.enable_light);
    try std.testing.expect(!NodeBuildConfig.browser.enable_engine_api);
    try std.testing.expect(NodeBuildConfig.browser.TelemetryType() == telemetry.NoopTelemetry);

    try std.testing.expect(!NodeBuildConfig.light_only.enable_trusted);
    try std.testing.expect(NodeBuildConfig.light_only.enable_light);
    try std.testing.expect(!NodeBuildConfig.light_only.enable_kzg);
    try std.testing.expect(NodeBuildConfig.light_only.TelemetryType() == telemetry.NoopTelemetry);
}
