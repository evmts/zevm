// Builds a chain on the reference node, exports it as block RLP, starts both
// executables from the file and compares everything readable, then goes on.
//   node test/chain-import.mjs REFERENCE_BINARY PORT_BINARY BASE_PORT CONFIG...
// Damaged files follow: both must refuse to start, or stop at the same block.
import { spawn } from "node:child_process"
import { mkdtempSync, readFileSync, writeFileSync, rmSync } from "node:fs"
import http from "node:http"
import { A, h, word, STORE, deployer, setCall } from "./scenarios/common.js"
const [ref, port, base, ...configs] = process.argv.slice(2)
const dir = mkdtempSync((process.env.TMPDIR ?? "/tmp") + "/chain-"), P = [Number(base), Number(base) + 1]
const stats = { files: 0, refused: 0, stopped: 0, requests: 0, errors: 0, different: 0, known: 0 }
const post = (p, body) => new Promise((ok, bad) => { const r = http.request({ host: "127.0.0.1", port: p, method: "POST", headers: { "content-type": "application/json", "content-length": Buffer.byteLength(body) } }, (s) => { const l = []; s.on("data", (c) => l.push(c)); s.on("end", () => ok(Buffer.concat(l).toString())) }); r.on("error", bad); r.end(body) })
const rpc = async (p, method, params) => { const r = JSON.parse(await post(p, JSON.stringify({ jsonrpc: "2.0", id: 1, method, params }))); if (r.error) throw new Error(method + " " + JSON.stringify(r.error)); return r.result }
/** Starts a node; resolves to it once it answers, or to null when it exits instead. */
const start = async (bin, p, args) => {
  const n = spawn(bin, ["--host", "127.0.0.1", "--port", String(p), ...args], { stdio: "ignore" })
  for (let i = 0; i < 600 && n.exitCode === null; i++) { try { await post(p, "[]"); return n } catch { await new Promise((ok) => setTimeout(ok, 15)) } }
  if (n.exitCode === null) throw new Error("no answer from " + bin)
  return null
}
const stop = (n) => n === null ? null : new Promise((ok) => { if (n.exitCode !== null) return ok(); n.on("exit", ok); n.kill() })
const compare = async (label, method, params) => {
  const body = JSON.stringify({ jsonrpc: "2.0", id: 1, method, params }), [a, b] = await Promise.all(P.map((p) => post(p, body)))
  stats.requests++
  if (a.includes('"error":')) stats.errors++
  // The reference leaves requestsHash out of the size of a Prague genesis block.
  const plain = (t) => t.replace(/("number":"0x0",.*"size":)"0x[0-9a-f]+"/, "$1 0")
  if (a !== b && a.includes('"requestsHash"') && plain(a) === plain(b)) stats.known++
  else if (a !== b) { stats.different++; let i = 0; while (a[i] === b[i]) i++; console.log(`DIFF ${label} ${method} ${JSON.stringify(params).slice(0, 160)}\n  ref  ${a.slice(Math.max(0, i - 80), i + 200)}\n  port ${b.slice(Math.max(0, i - 80), i + 200)}`) }
  return JSON.parse(a).result
}
async function build(args) {
  const n = await start(ref, P[0], args), send = (method, ...params) => rpc(P[0], method, params)
  let t = Number((await send("eth_getBlockByNumber", "latest", false)).timestamp)
  const at = async (tx) => { await send("evm_setNextBlockTimestamp", h(t += 10)); return tx === null ? send("evm_mine") : send("eth_sendTransaction", tx) }
  const c = "0x5fbdb2315678afecb367f032d93f642f64180aa3"
  for (let i = 0; i < 9; i++) await at(null)
  await at({ from: A[0], data: deployer(STORE), gas: "0x40000", gasPrice: "0x77359400" })
  for (let i = 0; i < 24; i++) await at(i % 4 === 3 ? { from: A[1], to: A[2 + i % 3], value: h(i * 1000), gasPrice: "0x77359400" } : i % 7 === 5 ? null : { from: A[i % 2], to: c, data: setCall(i % 5, i % 3), gas: "0x20000", gasPrice: "0x77359400" })
  await send("evm_setAutomine", false)
  for (let i = 0; i < 12; i++) await send("eth_sendTransaction", { from: A[i % 3], to: i % 2 ? c : A[4], ...(i % 2 ? { data: setCall(i, i) } : { value: h(i) }), gas: "0x20000", gasPrice: "0x77359400" })
  await at(null)
  const head = Number(await send("eth_blockNumber")), blocks = []
  for (let i = 0; i <= head; i++) blocks.push(Buffer.from((await send("debug_getRawBlock", h(i))).slice(2), "hex"))
  await stop(n)
  return blocks
}
async function check(label, args, bytes, deep) {
  writeFileSync(dir + "/chain", bytes)
  const nodes = await Promise.all([ref, port].map((b, i) => start(b, P[i], [...args, "--chain-rlp", dir + "/chain"])))
  stats.files++
  try {
    if (nodes.includes(null)) { stats.refused++; if (nodes[0] !== nodes[1]) { stats.different++; console.log(`DIFF ${label}: ${nodes.map((n) => n === null ? "refused" : "started")}`) } return }
    const ask = (method, ...params) => compare(label, method, params), head = Number(await ask("eth_blockNumber"))
    if (head < deep) stats.stopped++
    for (let i = deep === 0 ? 0 : Math.max(0, head - 3); i <= head; i++) {
      const b = await ask("eth_getBlockByNumber", h(i), true)
      await ask("eth_getBlockReceipts", h(i)); await ask("debug_getRawBlock", h(i)); await ask("eth_getBalance", b.miner, h(i))
      for (const a of A.slice(0, 5)) { await ask("eth_getBalance", a, h(i)); await ask("eth_getTransactionCount", a, h(i)) }
      for (const x of b.transactions) { await ask("eth_getTransactionByHash", x.hash); await ask("eth_getTransactionReceipt", x.hash); await ask("debug_traceTransaction", x.hash, { tracer: "callTracer" }) }
    }
    const c = "0x5fbdb2315678afecb367f032d93f642f64180aa3"
    for (let i = 0; i < 6; i++) await ask("eth_getStorageAt", c, word(i), "latest")
    for (const [m, ...p] of [["eth_getCode", c, "latest"], ["eth_getLogs", { fromBlock: "0x0", toBlock: h(head) }], ["eth_feeHistory", "0x5", "latest", [50]], ["eth_gasPrice"], ["eth_maxPriorityFeePerGas"], ["eth_blobBaseFee"], ["eth_syncing"], ["eth_getProof", c, [word(1)], "latest"], ["eth_call", { to: c, data: setCall(1, 1) }, "latest"], ["eth_estimateGas", { from: A[0], to: c, data: setCall(9, 9) }]]) await ask(m, ...p)
    const t = Number((await ask("eth_getBlockByNumber", "latest", false)).timestamp)
    await ask("evm_setNextBlockTimestamp", h(t + 25)); const x = await ask("eth_sendTransaction", { from: A[0], to: c, data: setCall(1, 9), gas: "0x20000", gasPrice: "0x77359400" })
    if (x) await ask("eth_getTransactionReceipt", x)
    await ask("eth_getBlockByNumber", "latest", true); await ask("zevm_reset"); await ask("eth_blockNumber"); await ask("eth_getBalance", A[0], "latest")
  } finally { await Promise.all(nodes.map(stop)) }
}
for (const config of configs) {
  const args = ["--config", config], name = config.replace(/.*\/|\.json/g, ""), blocks = await build(args), n = blocks.length - 1, all = Buffer.concat(blocks.slice(1))
  const changed = (k, f) => { const b = Buffer.from(blocks[k]); f(b); return b }, from = (list) => Buffer.concat(list), body = blocks.slice(1)
  await check(name + " chain", args, all, 0)
  await check(name + " with genesis", args, from(blocks), n)
  // The state root starts 91 bytes into a header: 3 + 33 + 33 + 21, then its length byte.
  const at = (b) => { const list = (p) => p + 1 + (b[p] > 0xf7 ? b[p] - 0xf7 : 0); return list(list(0)) }
  for (const [label, bytes] of [
    ["empty", Buffer.alloc(0)], ["garbage", Buffer.from("hello")], ["truncated", all.subarray(0, all.length - 5)], ["gap", from([...body.slice(0, 5), ...body.slice(6)])], ["first block missing", from(body.slice(1))],
    ["other genesis", from([changed(0, (b) => { b[at(b) + 100] ^= 1 }), ...body])], ["wrong state root in the last block", from([...body.slice(0, -1), changed(n, (b) => { b[at(b) + 88] ^= 1 })])],
    ["wrong parent", from([...body.slice(0, -1), changed(n, (b) => { b[at(b) + 5] ^= 1 })])], ["wrong receipts root in the last block", from([...body.slice(0, -1), changed(n, (b) => { b[at(b) + 33 * 4 + 21 + 5] ^= 1 })])], ["trailing byte", from([all, Buffer.from([1])])], ["string item", from([all, Buffer.from([0x83, 1, 2, 3])])], ["empty list", from([all, Buffer.from([0xc0])])]
  ]) await check(name + " " + label, args, bytes, n)
}
rmSync(dir, { recursive: true })
console.log("SUMMARY " + JSON.stringify(stats))
process.exit(stats.different === 0 && stats.files > 0 ? 0 : 1)
