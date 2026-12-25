// Head-to-head block import: the same payloads into two client executables.
//   node bench/import.mjs REFERENCE_BINARY PORT_BINARY [RUNS] [WORKLOAD...]
// The reference builds each chain from its pool. Every payload then goes to
// both clients once, and all replies and the final state proof must be equal
// before anything is timed. A timed run is a fresh process: "cold" is the first
// block after start-up, "warm" the blocks after the first five. Runs alternate
// between the clients. Time is measured around engine_newPayloadV3 plus
// engine_forkchoiceUpdatedV3 over loopback HTTP, so both carry the same transport.
import { execFileSync, spawn } from "node:child_process"
import { mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs"
import { createHmac } from "node:crypto"
import http from "node:http"
import { secp256k1 } from "@noble/curves/secp256k1.js"
import { keccak_256 } from "@noble/hashes/sha3.js"
import { raw } from "../test/scenarios/tx.js"
const [ref, port, runsArg, ...only] = process.argv.slice(2)
const RUNS = Number(runsArg ?? 7), BLOCKS = 25, SENDERS = 100, secret = "22".repeat(32), Z = "0x" + "00".repeat(32)
if (!Number.isSafeInteger(RUNS) || RUNS < 1 || !ref || !port) throw new Error("expected two binaries and a positive run count")
const dir = mkdtempSync((process.env.TMPDIR ?? "/tmp") + "/bench-")
writeFileSync(dir + "/jwt", secret)
const b64 = (s) => Buffer.from(s).toString("base64url"), agent = new http.Agent({ keepAlive: true, maxSockets: 1 })
const token = () => { const t = b64('{"alg":"HS256","typ":"JWT"}') + "." + b64(JSON.stringify({ iat: Math.floor(Date.now() / 1000) })); return t + "." + createHmac("sha256", Buffer.from(secret, "hex")).update(t).digest("base64url") }
const post = (p, body) => new Promise((ok, bad) => { const r = http.request({ host: "127.0.0.1", port: p, method: "POST", agent, headers: { "content-type": "application/json", authorization: "Bearer " + token(), "content-length": Buffer.byteLength(body) } }, (s) => { const l = []; s.on("data", (c) => l.push(c)); s.on("end", () => ok(Buffer.concat(l).toString())) }); r.on("error", bad); r.end(body) })
const text = (method, params) => JSON.stringify({ jsonrpc: "2.0", id: 1, method, params })
const call = async (p, method, params) => { const r = JSON.parse(await post(p, text(method, params))); if (r.error) throw new Error(method + " " + JSON.stringify(r.error) + " for " + text(method, params).slice(0, 600)); return r.result }
const keys = Array.from({ length: SENDERS }, (_, i) => Buffer.from(keccak_256(Buffer.from("bench" + i))).toString("hex"))
const addresses = keys.map((k) => "0x" + Buffer.from(keccak_256(secp256k1.getPublicKey(Buffer.from(k, "hex"), false).slice(1)).slice(12)).toString("hex"))
// ---- contracts: a tiny assembler, @name marks and [name] pushes a label ----
const OPS = { ADD: 1, MUL: 2, SUB: 3, MULMOD: 9, LT: 0x10, GT: 0x11, ISZERO: 0x15, XOR: 0x18, SHR: 0x1c, KECCAK: 0x20, CALLER: 0x33, CALLDATALOAD: 0x35, CALLDATASIZE: 0x36, POP: 0x50, MLOAD: 0x51, MSTORE: 0x52, SLOAD: 0x54, SSTORE: 0x55, JUMP: 0x56, JUMPI: 0x57, JUMPDEST: 0x5b, DUP1: 0x80, DUP2: 0x81, DUP3: 0x82, SWAP1: 0x90, SWAP2: 0x91, LOG3: 0xa3, STOP: 0, REVERT: 0xfd, RETURN: 0xf3 }
function assemble(src) {
  const out = [], labels = {}, fix = []
  for (const t of src.trim().split(/\s+/)) {
    if (t[0] === "@") { labels[t.slice(1)] = out.length; out.push(0x5b) }
    else if (t[0] === "[") { out.push(0x61, 0, 0); fix.push([out.length - 2, t.slice(1, -1)]) }
    else if (t in OPS) out.push(OPS[t])
    else { let x = BigInt(t).toString(16); if (x.length % 2) x = "0" + x; out.push(0x5f + x.length / 2, ...Buffer.from(x, "hex")) }
  }
  for (const [i, n] of fix) { out[i] = labels[n] >> 8; out[i + 1] = labels[n] & 255 }
  return "0x" + Buffer.from(out).toString("hex")
}
// transfer(address,uint256) with Solidity's storage layout (balances in slot 0) and the ERC-20 Transfer event.
const TOKEN = assemble(`0 CALLDATALOAD 224 SHR 0xa9059cbb XOR [bad] JUMPI
  CALLER 0 MSTORE 0 32 MSTORE 64 0 KECCAK DUP1 SLOAD 36 CALLDATALOAD DUP1 DUP3 LT [bad] JUMPI
  SWAP1 SUB SWAP1 SSTORE 4 CALLDATALOAD 0 MSTORE 64 0 KECCAK DUP1 SLOAD 36 CALLDATALOAD ADD SWAP1 SSTORE
  36 CALLDATALOAD 0 MSTORE 4 CALLDATALOAD CALLER 0xddf252ad1be2c89b69c2b068fc378daa952ba7f163c4a11628f55a4df523b3ef 32 0 LOG3
  1 0 MSTORE 32 0 RETURN @bad 0 0 REVERT`)
// Rounds of 256-bit arithmetic, memory and hashing; the count is calldata[0:32]. The result is stored.
const WORK = assemble(`0 CALLDATALOAD 7 @loop
  DUP1 MUL 0x100000001b3 ADD DUP1 0xfffffffffffffffffffffffffffffffebaaedce6af48a03bbfd25e8cd0364141 SWAP1 DUP1 MULMOD
  DUP1 0 MSTORE DUP1 32 MSTORE 64 0 KECCAK XOR
  SWAP1 1 SWAP1 SUB SWAP1 DUP2 [loop] JUMPI
  0 SSTORE POP STOP`)
const TOKEN_AT = "0x" + "70".repeat(20), WORK_AT = "0x" + "77".repeat(20)
const word = (x) => BigInt(x).toString(16).padStart(64, "0")
const slotOf = (a) => "0x" + Buffer.from(keccak_256(Buffer.from(word(a) + word(0), "hex"))).toString("hex")
const genesis = { config: { chainId: 31337 }, timestamp: "0x64", gasLimit: "0x1c9c380", difficulty: "0x0", baseFeePerGas: "0x3b9aca00", alloc: { ...Object.fromEntries(addresses.map((a) => [a, { balance: "0xd3c21bcecceda1000000" }])), [TOKEN_AT]: { balance: "0x0", code: TOKEN, storage: Object.fromEntries(addresses.map((a) => [slotOf(a), "0x" + word(10n ** 24n)])) }, [WORK_AT]: { balance: "0x0", code: WORK } } }
writeFileSync(dir + "/g", JSON.stringify(genesis))
const NEVER = "18446744073709551615"
writeFileSync(dir + "/c", readFileSync(new URL("../test/configs/cancun.json", import.meta.url)))
void NEVER
/** Transactions of block `b`: [sender, transaction fields]. */
const fresh = (b, i) => "0x" + Buffer.from(keccak_256(Buffer.from(b + "/" + i))).toString("hex").slice(0, 40)
const pays = (b, n) => Array.from({ length: n }, (_, i) => [i % SENDERS, { to: i % 2 ? fresh(b, i) : addresses[(i * 7) % SENDERS], value: 1000 + i, gas: 21000 }])
const tokens = (b, n) => Array.from({ length: n }, (_, i) => [i % SENDERS, { to: TOKEN_AT, gas: 80000, data: "0xa9059cbb" + word(i % 3 ? fresh(b, i) : addresses[(i * 11) % SENDERS]) + word(5 + i) }])
const works = (b, n, rounds) => Array.from({ length: n }, (_, i) => [(b * 3 + i) % SENDERS, { to: WORK_AT, gas: 3000000, data: "0x" + word(rounds) }])
const WORKLOADS = {
  empty: () => [],
  transfers: (b) => pays(b, 200),
  token: (b) => tokens(b, 200),
  compute: (b) => works(b, 5, 8000),
  mixed: (b) => [...pays(b, 80), ...tokens(b, 100), ...works(b, 2, 4000)]
}
if (only.some((x) => !Object.hasOwn(WORKLOADS, x))) throw new Error("unknown workload")
const running = new Set()
// CPU and RSS are read outside the timed section. macOS exposes both through ps.
const hz = process.platform === "linux" ? Number(execFileSync("getconf", ["CLK_TCK"])) : null
function usage(pid) {
  if (hz) {
    const stat = readFileSync(`/proc/${pid}/stat`, "utf8").split(") ")[1].split(" ")
    const rss = Number(/VmRSS:\s+(\d+)/.exec(readFileSync(`/proc/${pid}/status`, "utf8"))[1])
    return { rss: rss / 1024, cpu: (Number(stat[11]) + Number(stat[12])) * 1000 / hz }
  }
  const [rss, time] = execFileSync("ps", ["-p", String(pid), "-o", "rss=,time="], { encoding: "utf8" }).trim().split(/\s+/)
  const cpu = time.split(":").reduce((seconds, part) => seconds * 60 + Number(part), 0) * 1000
  if (!Number.isFinite(cpu) || !(Number(rss) > 0)) throw new Error("unrecognized process counters")
  return { rss: Number(rss) / 1024, cpu }
}
process.on("exit", () => { for (const n of running) n.kill("SIGKILL"); rmSync(dir, { recursive: true, force: true }) })
async function start(binary, p) {
  const at = performance.now(), n = spawn(binary, ["--host", "127.0.0.1", "--port", String(p), "--engine-port", String(p + 1), "--genesis", dir + "/g", "--config", dir + "/c", "--authrpc.jwtsecret", dir + "/jwt", "--mining", "manual"], { stdio: ["ignore", process.env.LOG ? 1 : "ignore", "ignore"] })
  running.add(n); n.on("exit", () => running.delete(n))
  for (;;) { try { await post(p, "[]"); await post(p + 1, "[]"); break } catch { await new Promise((ok) => setTimeout(ok, 2)) } if (n.exitCode !== null || performance.now() - at > 20000) throw new Error("no start: " + binary) }
  return { ready: performance.now() - at, port: p, pid: n.pid, stop: () => new Promise((ok) => { n.on("exit", ok); n.kill() }) }
}
const fcu = (h) => text("engine_forkchoiceUpdatedV3", [{ headBlockHash: h, safeBlockHash: Z, finalizedBlockHash: Z }, null])
async function buildChain(make) {
  const n = await start(ref, 19401), nonces = Array(SENDERS).fill(0), out = []
  let head = (await call(n.port, "eth_getBlockByNumber", ["0x0", false])).hash, gas = 0, count = 0
  for (let b = 0; b < BLOCKS; b++) {
    for (const [s, f] of make(b)) await call(n.port, "eth_sendRawTransaction", [raw(2, keys[s], { ...f, nonce: nonces[s]++, maxFee: 1e11, tip: 1e9 })])
    const id = (await call(n.port + 1, "engine_forkchoiceUpdatedV3", [{ headBlockHash: head, safeBlockHash: Z, finalizedBlockHash: Z }, { timestamp: "0x" + (112 + 12 * b).toString(16), prevRandao: Z, suggestedFeeRecipient: "0x" + "fe".repeat(20), withdrawals: [], parentBeaconBlockRoot: Z }])).payloadId
    const { executionPayload: p } = await call(n.port + 1, "engine_getPayloadV3", [id])
    if (p.transactions.length !== make(b).length) throw new Error(`block ${b}: ${p.transactions.length} of ${make(b).length} transactions`)
    head = p.blockHash; gas += Number(p.gasUsed); count += p.transactions.length
    out.push({ send: text("engine_newPayloadV3", [p, [], Z]), move: fcu(head) })
    for (const x of [out[b].send, out[b].move]) { const r = await post(n.port + 1, x); if (!r.includes('"VALID"')) throw new Error("the reference refuses its own block: " + r) }
  }
  await n.stop()
  return { blocks: out, gas: gas / BLOCKS, txs: count / BLOCKS }
}
async function replies(binary, chain) {
  const n = await start(binary, 19401), out = []
  for (const b of chain.blocks) out.push(await post(n.port + 1, b.send), await post(n.port + 1, b.move))
  out.push(await post(n.port, text("eth_getBlockByNumber", ["latest", true])), await post(n.port, text("eth_getProof", [TOKEN_AT, [slotOf(addresses[1])], "latest"])), await post(n.port, text("eth_getBlockReceipts", ["latest"])))
  await n.stop()
  return out
}
async function timed(binary, chain, expected) {
  const n = await start(binary, 19401), ms = [], first = usage(n.pid).cpu
  for (const [i, b] of chain.blocks.entries()) {
    const a = performance.now()
    const send = await post(n.port + 1, b.send), move = await post(n.port + 1, b.move)
    ms.push(performance.now() - a)
    if (send !== expected[i * 2] || move !== expected[i * 2 + 1]) throw new Error("unexpected reply in timed block " + i)
  }
  const last = usage(n.pid)
  const r = { ready: n.ready, cold: ms[0], warm: ms.slice(5), rss: last.rss, cpu: (last.cpu - first) / BLOCKS }
  await n.stop()
  return r
}
const sorted = (l) => [...l].sort((a, b) => a - b), at = (l, q) => { const s = sorted(l), i = (s.length - 1) * q, f = Math.floor(i); return s[f] + (s[Math.min(f + 1, s.length - 1)] - s[f]) * (i - f) }
const cell = (l) => `${at(l, 0.5).toFixed(2)} [${at(l, 0.25).toFixed(2)}–${at(l, 0.75).toFixed(2)}]`
console.log(`${RUNS} runs per client, ${BLOCKS} blocks per run; milliseconds as median [quartiles]`)
console.log("| workload | tx/block | Mgas/block | client | cold block | warm block | warm Mgas/s | CPU/block | ready | RSS MiB |\n|---|---|---|---|---|---|---|---|---|---|")
let fault = false
for (const [name, make] of Object.entries(WORKLOADS)) {
  if (only.length && !only.includes(name)) continue
  const chain = await buildChain(make), a = await replies(ref, chain), b = await replies(port, chain)
  const refused = [...a.slice(0, 2 * BLOCKS), ...b.slice(0, 2 * BLOCKS)].findIndex((x) => !x.includes('"VALID"'))
  if (refused >= 0) console.log("reply " + refused + ": " + [...a.slice(0, 2 * BLOCKS), ...b.slice(0, 2 * BLOCKS)][refused].slice(0, 300))
  if (a.some((x, i) => x !== b[i]) || a.slice(0, 2 * BLOCKS).some((x) => !x.includes('"VALID"'))) { fault = true; console.log(`${name}: outputs differ at reply ${a.findIndex((x, i) => x !== b[i])}; not timed\n${a.find((x, i) => x !== b[i])?.slice(0, 300)}\n${b.find((x, i) => x !== a[i])?.slice(0, 300)}`); continue }
  const got = { zig: [], vibelang: [] }
  for (let i = 0; i < RUNS; i++) for (const k of i % 2 ? ["vibelang", "zig"] : ["zig", "vibelang"]) got[k].push(await timed(k === "zig" ? ref : port, chain, a))
  for (const [k, l] of Object.entries(got)) {
    const warm = l.flatMap((r) => r.warm)
    console.log(`| ${name} | ${chain.txs} | ${(chain.gas / 1e6).toFixed(2)} | ${k} | ${cell(l.map((r) => r.cold))} | ${cell(warm)} | ${(chain.gas / 1e3 / at(warm, 0.5)).toFixed(0)} | ${at(l.map((r) => r.cpu), 0.5).toFixed(1)} | ${cell(l.map((r) => r.ready))} | ${at(l.map((r) => r.rss), 0.5).toFixed(0)} |`)
  }
}
process.exit(fault ? 1 : 0)
