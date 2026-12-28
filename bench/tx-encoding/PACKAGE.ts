import { benchSuite } from "../suite.ts"

const suite = benchSuite({
  name: "tx-encoding",
  summary: "Legacy and EIP-1559 RLP encoding/decoding, tx hashing, signing, and secp256k1 sender recovery",
  srcs: [
    "src/bn254_fast.zig",
    "src/browser_kzg_setup.zig",
    "src/kzg_verification.zig",
    "src/modexp256.zig",
    "src/native_precompiles.zig",
    "src/platform/native/io.zig",
    "src/platform/native/stack_fallback.zig",
    "src/secp256k1_c.zig",
    "src/transaction_encoding.zig",
  ],
})

export const Package = suite.Package
