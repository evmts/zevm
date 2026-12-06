import { benchSuite } from "../suite.ts"
        S.file("//src/modexp256.zig"),

const suite = benchSuite({
  name: "txpool",
  summary: "TransactionPool insertion, gas replacement, pendingNonce, pendingCount, getReady, and removeMined",
  srcs: [
    "src/native_precompiles.zig",
    "src/secp256k1_c.zig",
    "src/transaction_encoding.zig",
    "src/txpool.zig",
  ],
})

export const Package = suite.Package
