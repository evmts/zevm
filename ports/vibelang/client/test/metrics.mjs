// The metrics listener and the status methods of both executables, in the same states:
//   node test/metrics.mjs REFERENCE_BINARY PORT_BINARY BASE_PORT
// Memory, uptime and thread numbers are only checked to be plausible.
import { spawn } from "node:child_process"
import { createHmac } from "node:crypto"
import { mkdtempSync, rmSync, writeFileSync } from "node:fs"
import { connect } from "node:net"
import { resolve } from "node:path"
import { KZG } from "micro-eth-signer/kzg.js"
import { trustedSetup } from "@paulmillr/trusted-setups/fast-peerdas.js"
import { sha256 } from "@noble/hashes/sha2.js"
import { A } from "./scenarios/common.js"
import { KEYS, bytes, hex, raw } from "./scenarios/tx.js"

const binaries = process.argv.slice(2, 4).map((x) => resolve(x)), base = Number(process.argv[4]), dir = mkdtempSync((process.env.TMPDIR ?? "/tmp") + "/metrics-"), secret = "33".repeat(32), stats = { requests: 0, different: 0 }
let nodes = []
process.on("exit", () => { for (const n of nodes) n.kill("SIGKILL") })
writeFileSync(dir + "/jwt", secret)
const sleep = (ms) => new Promise((ok) => setTimeout(ok, ms)), b64 = (x) => Buffer.from(x).toString("base64url")
const differs = (label, a, b) => { stats.different++; console.log(`DIFF ${label}\n  ref  ${String(a).slice(0, 400)}\n  port ${String(b).slice(0, 400)}`) }
/** One raw request; the whole answer. */
const talk = (port, text) => new Promise((ok) => { const s = connect(port, "127.0.0.1"); let got = ""; s.setTimeout(3000, () => s.destroy()); s.on("connect", () => s.write(text)); s.on("data", (d) => { got += d }); s.on("error", () => {}); s.on("close", () => ok(got)) })
const post = async (port, method, params, token = null) => { const body = JSON.stringify({ jsonrpc: "2.0", id: 1, method, params }); return (await fetch(`http://127.0.0.1:${port}`, { method: "POST", headers: { "content-type": "application/json", ...(token ? { authorization: "Bearer " + token } : {}) }, body })).text() }
/** Numbers that belong to the process become words, or stay when they cannot be right. */
const settle = (t) => t.replace(/(residentMemoryBytes":|_bytes )([0-9]+)/g, (m, k, v) => k === "_bytes " || (+v > 1e6 && +v < 1e9) ? k + (+v > 1e5 && +v < 1e9 ? "SIZE" : v) : m).replace(/(uptimeSeconds":|uptime_seconds )([0-9]+)/g, (m, k, v) => +v < 60 ? k + "TIME" : m).replace(/(process_threads )([0-9]+)/, (m, k, v) => +v > 0 && +v < 100 ? k + "COUNT" : m)
/** Status, type and body; the port has no telemetry families and lists fewer pages. */
const page = (t) => { const i = t.indexOf("\r\n\r\n"), h = t.slice(0, i), type = /content-type: (.*)/i.exec(h)?.[1], length = /content-length: (.*)/i.exec(h)?.[1], body = t.slice(i + 4); return [h.split(" ")[1], type, /connection: close/i.test(h), body === "" || Number(length) === Buffer.byteLength(body), settle(body).split("\n").filter((l) => !l.includes("zevm_telemetry_") && !l.includes("zevm_rpc_")).join("\n").replace(/\/debug\/(telemetry|trace|otel) /g, "")].join("|") }
async function compare(label, text) { const [a, b] = (await Promise.all([talk(base + 2, text), talk(base + 3, text)])).map(page); stats.requests++; if (a !== b || a.startsWith("|")) differs(label, a, b) }
const get = (path, method = "GET", host = "Host: localhost\r\n", version = "1.1") => `${method} ${path} HTTP/${version}\r\n${host}\r\n`
async function call(method, params, ports = [base, base + 1], token = null) { const [a, b] = (await Promise.all(ports.map((p) => post(p, method, params, token)))).map(settle); stats.requests++; if (a !== b) differs(method, a, b); return a }
const PAGES = ["/metrics", "/healthz", "/readyz", "/debug/storage", "/debug/shadow", "/", "/metrics?x=1", "/healthz/", "/nope"], METHODS = ["zevm_syncStatus", "zevm_storageStats", "zevm_shadowDiffStatus"]
const state = async (label) => { for (const p of PAGES) await compare(label + " " + p, get(p)); for (const m of METHODS) await call(m, []) }
async function start(args) {
  for (const n of nodes) { n.kill("SIGKILL") } await sleep(100)
  nodes = [0, 1].map((i) => spawn(binaries[i], ["--port", String(base + i), "--metrics-port", String(base + 2 + i), ...args.map((x) => x === "ENGINE" ? String(base + 4 + i) : x)], { stdio: "ignore", cwd: dir, env: { ...process.env, HOME: dir } }))
  for (let i = 0; i < 4; i++) for (let k = 0; !(await talk(base + i, get("/x"))).includes("404"); k++) { if (k > 200) throw new Error("no answer on port " + (base + i)); await sleep(25) }
}

await start(["--mining", "manual"])
await state("new node")
for (const m of METHODS) { await call(m, [1]); await call(m, {}); await call(m, undefined) }
await call("eth_sendTransaction", [{ from: A[0], to: A[1], value: "0x1" }]); await call("eth_sendTransaction", [{ from: A[1], to: A[2], data: "0x" + "ab".repeat(300), gas: "0x186a0" }]); await call("eth_sendTransaction", [{ from: A[0], to: A[1], nonce: "0x9", gas: "0x186a0" }])
await state("three pooled")
const kzg = new KZG(trustedSetup), blob = "0x" + "00".repeat(131072), commitment = kzg.blobToKzgCommitment(blob), id = sha256(bytes(commitment)); id[0] = 1
const fees = { chainId: 31337, nonce: 0, tip: 2e9, maxFee: 5e10, gas: 21000, to: A[1], value: 0, maxBlobFee: 1e9, blobHashes: [hex(id)] }
await call("eth_sendRawTransaction", [raw(3, KEYS[KEYS.length - 1], fees)]); await call("eth_sendRawTransaction", [raw(3, KEYS[KEYS.length - 1], { ...fees, nonce: 1, wrap: [[bytes(blob)], [bytes(commitment)], [bytes(kzg.computeBlobProof(blob, commitment))]] })])
await state("blobs pooled")
const pool = await call("zevm_syncStatus", [])
if (!pool.includes('"txpoolPending":4,"txpoolQueued":1,')) differs("the pool is not as meant", pool, "")
await call("evm_mine", []); await call("evm_mine", [])
await state("mined")
for (const method of ["HEAD", "POST", "PUT", "OPTIONS", "DELETE"]) for (const p of ["/healthz", "/nope"]) await compare(method + " " + p, get(p, method))
for (const host of ["localhost:1", "LOCALHOST", "127.0.0.1", "127.9.8.7:80", "[::1]", "[::1]:80", "[0:0:0:0:0:0:0:1]", "::1", "a.example", "a.example:80", "localhost:", "localhost:x", "localhost:99999", "[localhost]", "[127.0.0.1]", "[::2]", "[::1", "[::1]x", "", "10.0.0.1", "127.1", "localhost."]) await compare("host " + host, get("/healthz", "GET", `Host: ${host}\r\n`))
await compare("no host", get("/healthz", "GET", "")); await compare("no host 1.0", get("/healthz", "GET", "", "1.0")); await compare("two hosts", get("/healthz", "GET", "Host: localhost\r\nHost: localhost\r\n"))

await start(["--engine-host", "127.0.0.1", "--engine-port", "ENGINE", "--authrpc.jwtsecret", dir + "/jwt"])
await state("engine")
const head = b64('{"alg":"HS256","typ":"JWT"}') + "." + b64(JSON.stringify({ iat: Math.floor(Date.now() / 1000) })), token = head + "." + createHmac("sha256", Buffer.from(secret, "hex")).update(head).digest("base64url"), engine = [base + 4, base + 5], zero = "0x" + "00".repeat(32)
for (const m of [...METHODS, "zevm_nodeInfo"]) { await call(m, [], engine, token); await call(m, []) }
await call("engine_forkchoiceUpdatedV1", [{ headBlockHash: "0x" + "12".repeat(32), safeBlockHash: zero, finalizedBlockHash: zero }, null], engine, token)
await state("waiting for a head")
if (stats.requests < 100) { stats.different++; console.log("too few requests") }
console.log("SUMMARY " + JSON.stringify(stats))
for (const n of nodes) n.kill("SIGKILL")
rmSync(dir, { recursive: true, force: true })
process.exit(stats.different === 0 ? 0 : 1)
