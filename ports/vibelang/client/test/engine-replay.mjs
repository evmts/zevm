// Replays engine fixtures into two executables and compares every reply.
//   node test/engine-replay.mjs REFERENCE_BINARY PORT_BINARY BASE_PORT EVERY FILTER FILE...
// Each fixture gets a fresh node pair from its own genesis; only the EVERYth
// matching test is run. FILTER: "invalid" (tests with a refused payload), "all",
// or text the test name must contain. A reply is compared as text.
import { spawn } from "node:child_process"
import { mkdtempSync, readFileSync, writeFileSync, rmSync } from "node:fs"
import { createHmac } from "node:crypto"
import http from "node:http"
const [ref, port, base, every, filter, ...files] = process.argv.slice(2)
const dir = mkdtempSync((process.env.TMPDIR ?? "/tmp") + "/replay-"), secret = "22".repeat(32), b64 = (s) => Buffer.from(s).toString("base64url")
writeFileSync(dir + "/jwt", secret)
const token = () => { const t = b64('{"alg":"HS256","typ":"JWT"}') + "." + b64(JSON.stringify({ iat: Math.floor(Date.now() / 1000) })); return t + "." + createHmac("sha256", Buffer.from(secret, "hex")).update(t).digest("base64url") }
const post = (p, body) => new Promise((ok, bad) => { const r = http.request({ host: "127.0.0.1", port: p, method: "POST", headers: { "content-type": "application/json", authorization: "Bearer " + token(), "content-length": Buffer.byteLength(body) } }, (s) => { const l = []; s.on("data", (c) => l.push(c)); s.on("end", () => ok(Buffer.concat(l).toString())) }); r.on("error", bad); r.end(body) })
const ready = async (p) => { for (let i = 0; i < 400; i++) { try { await post(p, "[]"); return } catch { await new Promise((ok) => setTimeout(ok, 10)) } } throw new Error("no node on " + p) }
const ORDER = ["Paris", "Shanghai", "Cancun", "Prague", "Osaka"], NEVER = 18446744073709551615n
/** The --config text for a fixture's network name, or null when it is not one of the engine forks. */
function schedule(network) {
  const m = /^(\w+?)(?:To(\w+)AtTime15k)?$/.exec(network), from = ORDER.indexOf(m?.[1]), to = m?.[2] ? ORDER.indexOf(m[2]) : from
  if (from < 0 || to < 0) return null
  const blocks = ["homestead", "dao", "tangerineWhistle", "spuriousDragon", "byzantium", "constantinople", "petersburg", "istanbul", "muirGlacier", "berlin", "london", "arrowGlacier", "grayGlacier", "merge"].map((n) => `"${n}Block":0`)
  const times = ORDER.slice(1).map((n, i) => `"${n.toLowerCase()}Timestamp":${i + 1 <= from ? 0 : i + 1 <= to ? 15000 : NEVER}`)
  return `{"mode":{"trusted":{"hardfork":{${[...blocks, ...times].join(",")},"blobSchedule":[]}}}}`
}
const GENESIS = { coinbase: "coinbase", difficulty: "difficulty", extraData: "extraData", gasLimit: "gasLimit", mixHash: "mixHash", nonce: "nonce", timestamp: "timestamp", parentHash: "parentHash", baseFeePerGas: "baseFeePerGas", blobGasUsed: "blobGasUsed", excessBlobGas: "excessBlobGas", parentBeaconBlockRoot: "parentBeaconBlockRoot", requestsHash: "requestsHash", withdrawalsRoot: "withdrawalsRoot" }
const stats = { tests: 0, replies: 0, different: 0, refused: 0, notComparable: 0 }
let seen = 0
process.on("SIGTERM", () => { console.log("STOPPED " + JSON.stringify(stats)); process.exit(2) })
for (const f of files) for (const [name, t] of Object.entries(JSON.parse(readFileSync(f, "utf8")))) {
  if (!t.engineNewPayloads || (filter === "invalid" ? !t.engineNewPayloads.some((p) => p.validationError || p.errorCode) : filter !== "all" && !name.includes(filter)) || seen++ % Number(every)) continue
  const config = schedule(t.network)
  if (config === null) { stats.notComparable++; continue }
  const g = { config: { chainId: 1 }, alloc: t.pre }
  for (const [k, v] of Object.entries(GENESIS)) if (t.genesisBlockHeader[v] !== undefined) g[k] = t.genesisBlockHeader[v]
  writeFileSync(dir + "/g", JSON.stringify(g)); writeFileSync(dir + "/c", config)
  const ports = [Number(base), Number(base) + 2]
  const nodes = [ref, port].map((b, i) => spawn(b, ["--host", "127.0.0.1", "--port", String(ports[i]), "--engine-port", String(ports[i] + 1), "--genesis", dir + "/g", "--config", dir + "/c", "--chain-id", String(Number(t.config.chainid)), "--authrpc.jwtsecret", dir + "/jwt"], { stdio: "ignore" }))
  try {
    await Promise.all(ports.map((p) => ready(p + 1)))
    stats.tests++
    let id = 0, expected = ""
    const both = async (method, params) => {
      const body = JSON.stringify({ jsonrpc: "2.0", id: ++id, method, params }), [a, b] = await Promise.all(ports.map((p) => post(p + 1, body)))
      stats.replies++
      if (/"INVALID"|"error":/.test(a)) stats.refused++
      if (a !== b) { stats.different++; console.log(`DIFF ${name}${expected}\n  ${method} ${id}\n  ref  ${a.slice(0, 300)}\n  port ${b.slice(0, 300)}`) }
      return a
    }
    for (const p of t.engineNewPayloads) {
      expected = " (fixture: " + (p.errorCode ?? p.validationError ?? "valid") + ")"
      const r = await both("engine_newPayloadV" + p.newPayloadVersion, p.params), hash = p.params[0].blockHash
      if (r.includes('"VALID"')) await both("engine_forkchoiceUpdatedV" + p.forkchoiceUpdatedVersion, [{ headBlockHash: hash, safeBlockHash: hash, finalizedBlockHash: "0x" + "00".repeat(32) }, null])
    }
  } finally { await Promise.all(nodes.map((n) => new Promise((ok) => { if (n.exitCode !== null) return ok(); n.on("exit", ok); n.kill() }))) }
}
rmSync(dir, { recursive: true })
console.log("SUMMARY " + JSON.stringify(stats))
process.exit(stats.different === 0 && stats.tests > 0 ? 0 : 1)
