import { benchSuite } from "../suite.ts"

const suite = benchSuite({
  name: "evm-exec",
  summary: "EVM interpreter throughput (Mgas/s), precompiles, crypto primitives, and state-scale benchmarks",
  srcs: [
    "src/account_trie_cache.zig",
    "src/blob_fee.zig",
    "src/block_builder.zig",
    "src/bn254_fast.zig",
    "src/console_log.zig",
    "src/database/database.zig",
    "src/database/state_store.zig",
    "src/evm_backend.zig",
    "src/gpu_abi.zig",
    "src/gpu_shadow.zig",
    "src/guillotine_backend.zig",
    "src/hardfork_schedule.zig",
    "src/host_adapter.zig",
    "src/incremental_trie.zig",
    "src/lean_sphincs.zig",
    "src/log.zig",
    "src/modexp256.zig",
    "src/native_precompiles.zig",
    "src/platform/clock.zig",
    "src/platform/executor.zig",
    "src/post_quantum.zig",
    "src/precompile_compat.zig",
    "src/rpc/dev_runtime.zig",
    "src/secp256k1_c.zig",
    "src/state_diff.zig",
    "src/system_contracts.zig",
    "src/telemetry.zig",
    "src/transaction_encoding.zig",
    "src/tx_processor.zig",
  ],
})

export const Package = suite.Package
