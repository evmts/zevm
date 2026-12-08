const std = @import("std");
const builtin = @import("builtin");
const log_mod = @import("log.zig");
const zevm_build_options = @import("zevm_build_options");

pub const is_test = builtin.is_test;

pub const std_options: std.Options = .{
    .log_level = if (builtin.mode == .Debug) .debug else .info,
    .logFn = log_mod.logFn,
};

pub const database = @import("database/root.zig");
pub const flat = if (zevm_build_options.light_only_wasm) struct {} else @import("flat/root.zig");
pub const pathtrie = if (zevm_build_options.light_only_wasm) struct {} else @import("pathtrie/root.zig");
pub const chainstore = if (zevm_build_options.light_only_wasm) struct {} else @import("chainstore/root.zig");
pub const prewarm = if (zevm_build_options.light_only_wasm) struct {} else @import("prewarm/root.zig");
pub const speculation = if (zevm_build_options.light_only_wasm) struct {} else @import("speculation/root.zig");
pub const era = if (zevm_build_options.light_only_wasm) struct {} else @import("era/root.zig");
pub const snapsync = if (zevm_build_options.light_only_wasm) struct {} else @import("snapsync/root.zig");
pub const lsm = if (zevm_build_options.light_only_wasm or builtin.target.cpu.arch == .wasm32)
    struct {}
else
    @import("lsm/root.zig");
pub const fullnode = if (zevm_build_options.light_only_wasm) struct {} else @import("fullnode/root.zig");
pub const p2p = @import("p2p/root.zig");
pub const platform = @import("platform/root.zig");
pub const blockchain = @import("blockchain");
pub const host_adapter = @import("host_adapter.zig");
pub const console_log = @import("console_log.zig");
pub const tx_processor = @import("tx_processor.zig");
pub const evm_backend = @import("evm_backend.zig");
pub const guillotine_backend = evm_backend.guillotine_backend;
pub const chains = if (zevm_build_options.light_only_wasm) struct {} else @import("chains.zig");
pub const transaction_encoding = @import("transaction_encoding.zig");
pub const secp256k1_c = @import("precompiles").secp256k1_c;
pub const block_builder = @import("block_builder.zig");
pub const blob_fee = @import("blob_fee.zig");
pub const blob_kzg = @import("blob_kzg.zig");
pub const hardfork_schedule = @import("hardfork_schedule.zig");
pub const consensus_verifier = @import("consensus_verifier.zig");
pub const beacon_api = @import("beacon_api.zig");
pub const consensus_sync = @import("consensus_sync.zig");
pub const light_proof = @import("light_proof.zig");
pub const checkpoint = @import("checkpoint.zig");
pub const chain_import = @import("chain_import.zig");
pub const mpt_proof = @import("mpt_proof.zig");
pub const incremental_trie = @import("incremental_trie.zig");
pub const ordered_trie = @import("ordered_trie.zig");
pub const receipt_root_stream = @import("receipt_root_stream.zig");
pub const account_trie_cache = @import("account_trie_cache.zig");
pub const state_diff = @import("state_diff.zig");
pub const mining = @import("mining.zig");
pub const mining_coordinator = @import("mining_coordinator.zig");
pub const txpool = @import("txpool.zig");
pub const receipt_index = @import("receipt_index.zig");
pub const log_index = @import("log_index.zig");
pub const cli = @import("cli.zig");
pub const config = @import("config.zig");
pub const genesis = @import("genesis.zig");
pub const genesis_alloc = @import("genesis_alloc.zig");
pub const network_presets = @import("network_presets.zig");
pub const network_presets_genesis = @import("network_presets_genesis.zig");
pub const system_contracts = @import("system_contracts.zig");
pub const node_runtime = @import("node/runtime.zig");
pub const node_config = @import("node/config.zig");
pub const node = @import("node/node.zig");
pub const NodeBuildConfig = node_config.NodeBuildConfig;
pub const ConfiguredNode = node.ConfiguredNode;
pub const ChainNode = node.ChainNode;
pub const DefaultNode = node.DefaultNode;
pub const BrowserNode = node.BrowserNode;
pub const BrowserLightNode = node.BrowserLightNode;
pub const LightOnlyNode = node.LightOnlyNode;
pub const rpc = @import("rpc/root.zig");
pub const release_metadata = @import("release_metadata.zig");
pub const difficulty = @import("difficulty.zig");
pub const eof = @import("eof.zig");
pub const exex = @import("exex.zig");
pub const rebase_fork = @import("rebase_fork.zig");
pub const telemetry = @import("telemetry.zig");
pub const otel = if (zevm_build_options.light_only_wasm or builtin.target.cpu.arch == .wasm32)
    struct {}
else
    @import("otel.zig");
pub const metrics = if (zevm_build_options.light_only_wasm or builtin.target.cpu.arch == .wasm32)
    struct {}
else
    @import("metrics.zig");
pub const mcp = if (zevm_build_options.light_only_wasm or builtin.target.cpu.arch == .wasm32)
    struct {}
else
    @import("mcp.zig");
pub const post_quantum = @import("post_quantum.zig");
pub const log = log_mod;
pub const heap_accounting = @import("heap_accounting.zig");

pub fn Node(comptime Extensions: anytype) type {
    return exex.NodeWith(node_runtime.NodeRuntime, Extensions);
}

test {
    _ = @import("log.zig");
    _ = @import("database/root.zig");
    if (!zevm_build_options.light_only_wasm) {
        _ = @import("flat/root.zig");
        _ = @import("pathtrie/root.zig");
        _ = @import("chainstore/root.zig");
        _ = @import("prewarm/root.zig");
        _ = @import("speculation/root.zig");
        _ = @import("era/root.zig");
        _ = @import("snapsync/root.zig");
        if (builtin.target.cpu.arch != .wasm32) _ = @import("lsm/root.zig");
        _ = @import("fullnode/root.zig");
    }
    _ = @import("p2p/root.zig");
    _ = @import("platform/root.zig");
    _ = @import("host_adapter_test.zig");
    _ = @import("evm_backend.zig");
    if (evm_backend.guillotine_supported) {
        _ = @import("guillotine_backend.zig");
        _ = @import("guillotine_backend_test.zig");
    }
    if (!zevm_build_options.light_only_wasm) {
        _ = @import("chains.zig");
    }
    _ = @import("transaction_encoding.zig");
    _ = @import("precompile_compat.zig");
    _ = @import("post_quantum.zig");
    _ = @import("node/sender_recovery.zig");
    _ = @import("hardfork_schedule.zig");
    _ = @import("blob_fee.zig");
    _ = @import("blob_kzg.zig");
    _ = @import("tx_processor_test.zig");
    _ = @import("block_builder_test.zig");
    _ = @import("consensus_verifier_test.zig");
    _ = @import("beacon_api_test.zig");
    _ = @import("consensus_sync_test.zig");
    _ = @import("browser_light.zig");
    _ = @import("light_proof.zig");
    _ = @import("light_exec/cache.zig");
    _ = @import("light_default_checkpoints_test.zig");
    _ = @import("checkpoint_test.zig");
    _ = @import("chain_import_test.zig");
    _ = @import("console_log.zig");
    _ = @import("console_log_fuzz_test.zig");
    _ = @import("mpt_proof.zig");
    _ = @import("incremental_trie.zig");
    _ = @import("ordered_trie_test.zig");
    _ = @import("receipt_root_stream_test.zig");
    _ = @import("account_trie_cache.zig");
    _ = @import("state_diff.zig");
    _ = @import("node/engine_pending.zig");
    _ = @import("mining_test.zig");
    _ = @import("cli_test.zig");
    _ = @import("config_test.zig");
    _ = @import("config_network_test.zig");
    _ = @import("genesis_alloc_test.zig");
    _ = @import("genesis_test.zig");
    _ = @import("network_presets.zig");
    _ = @import("network_presets_genesis.zig");
    _ = @import("system_contracts_test.zig");
    _ = @import("log_index_test.zig");
    _ = @import("main_test.zig");
    _ = @import("node_test.zig");
    _ = @import("node/runtime_test.zig");
    _ = @import("node/runtime_disk_test.zig");
    _ = @import("node/imported_tx_options.zig");
    _ = @import("node/receipt_root_import_test.zig");
    if (!zevm_build_options.light_only_wasm and builtin.target.cpu.arch != .wasm32) {
        _ = @import("node/runtime_full_test.zig");
        _ = @import("node/runtime_lookahead_test.zig");
        _ = @import("node/import_speculation_test.zig");
        _ = @import("node/import_speculation.zig");
        _ = @import("node/runtime_forkchoice_safety_test.zig");
        _ = @import("node/runtime_preview_root_test.zig");
        _ = @import("node/runtime_full_rewind_test.zig");
        _ = @import("node/runtime_full_soak_test.zig");
        _ = @import("node/runtime_worker_budget_test.zig");
        _ = @import("node/payload_stages.zig");
        _ = @import("node/runtime_full_persist_test.zig");
        _ = @import("node/persist_worker.zig");
    }
    _ = @import("node/fork_header.zig");
    _ = @import("node/fork_disk_cache_test.zig");
    _ = @import("node/fork_root_test.zig");
    _ = @import("node/history_index.zig");
    _ = @import("node/config.zig");
    _ = @import("node/node.zig");
    _ = @import("receipt_index_test.zig");
    _ = @import("safety_rpc_fuzz_test.zig");
    _ = @import("txpool.zig");
    _ = @import("rpc/root.zig");
    _ = @import("release_metadata.zig");
    _ = @import("difficulty.zig");
    _ = @import("eof.zig");
    _ = @import("exex.zig");
    _ = @import("rebase_fork.zig");
    _ = @import("telemetry.zig");
    if (!zevm_build_options.light_only_wasm and builtin.target.cpu.arch != .wasm32) {
        _ = @import("otel.zig");
        _ = @import("metrics.zig");
        _ = @import("metrics_render.zig");
        _ = @import("metrics_memory.zig");
        _ = @import("metrics_persist.zig");
        _ = @import("heap_accounting.zig");
        _ = @import("mcp.zig");
        _ = @import("mcp_catalog.zig");
    }
    _ = @import("exex_rebase_integration_test.zig");
    _ = @import("execution_fixture_rpc.zig");
    _ = @import("fuzz/root.zig");
}
