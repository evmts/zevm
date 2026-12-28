import { benchSuite } from "../suite.ts"

const suite = benchSuite({
  name: "blob-kzg",
  summary: "Blob fee math, EIP-7892 schedule lookup, hardfork resolution, and KZG v0/v1 proof verification",
  srcs: [
    "src/blob_fee.zig",
    "src/blob_kzg.zig",
    "src/bn254_fast.zig",
    "src/browser_kzg_setup.zig",
    "src/hardfork_schedule.zig",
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
