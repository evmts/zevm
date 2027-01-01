// Light mode of both executables against a made-up beacon chain whose blocks come
// from a development node of the reference:
//   node test/light-mode.mjs REFERENCE_BINARY PORT_BINARY BASE_PORT [sync|feeds|beacon|execution|queries|blocks|receipts]
// Each case starts both nodes, waits until they settle and compares replies.
import { sha256 } from "@noble/hashes/sha2.js"
import { spawn } from "node:child_process"
import { mkdtempSync, readFileSync, writeFileSync, mkdirSync, existsSync, rmSync } from "node:fs"
import { createServer, request } from "node:http"
import { resolve } from "node:path"
import { A, h, word, STORE, deployer, setCall } from "./scenarios/common.js"
import { KEYS, authorization, hex, raw as rawTransaction } from "./scenarios/tx.js"
import { bootstrapFor, lightHeader, periodOf, serveBeacon, signed, slotNow, updateFor } from "./beacon-chain.mjs"

const [reference, port] = process.argv.slice(2, 4).map((x) => resolve(x)), base = process.argv[4], part = process.argv[5] ?? "all", P = (i) => Number(base) + i
const dir = mkdtempSync((process.env.TMPDIR ?? "/tmp") + "/light-"), nodes = []
process.on("exit", () => { for (const n of nodes) n.kill("SIGKILL") })
const stats = { cases: 0, requests: 0, errors: 0, different: 0 }
const sleep = (ms) => new Promise((ok) => setTimeout(ok, ms))
const post = (p, body) => new Promise((ok, bad) => { const r = request({ host: "127.0.0.1", port: p, method: "POST", headers: { "content-type": "application/json", "content-length": Buffer.byteLength(body) } }, (s) => { const l = []; s.on("data", (c) => l.push(c)); s.on("end", () => ok(Buffer.concat(l).toString())) }); r.on("error", bad); r.end(body) })
const raw = (p, method, params) => post(p, JSON.stringify({ jsonrpc: "2.0", id: 1, method, params }))
const rpc = async (p, method, ...params) => { const r = JSON.parse(await raw(p, method, params)); if (r.error) throw new Error(method + " " + JSON.stringify(r.error)); return r.result }
async function start(binary, p, args) {
  const n = spawn(binary, ["--host", "127.0.0.1", "--port", String(p), ...args], { stdio: process.env.DBG ? "inherit" : "ignore", cwd: dir, env: { ...process.env, HOME: dir } })
  nodes.push(n)
  for (let i = 0; i < 400 && n.exitCode === null; i++) { try { await post(p, "[]"); return n } catch { await sleep(15) } }
  if (n.exitCode === null) throw new Error("no answer from " + binary)
  return n
}
const stop = (n) => new Promise((ok) => { if (n.exitCode !== null) return ok(); n.on("exit", ok); n.kill() })
const differ = (label, what, a, b) => { stats.different++; console.log(`DIFF ${label} ${what}\n  ref  ${a.slice(0, 500)}\n  port ${b.slice(0, 500)}`) }
const PROCESS = /,"(uptimeSeconds|residentMemoryBytes)":[0-9]+/g
async function compare(label, method, params) {
  const [a, b] = await Promise.all([raw(P(0), method, params), raw(P(1), method, params)])
  stats.requests++
  if (a.includes('"error":')) stats.errors++
  // Process numbers of the status methods differ.
  if (a.replace(PROCESS, "") !== b.replace(PROCESS, "")) differ(label, method + " " + JSON.stringify(params).slice(0, 200), a, b)
  return a
}

// ---- the execution chain ----
const execution = await start(reference, P(2), ["--mining", "manual", "--chain-id", "1", "--config", resolve(import.meta.dirname, "configs/osaka.json")])
const send = (method, ...params) => rpc(P(2), method, ...params)
const store = "0x5fbdb2315678afecb367f032d93f642f64180aa3"
// Returns BLOCKHASH(calldata word).
const ANCESTOR = "0x600d80600b6000396000f3" + "6000354060005260206000f3" + "00"
const mine = async (...txs) => { for (const t of txs) await send("eth_sendTransaction", { gasPrice: "0x77359400", gas: "0x40000", ...t }); await send("evm_mine") }
await mine({ from: A[0], data: deployer(STORE) })
await mine({ from: A[0], data: ANCESTOR })
// One transaction of each type, sent by account 2; the legacy one has no chain id.
let rawNonce = 0
const access = [{ address: store, storageKeys: [word(1), word(2)] }, { address: "0x" + "44".repeat(20), storageKeys: [] }]
const versioned = "0x01" + "ab".repeat(31)
const typed = (type, x = {}) => rawTransaction(type, KEYS[2], { chainId: type === 0 ? 0 : 1, nonce: rawNonce, to: store, data: setCall(20 + type, rawNonce), accessList: access, gas: 200000, ...(type === 3 ? { blobHashes: [versioned, versioned] } : {}), ...(type === 4 ? { authorizations: [authorization("11".repeat(32), store, 0, 1), authorization("22".repeat(32), "0x" + "77".repeat(20), 9, 0)] } : {}), ...x })
const sendTyped = async () => { for (const type of [0, 1, 2, 3, 4]) { await send("eth_sendRawTransaction", typed(type)); rawNonce++ } }
for (let i = 0; i < 10; i++) { if (i > 5) await sendTyped(); await mine({ from: A[1], to: A[2], value: h(1000 + i) }, { from: A[1], to: store, data: setCall(i, i * 7 + 1) }) }
const reader = (await send("eth_getTransactionReceipt", (await send("eth_getBlockByNumber", "0x2", false)).transactions[0])).contractAddress
const block = (n) => send("eth_getBlockByNumber", typeof n === "string" ? n : h(n), false)

// ---- the beacon chain ----
const now = slotNow(), period = periodOf(now)
if (now % 8192 < 400) throw new Error("too close to the start of a sync-committee period; run again in an hour")
const chain = { bootstraps: new Map(), updates: new Map(), final: null, optimistic: null }
const first = (period - 2) * 8192 + 320
const boot = bootstrapFor(first, await block(2))
chain.bootstraps.set(boot.root, boot.data)
chain.updates.set(period - 2, updateFor(first + 100, await block(4), first + 32, await block(3)))
chain.updates.set(period - 1, updateFor((period - 1) * 8192 + 500, await block(6), (period - 1) * 8192 + 416, await block(5)))
chain.updates.set(period, updateFor(now - 100, await block(8), now - 200 - ((now - 200) % 32), await block(7)))
const finalSlot = now - 64 - (now % 32)
chain.final = updateFor(now - 6, await block(11), finalSlot, await block(9))
const optimistic = (slot, b) => { const a = lightHeader(slot, b, chain.final.finalized_header).header; return { attested_header: a, ...signed(a, slot + 1) } }
chain.optimistic = optimistic(now - 3, await block(12))

const settle = async (method, wanted, seconds) => { for (let i = 0; i < seconds * 10; i++) { const r = await Promise.all([raw(P(0), method, []), raw(P(1), method, [])]); if (r.every((x) => x.includes(wanted))) return true; await sleep(100) } return false }
let cases = 0
async function withNodes(group, label, args, run) {
  if (part !== "all" && part !== group) return
  stats.cases++
  const store = (i) => `${dir}/cp${cases}-${i}`
  const pair = []
  for (const i of [0, 1]) pair.push(await start([reference, port][i], P(i), ["--mode", "light", "--checkpoint-dir", store(i), ...args]))
  const before = stats.different
  await run(pair, store)
  for (const n of pair) await stop(n)
  cases++
  console.log(`${stats.different === before ? "PASS" : "FAIL"} ${label}`)
}
const beacon = await serveBeacon(P(3), chain)
const good = `http://127.0.0.1:${P(2)}`

const TAGS = ["latest", "safe", "finalized", "earliest", "pending", "0x0", "0x1", "0x2", "0x3", "0x5", "0x9", "0xa", "0xb", "0xc", "0xd", "0x02", "0xffffffffffffffffff", "head", 5, null]
async function reads(label) {
  for (const t of TAGS) {
    await compare(label, "eth_getStorageAt", [store, word(3), t]); await compare(label, "eth_getStorageAt", [store, "0x9", t])
    await compare(label, "eth_call", [{ to: store, data: word(4) }, t])
    for (const m of ["eth_getBalance", "eth_getTransactionCount", "eth_getCode"]) for (const a of [A[1], A[2], store, "0x00000000000000000000000000000000000000ff", "0x0000F90827F1C53a10cb7A02335B175320002935"]) await compare(label, m, [a, t])
  }
  for (const n of [0, 1, 5, 10, 11, 12, 13]) for (const t of ["latest", "finalized", "0x8"]) await compare(label, "eth_call", [{ to: reader, data: word(n) }, t])
  for (const m of ["eth_estimateGas", "eth_createAccessList", "eth_call"]) for (const c of [{ from: A[0], to: A[3], value: "0x5" }, { from: A[0], to: store, data: setCall(3, 99) }, { from: A[0], data: deployer(STORE) }, { to: store, data: word(2), gas: "0x5208" }, { from: "0x00000000000000000000000000000000000000ff", to: A[3], value: "0x5" }, { from: A[0], to: A[3], nonce: "0x99" }, {}]) {
    await compare(label, m, [c, "latest"]); await compare(label, m, [c, "0xa"]); await compare(label, m, [c])
  }
  const own = { [store]: { balance: "0x7", stateDiff: { [word(4)]: word(1234) } }, ["0x" + "55".repeat(20)]: { code: "0x4760005260206000f3" } }
  for (const c of [{ to: store, data: word(4) }, { to: "0x" + "55".repeat(20) }]) for (const m of ["eth_call", "eth_estimateGas", "eth_createAccessList"]) await compare(label, m, [c, "latest", own])
  // Block overrides, seen by code that returns NUMBER, TIMESTAMP, GASLIMIT, COINBASE, BASEFEE, BLOBBASEFEE, PREVRANDAO and three BLOCKHASHes.
  const view = "0x" + "77".repeat(20), code = "0x" + ["43", "42", "45", "41", "48", "4a", "44", "600c40", "600a40", "60014303" + "40"].map((x, i) => x + "61" + (32 * i).toString(16).padStart(4, "0") + "52").join("") + "6101406000f3"
  for (const t of ["latest", "0xa"]) for (const o of [{}, { number: "0xb" }, { number: "0x20" }, { number: "0x0" }, { number: "0x200" }, { time: "0x1" }, { timestamp: "0x64000000" }, { time: "0x7fffffff" }, { gasLimit: "0x10000" }, { feeRecipient: A[2], baseFeePerGas: "0x7", blobBaseFee: "0x9", prevRandao: word(5) }, { withdrawals: [] }, { other: 1 }, { number: 5 }, null, 7])
    for (const m of ["eth_call", "eth_estimateGas", "eth_createAccessList"]) await compare(label, m, [{ to: view }, t, { [view]: { code } }, o])
}
async function shapes(label) {
  for (const [m, p] of [["eth_chainId", []], ["eth_chainId", [1]], ["eth_blockNumber", []], ["eth_blockNumber", [1]], ["zevm_lightSyncStatus", []], ["zevm_lightSyncStatus", [1]], ["zevm_syncStatus", []], ["zevm_syncStatus", [1]], ["zevm_storageStats", []], ["zevm_shadowDiffStatus", []], ["eth_getBalance", []], ["eth_getBalance", [A[0]]], ["eth_getBalance", ["0x1", "latest"]],
    ["eth_getStorageAt", [store, "zz", "latest"]], ["eth_getStorageAt", [store, "0x0"]], ["eth_call", []], ["eth_call", [{}]], ["eth_call", ["x", "latest"]], ["eth_accounts", []], ["net_version", []], ["web3_clientVersion", []], ["evm_mine", []], ["eth_getProof", [store, [], "latest"]],
    ["engine_exchangeCapabilities", [[]]], ["debug_traceTransaction", [word(1)]], ["eth_subscribe", ["newHeads"]], ["eth_nothing", []], ["zevm_nothing", []]]) await compare(label, m, p)
}
const blockAt = {}
for (const n of [3, 9, 10, 11, 12]) blockAt[n] = await send("eth_getBlockByNumber", h(n), true)
// The contract logs the topics 1 and its caller.
const caller = (i) => "0x" + "0".repeat(24) + A[i].slice(2), sent = blockAt[12].transactions
async function queries(label, few) {
  for (const t of few ? ["latest", "0xa"] : [...TAGS, blockAt[11].hash, blockAt[11].hash.toUpperCase().replace("0X", "0x"), word(7)]) {
    for (const full of [true, false]) await compare(label, "eth_getBlockByNumber", [t, full])
    await compare(label, "eth_getBlockReceipts", [t])
  }
  for (const id of few ? [blockAt[11].hash] : [...Object.values(blockAt).map((b) => b.hash), blockAt[12].hash.toUpperCase().replace("0X", "0x"), word(5), "0x1", "latest", 7]) for (const full of few ? [true] : [true, false]) await compare(label, "eth_getBlockByHash", [id, full])
  for (const id of [...sent.map((t) => t.hash), blockAt[3].transactions[1].hash, ...(few ? [] : [word(9), "0x1", 3])]) for (const m of ["eth_getTransactionByHash", "eth_getTransactionReceipt"]) await compare(label, m, [id])
  for (const q of [{ fromBlock: "0x9", toBlock: "latest" }, { fromBlock: "0xa", address: store, topics: [null, caller(2)] }, { fromBlock: "0xa", topics: [word(1)] }, { fromBlock: "0x3", topics: [[word(5), word(1)], [caller(1), caller(3)]] }, { address: A[1], fromBlock: "0x3" }, ...(few ? [] : [
    {}, { fromBlock: "0x3" }, { fromBlock: "0x3", toBlock: "finalized" }, { fromBlock: "0xb", toBlock: "0xa" }, { fromBlock: "0x1" }, { fromBlock: "0x3", address: [store, A[2]] }, { fromBlock: "0x3", address: [] }, { fromBlock: "0x3", topics: [] }, { fromBlock: "0x3", topics: [[]] },
    { blockHash: blockAt[11].hash }, { blockHash: blockAt[11].hash, topics: [null, caller(1)] }, { blockHash: blockAt[11].hash, fromBlock: "0x1" }, { blockHash: word(3) }, { blockHash: "0x1" }, { fromBlock: "pending" }, { fromBlock: "0x99" }, { extra: 1 }, { address: "0x1" }, { topics: "x" }, { topics: [null, null, null, null, null] }, { fromBlock: "0xb", topics: [null, null, null] }, 5])]) await compare(label, "eth_getLogs", [q])
  for (const m of ["eth_gasPrice", "eth_maxPriorityFeePerGas", "eth_blobBaseFee"]) { await compare(label, m, []); if (!few) await compare(label, m, [1]) }
  for (const p of [["0x4", "latest"], ["0x3", "0xb", [0, 10, 50, 99.5, 100]], ...(few ? [] : [["0x40", "latest", []], ["0x2", "finalized", [25]], ["0x1", "0x5", [50]], ["0x0", "latest"], ["0x4", "pending"], ["0x4"], ["0x4", "latest", [50, 10]], ["0x4", "latest", [101]], ["0x4", "latest", [-1]], ["0x4", "latest", ["1"]], ["0x4", "latest", [1], 1], [4, "latest"], ["0x4", "latest", Array(101).fill(1)]])]) await compare(label, "eth_feeHistory", p)
}
/** Both nodes pass the same transaction on, one after the other, so each asks an empty pool. */
async function relays(label) {
  const good = typed(2), bad = [typed(2, { chainId: 5 }), typed(0, { chainId: 5 }), typed(2, { gas: 100 }), typed(2, { maxFee: 1, tip: 2 }), typed(3, { blobHashes: [] }), typed(3, { blobHashes: [word(1)] }), typed(4, { authorizations: [] }), typed(2, { tail: "0x00" }), good.slice(0, -2), "0x", "0x05", "zz", 4,
    typed(2, { sig: () => ({ r: 0n }) }), typed(3, { wrap: [[], [], []] }), typed(2, { gas: 16777217 }), typed(2, { nonce: 0 })]
  // Blobs in network form: only the commitments and the version are checked before relaying.
  const point = new Uint8Array(48).fill(7), id = sha256(point); id[0] = 1
  const one = { blobHashes: [hex(id)] }, blob = new Uint8Array(131072), cells = Array(128).fill(point)
  const wrapped = [[new Uint8Array([1]), [blob], [point], cells], [[blob], [point], [point]], [new Uint8Array([1]), [blob], [point], [point]], [new Uint8Array([2]), [blob], [point], cells]].map((wrap) => typed(3, { ...one, wrap }))
  wrapped.push(typed(3, { wrap: [new Uint8Array([1]), [blob], [point], cells] }))
  for (const x of [good, typed(0, { data: "0x" }), typed(3), ...wrapped, ...bad]) {
    const replies = []
    for (const i of [0, 1]) { replies.push(await raw(P(i), "eth_sendRawTransaction", [x])); await send("anvil_dropAllTransactions") }
    stats.requests++
    if (replies[0].includes('"error":')) stats.errors++
    if (replies[0] !== replies[1]) differ(label, "eth_sendRawTransaction " + String(x).slice(0, 80), ...replies)
  }
}
const main = ["--network", "mainnet", "--checkpoint", boot.root, "--consensus-rpc-url", beacon.url, "--execution-rpc-url", good]

await withNodes("sync", "three periods, then reads and calls", main, async (_n, store) => {
  if (!await settle("zevm_lightSyncStatus", '"synced"', 20)) console.log("not synced")
  await shapes("synced"); await reads("synced")
  const saved = [0, 1].map((i) => existsSync(store(i) + "/checkpoint") ? readFileSync(store(i) + "/checkpoint", "utf8") : "none")
  if (saved[0] !== saved[1]) differ("checkpoint file", "", ...saved)
  // The head moves: a new block, a newer finalized one.
  await mine({ from: A[0], to: A[3], value: "0x9" })
  const s = slotNow()
  chain.final = updateFor(s - 2, await block(12), s - (s % 32) - 32, await block(10)); chain.optimistic = optimistic(s - 1, await block(13))
  if (!await settle("eth_blockNumber", '"0xd"', 30)) console.log("head did not move")
  await shapes("moved"); for (const t of TAGS) await compare("moved", "eth_getBalance", [A[3], t])
})
if (part === "all" || part === "sync") { // Both read the same saved checkpoint.
  const final = chain.final.finalized_header, b = bootstrapFor(Number(final.beacon.slot), await block(10))
  chain.bootstraps.set(b.root, b.data)
  const s = slotNow(); chain.final = updateFor(s - 2, await block(12), Number(final.beacon.slot), await block(10)); chain.optimistic = optimistic(s - 1, await block(13))
  for (const i of [0, 1]) { mkdirSync(`${dir}/cp${cases}-${i}`, { recursive: true }); writeFileSync(`${dir}/cp${cases}-${i}/checkpoint`, b.root.slice(2) + "\n") }
  await withNodes("sync", "saved checkpoint", main.filter((x, i) => x !== "--checkpoint" && main[i - 1] !== "--checkpoint"), async () => {
    if (!await settle("zevm_lightSyncStatus", '"synced"', 20)) console.log("not synced")
    await shapes("saved"); await compare("saved", "eth_getBalance", [A[1], "latest"])
  })
}
// ---- damaged answers ----
const flip = (s) => s.slice(0, -1) + (s.endsWith("0") ? "1" : "0")
const beaconDamage = {
  "bootstrap committee": (p, b) => { if (p.includes("bootstrap")) b.data.current_sync_committee.pubkeys[3] = b.data.current_sync_committee.pubkeys[4]; return b },
  "bootstrap state root": (p, b) => { if (p.includes("bootstrap")) b.data.header.execution.state_root = flip(b.data.header.execution.state_root); return b },
  "genesis root": (p, b) => { if (p === "genesis") b.data.genesis_validators_root = flip(b.data.genesis_validators_root); return b },
  "header slot": (p, b) => { if (p.startsWith("headers/")) b.data.header.message.slot = String(Number(b.data.header.message.slot) + 1); return b },
  "update signature": (p, b) => { if (p === "light_client/updates") b[1].data.sync_aggregate.sync_committee_bits = "0x" + "ff".repeat(64); return b },
  "update next committee": (p, b) => { if (p === "light_client/updates") b[0].data.next_sync_committee.pubkeys.reverse(); return b },
  "finality branch": (p, b) => { if (p.endsWith("finality_update")) b.data.finality_branch[0] = flip(b.data.finality_branch[0]); return b },
  "optimistic from the future": (p, b) => { if (p.endsWith("optimistic_update")) b.data.signature_slot = String(slotNow() + 1000); return b },
  "unknown fork": (p, b) => { if (p.endsWith("optimistic_update")) b.version = "zeta"; return b },
  "missing endpoint": (p, b) => p.endsWith("finality_update") ? null : b
}
for (const [name, damage] of Object.entries(beaconDamage)) {
  const bad = await serveBeacon(P(4), chain, damage), swap = (list) => main.map((x) => x === beacon.url ? list : x)
  await withNodes("beacon", "bad beacon alone: " + name, swap(bad.url), async () => { await sleep(1500); await shapes(name) })
  await withNodes("beacon", "bad beacon first: " + name, swap(bad.url + "," + beacon.url), async () => { if (!await settle("zevm_lightSyncStatus", '"synced"', 15)) console.log("not synced"); await shapes(name) })
  bad.close()
}
await withNodes("beacon", "checkpoint too old", [...main, "--strict-checkpoint-age", "--max-checkpoint-age-seconds", "1000"], async () => { await sleep(1500); await shapes("too old") })
const queryDamage = {
  "transaction value": (m, r) => { if (m === "eth_getBlockByHash" && r.result.transactions[1]?.value) r.result.transactions[1].value = "0x5"; return r },
  "transaction sender": (m, r) => { if (m === "eth_getBlockByHash" && r.result.transactions[1]?.from) r.result.transactions[1].from = A[0]; return r },
  "transaction missing": (m, r) => { if (m === "eth_getBlockByHash") r.result.transactions.pop(); return r },
  "no signature": (m, r) => { if (m === "eth_getBlockByHash" && r.result.transactions[0]?.r) delete r.result.transactions[0].r; return r },
  "withdrawal": (m, r) => { if (m === "eth_getBlockByHash") r.result.withdrawals = [{ index: "0x1", validatorIndex: "0x1", address: A[0], amount: "0x1" }]; return r },
  "uncle": (m, r) => { if (m === "eth_getBlockByHash") r.result.uncles = [word(1)]; return r },
  "size": (m, r) => { if (m === "eth_getBlockByHash") r.result.size = "0x1"; return r },
  "fewer fields": (m, r) => { if (m === "eth_getBlockByHash") { delete r.result.size; for (const t of r.result.transactions) if (t.hash) for (const k of ["from", "hash", "blockHash", "gasPrice", "v"]) if (t.type !== "0x0" && (t.type !== "0x1" || k !== "gasPrice")) delete t[k] } if (m === "eth_getBlockReceipts") for (const x of r.result) for (const k of ["from", "to", "gasUsed", "contractAddress", "type"]) delete x[k]; return r },
  "receipt status": (m, r) => { if (m === "eth_getBlockReceipts") r.result[0].status = "0x0"; return r },
  "receipt gas": (m, r) => { if (m === "eth_getBlockReceipts") r.result[0].gasUsed = "0x1"; return r },
  "receipt log": (m, r) => { if (m === "eth_getBlockReceipts") for (const x of r.result) for (const l of x.logs) l.data = word(77); return r },
  "log index": (m, r) => { if (m === "eth_getBlockReceipts") for (const x of r.result) for (const l of x.logs) l.logIndex = "0x63"; return r },
  "receipt missing": (m, r) => { if (m === "eth_getBlockReceipts") r.result.pop(); return r },
  "no receipts": (m, r) => { if (m === "eth_getBlockReceipts") r.result = null; return r },
  "hint": (m, r) => { if (m.startsWith("eth_getTransaction") && r.result) r.result.transactionIndex = "0x0"; return r },
  "hint pending": (m, r) => { if (m.startsWith("eth_getTransaction") && r.result) r.result.blockHash = null; return r },
  "hint block": (m, r) => { if (m.startsWith("eth_getTransaction") && r.result) r.result.blockNumber = "0xb"; return r },
  "tip": (m, r) => { if (m === "eth_maxPriorityFeePerGas") r.result = "0x7"; return r },
  "tip malformed": (m, r) => { if (m === "eth_maxPriorityFeePerGas") r.result = 7; return r },
  "relayed hash": (m, r) => { if (m === "eth_sendRawTransaction" && r.result) r.result = word(3); return r }
}
const proofDamage = {
  "balance": (m, r) => { if (m === "eth_getProof") r.result.balance = "0x1"; return r },
  "proof node": (m, r) => { if (m === "eth_getProof") r.result.accountProof[0] = flip(r.result.accountProof[0]); return r },
  "no proof": (m, r) => { if (m === "eth_getProof") r.result.accountProof = []; return r },
  "slot value": (m, r) => { if (m === "eth_getProof" && r.result.storageProof[0]) r.result.storageProof[0].value = "0x55"; return r },
  "slot proof missing": (m, r) => { if (m === "eth_getProof") r.result.storageProof = []; return r },
  "code": (m, r) => { if (m === "eth_getCode") r.result = "0x6000"; return r },
  "malformed": (m, r) => { if (m === "eth_getProof") r.result.nonce = 5; return r },
  "upstream error": () => ({ jsonrpc: "2.0", id: 1, error: { code: -32000, message: "no" } }),
  "no result": () => ({ jsonrpc: "2.0", id: 1 }),
  "block header": (m, r) => { if (m === "eth_getBlockByHash") r.result.gasUsed = "0x1"; return r }
}
// Two connections to each node follow the head: three blocks at once, then one. A node asks
// for a new head once per slot, and the head must be of a later slot than the last.
await withNodes("feeds", "subscriptions", main, async () => {
  if (!await settle("zevm_lightSyncStatus", '"synced"', 20)) console.log("not synced")
  const connect = (p) => new Promise((ok, bad) => { const w = new WebSocket(`ws://127.0.0.1:${p}`), got = []; w.onmessage = (m) => got.push(m.data); w.onerror = bad; w.onopen = () => ok({ got, send: (t) => w.send(t), close: () => w.close() }) })
  const pair = async () => [await connect(P(0)), await connect(P(1))], one = await pair(), two = await pair()
  const quiet = async (label) => {
    for (const p of [one, two]) {
      for (let n = -1; n !== p[0].got.length + p[1].got.length;) { n = p[0].got.length + p[1].got.length; await sleep(150) }
      stats.requests++
      const [a, b] = p.map((w) => w.got.splice(0).join("\n"))
      if (a !== b) differ("subscriptions", label, a, b)
      if (label.startsWith("head") && a === "") differ("subscriptions", label, "no notice", "no notice")
    }
  }
  let id = 0, last = slotNow()
  const say = async (p, method, params) => { const t = JSON.stringify({ jsonrpc: "2.0", id: ++id, method, params }); p.forEach((w) => w.send(t)); await quiet(t) }
  for (const p of [["newHeads"], ["logs"], ["logs", { address: store, topics: [null, caller(1)] }], ["logs", { address: A[1] }], ["newPendingTransactions"], ["newPendingTransactions", 5], ["x"], []]) await say(one, "eth_subscribe", p)
  await say(two, "eth_subscribe", ["logs", { topics: [word(1), [caller(2), caller(3)]] }]); await say(two, "eth_chainId", [])
  const advance = async (count) => {
    let n = Number(await send("eth_blockNumber"))
    for (let i = 0; i < count; i++) { await sendTyped(); await mine({ from: A[1], to: store, data: setCall(3, n + i) }) }
    n += count
    while (slotNow() === last) await sleep(200)
    last = slotNow(); chain.optimistic = optimistic(last - 1, await block(n))
    if (!await settle("eth_blockNumber", `"${h(n)}"`, 30)) console.log("head did not move")
    await quiet("head " + n)
  }
  await advance(3); await say(one, "eth_unsubscribe", ["0x2"]); await advance(1)
  for (const w of [...one, ...two]) w.close()
})
const settled = async () => { if (!await settle("zevm_lightSyncStatus", '"synced"', 15)) console.log("not synced") }
await withNodes("queries", "blocks, transactions, receipts, logs, fees and relay", main, async () => { await settled(); await queries("queries", false); await relays("relay") })
for (const [group, name, damage] of [...Object.entries(proofDamage).map((x) => ["execution", ...x]), ...Object.entries(queryDamage).map((x, i) => [i < 10 ? "blocks" : "receipts", ...x])]) {
  if (part !== "all" && part !== group) continue
  const server = createServer((q, r) => { const l = []; q.on("data", (c) => l.push(c)); q.on("end", async () => { const body = Buffer.concat(l).toString(); const reply = JSON.parse(await post(P(2), body))
    if (reply.error) console.log(`note: the execution node refused ${body}: ${JSON.stringify(reply.error)}`)
    r.writeHead(200, { "content-type": "application/json" }).end(JSON.stringify(reply.error ? reply : damage(JSON.parse(body).method, reply))) }) })
  await new Promise((ok) => server.listen(P(5), "127.0.0.1", ok))
  const bad = `http://127.0.0.1:${P(5)}`
  for (const list of [bad, bad + "," + good]) await withNodes(group, `bad execution endpoint${list === bad ? " alone" : " first"}: ${name}`, main.map((x) => x === good ? list : x), async () => {
    await settled()
    if (group !== "execution") { await queries(name, true); if (name.startsWith("relayed")) await relays(name); return }
    for (const t of ["latest", "0xa", "0x5"]) { for (const m of ["eth_getBalance", "eth_getTransactionCount", "eth_getCode"]) for (const a of [A[1], store, "0x00000000000000000000000000000000000000ff"]) await compare(name, m, [a, t]); await compare(name, "eth_getStorageAt", [store, "0x3", t]); await compare(name, "eth_call", [{ to: store, data: word(4) }, t]); await compare(name, "eth_call", [{ to: reader, data: word(3) }, t]) }
  })
  server.close()
}
console.log("SUMMARY " + JSON.stringify(stats))
beacon.close()
rmSync(dir, { recursive: true })
process.exit(stats.different === 0 ? 0 : 1)
