// Sends one request sequence to two nodes and compares every response text.
//   node test/differential.mjs REFERENCE_URL PORT_URL [scenario ...]
// Both nodes must be fresh, with equal options. Values that depend on the
// clock are fixed by the scenarios with setNextBlockTimestamp / setTime.
import { readFileSync, readdirSync } from "node:fs"
import { createHmac } from "node:crypto"
import http from "node:http"
const [ref, port, ...only] = process.argv.slice(2)
// With ENGINE="REFERENCE_URL PORT_URL" and JWT=HEX, engine_* calls go to those
// listeners and only the engine scenarios run (nodes with an Engine API serve no
// zevm_reset, so both must start from one genesis file).
const engine = process.env.ENGINE?.split(" ") ?? null
const b64 = (s) => Buffer.from(s).toString("base64url")
export function token(claims = { iat: Math.floor(Date.now() / 1000) }, header = { alg: "HS256", typ: "JWT" }, key = process.env.JWT) {
  const text = b64(JSON.stringify(header)) + "." + b64(JSON.stringify(claims))
  return text + "." + createHmac("sha256", Buffer.from(key, "hex")).update(text).digest("base64url")
}
const agent = new http.Agent({ keepAlive: true, maxSockets: 1 })
export function post(url, body, extra = {}) {
  return new Promise((ok, bad) => {
    const r = http.request(url, { method: "POST", agent, headers: { "content-type": "application/json", "content-length": Buffer.byteLength(body), ...extra } }, (res) => {
      const parts = []; res.on("data", (c) => parts.push(c)); res.on("end", () => ok({ status: res.statusCode, text: Buffer.concat(parts).toString() }))
    })
    r.on("error", bad); r.end(body)
  })
}
const stats = { requests: 0, errors: 0, different: 0, normalized: 0, known: 0 }
/**
 * The Zig node prints account storage in hash-map order and keeps slots it has
 * set to zero. Neither is defined behaviour, so these three methods compare
 * with sorted slots and without zero slots; each such use is counted.
 */
const STORAGE_MAPS = new Set(["zevm_getAccount", "zevm_dumpState", "anvil_dumpState"])
function sortStorage(a) { a.storage = Object.fromEntries(Object.entries(a.storage).filter(([, v]) => BigInt(v) !== 0n).sort(([x], [y]) => x < y ? -1 : 1)); return a }
function normalize(text) {
  const r = JSON.parse(text)
  if (r.result === undefined) return text
  if (typeof r.result === "string") { const d = JSON.parse(Buffer.from(r.result.slice(2), "hex")); Object.values(d.accounts).forEach(sortStorage); r.result = d }
  else sortStorage(r.result)
  return JSON.stringify(r)
}
let id = 0
const wide = Number(process.env.SHOW ?? 700)
/** From newPayloadV3 on, null withdrawals are invalid parameters; the Zig node fails with an internal error. */
const knownNullWithdrawals = (method, params, a, b) => /^engine_newPayloadV[345]$/.test(method) && params[0]?.withdrawals === null && a.includes('"code":-32603') && b.includes('"code":-32602')
const show = (s) => s.length > wide ? s.slice(0, wide) + "…(" + s.length + ")" : s
function firstDiff(a, b) { let i = 0; while (i < a.length && a[i] === b[i]) i++; return i }
/** Sends raw text or a [method, params] pair; returns the reference result. */
export async function both(method, params) {
  const body = params === undefined && !/^\w+_\w+$/.test(method) ? method : JSON.stringify({ jsonrpc: "2.0", id: ++id, method, params })
  const to = engine !== null && String(method).startsWith("engine_") ? engine : [ref, port]
  const auth = to === engine ? { authorization: "Bearer " + token() } : {}
  const [a, b] = [await post(to[0], body, auth), await post(to[1], body, auth)]
  stats.requests++
  if (process.env.TRACE) console.log(show(body).slice(0, 300) + "\n  = " + a.text.slice(0, 300))
  let parsed; try { parsed = JSON.parse(a.text) } catch { parsed = null }
  if (parsed?.error) stats.errors++
  if (a.text !== b.text && STORAGE_MAPS.has(method)) { stats.normalized++; a.text = normalize(a.text); b.text = normalize(b.text) }
  if (a.text !== b.text && knownNullWithdrawals(method, params, a.text, b.text)) stats.known++
  else if (a.status !== b.status || a.text !== b.text) {
    stats.different++
    const at = process.env.SHOW ? 0 : Math.max(0, firstDiff(a.text, b.text) - 60)
    console.log(`DIFF ${current} ${show(body).slice(0, process.env.SHOW ? 5000 : 400)}\n  ref  ${a.status} …${show(a.text.slice(at))}\n  port ${b.status} …${show(b.text.slice(at))}`)
  }
  return parsed?.result
}
/** Compares text a scenario collected itself, such as WebSocket messages. */
export function report(label, a, b) {
  stats.requests++
  if (a === b) return
  stats.different++
  console.log(`DIFF ${current} ${label}\n  ref  0 ${show(a.slice(Math.max(0, firstDiff(a, b) - 60)))}\n  port 0 ${show(b.slice(Math.max(0, firstDiff(a, b) - 60)))}`)
}
/** One raw request to both Engine listeners: status and body must agree. */
export async function engineHttp(label, body, headers) {
  const [a, b] = [await post(engine[0], body, headers), await post(engine[1], body, headers)]
  stats.requests++
  if (a.status === b.status && a.text === b.text) return a.status
  stats.different++
  console.log(`DIFF ${current} http ${label}\n  ref  ${a.status} ${show(a.text)}\n  port ${b.status} ${show(b.text)}`)
}
export async function all(...calls) { const out = []; for (const [m, p] of calls) out.push(await both(m, p)); return out }
/** Genesis takes the wall clock: reset both nodes until they start in the same second. */
async function alignClocks() {
  const ask = async (url, method, params) => JSON.parse((await post(url, JSON.stringify({ jsonrpc: "2.0", id: 0, method, params }))).text).result
  for (let i = 0; i < 50; i++) {
    const ms = Date.now() % 1000
    if (ms > 600) await new Promise((ok) => setTimeout(ok, 1010 - ms))
    await Promise.all([ref, port].map((u) => ask(u, "zevm_reset", [])))
    const [a, b] = await Promise.all([ref, port].map((u) => ask(u, "eth_getBlockByNumber", ["earliest", false])))
    if (a.timestamp === b.timestamp) return
  }
  throw new Error("the nodes' genesis clocks do not agree")
}
let current = ""
const dir = new URL("./scenarios/", import.meta.url)
for (const f of readdirSync(dir).filter((x) => x.endsWith(".mjs")).sort()) {
  const name = f.slice(0, -4)
  if (only.length && !only.some((o) => name.includes(o))) continue
  if (name.includes("engine") !== (engine !== null)) { if (only.length) console.log("NOT RUN " + name + ": " + (engine ? "engine mode" : "needs ENGINE")); continue }
  if (name.includes("presets") && !only.length) { console.log("NOT RUN " + name + ": needs nodes started with --network NAME --in-memory; ask for it by name"); continue }
  if (name.includes("forking") && !process.env.UPSTREAM) { console.log("NOT RUN " + name + ": needs UPSTREAM, the URL of a third node to fork from"); continue }
  current = name
  const before = { ...stats }
  if (engine === null) { await alignClocks(); await both("zevm_reset", []) }
  await (await import(new URL(f, dir))).default(both, all, { engineHttp, token, report, post, urls: [ref, port] })
  console.log(`${stats.different === before.different ? "PASS" : "FAIL"} ${name}: ${stats.requests - before.requests} requests, ${stats.different - before.different} different, ${stats.errors - before.errors} reference errors`)
}
console.log("SUMMARY " + JSON.stringify(stats))
process.exit(stats.different === 0 && stats.requests > 0 ? 0 : 1)
