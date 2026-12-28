import { benchSuite } from "../suite.ts"

const suite = benchSuite({
  name: "txpool",
  summary: "TransactionPool insertion, gas replacement, pendingNonce, pendingCount, getReady, and removeMined",
  srcs: [
    "src/bn254_fast.zig",
    "src/browser_kzg_setup.zig",
    "src/kzg_verification.zig",
    "src/modexp256.zig",
    "src/native_precompiles.zig",
    "src/fuzz/byte_input.zig",
    "src/platform/native/io.zig",
    "src/platform/native/stack_fallback.zig",
    "src/secp256k1_c.zig",
    "src/transaction_encoding.zig",
    "src/txpool.zig",
  ],
})

export const Package = suite.Package
