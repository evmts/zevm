import { benchSuite } from "../suite.ts"

const suite = benchSuite({
  name: "tx-processor",
  summary: "EVM transaction execution (ETH transfer, storage+log contract, keccak loop, CREATE, SHA256 precompile)",
  srcs: [
    "src/blob_fee.zig",
    "src/bn254_fast.zig",
    "src/browser_kzg_setup.zig",
    "src/console_log.zig",
    "src/database/state_store.zig",
    "src/evm_backend.zig",
    "src/evm_overrides.zig",
    "src/guillotine_backend.zig",
    "src/hardfork_schedule.zig",
    "src/host_adapter.zig",
    "src/kzg_verification.zig",
    "src/lean_sphincs.zig",
    "src/log.zig",
    "src/modexp256.zig",
    "src/native_precompiles.zig",
    "src/platform/clock.zig",
    "src/platform/native/io.zig",
    "src/platform/native/stack_fallback.zig",
    "src/post_quantum.zig",
    "src/precompile_compat.zig",
    "src/secp256k1_c.zig",
    "src/telemetry.zig",
    "src/transaction_encoding.zig",
    "src/transaction_gas.zig",
    "src/tx_processor.zig",
  ],
})

export const Package = suite.Package
