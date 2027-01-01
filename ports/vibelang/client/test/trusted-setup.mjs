// The preparsed trusted setup the client uses skips point checks when it loads.
// Here every point of it is compared with the compressed setup, which is checked.
import { trustedSetup as small } from "@paulmillr/trusted-setups/small-peerdas.js"
import { trustedSetup as fast } from "@paulmillr/trusted-setups/fast-peerdas.js"
import { KZG } from "micro-eth-signer/kzg.js"
const a = new KZG(small), b = new KZG(fast)
let bad = 0, n = 0
for (const k of ["G1LB", "G1M", "G2M"]) { if (a[k].length !== b[k].length) bad++; a[k].forEach((p, i) => { n++; if (!p.equals(b[k][i])) bad++ }) }
console.log(`${n} points compared, ${bad} different`)
process.exit(bad === 0 && n === 4096 * 2 + 65 ? 0 : 1)
