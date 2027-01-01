// Random sequences of calls that change the node, one at a time; every reply and the state after it must be the same.
//   node test/state-fuzz.mjs REFERENCE_BINARY PORT_BINARY BASE_PORT [SEED] [STEPS] [CONFIG]
import { spawn } from "node:child_process"
import { mkdtempSync, rmSync } from "node:fs"
import { resolve } from "node:path"
import { checkProof } from "./proof.mjs"

const binaries = process.argv.slice(2, 4).map((x) => resolve(x)), base = Number(process.argv[4]), seed = Number(process.argv[5] ?? 1), steps = Number(process.argv[6] ?? 4000), dir = mkdtempSync((process.env.TMPDIR ?? "/tmp") + "/state-"), stats = { seed, steps: 0, ok: 0, errors: 0, blocks: 0, different: 0, referenceReplay: 0, clock: 0 }
let nodes = [], state = seed * 2654435761 >>> 0
for (const s of ["SIGTERM", "SIGINT"]) process.on(s, () => process.exit(1))
process.on("exit", () => { for (const n of nodes) n.kill("SIGKILL") })
const rnd = (n) => { state ^= state << 13; state >>>= 0; state ^= state >>> 17; state ^= state << 5; state >>>= 0; return state % n }, pick = (l) => l[rnd(l.length)]
const post = async (port, method, params) => (await fetch("http://127.0.0.1:" + port, { method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify({ jsonrpc: "2.0", id: 1, method, params }) })).text()
const both = (method, params = []) => Promise.all([post(base, method, params), post(base + 1, method, params)])
{
  nodes = [0, 1].map((i) => spawn(binaries[i], ["--port", String(base + i), ...(process.argv[7] === undefined ? [] : ["--config", resolve(process.argv[7])])], { cwd: dir, stdio: "ignore", env: { PATH: process.env.PATH, HOME: dir } }))
  for (let k = 0; ; k++) { try { await both("eth_chainId"); break } catch (e) { if (k > 300) throw e; await new Promise((ok) => setTimeout(ok, 20)) } }
  const h = (await both("eth_getBlockByNumber", ["0x0", false])).map((r) => r.match(/"hash":"(0x[0-9a-f]+)"/)[1])
  if (h[0] !== h[1]) throw new Error("genesis mismatch")
}
const A = ["0xf39fd6e51aad88f6f4ce6ab8827279cfffb92266", "0x70997970c51812dc3a010c7d01b50e0d17dc79c8", "0x3c44cdddb6a900fa2b585dd299e03d12fa4293bc"], OTHER = ["0x00000000000000000000000000000000000000bb", "0x0000000000000000000000000000000000000004", "0x5fbdb2315678afecb367f032d93f642f64180aa3", "0xe7f1725e7734ce288f8367e1bb143e90bb3f0512", "0x8464135c8f25da09e49bc8782676a84730c318bc"]
const CODES = ["0x", "0x600035600155600154600052600160006020a160206000f3", "0x60006000600060006000335af1600055", "0x33ff", "0x30ff", "0x60006000fd", "0xfe", "0x4360005542600155446002553a600355", "0x600054600101600055", "0x6000600055"], INIT = CODES.map((c) => { const b = c.slice(2); return "0x60" + (b.length / 2).toString(16).padStart(2, "0") + "80600b6000396000f3" + b })
const any = () => pick(rnd(3) ? A : OTHER), H = (n) => "0x" + n.toString(16), odd = (good) => rnd(14) ? good : pick([null, "0x", "0x01", -1, 1.5, "x", {}, [], "0xffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff", true]), num = () => odd(pick([H(rnd(10)), H(rnd(1000000)), rnd(50), "0xffffffffffffffff"])), wei = () => odd(pick(["0x0", "0x1", "0xde0b6b3a7640000", H(rnd(2 ** 30)), "0x21e19e0c9bab2400000"])), slot = () => odd(rnd(2) ? "0x0" : "0x" + H(rnd(4)).slice(2).padStart(64, "0")), word = () => odd("0x" + H(rnd(2 ** 30)).slice(2).padStart(64, "0"))
let hashes = ["0x" + "11".repeat(32)], ids = ["0x1"], filters = ["0x1"], blocks = ["0x" + "22".repeat(32)]
const tx = () => { const t = { from: odd(rnd(10) ? pick(A) : any()) }; if (rnd(5)) t.to = odd(any()); if (t.to === undefined || !rnd(4)) t.data = odd(pick(rnd(4) ? INIT : CODES)); if (rnd(2)) t.value = wei(); if (rnd(3)) t.gas = odd(pick(["0x5208", "0x186a0", "0x30d40", "0xf4240"])); const f = rnd(4); if (f === 0) t.gasPrice = pick(["0x77359400", "0xb2d05e00", "0x1", "0x0"]); if (f === 1) { t.maxFeePerGas = pick(["0xb2d05e00", "0x1"]); t.maxPriorityFeePerGas = pick(["0x1", "0x3b9aca00", "0xb2d05e01"]) } if (!rnd(6)) t.nonce = H(rnd(12)); return t }
const CALLS = [["eth_sendTransaction", () => [tx()], 14], ["PRE_mine", () => pick([[], [H(rnd(4))], [H(rnd(3)), H(rnd(20))], [num()]]), 4], ["evm_mine", () => pick([[], [], [num()], [{}], [{ blocks: rnd(4) }]]), 3], ["PRE_setBalance", () => [any(), wei()], 3], ["PRE_setNonce", () => [any(), num()], 1], ["PRE_setCode", () => [pick(OTHER), odd(pick(CODES))], 3], ["PRE_setStorageAt", () => [any(), slot(), word()], 3], ["zevm_deal", () => [any(), wei()], 1], ["zevm_addBalance", () => [any(), wei()], 1], ["zevm_getAccount", () => [any()], 1],
  ["evm_snapshot", () => [], 3], ["evm_revert", () => [odd(pick(ids))], 2], ["evm_setAutomine", () => [odd(rnd(3) > 0)], 2], ["PRE_impersonateAccount", () => [any()], 1], ["PRE_stopImpersonatingAccount", () => [any()], 1], ["PRE_setCoinbase", () => [any()], 1], ["PRE_setPrevRandao", () => [word()], 1], ["PRE_setNextBlockBaseFeePerGas", () => [pick(["0x1", "0x3b9aca00", "0x0", "0x59682f00"])], 1], ["evm_setBlockGasLimit", () => [odd(pick(["0x1c9c380", "0x30d40", "0xe4e1c0"]))], 1], ["PRE_dropTransaction", () => [odd(pick(hashes))], 1], ["zevm_dropAllTransactions", () => [], 1], ["zevm_removePoolTransactions", () => [any()], 1], ["PRE_setMinGasPrice", () => [pick(["0x0", "0x1", "0x77359400"])], 1], ["zevm_mineDetailed", () => [H(rnd(3))], 1],
  ["eth_newFilter", () => [pick([{}, { address: any() }, { fromBlock: "0x0" }, { fromBlock: num(), toBlock: "latest" }, { topics: [null] }])], 1], ["eth_newBlockFilter", () => [], 1], ["eth_newPendingTransactionFilter", () => [], 1], ["eth_getFilterChanges", () => [odd(pick(filters))], 3], ["eth_getFilterLogs", () => [pick(filters)], 1], ["eth_uninstallFilter", () => [pick(filters)], 1],
  ["eth_getTransactionReceipt", () => [odd(pick(hashes))], 3], ["eth_getTransactionByHash", () => [pick(hashes)], 3], ["debug_traceTransaction", () => [pick(hashes), pick([{}, { tracer: "callTracer" }, { tracer: "prestateTracer" }, { tracer: "prestateTracer", tracerConfig: { diffMode: true } }])], 3], ["debug_traceBlockByNumber", () => [pick(["latest", H(rnd(20))]), pick([{}, { tracer: "callTracer" }])], 1], ["debug_traceBlockByHash", () => [pick(blocks), { tracer: "callTracer" }], 1], ["eth_getBlockReceipts", () => [pick(["latest", H(rnd(20)), pick(blocks)])], 2], ["eth_getBlockByNumber", () => [pick(["pending", H(rnd(20))]), rnd(2) > 0], 2], ["eth_getBlockByHash", () => [pick(blocks), true], 1], ["eth_getLogs", () => [pick([{ fromBlock: "0x0" }, { blockHash: pick(blocks) }, { fromBlock: H(rnd(9)), toBlock: H(rnd(20)), address: any() }])], 2], ["eth_getProof", () => [any(), [word()], pick(["latest", H(rnd(20))])], 1], ["txpool_content", () => [], 1], ["txpool_inspect", () => [], 1], ["eth_getBalance", () => [any(), pick(["pending", { blockNumber: H(rnd(20)) }, { blockHash: pick(blocks) }])], 1], ["eth_feeHistory", () => [H(rnd(5)), "latest", [10, 90]], 1], ["eth_estimateGas", () => [tx()], 1], ["eth_fillTransaction", () => [tx()], 1], ["zevm_dumpState", () => [], 1]]
const LIST = CALLS.flatMap(([m, p, w]) => Array(w).fill([m, p])), trail = []
/** Storage keys and accounts of a state dump have no fixed order, and Zig keeps zero slots. */
const sorted = (v) => Array.isArray(v) ? v.map(sorted) : v !== null && typeof v === "object" ? Object.fromEntries(Object.keys(v).sort().filter((k) => !/^0x0+$/.test(String(v[k]))).map((k) => [k, sorted(v[k])])) : v
const dump = (t) => { const hex = JSON.parse(t).result; return typeof hex === "string" ? JSON.stringify(sorted(JSON.parse(Buffer.from(hex.slice(2), "hex").toString()))) : t }
let shown = 0
async function check(method, params) {
  let [x, y] = await both(method, params)
  if (x !== y && method.endsWith("dumpState")) { x = dump(x); y = dump(y) }
  if (x === y) return x
  if (method === "zevm_getAccount" && JSON.stringify(sorted(JSON.parse(x))) === JSON.stringify(sorted(JSON.parse(y)))) return x
  if ((method === "eth_getProof" || method === "eth_getBalance") && y.includes('"result"')) {
    // Classify the replay discrepancy only if both nodes agree on the exact
    // block and an independent MPT verifier accepts the port's entire proof.
    // Reference discrepancies still fail this differential test.
    const at = params.at(-1)
    const [a, b] = (await both(at.blockHash ? "eth_getBlockByHash" : "eth_getBlockByNumber", [at.blockHash ?? at.blockNumber ?? at, false])).map((r) => JSON.parse(r).result)
    if (a && b && a.hash === b.hash && a.stateRoot === b.stateRoot) {
      const query = method === "eth_getProof" ? params : [params[0], [], at]
      const [ref, port] = (await both("eth_getProof", query)).map((r) => JSON.parse(r))
      if (port.result) {
        await checkProof(b, params[0], port.result)
        if (method === "eth_getBalance" && port.result.balance !== JSON.parse(y).result) throw new Error("balance differs from proof")
        let refFailed = ref.error?.code === -32603
        if (ref.result) {
          try { await checkProof(a, params[0], ref.result) } catch { refFailed = true }
        }
        if (refFailed) {
          if (++stats.referenceReplay <= 3) console.log("REPLAY step " + stats.steps + " " + method + " at " + a.number + " root " + a.stateRoot)
          return x
        }
      }
    }
  }
  const [s, t] = [x, y].map((r) => Number(r.match(/"timestamp":"(0x[0-9a-f]+)"/)?.[1]))
  if (Math.abs(s - t) === 1) stats.clock++
  let i = 0; while (x[i] === y[i]) i++
  stats.different++
  const cut = (t) => t.length < 400 ? t : t.slice(Math.max(0, i - 120), i + 220)
  if (shown++ < 8) console.log(`DIFF step ${stats.steps} ${method} ${JSON.stringify(params)}\n  ref  ${cut(x)}\n  port ${cut(y)}\n  after ${trail.slice(-6).join(" ; ")}`)
  return null
}
// The first block of every sequence is in 2100. Later automatic blocks use
// parent + 1, independent of the wall clock, including after a snapshot revert.
await check("zevm_setBlockTimestampInterval", [7])
await check("evm_setNextBlockTimestamp", [4102444800])
const first = JSON.parse(await check("evm_snapshot", [])).result
for (let root = first; stats.steps < steps && shown < 8;) {
  for (let i = 0; i < 60 && stats.steps < steps && shown < 8; i++) {
    const [name, make] = pick(LIST), method = name.replace("PRE_", pick(["zevm_", "anvil_", "hardhat_"])), params = make()
    stats.steps++
    const r = await check(method, params); trail.push(method + " " + JSON.stringify(params)); if (r === null) continue
    const v = JSON.parse(r)
    if (v.error !== undefined) { stats.errors++; continue }
    stats.ok++
    if (method === "eth_sendTransaction") hashes.push(v.result); else if (method === "evm_snapshot") ids.push(v.result); else if (/^eth_new/.test(method)) filters.push(v.result)
    hashes = hashes.slice(-8); ids = ids.slice(-3); filters = filters.slice(-5)
    const head = await check("eth_getBlockByNumber", ["latest", true]), b = head === null ? null : JSON.parse(head).result
    if (b !== null && !blocks.includes(b.hash)) { blocks.push(b.hash); blocks = blocks.slice(-6); stats.blocks++ }
    await check("txpool_status", [])
  }
  // Every sequence starts from the first state.
  await check("evm_revert", [root]); root = JSON.parse(await check("evm_snapshot", [])).result; ids = [root + "0"]
  await check("evm_setAutomine", [true]); await check("evm_setBlockGasLimit", ["0x1c9c380"])
}
if (stats.ok < stats.steps / 3 || stats.blocks < stats.steps / 30 || stats.clock > stats.steps / 300) { stats.different++; console.log("the calls are not varied enough") }
console.log("SUMMARY " + JSON.stringify(stats))
rmSync(dir, { recursive: true, force: true })
process.exit(stats.different === 0 && stats.referenceReplay === 0 ? 0 : 1)
