// Raw HTTP requests, byte for byte, to both executables:
//   node test/transport.mjs REFERENCE_BINARY PORT_BINARY BASE_PORT
// Compares the status, the body, the headers named below and whether the connection stays open.
import { spawn } from "node:child_process"
import { createHmac } from "node:crypto"
import { mkdtempSync, rmSync, writeFileSync } from "node:fs"
import { connect } from "node:net"
import { resolve } from "node:path"

const binaries = process.argv.slice(2, 4).map((x) => resolve(x)), base = Number(process.argv[4]), dir = mkdtempSync((process.env.TMPDIR ?? "/tmp") + "/transport-"), nodes = []
process.on("exit", () => { for (const n of nodes) n.kill("SIGKILL") })
const secret = "11".repeat(32), sleep = (ms) => new Promise((ok) => setTimeout(ok, ms))
writeFileSync(dir + "/jwt", secret)
for (const i of [0, 1]) nodes.push(spawn(binaries[i], ["--port", String(base + i), "--engine-port", String(base + 2 + i), "--host", "127.0.0.1", "--engine-host", "127.0.0.1", "--authrpc.jwtsecret", dir + "/jwt"], { stdio: "ignore", cwd: dir, env: { ...process.env, HOME: dir } }))
/** Sends `text` and reads for a moment after the last byte. */
const talk = (port, text, quiet) => new Promise((ok) => {
  const s = connect(port, "127.0.0.1"), got = []; let open = true, t
  const wait = () => { clearTimeout(t); t = setTimeout(() => { ok({ text: Buffer.concat(got).toString("latin1"), open }); s.destroy() }, quiet) }
  s.on("connect", () => { s.write(text, "latin1"); wait() }); s.on("data", (d) => { got.push(d); wait() }); s.on("error", () => { open = false }); s.on("end", () => { open = false }); s.on("close", () => { open = false; clearTimeout(t); ok({ text: Buffer.concat(got).toString("latin1"), open }) })
})
const NAMES = ["content-type", "www-authenticate", "access-control-allow-origin", "access-control-allow-methods", "sec-websocket-version", "sec-websocket-accept", "transfer-encoding"]
function normal({ text, open }) {
  const out = []
  while (text.startsWith("HTTP/1.")) {
    const end = text.indexOf("\r\n\r\n"), lines = text.slice(0, end).split("\r\n"), h = Object.fromEntries(lines.slice(1).map((l) => [l.slice(0, l.indexOf(":")).toLowerCase(), l.slice(l.indexOf(":") + 1).trim()])), n = Number(h["content-length"] ?? 0)
    out.push([Number(lines[0].split(" ")[1]), Object.fromEntries(NAMES.filter((k) => h[k] !== undefined).map((k) => [k, h[k]])), text.slice(end + 4, end + 4 + n)])
    text = text.slice(end + 4 + n)
  }
  return JSON.stringify({ out, rest: text, open })
}
const call = '{"jsonrpc":"2.0","id":1,"method":"eth_chainId","params":[]}'
const post = (o = {}) => { const { host = "Host: localhost", type = "Content-Type: application/json", length = `Content-Length: ${(o.body ?? call).length}`, line = "POST / HTTP/1.1", more = [], body = call } = o; return [line, host, type, length, ...more].filter((x) => x !== null).join("\r\n") + "\r\n\r\n" + body }
const chunk = (s) => s.length.toString(16) + "\r\n" + s + "\r\n"
const b64 = (s) => Buffer.from(s).toString("base64url"), token = (claims, alg = "HS256") => { const x = b64(JSON.stringify({ alg, typ: "JWT" })) + "." + b64(JSON.stringify(claims)); return x + "." + createHmac("sha256", Buffer.from(secret, "hex")).update(x).digest("base64url") }
const te = { length: "Transfer-Encoding: chunked" }, upgrade = (...x) => ["GET / HTTP/1.1", "Host: localhost", "Upgrade: websocket", "Connection: Upgrade", "Sec-WebSocket-Version: 13", "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==", ...x]
const heads = (l) => l.join("\r\n") + "\r\n\r\n"
const cases = {
  "plain": post(), "two in one write": post() + post(), "http/1.0": post({ line: "POST / HTTP/1.0" }), "http/1.0 keep-alive": post({ line: "POST / HTTP/1.0", more: ["Connection: keep-alive"] }), "connection close": post({ more: ["Connection: close"] }),
  "lower-case names": post({ host: "host: localhost", type: "content-type: application/json" }), "notification": post({ body: '{"jsonrpc":"2.0","method":"eth_chainId"}' }), "empty body": post({ body: "" }), "bad json": post({ body: "{" }), "not utf-8": post({ body: '"\xff"' }),
  "path": post({ line: "POST /x HTTP/1.1" }), "query": post({ line: "POST /?a=1 HTTP/1.1" }), "absolute target": post({ line: "POST http://localhost/ HTTP/1.1" }), "bad path before method": post({ line: "GET /x HTTP/1.1" }),
  ...Object.fromEntries(["GET", "PUT", "DELETE", "HEAD", "PATCH", "OPTIONS", "TRACE"].map((m) => ["method " + m, post({ line: m + " / HTTP/1.1", length: null, body: "" })])), "preflight": post({ line: "OPTIONS / HTTP/1.1", length: null, body: "", more: ["Origin: http://a.example", "Access-Control-Request-Method: POST"] }),
  ...Object.fromEntries(["localhost:8545", "127.0.0.1", "127.0.0.1:1", "[::1]", "[::1]:80", "LOCALHOST", "example.com", "example.com:80", "localhost:", "localhost:0", "localhost:99999", "localhost:123456", "localhost:x", "[::1", "[::1]x", "[::1]:", "", ":80", "127.0.0.2", "localhost.", "a:b:c"].map((h) => ["host " + h, post({ host: "Host: " + h })])),
  "no host": post({ host: null }), "two hosts": post({ more: ["Host: localhost"] }), "two other hosts": post({ more: ["Host: example.com"] }),
  ...Object.fromEntries(["application/json; charset=utf-8", "APPLICATION/JSON", "text/plain", "application/jsonx", "", "application/json ;x", ";application/json", "application/x-www-form-urlencoded"].map((t) => ["type " + t, post({ type: "Content-Type: " + t })])), "no type": post({ type: null }),
  "no length": post({ length: null, body: "" }), "too long": post({ length: "Content-Length: 99999999999", body: "" }), "bad length": post({ length: "Content-Length: x" }), "negative length": post({ length: "Content-Length: -1" }), "both lengths": post({ more: ["Transfer-Encoding: chunked"], body: call }),
  "chunked": post({ ...te, body: chunk(call) + "0\r\n\r\n" }), "chunks": post({ ...te, body: chunk(call.slice(0, 20)) + chunk(call.slice(20)) + "0\r\n\r\n" }), "chunk extension": post({ ...te, body: call.length.toString(16) + ";a=b\r\n" + call + "\r\n0\r\n\r\n" }),
  "content encoding": post({ more: ["Content-Encoding: gzip"] }), "identity encoding": post({ more: ["Content-Encoding: identity"] }), "gzip transfer": post({ length: "Transfer-Encoding: gzip, chunked", body: "0\r\n\r\n" }),
  "origin": post({ more: ["Origin: http://a.example"] }), "expect": post({ more: ["Expect: 100-continue"] }), "large head": post({ more: ["X-A: " + "a".repeat(6000)] }), "largest head": post({ more: ["X-A: " + "a".repeat(40000)] }), "garbage": "hello\r\n\r\n", "spaces": "POST  / HTTP/1.1\r\n\r\n", "http/2": "PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n",
  "websocket": heads(upgrade()), "websocket other version": heads(upgrade().map((x) => x.replace(": 13", ": 12"))), "websocket short key": heads(upgrade().map((x) => x.replace("dGhl", ""))), "websocket no key": heads(upgrade().filter((x) => !x.includes("-Key"))), "websocket host": heads(upgrade().map((x) => x.replace("localhost", "example.com"))),
  "websocket same origin": heads(upgrade("Origin: http://localhost")), "websocket other origin": heads(upgrade("Origin: http://a.example")), "websocket null origin": heads(upgrade("Origin: null")), "websocket https origin": heads(upgrade("Origin: https://localhost")), "websocket 1.0": heads(upgrade()).replace("1.1", "1.0"), "websocket path": heads(upgrade()).replace("GET /", "GET /ws"),
  "websocket post": heads(upgrade()).replace("GET", "POST"), "websocket no connection": heads(upgrade().filter((x) => !x.startsWith("Connection"))), "websocket length": heads(upgrade("Content-Length: 0")), "other upgrade": heads(upgrade().map((x) => x.replace("websocket", "h2c")))
}
const now = () => Math.floor(Date.now() / 1000), auth = (x) => post({ more: x === null ? [] : ["Authorization: " + x], body: '{"jsonrpc":"2.0","id":1,"method":"engine_exchangeCapabilities","params":[["engine_newPayloadV4"]]}' })
const engine = {
  "none": auth(null), "good": auth("Bearer " + token({ iat: now() })), "lower case": auth("bearer " + token({ iat: now() })), "old": auth("Bearer " + token({ iat: now() - 90 })), "future": auth("Bearer " + token({ iat: now() + 90 })), "near": auth("Bearer " + token({ iat: now() - 50 })), "no iat": auth("Bearer " + token({})), "text iat": auth("Bearer " + token({ iat: String(now()) })),
  "other algorithm": auth("Bearer " + token({ iat: now() }, "none")), "changed": auth("Bearer " + token({ iat: now() }).slice(0, -3) + "abc"), "basic": auth("Basic " + token({ iat: now() })), "no token": auth("Bearer"), "exp": auth("Bearer " + token({ iat: now(), exp: 1 })), "spaces": auth("Bearer   " + token({ iat: now() }) + "  "), "extra": auth("Bearer " + token({ iat: now() }) + " x")
}
for (const p of [0, 1, 2, 3]) for (let i = 0; ; i++) { const r = await talk(base + p, "GET /x HTTP/1.0\r\n\r\n", 30); if (r.text.includes("404")) break; if (i === 400) throw new Error("no answer on port " + (base + p)); await sleep(20) }
// Bun's HTTP server closes after an HTTP/1.0 request and answers a bad request line itself.
const KNOWN = ["http/1.0 keep-alive", "spaces"]
const stats = { requests: 0, different: 0, known: 0 }
async function compare(label, ports, text, quiet = 250) {
  const [a, b] = (await Promise.all(ports.map((p) => talk(p, text, quiet)))).map(normal)
  stats.requests++
  if (a !== b && KNOWN.includes(label)) stats.known++
  else if (a !== b || (label === "plain" && !a.includes("0x7a69"))) { stats.different++; console.log(`DIFF ${label}\n  ref  ${a.slice(0, 400)}\n  port ${b.slice(0, 400)}`) }
}
const jobs = [...Object.entries(cases).map(([k, v]) => [k, [base, base + 1], v]), ...Object.entries(engine).map(([k, v]) => ["engine " + k, [base + 2, base + 3], v])]
await Promise.all(Array.from({ length: 4 }, async () => { for (let j; (j = jobs.shift()) !== undefined;) await compare(...j) }))
// A body that stops half-way, and one that never ends.
const late = async (port) => { const t = Date.now(), r = await talk(port, post().slice(0, -5), 20000); return JSON.stringify([normal(r), Math.round((Date.now() - t) / 2000)]) }
const drip = (port) => new Promise((ok) => {
  const s = connect(port, "127.0.0.1"), t = Date.now(); let got = ""
  const k = setInterval(() => { if (s.writable) s.write(" ") }, 1000)
  s.on("connect", () => s.write(post({ length: "Content-Length: 1000" }))); s.on("data", (d) => { got += d }); s.on("error", () => {}); s.on("close", () => { clearInterval(k); ok(got.split("\r\n")[0] + " after about " + Math.round((Date.now() - t) / 2000) * 2 + " s") })
})
await Promise.all([["half a body", late], ["dripping body", drip]].map(async ([label, f]) => { const [a, b] = await Promise.all([f(base), f(base + 1)]); stats.requests++; if (a !== b || !a.includes("408")) { stats.different++; console.log(`DIFF ${label}\n  ref  ${a}\n  port ${b}`) } }))
console.log("SUMMARY " + JSON.stringify(stats))
rmSync(dir, { recursive: true })
process.exit(stats.different === 0 ? 0 : 1)
