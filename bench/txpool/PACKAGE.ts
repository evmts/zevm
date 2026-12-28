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
    "src/secp256k1_c.zig",
    "src/transaction_encoding.zig",
    "src/txpool.zig",
  ],
})

export const Package = suite.Package
