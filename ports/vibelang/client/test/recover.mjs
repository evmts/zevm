// Public key recovery: libsecp256k1 against @noble/curves on random and edge signatures.
import { createRequire } from "node:module"
import { secp256k1 } from "@noble/curves/secp256k1.js"
const require = createRequire(import.meta.url), lib = require("secp256k1/bindings.js")
const N = secp256k1.Point.Fn.ORDER, P = secp256k1.Point.Fp.ORDER, b32 = (n) => Uint8Array.from(Buffer.from(n.toString(16).padStart(64, "0"), "hex"))
const native = (d, r, s, v) => { try { return Buffer.from(lib.ecdsaRecover(Uint8Array.from([...b32(r), ...b32(s)]), v, d, false)).toString("hex") } catch { return null } }
const noble = (d, r, s, v) => { try { return Buffer.from(new secp256k1.Signature(r, s, v).recoverPublicKey(d).toBytes(false)).toString("hex") } catch { return null } }
let n = 0, bad = 0, none = 0
const check = (d, r, s) => { for (const v of [0, 1]) { const a = native(d, r, s, v), b = noble(d, r, s, v); n++; if (a === null) none++; if (a !== b) { bad++; console.log("DIFF", Buffer.from(d).toString("hex"), r, s, v, a, b) } } }
const random = () => crypto.getRandomValues(new Uint8Array(32)), scalar = () => BigInt("0x" + Buffer.from(random()).toString("hex")) % (N - 1n) + 1n
for (let i = 0; i < 400; i++) { const d = random(); const g = secp256k1.sign(d, b32(scalar()), { prehash: false, lowS: false, format: "recovered" }), s = secp256k1.Signature.fromBytes(g, "recovered"); check(d, s.r, s.s); check(d, s.r, N - s.s); check(random(), scalar(), scalar()) }
const edge = [1n, 2n, 3n, N >> 1n, (N >> 1n) + 1n, N - 2n, N - 1n, P - N, P - N - 1n]
for (const d of [new Uint8Array(32), new Uint8Array(32).fill(255), b32(N), b32(N - 1n), b32(1n)]) for (const r of edge) for (const s of edge) check(d, r, s)
console.log(`${n} recoveries compared, ${bad} different, ${none} without a key`)
process.exit(bad === 0 ? 0 : 1)
