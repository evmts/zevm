import { benchSuite } from "../suite.ts"
        S.file("//src/modexp256.zig"),

const suite = benchSuite({
  name: "tx-encoding",
  summary: "Legacy and EIP-1559 RLP encoding/decoding, tx hashing, signing, and secp256k1 sender recovery",
  srcs: [
    "src/native_precompiles.zig",
    "src/secp256k1_c.zig",
    "src/transaction_encoding.zig",
  ],
})

export const Package = suite.Package
