// Root of a list trie (rlp(index) -> item), written apart from the port's trie
// so that scenarios can build blocks with a matching header hash.
import { keccak_256 } from "@noble/hashes/sha3.js"
import { rlp, num } from "./tx.js"
const compact = (n, leaf) => { const odd = n.length % 2, f = (leaf ? 2 : 0) + odd, all = odd ? [f, ...n] : [f, 0, ...n]; return Uint8Array.from({ length: all.length / 2 }, (_, i) => all[2 * i] * 16 + all[2 * i + 1]) }
const ref = (node) => { const e = rlp(node); return e.length < 32 ? node : keccak_256(e) }
function node(items) {
  if (items.length === 1) return [compact(items[0][0], true), items[0][1]]
  let p = 0
  while (items.every(([k]) => k.length > p && k[p] === items[0][0][p])) p++
  if (p > 0) return [compact(items[0][0].slice(0, p), false), ref(node(items.map(([k, v]) => [k.slice(p), v])))]
  const out = Array.from({ length: 17 }, () => new Uint8Array(0))
  for (let i = 0; i < 16; i++) { const under = items.filter(([k]) => k[0] === i).map(([k, v]) => [k.slice(1), v]); if (under.length) out[i] = ref(node(under)) }
  const here = items.find(([k]) => k.length === 0); if (here) out[16] = here[1]
  return out
}
export function listRoot(values) {
  if (values.length === 0) return keccak_256(Uint8Array.of(0x80))
  return keccak_256(rlp(node(values.map((v, i) => [[...rlp(num(i))].flatMap((b) => [b >> 4, b & 15]), v]))))
}
