// Signs test transactions with micro-eth-signer, independent of the port's encoder.
import { createRequire } from "node:module"
import { keccak_256 } from "@noble/hashes/sha3.js"
import { secp256k1 } from "@noble/curves/secp256k1.js"
void createRequire
export const KEYS = ["ac0974bec39a17e36ba4a6b4d238ff944bacb478cbed5efcae784d7bf4f2ff80", "59c6995e998f97a5a0044966f0945389dc9e86dae88c7a8412f4603b6b78690d", "5de4111afa1a4b94908f83103eb1f1706367c2e68ca870fc3fb9a804cdab365a"]
const bytes = (h) => Uint8Array.from(Buffer.from(h.replace("0x", ""), "hex"))
const num = (n) => { n = BigInt(n); if (n === 0n) return new Uint8Array(0); let s = n.toString(16); if (s.length % 2) s = "0" + s; return bytes(s) }
const cat = (l) => Uint8Array.from(l.flatMap((x) => [...x]))
const head = (len, base) => len < 56 ? [base + len] : (() => { const l = [...num(len)]; return [base + 55 + l.length, ...l] })()
export const rlp = (x) => Array.isArray(x) ? (() => { const b = cat(x.map(rlp)); return cat([head(b.length, 0xc0), b]) })() : x.length === 1 && x[0] < 128 ? x : cat([head(x.length, 0x80), x])
const hex = (b) => "0x" + Buffer.from(b).toString("hex")
const sign = (digest, key) => { const s = secp256k1.sign(digest, bytes(key), { prehash: false, format: "recovered" }); return { p: s[0], r: BigInt(hex(s.slice(1, 33))), s: BigInt(hex(s.slice(33, 65))) } }
const access = (l) => l.map((e) => [bytes(e.address), e.storageKeys.map(bytes)])
/** type 0..4; `o.sig` overrides signature fields after signing. */
export function raw(type, key, o) {
  const chain = o.chainId ?? 31337, to = o.to ? bytes(o.to) : new Uint8Array(0), data = bytes(o.data ?? "0x"), gas = num(o.gas ?? 100000), value = num(o.value ?? 0), nonce = num(o.nonce ?? 0)
  const price = num(o.gasPrice ?? 3e9), max = num(o.maxFee ?? 3e9), tip = num(o.tip ?? 1e9)
  let f
  if (type === 0) f = [nonce, price, gas, to, value, data]
  else if (type === 1) f = [num(chain), nonce, price, gas, to, value, data, access(o.accessList ?? [])]
  else f = [num(chain), nonce, tip, max, gas, to, value, data, access(o.accessList ?? [])]
  if (type === 3) f.push(num(o.maxBlobFee ?? 1e9), (o.blobHashes ?? []).map(bytes))
  if (type === 4) f.push(o.authorizations ?? [])
  const body = (x) => type === 0 ? rlp(x) : cat([[type], rlp(x)])
  const s = sign(keccak_256(body(type === 0 && chain ? [...f, num(chain), num(0), num(0)] : f)), key)
  const v = type !== 0 ? s.p : chain ? 35 + 2 * chain + s.p : 27 + s.p
  const sig = { v, r: s.r, s: s.s, ...(o.sig?.(s) ?? {}) }
  const fields = [...f, num(sig.v), num(sig.r), num(sig.s)]
  if (o.wrap) return hex(cat([[type], rlp([fields, ...o.wrap])]))
  return hex(cat([body(fields), o.tail ? bytes(o.tail) : []]))
}
export function authorization(key, address, nonce, chainId = 31337) {
  const f = [num(chainId), bytes(address), num(nonce)]
  const s = sign(keccak_256(cat([[5], rlp(f)])), key)
  return [...f, num(s.p), num(s.r), num(s.s)]
}
export const N = secp256k1.Point.Fn.ORDER
export { bytes, num, hex }
