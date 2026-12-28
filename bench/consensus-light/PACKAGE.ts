import { benchSuite } from "../suite.ts"

const suite = benchSuite({
  name: "consensus-light",
  summary: "Beacon API JSON parsing, consensus header hashing/signing roots, participating keys, and checkpoint I/O",
  srcs: [
    "src/beacon_api.zig",
    "src/blob_kzg.zig",
    "src/bn254_fast.zig",
    "src/browser_kzg_setup.zig",
    "src/checkpoint.zig",
    "src/consensus_verifier.zig",
    "src/kzg_verification.zig",
    "src/log.zig",
    "src/modexp256.zig",
    "src/native_precompiles.zig",
    "src/platform/crypto.zig",
    "src/platform/http.zig",
    "src/platform/native/crypto.zig",
    "src/platform/native/http.zig",
    "src/platform/native/http_plain.zig",
    "src/platform/native/io.zig",
    "src/platform/native/net.zig",
    "src/platform/native/stack_fallback.zig",
    "src/secp256k1_c.zig",
    "src/transaction_encoding.zig",
  ],
})

export const Package = suite.Package
