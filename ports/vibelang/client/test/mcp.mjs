// The MCP servers of both executables, with the same lines on standard input:
//   node test/mcp.mjs REFERENCE_BINARY PORT_BINARY BASE_PORT
// A local HTTP server stands in for the node; the requests it gets are compared as well.
import { spawn } from "node:child_process"
import { createHmac } from "node:crypto"
import { mkdtempSync, rmSync, writeFileSync } from "node:fs"
import { createServer } from "node:http"
import { resolve } from "node:path"

const binaries = process.argv.slice(2, 4).map((x) => resolve(x)), base = Number(process.argv[4]), dir = mkdtempSync((process.env.TMPDIR ?? "/tmp") + "/mcp-"), secret = "0x" + "42".repeat(32), stats = { lines: 0, requests: 0, different: 0, known: 0 }
writeFileSync(dir + "/jwt", " " + secret + "\n"); writeFileSync(dir + "/bad", "0x12"); writeFileSync(dir + "/large", "a".repeat(5000))
/** Answers by path or by method; `seen` records every request. */
function answer(path, body) {
  if (path === "/metrics") return [200, "# HELP x\nx 1\n"]
  if (path === "/healthz") return [200, '{"ok":true, "text":"\\u00e9 \u00fc"}']
  if (path === "/debug/trace") return [200, '{"a":"' + "é".repeat(600000) + '"}']
  if (path === "/debug/otel") return [302, "", { location: "/metrics" }]
  if (path !== "/" || body === "") return [404, "no"]
  const { method, params } = JSON.parse(body), ok = (r) => [200, `{"jsonrpc":"2.0","id":1,"result":${r}}`]
  if (method === "zevm_syncStatus") return ok('{ "2":1, "1" : [1.50, 1e21, 1e-7, -0, -0.0, 123456789012345678901234567890, 1E3], "x\\u0041\\/\\n":"\\ud83d\\ude00\\u0007" }')
  if (method === "zevm_storageStats") return ok("null")
  if (method === "zevm_telemetry") return [200, '{"error":null,"result":1}']
  if (method === "zevm_otelTrace") return [200, "not json"]
  if (method === "zevm_shadowDiffStatus") return [200, "[1, 2]"]
  if (method === "zevm_lightSyncStatus") return [500, "x"]
  if (method === "large") return ok('"' + "a".repeat(params[0]) + '"')
  if (method === "error") return [200, '{"jsonrpc":"2.0","id":1,"error":{"code":-32601,"message":"no"}}']
  if (method === "chunked") return [200, '{"result":"chunked"}', { "transfer-encoding": "chunked" }]
  return ok(JSON.stringify(method) + "   ")
}
const seen = [[], []], stubs = [0, 1].map((i) => createServer((q, r) => {
  let body = ""; q.setEncoding("utf8"); q.on("data", (d) => { body += d }); q.on("end", () => {
    const auth = q.headers.authorization, [h, p, s] = (auth ?? "").replace("Bearer ", "").split(".")
    const signed = auth === undefined ? null : createHmac("sha256", Buffer.from(secret.slice(2), "hex")).update(h + "." + p).digest("base64url") === s && Math.abs(JSON.parse(Buffer.from(p, "base64url")).iat - Date.now() / 1000) < 3 && Buffer.from(h, "base64url").toString()
    seen[i].push([q.method, q.url, q.headers["content-type"] ?? null, signed, body])
    const [status, text, extra] = answer(q.url, body)
    r.writeHead(status, { ...(extra?.["transfer-encoding"] ? {} : { "content-length": String(Buffer.byteLength(text)) }), ...extra }); r.end(text)
  })
}))
await Promise.all(stubs.map((s, i) => new Promise((ok) => s.listen(base + i, "127.0.0.1", ok))))
const run = (i, args, input, env = {}) => new Promise((ok) => {
  const mine = (t) => t.replaceAll("PORT", String(base + i)), p = spawn(binaries[i], ["mcp", ...args.map(mine)], { cwd: dir, env: { PATH: process.env.PATH, ...Object.fromEntries(Object.entries(env).map(([k, v]) => [k, mine(v)])) } }), out = [], err = []
  p.stdout.on("data", (d) => out.push(d)); p.stderr.on("data", (d) => err.push(d)); p.stdin.on("error", () => {})
  p.on("close", (code) => ok({ code, out: Buffer.concat(out).toString().replaceAll(String(base + i), "PORT").split("\n"), err: Buffer.concat(err).toString() }))
  p.stdin.end(Buffer.concat(input.map((x) => typeof x === "string" ? Buffer.from(mine(x)) : x)))
})
let id = 0
const line = (method, params, more = {}) => JSON.stringify({ jsonrpc: "2.0", id: ++id, method, ...(params === undefined ? {} : { params }), ...more }) + "\n"
const tool = (name, args) => line("tools/call", { name, ...(args === undefined ? {} : { arguments: args }) }), raw = (text) => text + "\n"
const TOOLS = ["zevm_rpc", "zevm_engine_rpc", "zevm_node_health", "zevm_light_sync_status", "zevm_storage_stats", "zevm_telemetry", "zevm_trace", "zevm_shadow_diff", "zevm_metrics"]
const URLS = ["http://127.0.0.1:PORT", "http://127.0.0.1:PORT/", "HTTP://127.0.0.1:PORT", "http://127.0.0.1:PORT/%2F", "http://127.0.0.1:PORT/%2f?", "http://127.0.0.1:PORT/x", "http://127.0.0.1:PORT?a", "http://127.0.0.1:PORT#a", "http://u@127.0.0.1:PORT", "http://u:p@127.0.0.1:PORT", "http://@127.0.0.1:PORT", "http://127.0.0.1", "http://127.0.0.1:", "http://127.0.0.1:99999", "http://127.0.0.1:+PORT", "http://127.0.0.1:0PORT", "http://127.0.0.%31:PORT", "http://localhost:PORT", "https://127.0.0.1:PORT", "ftp://127.0.0.1:PORT", "127.0.0.1:PORT", "//127.0.0.1:PORT", "http:127.0.0.1", "http://", "http:///", "http://[::1]:PORT", "http://[::1", "http://]:1", "http://a:b:c", "http://a b", "x", " http://127.0.0.1:PORT", 1, null, "", {}]
const good = { protocolVersion: "x", capabilities: {}, clientInfo: { name: "a", version: "b" } }
const protocol = [
  line("initialize", good), line("ping"), line("ping", [1]), line("tools/list"), line("resources/list"), line("nope"), line("notifications/initialized"), raw(JSON.stringify({ jsonrpc: "2.0", method: "ping" })), raw(""), raw("   \t \r"), raw("{"), raw("[]"), raw("[".repeat(200000)), raw("[".repeat(4900) + "]".repeat(4900)), raw("1"), raw("null"), raw("{}"), raw('{"id":7}'), Buffer.from([0x22, 0xff, 0x22, 10]), Buffer.from([0xef, 0xbb, 0xbf, 0x7b, 0x7d, 10]), raw('\u00a0{"a":1}'), raw(' {"jsonrpc":"2.0","id":1,"method":"ping"} \r'), raw('{"jsonrpc":"2.0","id":1,"id":2,"method":"ping"}'), raw('{"jsonrpc":"2.0","id":1,"method":"ping"}x'), raw('{"jsonrpc":"2.0","id":1,"method":"p\\u0069ng"}'),
  ...["null", "1.5", "1.0", "1e2", "-0", "-5", "9223372036854775807", "9223372036854775808", "true", "[]", "{}", '""', '"a\\u0041\\"\\n/\\/é\\u0001"', '"\\ud800"'].map((v) => raw(`{"jsonrpc":"2.0","id":${v},"method":"ping"}`)),
  ...['"1.0"', "2.0", "null", '"2.0 "'].map((v) => raw(`{"jsonrpc":${v},"id":"q","method":"ping"}`)), ...["1", "null", '""', "{}"].map((v) => raw(`{"jsonrpc":"2.0","id":3,"method":${v}}`)), raw('{"jsonrpc":"2.0","id":3}'), raw('{"jsonrpc":"2.0","method":5}'),
  ...[{}, { ...good, protocolVersion: "" }, { ...good, protocolVersion: 1 }, { ...good, capabilities: [] }, { ...good, capabilities: undefined }, { ...good, clientInfo: { name: "a" } }, { ...good, clientInfo: { name: "", version: "b" } }, { ...good, clientInfo: "x" }, [], "x", 1].map((p) => line("initialize", p)), line("initialize"),
  line("tools/call"), line("tools/call", []), line("tools/call", {}), line("tools/call", { name: 1 }), line("tools/call", { name: "zevm_metrics", arguments: [] }), line("tools/call", { name: "zevm_metrics", arguments: null }), tool("nope"), tool("toString"), tool("__proto__"),
  ...["fullnode", "light", "dev", "shadow", "observability", "x", "toString", 1, true].map((topic) => tool("zevm_cli_reference", { topic })),
  line("resources/read"), line("resources/read", []), line("resources/read", {}), line("resources/read", { uri: 1 }), line("resources/read", { uri: "zevm://x" }), line("resources/read", { uri: "toString" })
]
const node = [
  ...TOOLS.flatMap((t) => [tool(t), tool(t, {}), tool(t, { method: "eth_chainId" }), ...["rpcUrl", "metricsUrl", "engineUrl"].map((k) => tool(t, { method: "x", [k]: "http://127.0.0.1:PORT" })), tool(t, { method: "x", rpcUrl: "http://127.0.0.1:PORT", metricsUrl: "http://127.0.0.1:PORT/" }), tool(t, { method: "x", metricsUrl: 1 }), tool(t, { method: "x", rpcUrl: 1 })]),
  ...["otel", "chrome", "x", "", null, 1].map((format) => tool("zevm_trace", { format })), ...["health", "metrics", "telemetry", "storage", "shadow-diff"].map((x) => line("resources/read", { uri: "zevm://node/" + x })),
  ...["error", "chunked", "", 1, null, 'a"\n\u0001é'].map((method) => tool("zevm_rpc", { method })), ...[1000000, 1048500, 1048536, 1048537, 1048600, 4194260, 4194400].map((n) => tool("zevm_rpc", { method: "large", params: [n] })), ...[null, {}, "x", 1, [], [[]]].flatMap((params) => [tool("zevm_rpc", { method: "m", params }), tool("zevm_engine_rpc", { method: "m", params })]),
  raw('{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"arguments":{"params":[ {"2":1,"1":2 , "b":[1.0,1e3,1.5e-9,2.5E+3,-0,0.1,1e400,12345678901234567890123,-7]}, "\\u0041\\u00e9\\u2028\\/\\t" ],"method":"m"},"name":"zevm_rpc"}}'),
  raw('{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"zevm_rpc","arguments":{"\\u006dethod":"m","p\\u0061rams":[1]}}}')
]
const urls = URLS.flatMap((u) => [tool("zevm_rpc", { method: "m", rpcUrl: u }), tool("zevm_metrics", { metricsUrl: u })])
const local = ["--rpc-url", "http://127.0.0.1:PORT", "--metrics-url", "http://127.0.0.1:PORT", "--engine-url", "http://127.0.0.1:PORT"]
const runs = {
  protocol: [[], protocol], "read only": [["--read-only", ...local], [...protocol.slice(0, 5), ...node]], node: [[...local, "--jwt-secret", dir + "/jwt"], node], "no secret": [local, node.slice(9, 20)], urls: [local, urls], "any url": [["--allow-arbitrary-urls", ...local], urls.filter((x) => !x.includes("[::1]"))],
  environment: [[], node.slice(0, 30), { ZEVM_RPC_URL: "http://127.0.0.1:PORT/", ZEVM_METRICS_URL: "http://127.0.0.1:PORT//", ZEVM_ENGINE_URL: "http://127.0.0.1:PORT", ZEVM_JWT_SECRET: dir + "/jwt" }], "nobody there": [["--rpc-url", "http://user:pw@127.0.0.1:1/key?x=1", "--metrics-url", "x"], node.slice(0, 40)],
  "long lines": [[], [Buffer.alloc(8388608 - 40, 32), raw('{"jsonrpc":"2.0","id":1,"method":"ping"}'), Buffer.alloc(8388609, 32), raw(""), Buffer.alloc(8388608, 32), raw(""), line("ping"), Buffer.alloc(9000000, 97)]], "no last newline": [[], [line("ping").trimEnd()]], empty: [[], []],
  ...Object.fromEntries([["--help"], ["--nope", "-h"], ["--nope"], ["--rpc-url"], ["--rpc-url", ""], ["--jwt-secret", dir + "/none"], ["--jwt-secret", dir + "/bad"], ["--jwt-secret", dir + "/large"], ["--jwt-secret", dir], ["--authrpc.jwtsecret", dir + "/jwt"], ["x"]].map((a) => [a.join(" ").replace(dir, ""), [a, [line("ping")]]])), "bad secret in the environment": [[], [line("ping")], { ZEVM_JWT_SECRET: dir + "/bad" }], "help before the secret": [["-h"], [], { ZEVM_JWT_SECRET: dir + "/bad" }]
}
// Bun's fetch sends a path of two slashes as one.
const KNOWN = ["any url line 6", "any url line 7", "any url request 6", "any url request 7", "any url request 8", "any url request 9"]
const differs = (label, a, b) => { if (KNOWN.includes(label)) { stats.known++; return } stats.different++; console.log(`DIFF ${label}\n  ref  ${String(a).slice(0, 300)}\n  port ${String(b).slice(0, 300)}`) }
for (const [name, [args, input, env]] of Object.entries(runs)) {
  seen[0].length = seen[1].length = 0
  const [a, b] = await Promise.all([run(0, args, input, env), run(1, args, input, env)])
  if (a.code !== b.code || a.err !== b.err) differs(name + " exit", a.code + " " + a.err, b.code + " " + b.err)
  for (let i = 0; i < Math.max(a.out.length, b.out.length); i++) { stats.lines++; if (a.out[i] !== b.out[i]) differs(`${name} line ${i}`, a.out[i], b.out[i]) }
  const [x, y] = seen.map((s, i) => s.map((q) => JSON.stringify(q).replaceAll(String(base + i), "PORT")))
  for (let i = 0; i < Math.max(x.length, y.length); i++) { stats.requests++; if (x[i] !== y[i]) differs(`${name} request ${i}`, x[i], y[i]) }
}
if (stats.requests < 100) { stats.different++; console.log("too few requests reached the node") }
console.log("SUMMARY " + JSON.stringify(stats))
rmSync(dir, { recursive: true })
process.exit(stats.different === 0 ? 0 : 1)
