// Engine API: payload building, import, reorgs, refusals and transport checks.
// FORK names the genesis file both nodes were started with.
import { A, h, word, STORE, deployer, setCall } from "./common.js"
import { raw, KEYS, rlp, bytes, hex, num } from "./tx.js"
import { keccak_256 } from "@noble/hashes/sha3.js"
import { KZG } from "micro-eth-signer/kzg.js"
import { trustedSetup } from "@paulmillr/trusted-setups/fast-peerdas.js"
import { sha256 } from "@noble/hashes/sha2.js"
import { rng } from "./random.js"
const FORKS = ["merge", "shanghai", "cancun", "prague", "osaka"]
const Z = word(0)
const forkAt = (name, time) => name !== "ladder" ? FORKS.indexOf(name) : time >= 190 ? 4 : time >= 170 ? 3 : time >= 150 ? 2 : time >= 130 ? 1 : 0
export default async function (both, all, { engineHttp, token }) {
  const fork = process.env.FORK ?? "cancun"
  const g = await both("eth_getBlockByNumber", ["0x0", true])
  const attributes = (t, x = {}) => {
    const f = forkAt(fork, t)
    return { timestamp: h(t), prevRandao: word(t * 7), suggestedFeeRecipient: A[3], ...(f >= 1 ? { withdrawals: [{ index: h(t), validatorIndex: "0x1", address: A[2], amount: "0x5" }] } : {}), ...(f >= 2 ? { parentBeaconBlockRoot: word(t * 11) } : {}), ...x }
  }
  const state = (head, safe = Z, fin = Z) => ({ headBlockHash: head, safeBlockHash: safe, finalizedBlockHash: fin })
  const fcuV = (t) => { const f = forkAt(fork, t); return f >= 2 ? 3 : f + 1 }
  const getV = (t) => forkAt(fork, t) + 1
  const newV = (t) => { const f = forkAt(fork, t); return f >= 3 ? 4 : f + 1 }
  const views = () => all(["eth_blockNumber", []], ["eth_getBlockByNumber", ["latest", true]], ["eth_getBlockByNumber", ["safe", false]], ["eth_getBlockByNumber", ["finalized", false]], ["eth_getBlockByNumber", ["pending", false]], ["eth_gasPrice", []], ["eth_blobBaseFee", []], ["eth_getBlockReceipts", ["latest"]], ["eth_getTransactionCount", [A[0], "latest"]], ["eth_getTransactionCount", [A[0], "pending"]], ["eth_getBalance", [A[3], "latest"]], ["eth_getBalance", [A[2], "latest"]], ["eth_getProof", [A[0], [], "latest"]], ["eth_feeHistory", ["0x4", "latest", [50]]], ["txpool_content", []], ["txpool_status", []])
  // Block hash of a payload, to alter a field and still pass the hash check.
  const trie = await import("./list-trie.js")
  const hashOf = (p, extra) => {
    const f = forkAt(fork, Number(p.timestamp))
    const list = [p.parentHash, "0x1dcc4de8dec75d7aab85b567b6ccd41ad312451b948a7413f0a142fd40d49347", p.feeRecipient, p.stateRoot, trie.listRoot(p.transactions.map(bytes)), p.receiptsRoot, p.logsBloom].map((x) => typeof x === "string" ? bytes(x) : x)
    list.push(num(0), num(p.blockNumber), num(p.gasLimit), num(p.gasUsed), num(p.timestamp), bytes(p.extraData), bytes(p.prevRandao), bytes("0000000000000000"), num(p.baseFeePerGas))
    if (p.withdrawals) list.push(trie.listRoot(p.withdrawals.map((w) => rlp([num(w.index), num(w.validatorIndex), bytes(w.address), num(w.amount)]))))
    if (f >= 2) list.push(num(p.blobGasUsed), num(p.excessBlobGas), bytes(extra.beacon))
    if (f >= 3) list.push(sha256(Uint8Array.from((extra.requests ?? []).flatMap((r) => [...sha256(bytes(r))]))))
    return hex(keccak_256(rlp(list)))
  }
  let built = 0
  const importParams = (p, extra) => { const v = newV(Number(p.timestamp)); return v < 3 ? [p] : v === 3 ? [p, extra.hashes ?? [], extra.beacon] : [p, extra.hashes ?? [], extra.beacon, extra.requests ?? []] }
  const importIt = (p, extra) => both("engine_newPayloadV" + newV(Number(p.timestamp)), importParams(p, extra))
  /** Builds on `head` from the pool; both nodes must return the same payload. */
  const build = async (head, t, x) => {
    const r = await both("engine_forkchoiceUpdatedV" + fcuV(t), [state(head), attributes(t, x)])
    const v = getV(t)
    const got = await both("engine_getPayloadV" + v, [r?.payloadId])
    if (!got) return null
    const p = v === 1 ? got : got.executionPayload
    built += p.transactions.length
    return { p, extra: { beacon: attributes(t, x).parentBeaconBlockRoot, requests: got.executionRequests, hashes: (got.blobsBundle?.commitments ?? []).map((c) => { const d = sha256(bytes(c)); d[0] = 1; return hex(d) }) } }
  }
  await all(["engine_exchangeCapabilities", [["engine_newPayloadV3"]]], ["engine_exchangeCapabilities", []], ["engine_exchangeCapabilities", [[1]]], ["engine_getClientVersionV1", [{ code: "GE", name: "x", version: "1", commit: "0x12" }]], ["engine_getClientVersionV1", []], ["engine_getClientVersionV1", [{ code: "GEX" }]], ["engine_getClientVersionV1", [{ commit: "0x" }]], ["engine_getClientVersionV1", [{ commit: "xyz" }]],
    ["engine_exchangeTransitionConfigurationV1", [{ terminalTotalDifficulty: "0x0", terminalBlockHash: Z, terminalBlockNumber: "0x0" }]], ["engine_exchangeTransitionConfigurationV1", [{ terminalTotalDifficulty: "0x0", terminalBlockHash: Z }]], ["engine_nothing", []], ["eth_blockNumber", []], ["zevm_reset", []], ["evm_mine", []], ["zevm_lightSyncStatus", []])
  let t = Number(g.timestamp) + 10
  const send = (type, k, o) => both("eth_sendRawTransaction", [raw(type, KEYS[k], o)])
  await send(0, 0, { nonce: 0, data: deployer(STORE), gas: 200000 })
  await send(2, 1, { nonce: 0, to: A[2], value: 7, gas: 21000 })
  const c = "0x5fbdb2315678afecb367f032d93f642f64180aa3"
  const b1 = await build(g.hash, t)
  if (!b1) throw new Error("no payload")
  await importIt(b1.p, b1.extra); await importIt(b1.p, b1.extra)
  await all(["eth_getBlockByHash", [b1.p.blockHash, true]], ["engine_getPayloadBodiesByHashV1", [[b1.p.blockHash, Z, g.hash]]])
  await views()
  await both("engine_forkchoiceUpdatedV" + fcuV(t), [state(b1.p.blockHash)]); await views()
  // Two children of block 1 with different contents, then a longer branch.
  await send(2, 0, { nonce: 1, to: c, data: setCall(1, 9), gas: 90000 })
  await send(2, 0, { nonce: 2, to: c, data: setCall(2, 9), gas: 90000 })
  const b2 = await build(b1.p.blockHash, t + 12)
  const b2x = await build(b1.p.blockHash, t + 13, { suggestedFeeRecipient: A[1] })
  await importIt(b2.p, b2.extra); await importIt(b2x.p, b2x.extra)
  await both("engine_forkchoiceUpdatedV" + fcuV(t), [state(b2.p.blockHash, b1.p.blockHash, g.hash), null]); await views()
  await send(2, 0, { nonce: 3, to: c, data: setCall(1, 0), gas: 90000 })
  const b3 = await build(b2.p.blockHash, t + 24)
  await importIt(b3.p, b3.extra)
  await both("engine_forkchoiceUpdatedV" + fcuV(t), [state(b3.p.blockHash, b2.p.blockHash, b1.p.blockHash)]); await views()
  await all(["eth_getStorageAt", [c, "0x1", "latest"]], ["eth_getStorageAt", [c, "0x1", b2.p.blockHash]], ["eth_getStorageAt", [c, "0x2", "0x1"]], ["eth_getLogs", [{ fromBlock: "0x0", toBlock: "latest" }]])
  // Reorg to the sibling, back again, and to an ancestor.
  await both("engine_forkchoiceUpdatedV" + fcuV(t), [state(b2x.p.blockHash)]); await views()
  await all(["eth_getStorageAt", [c, "0x1", "latest"]], ["eth_getLogs", [{ fromBlock: "0x0", toBlock: "latest" }]], ["eth_getBlockByNumber", ["0x3", false]], ["eth_getBlockByHash", [b3.p.blockHash, false]], ["eth_getTransactionReceipt", [hex(keccak_256(bytes(b3.p.transactions[0] ?? "0x")))]])
  for (const id of [b3, b2x, b1, b3]) { await both("engine_forkchoiceUpdatedV" + fcuV(t), [state(id.p.blockHash)]); await both("eth_getBlockByNumber", ["latest", false]); await both("eth_getProof", [c, [word(1), word(2)], "latest"]) }
  // Finality rules.
  const F = "engine_forkchoiceUpdatedV" + fcuV(t)
  for (const s of [state(b3.p.blockHash, b2x.p.blockHash), state(b3.p.blockHash, Z, b2x.p.blockHash), state(b3.p.blockHash, word(9)), state(b3.p.blockHash, b1.p.blockHash, b2.p.blockHash), state(word(8)), state(Z), state(b3.p.blockHash, b3.p.blockHash, b2.p.blockHash), state(b3.p.blockHash, b1.p.blockHash, b1.p.blockHash), state(b3.p.blockHash, Z, Z), state(b2x.p.blockHash)]) { await both(F, [s]); await all(["eth_getBlockByNumber", ["safe", false]], ["eth_getBlockByNumber", ["finalized", false]], ["eth_blockNumber", []]) }
  // Attributes and parameter refusals, on every method version.
  const at = attributes(t + 40)
  const without = (o, k) => { const r = { ...o }; delete r[k]; return r }
  for (const v of [1, 2, 3, 4]) for (const a of [at, { ...at, timestamp: b3.p.timestamp }, without(at, "withdrawals"), without(at, "parentBeaconBlockRoot"), { ...at, withdrawals: null }, { ...at, withdrawals: [], parentBeaconBlockRoot: Z }, without(at, "prevRandao"), { ...at, timestamp: 5 }, "x", {}]) await both("engine_forkchoiceUpdatedV" + v, [state(b3.p.blockHash), a])
  for (const p of [[], [{}], [state("0x1")], [state(b3.p.blockHash), null, null], [state(b3.p.blockHash), null, "0x01"], "x", null]) await all([F, p], ["engine_forkchoiceUpdatedV4", p])
  for (const v of [1, 2, 3, 4, 5]) await both("engine_getPayloadV" + v, ["0x0000000000000001"])
  await all(["engine_getPayloadV1", []], ["engine_getPayloadV1", ["0x1"]], ["engine_getPayloadV1", ["0x00000000000000ff"]], ["engine_getPayloadV3", [1]])
  // Payloads with one wrong field: with the old hash, and with a matching one.
  const b4 = await build(b3.p.blockHash, t + 48)
  const p = b4.p, big = (k, d) => h(BigInt(p[k]) + BigInt(d))
  const wrong = [{ stateRoot: word(1) }, { receiptsRoot: word(2) }, { logsBloom: "0x" + "01".repeat(256) }, { gasUsed: big("gasUsed", 1) }, { gasUsed: big("gasLimit", 1) }, { gasLimit: big("gasLimit", 100000) }, { gasLimit: "0x1" }, { timestamp: b3.p.timestamp }, { timestamp: big("timestamp", 1) }, { blockNumber: big("blockNumber", 1) }, { baseFeePerGas: big("baseFeePerGas", 1) }, { extraData: "0x" + "11".repeat(32) }, { parentHash: word(77) }, { feeRecipient: A[1] }, { prevRandao: word(5) }, { transactions: [raw(2, KEYS[0], { nonce: 99, to: A[1], gas: 21000 })] }, { transactions: [raw(2, KEYS[0], { nonce: 0, to: A[1], gas: 21000 })] }, { transactions: [raw(2, KEYS[0], { chainId: 5, nonce: 4, to: A[1], gas: 21000 })] }, { transactions: ["0x02c0"] }, { transactions: ["0x05c0"] }, { transactions: [raw(2, KEYS[1], { nonce: 1, to: A[1], gas: 20000 })] }, { transactions: [raw(2, KEYS[1], { nonce: 1, to: A[1], gas: 21000, value: 10n ** 30n })] }, { transactions: [raw(2, KEYS[1], { nonce: 1, to: A[1], gas: 21000, maxFee: 5, tip: 1 })] }, ...(p.withdrawals ? [{ withdrawals: [] }] : []), ...(p.blobGasUsed ? [{ blobGasUsed: "0x20000" }, { excessBlobGas: "0x20000" }] : [])]
  for (const w of wrong) {
    const q = { ...p, ...w }
    await importIt(q, b4.extra)
    q.blockHash = hashOf(q, b4.extra)
    await importIt(q, b4.extra); await importIt(q, b4.extra)
    if (w.stateRoot) {
      const child = { ...p, parentHash: q.blockHash, blockNumber: big("blockNumber", 1), timestamp: big("timestamp", 12) }
      child.blockHash = hashOf(child, b4.extra)
      await importIt(child, b4.extra); await both(F, [state(q.blockHash)]); await both(F, [state(child.blockHash)])
    }
  }
  if (hashOf(p, b4.extra) !== p.blockHash) throw new Error("the scenario's header hash is wrong")
  for (const k of Object.keys(p)) for (const x of [without(p, k), { ...p, [k]: null }, { ...p, [k]: "0xzz" }]) await importIt(x, b4.extra)
  const P = importParams(p, b4.extra)
  for (const v of [1, 2, 3, 4, 5]) await all(["engine_newPayloadV" + v, P], ["engine_newPayloadV" + v, [p]], ["engine_newPayloadV" + v, [p, [], word(1)]], ["engine_newPayloadV" + v, [p, [], word(1), []]])
  if (P.length >= 3) for (const hs of [[word(1)], ["0x1"], null, Array(1025).fill(word(1))]) await importIt(p, { ...b4.extra, hashes: hs === null ? "x" : hs })
  if (P.length === 4) for (const rq of [["0x00"], ["0x0011", "0x0011"], ["0x0111", "0x0011"], ["0x0311"], ["0x"], ["0x0011"], null]) await importIt(p, { ...b4.extra, requests: rq === null ? "x" : rq })
  await importIt(p, b4.extra); await both(F, [state(p.blockHash, b3.p.blockHash, b2.p.blockHash)]); await views()
  for (const v of [1, 2]) await all(["engine_getPayloadBodiesByRangeV" + v, ["0x1", "0x3"]], ["engine_getPayloadBodiesByRangeV" + v, ["0x3", "0x20"]], ["engine_getPayloadBodiesByRangeV" + v, ["0x0", "0x1"]], ["engine_getPayloadBodiesByRangeV" + v, ["0x1", "0x0"]], ["engine_getPayloadBodiesByRangeV" + v, ["0x1", "0x401"]], ["engine_getPayloadBodiesByRangeV" + v, ["0x99", "0x1"]], ["engine_getPayloadBodiesByRangeV" + v, [1, 2]], ["engine_getPayloadBodiesByHashV" + v, [[b2.p.blockHash, word(1), b2x.p.blockHash]]], ["engine_getPayloadBodiesByHashV" + v, [Array(1025).fill(Z)]], ["engine_getPayloadBodiesByHashV" + v, [["0x1"]]], ["engine_getPayloadBodiesByHashV" + v, []])
  // Blob transactions through the pool into a payload.
  let time = t + 60, head = p.blockHash, nonce1 = 1
  if (forkAt(fork, time) >= 2) {
    const kzg = new KZG(trustedSetup), blob = "0x" + ("00" + "11".repeat(31)).repeat(4096), k = kzg.blobToKzgCommitment(blob)
    const d = sha256(bytes(k)); d[0] = 1; const bh = hex(d)
    for (const cells of [false, true]) {
      const proofs = cells ? kzg.computeCellsAndProofs?.(blob)?.[1] ?? [] : [kzg.computeBlobProof(blob, k)]
      if (proofs.length === 0) continue
      const wrap = cells ? [num(1), [bytes(blob)], [bytes(k)], proofs.map(bytes)] : [[bytes(blob)], [bytes(k)], proofs.map(bytes)]
      await send(3, 1, { nonce: nonce1, to: A[2], gas: 21000, blobHashes: [bh], wrap })
    }
    for (const v of [1, 2, 3]) await all(["engine_getBlobsV" + v, [[bh]]], ["engine_getBlobsV" + v, [[bh, word(1)]]], ["engine_getBlobsV" + v, [[]]], ["engine_getBlobsV" + v, [Array(129).fill(bh)]], ["engine_getBlobsV" + v, ["x"]])
    const b = await build(head, time)
    if (b) { if (b.extra.hashes.length) nonce1++; await importIt(b.p, { ...b.extra, hashes: [] }); await importIt(b.p, b.extra); await both("engine_forkchoiceUpdatedV" + fcuV(time), [state(b.p.blockHash)]); head = b.p.blockHash; await views() }
  }
  // A random walk: grow branches, jump between heads, refill the pool.
  const r = rng(Number(process.env.SEED ?? 1)), known = [{ hash: head, time }]
  for (let i = 0; i < Number(process.env.ROUNDS ?? 25); i++) {
    const on = known[r.int(known.length)], next = on.time + 1 + r.int(9)
    await both("engine_forkchoiceUpdatedV" + fcuV(on.time), [state(on.hash)])
    for (let j = r.int(4); j > 0; j--) {
      const w = r.int(2), n = Number(await both("eth_getTransactionCount", [A[w], "pending"]))
      await send([0, 1, 2][r.int(3)], w, r.int(2) ? { nonce: n, to: c, data: setCall(r.int(4), r.int(3)), gas: 90000, maxFee: 4e9, gasPrice: 4e9 } : { nonce: n + (r.int(6) === 0 ? 1 : 0), to: A[2], value: r.int(1000), gas: 21000 + r.int(2) * 9000, gasPrice: 4e9 })
    }
    const b = await build(on.hash, next)
    if (!b) continue
    if (r.int(5) > 0) { await importIt(b.p, b.extra); known.push({ hash: b.p.blockHash, time: next }) }
    if (r.int(2)) await both("engine_forkchoiceUpdatedV" + fcuV(next), [state(b.p.blockHash)])
    await all(["eth_getBlockByNumber", ["latest", true]], ["eth_getProof", [c, [word(0), word(1), word(2), word(3)], "latest"]], ["eth_getLogs", [{ fromBlock: "0x0", toBlock: "latest" }]], ["txpool_content", []])
  }
  await views()
  if (built < 20) throw new Error("payloads held only " + built + " transactions; start both nodes with --mining manual")
  // Transport.
  const body = JSON.stringify({ jsonrpc: "2.0", id: 1, method: "engine_exchangeCapabilities", params: [[]] }), now = Math.floor(Date.now() / 1000)
  const none = token({ iat: now }, { alg: "none" })
  for (const [label, a] of Object.entries({ ok: "Bearer " + token(), lower: "bearer " + token(), spaces: "Bearer   " + token(), other: "Basic " + token(), bare: token(), three: "Bearer " + token() + " x", key: "Bearer " + token({ iat: now }, undefined, "00".repeat(32)), old: "Bearer " + token({ iat: now - 90 }), future: "Bearer " + token({ iat: now + 90 }), near: "Bearer " + token({ iat: now - 40 }), text: "Bearer " + token({ iat: String(now) }), missing: "Bearer " + token({}), fraction: "Bearer " + token({ iat: now + 0.5 }), none: "Bearer " + none, hs512: "Bearer " + token({ iat: now }, { alg: "HS512" }), padded: "Bearer " + token() + "=", two: "Bearer a.b", empty: "Bearer ..", extra: "Bearer " + token({ iat: now, exp: 1 }) })) await engineHttp(label, body, { authorization: a })
  await engineHttp("no authorization", body, {})
  const good = { authorization: "Bearer " + token() }
  for (const x of [{ host: "example.com" }, { host: "localhost:1" }, { host: "LOCALHOST" }, { host: "[::1]:8551" }, { "content-type": "text/plain" }, { "content-type": "application/json; charset=utf-8" }]) await engineHttp(JSON.stringify(x), body, { ...good, ...x })
  await engineHttp("batch", "[" + body + "," + body + "]", good); await engineHttp("not JSON", "{", good); await engineHttp("bad host without token", body, { host: "example.com" })
}
