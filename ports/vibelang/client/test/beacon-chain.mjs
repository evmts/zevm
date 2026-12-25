// A small beacon chain for tests: headers, committees and signatures that a light
// client accepts, built around the blocks of any execution node.
import { createHash } from "node:crypto"
import { createServer } from "node:http"
import { bls12_381 } from "@noble/curves/bls12-381.js"

const sha = (...parts) => { const h = createHash("sha256"); for (const p of parts) h.update(p); return h.digest() }
const hex = (b) => "0x" + Buffer.from(b).toString("hex")
const bin = (s) => Buffer.from(s.slice(2), "hex")
const ZERO = Buffer.alloc(32)
const uint = (v) => { const b = Buffer.alloc(32); let n = BigInt(v); for (let i = 0; n > 0n; i++, n >>= 8n) b[i] = Number(n & 255n); return b }
const padded = (b) => Buffer.concat([b, Buffer.alloc((32 - (b.length % 32)) % 32)])
function merkleize(chunks, width) {
  let layer = [...chunks], zero = ZERO
  for (let w = width; w > 1; w /= 2) {
    const next = []
    for (let i = 0; i < layer.length; i += 2) next.push(sha(layer[i], layer[i + 1] ?? zero))
    zero = sha(zero, zero); layer = next
  }
  return layer[0]
}
const bytesRoot = (b) => { const p = padded(b), n = Math.max(1, p.length / 32); let w = 1; while (w < n) w *= 2; return merkleize(Array.from({ length: n }, (_, i) => p.subarray(i * 32, i * 32 + 32)), w) }
/** Root and branches of a tree with the given nodes; every other leaf at `depth` is filler. */
function tree(depth, nodes, wanted) {
  const at = (g) => nodes.get(g) ?? (g >= 2 ** depth ? sha("filler", String(g)) : sha(at(2 * g), at(2 * g + 1)))
  const branch = (g) => { const out = []; for (; g > 1; g >>= 1) out.push(hex(at(g ^ 1))); return out }
  return { root: at(1), branches: wanted.map(branch) }
}
export const beaconRoot = (b) => merkleize([uint(b.slot), uint(b.proposer_index), bin(b.parent_root), bin(b.state_root), bin(b.body_root)], 8)

const ORDER = bls12_381.fields.Fr.ORDER
const SECRETS = Array.from({ length: 512 }, (_, i) => (BigInt(hex(sha("sync committee member", String(i)))) % (ORDER - 1n)) + 1n)
const KEYS = SECRETS.map((s) => Buffer.from(bls12_381.G1.Point.BASE.multiply(s).toBytes(true)))
const AGGREGATE = Buffer.from(bls12_381.G1.Point.BASE.multiply(SECRETS.reduce((a, b) => (a + b) % ORDER, 0n)).toBytes(true))
/** The committee of a period: the same members in another order. */
const committee = (period) => { const k = period % 512; return { pubkeys: [...KEYS.slice(k), ...KEYS.slice(0, k)], secrets: [...SECRETS.slice(k), ...SECRETS.slice(0, k)] } }
const committeeRoot = (c) => sha(merkleize(c.pubkeys.map(bytesRoot), 512), bytesRoot(AGGREGATE))
const roots = new Map()
const rootOf = (period) => { if (!roots.has(period)) roots.set(period, committeeRoot(committee(period))); return roots.get(period) }
const committeeJson = (period) => ({ pubkeys: committee(period).pubkeys.map(hex), aggregate_pubkey: hex(AGGREGATE) })

export const MAINNET = { genesisTime: 1606824023, genesisRoot: "0x4b363db94e286120d76eb905340fdd4e54bfe9f06bf33ff6cf5ad27f511bfe95", version: "0x06000000" }
export const periodOf = (slot) => Math.floor(slot / 8192)
export const slotNow = (n = MAINNET) => Math.floor((Math.floor(Date.now() / 1000) - n.genesisTime) / 12)

/** A Fulu light-client header for an execution block, as `eth_getBlockByNumber` gives it. */
export function lightHeader(slot, b, finalized) {
  const e = {
    parent_hash: b.parentHash, fee_recipient: b.miner, state_root: b.stateRoot, receipts_root: b.receiptsRoot, logs_bloom: b.logsBloom, prev_randao: b.mixHash, block_number: String(BigInt(b.number)), gas_limit: String(BigInt(b.gasLimit)),
    gas_used: String(BigInt(b.gasUsed)), timestamp: String(BigInt(b.timestamp)), extra_data: b.extraData, base_fee_per_gas: String(BigInt(b.baseFeePerGas)), block_hash: b.hash, transactions_root: hex(sha("transactions", b.hash)),
    withdrawals_root: hex(sha("withdrawals", b.hash)), blob_gas_used: String(BigInt(b.blobGasUsed ?? 0)), excess_blob_gas: String(BigInt(b.excessBlobGas ?? 0))
  }
  const extra = bin(e.extra_data)
  const executionRoot = merkleize([bin(e.parent_hash), padded(bin(e.fee_recipient)), bin(e.state_root), bin(e.receipts_root), bytesRoot(bin(e.logs_bloom)), bin(e.prev_randao), uint(e.block_number), uint(e.gas_limit), uint(e.gas_used), uint(e.timestamp),
    sha(extra.length === 0 ? ZERO : padded(extra), uint(extra.length)), uint(e.base_fee_per_gas), bin(e.block_hash), bin(e.transactions_root), bin(e.withdrawals_root), uint(e.blob_gas_used), uint(e.excess_blob_gas)], 32)
  const body = tree(4, new Map([[25, executionRoot]]), [25])
  const p = periodOf(slot)
  const state = tree(7, new Map([[86, rootOf(p)], [87, rootOf(p + 1)], [169, finalized === null ? sha("nothing final") : beaconRoot(finalized.beacon)]]), [86, 87, 169])
  const beacon = { slot: String(slot), proposer_index: "7", parent_root: hex(sha("parent", String(slot))), state_root: hex(state.root), body_root: hex(body.root) }
  return { header: { beacon, execution: e, execution_branch: body.branches[0] }, current: state.branches[0], next: state.branches[1], finality: state.branches[2] }
}
/** Signs a header with `count` members of the committee of the signature slot. */
export function signed(attested, signatureSlot, count = 400, n = MAINNET) {
  const members = committee(periodOf(signatureSlot)).secrets.slice(0, count)
  const bits = Buffer.alloc(64)
  for (let i = 0; i < count; i++) bits[i >> 3] |= 1 << (i & 7)
  const domain = Buffer.concat([Buffer.from([7, 0, 0, 0]), sha(padded(bin(n.version)), bin(n.genesisRoot)).subarray(0, 28)])
  const point = bls12_381.G2.hashToCurve(sha(beaconRoot(attested.beacon), domain), { DST: "BLS_SIG_BLS12381G2_XMD:SHA-256_SSWU_RO_POP_" })
  const signature = point.multiply(members.reduce((a, b) => (a + b) % ORDER, 0n)).toBytes(true)
  return { sync_aggregate: { sync_committee_bits: hex(bits), sync_committee_signature: hex(signature) }, signature_slot: String(signatureSlot) }
}
export function updateFor(slot, block, finalSlot, finalBlock, count) {
  const final = lightHeader(finalSlot, finalBlock, null).header
  const a = lightHeader(slot, block, final)
  return { attested_header: a.header, next_sync_committee: committeeJson(periodOf(slot) + 1), next_sync_committee_branch: a.next, finalized_header: final, finality_branch: a.finality, ...signed(a.header, slot + 1, count) }
}
export function bootstrapFor(slot, block) {
  const a = lightHeader(slot, block, null)
  return { root: hex(beaconRoot(a.header.beacon)), data: { header: a.header, current_sync_committee: committeeJson(periodOf(slot)), current_sync_committee_branch: a.current } }
}
/** Serves `chain` = { bootstraps: Map(root → data), updates: Map(period → update), final, optimistic }; `damage(path, body)` may change a reply. */
export function serveBeacon(port, chain, damage = (_p, b) => b) {
  const hits = []
  const server = createServer((q, r) => {
    const url = new URL(q.url, "http://x"), path = url.pathname.replace("/eth/v1/beacon/", "")
    hits.push(path)
    const wrap = (data) => ({ version: "fulu", data })
    const word = path.split("/").pop()
    let body = null
    if (path === "genesis") body = { data: { genesis_time: String(MAINNET.genesisTime), genesis_validators_root: MAINNET.genesisRoot, genesis_fork_version: "0x00000000" } }
    else if (path.startsWith("headers/")) { const b = chain.bootstraps.get(word); if (b) body = { data: { root: word, canonical: true, header: { message: b.header.beacon, signature: "0x" } } } }
    else if (path.startsWith("light_client/bootstrap/")) { const b = chain.bootstraps.get(word); if (b) body = wrap(b) }
    else if (path === "light_client/updates") { const from = Number(url.searchParams.get("start_period")); body = []; for (let i = 0; i < Number(url.searchParams.get("count")); i++) if (chain.updates.has(from + i)) body.push(wrap(chain.updates.get(from + i))) }
    else if (path === "light_client/finality_update") { const { next_sync_committee, next_sync_committee_branch, ...rest } = chain.final; body = wrap(rest) }
    else if (path === "light_client/optimistic_update") body = wrap(chain.optimistic)
    body = damage(path, body === null ? null : structuredClone(body))
    r.writeHead(body === null ? 404 : 200, { "content-type": "application/json" }).end(JSON.stringify(body ?? {}))
  })
  return new Promise((done) => server.listen(port, "127.0.0.1", () => done({ url: "http://127.0.0.1:" + port, hits, close: () => server.close() })))
}
