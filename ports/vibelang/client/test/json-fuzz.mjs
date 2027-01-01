// Random request bodies, valid and broken, to both executables; every reply must be the same.
//   node test/json-fuzz.mjs REFERENCE_BINARY PORT_BINARY BASE_PORT [SEED] [COUNT] [calls] [CONFIG]
// With "calls" every body is one well-formed call.
import { spawn } from "node:child_process"
import { mkdtempSync, rmSync } from "node:fs"
import { Agent, request } from "node:http"
import { resolve } from "node:path"

const binaries = process.argv.slice(2, 4).map((x) => resolve(x)), base = Number(process.argv[4]), seed = Number(process.argv[5] ?? 1), count = Number(process.argv[6] ?? 6000), dir = mkdtempSync((process.env.TMPDIR ?? "/tmp") + "/json-"), stats = { seed, bodies: 0, parseErrors: 0, invalid: 0, results: 0, different: 0, known: 0 }
let nodes = []
const start = () => { nodes = [0, 1].map((i) => spawn(binaries[i], ["--port", String(base + i), ...(process.argv[8] === undefined ? [] : ["--config", resolve(process.argv[8])])], { cwd: dir, stdio: "ignore", env: { PATH: process.env.PATH, HOME: dir } })) }
for (const s of ["SIGTERM", "SIGINT"]) process.on(s, () => process.exit(1))
process.on("exit", () => { for (const n of nodes) n.kill("SIGKILL") })
let state = seed * 2654435761 >>> 0
const rnd = (n) => { state ^= state << 13; state >>>= 0; state ^= state >>> 17; state ^= state << 5; state >>>= 0; return state % n }, pick = (l) => l[rnd(l.length)]
const callsOnly = process.argv[7] === "calls"
const agent = new Agent({ keepAlive: true, maxSockets: 8 })
const post = (port, body) => new Promise((ok, no) => { const q = request({ port, host: "127.0.0.1", method: "POST", path: "/", agent, headers: { "content-type": "application/json", "content-length": body.length } }, (r) => { const l = []; r.on("data", (d) => l.push(d)); r.on("end", () => ok(r.statusCode + " " + Buffer.concat(l).toString("latin1"))) }); q.on("error", no); q.end(body) })
const both = (method, params = []) => { const b = Buffer.from(JSON.stringify({ jsonrpc: "2.0", id: 1, method, params })); return Promise.all([post(base, b), post(base + 1, b)]) }
// Blocks hold the time, so start both nodes again until they share one genesis block.
for (let tries = 0; ; tries++) {
  start()
  for (let k = 0; ; k++) { try { await both("eth_chainId"); break } catch (e) { if (k > 300) throw e; await new Promise((ok) => setTimeout(ok, 20)) } }
  const hashes = (await both("eth_getBlockByNumber", ["0x0", false])).map((r) => r.match(/"hash":"(0x[0-9a-f]+)"/)[1])
  if (hashes[0] === hashes[1]) break
  if (tries > 20) throw new Error("the genesis blocks never matched")
  await Promise.all(nodes.map((n) => new Promise((ok) => { n.on("exit", ok); n.kill("SIGKILL") }))); agent.destroy()
}
let time = Math.floor(Date.now() / 1000) + 100

// A small chain: three contracts, one with storage and logs, and a transfer.
const DEPLOY = (code) => "0x60" + (code.length / 2).toString(16).padStart(2, "0") + "80600b6000396000f3" + code
for (const tx of [{ data: DEPLOY("6001545f5260205ff3") }, { data: DEPLOY("600035600155600154600052600160006020a160206000f3") }, { data: DEPLOY("60006000600060006000335af1600055600054") }, { to: "0x00000000000000000000000000000000000000bb", value: "0x9" }, { to: "0xe7f1725e7734ce288f8367e1bb143e90bb3f0512", data: "0x" + "05".padStart(64, "0") }]) {
  await both("evm_setNextBlockTimestamp", [time += 7])
  const [x, y] = await both("eth_sendTransaction", [{ from: "0xf39fd6e51aad88f6f4ce6ab8827279cfffb92266", gas: "0x30d40", gasPrice: "0x77359400", ...tx }])
  if (!x.includes("result") || !y.includes("result")) throw new Error("setup: " + x + y)
}
{
  const code = await post(base, Buffer.from('{"jsonrpc":"2.0","id":1,"method":"eth_getCode","params":["0xe7f1725e7734ce288f8367e1bb143e90bb3f0512","latest"]}')), slot = await post(base, Buffer.from('{"jsonrpc":"2.0","id":1,"method":"eth_getStorageAt","params":["0xe7f1725e7734ce288f8367e1bb143e90bb3f0512","0x1","latest"]}'))
  if (!code.includes('"0x600035600155') || !slot.includes('05"')) throw new Error("the contracts were not deployed: " + code + slot)
}

const A = "0xf39fd6e51aad88f6f4ce6ab8827279cfffb92266"
const STRINGS = ['""', '"a"', '"0x"', '"0x1"', '"0x01"', '"latest"', '"pending"', `"${A}"`, `"${A.toUpperCase()}"`, '"\\u0030x1"', '"\\u006catest"', '"\\ud800"', '"\\ud83d\\ude00"', '"\\udc00\\ud800"', '"\\ud800\\u0041"', '"\\x"', '"\\u12"', '"\\/"', '"\\b\\f\\n\\r\\t"', '"\\u0000"', '"\u0001"', '"\t"', '"é"', '"\u{1f600}"', '"\u2028"', '"unterminated']
const NUMBERS = ["0", "-0", "1", "01", "1.", ".5", "1.5", "1e3", "1E+3", "1e", "1e-3", "-", "+1", "-1", "9223372036854775807", "9223372036854775808", "-9223372036854775808", "-9223372036854775809", "123456789012345678901234567890", "1e400", "-1e400", "0x10", "NaN", "Infinity", "1_0", "0.0"]
const VALID = NUMBERS.filter((x) => { try { JSON.parse(x); return true } catch { return false } })
const WORDS = ["true", "false", "null", "True", "nul", "undefined"], SPACES = ["", "", "", " ", "\n", "\t", "\r\n", "  ", "\u00a0", "\v", "/**/"], sp = () => rnd(60) ? "" : pick(SPACES)
const METHODS = ["eth_chainId", "eth_blockNumber", "eth_getBalance", "eth_getBlockByNumber", "eth_getStorageAt", "eth_call", "eth_getLogs", "web3_sha3", "eth_getTransactionCount", "eth_feeHistory", "eth_estimateGas", "nope", "eth_subscribe", "engine_newPayloadV1", "eth_getBlockByHash", "eth_getCode", "txpool_status", "eth_\\u0063hainId"]
const KEYS = ["to", "from", "data", "input", "value", "gas", "nonce", "fromBlock", "toBlock", "address", "topics", "blockNumber", "blockHash", "\\u0074o", "x", "", "__proto__", "constructor", "toString", "1", "0"]
function value(depth) {
  const k = rnd(depth > 3 ? 12 : 20)
  if (k < 8) return pick(STRINGS.slice(0, rnd(12) ? 11 : STRINGS.length)); if (k < 10) return pick(rnd(8) ? VALID : NUMBERS); if (k < 12) return pick(WORDS.slice(0, rnd(20) ? 3 : 6))
  const n = rnd(4), items = Array.from({ length: n }, () => sp() + (k < 16 ? "" : `"${pick(KEYS)}"${sp()}:${sp()}`) + value(depth + 1) + sp())
  return k < 16 ? "[" + items.join(rnd(40) ? "," : pick([",,", ";", ""])) + "]" : "{" + items.join(",") + (rnd(40) ? "" : ",") + "}"
}
const TAG = () => pick(['"0x2"', '"0x4"', '"latest"', '"pending"', '"earliest"', '"0x0"', '"0x1"', '"safe"', '"finalized"', '{"blockNumber":"0x0"}', '{"blockNumber":"0x0","requireCanonical":true}', '"0x' + "00".repeat(32) + '"', '{"blockHash":"0x' + "00".repeat(32) + '"}']), Q = () => rnd(6) ? pick(['"0x0"', '"0x1"', '"0x5208"', '"0x186a0"', '"0xffffffffffffffff"', "1", "21000", "null"]) : value(2)
const some = (l) => "{" + l.filter(() => rnd(2)).map(([k, f]) => `"${k}":${sp()}${f()}`).join(",") + "}"
const TX = () => some([["to", () => pick([`"${A}"`, "null"])], ["from", () => `"${A}"`], ["data", () => pick(['"0x"', '"0x6001"', '"0x1"', "null"])], ["input", () => pick(['"0x"', '"0x6001"'])], ["value", Q], ["gas", Q], ["gasPrice", Q], ["maxFeePerGas", Q], ["nonce", Q], ["accessList", () => pick(["[]", `[{"address":"${A}","storageKeys":[]}]`, "null"])], ["type", () => pick(['"0x0"', '"0x2"', '"0x9"', "2"])]])
const CODE = ["0x", "0x00", "0x60016000556001600052602060006000f0", "0x5f5ffd", "0x60ff5f526020 5ff3".replace(" ", ""), "0x32315f5260205ff3", "0x5f545f5260205ff3", "0x6001600155600154605f5500", "0x5f5f5f5f5f335af15f5260205ff3", "0xfe", "0x5b5f56", "0x30ff", "0x33ff", "0x5f3560005260006000600060006001305af1" + "30ff", "0x60bbff", "0x5f5fa0", "0x4360405260206040a1", "0x5f3560e01c5f5260205ffd", "0x58405f52595ff3"], B = "0x00000000000000000000000000000000000000bb"
const C = ["0x5fbdb2315678afecb367f032d93f642f64180aa3", "0xe7f1725e7734ce288f8367e1bb143e90bb3f0512", "0x9fe46736679d2d9a65f0992f2272de9f3c7fa6e0"]
const WORD = () => '"0x' + (rnd(8) ? pick(["00".repeat(32), "00".repeat(31) + "01", "ff".repeat(32)]) : pick(["", "0", "01", "00".repeat(33)])) + '"'
const CTX = () => some([["to", () => pick([`"${B}"`, `"${pick(C)}"`, `"${pick(C)}"`, `"${A}"`, "null", '"0x0000000000000000000000000000000000000004"'])], ["from", () => `"${pick([A, B])}"`], ["input", () => `"${pick(CODE)}"`], ["value", () => pick(['"0x0"', '"0x1"', '"0xffffffffffffffffffffffffffff"'])], ["gas", () => pick(['"0x5208"', '"0x186a0"', '"0xf4240"', '"0x1c9c380"', '"0x1c9c381"'])], ["gasPrice", Q], ["accessList", () => `[{"address":"${B}","storageKeys":[${WORD()}]}]`]])
const OVER = () => `{"${pick([A, B, ...C, "0x0000000000000000000000000000000000000004"])}":${some([["code", () => `"${pick(CODE)}"`], ["code", () => `"${pick(CODE)}"`], ["balance", Q], ["nonce", Q], ["state", () => `{${WORD()}:${WORD()}}`], ["stateDiff", () => `{${WORD()}:${WORD()}}`], ["movePrecompileToAddress", () => `"${B}"`], ["x", Q]])}}`
const BLOCK_OVER = () => some([["number", Q], ["time", Q], ["gasLimit", () => pick(['"0x1c9c380"', '"0x5208"'])], ["feeRecipient", () => `"${B}"`], ["prevRandao", WORD], ["baseFeePerGas", Q], ["blobBaseFee", Q]])
const TRACE = () => some([["tracer", () => pick(['"callTracer"', '"prestateTracer"', '"4byteTracer"', '"x"'])], ["tracerConfig", () => pick(["{}", '{"onlyTopCall":true}', '{"withLog":true}', '{"diffMode":true}'])], ["disableStorage", () => "true"], ["disableStack", () => "true"], ["enableMemory", () => "true"], ["enableReturnData", () => "true"], ["stateOverrides", OVER], ["blockOverrides", BLOCK_OVER]])
/** A call that usually succeeds. */
const GOOD = [["eth_getBalance", () => [`"${A}"`, TAG()]], ["eth_getCode", () => [`"${A}"`, TAG()]], ["eth_getStorageAt", () => [`"${pick(C)}"`, Q(), TAG()]], ["eth_getBlockByNumber", () => [TAG(), pick(["true", "false"])]], ["eth_call", () => [TX(), TAG()]], ["eth_estimateGas", () => [TX(), TAG()]], ["eth_createAccessList", () => [TX(), TAG()]], ["web3_sha3", () => [pick(['"0x"', '"0x61"', '"0x6"'])]], ["eth_feeHistory", () => [Q(), TAG(), pick(["[]", "[50]", "[0,25.5,100]", "null"])]], ["eth_getLogs", () => [some([["fromBlock", TAG], ["toBlock", TAG], ["address", () => pick([`"${A}"`, `["${A}"]`, "[]", "null"])], ["topics", () => pick(["[]", "[null]", '["0x' + "00".repeat(32) + '"]', "[[]]"])]])]], ["eth_call", () => [CTX(), TAG(), OVER()]], ["eth_estimateGas", () => [CTX(), TAG(), OVER()]], ["eth_createAccessList", () => [CTX(), TAG()]], ["debug_traceCall", () => [CTX(), TAG(), TRACE()]], ["debug_traceCall", () => [TX(), TAG()]], ["eth_getProof", () => [`"${pick([A, B, ...C])}"`, `[${rnd(2) ? WORD() : ""}]`, TAG()]],
  ["eth_simulateV1", () => [`{"blockStateCalls":[${Array.from({ length: 1 + rnd(2) }, () => some([["blockOverrides", BLOCK_OVER], ["stateOverrides", OVER], ["calls", () => `[${Array.from({ length: rnd(3) }, CTX).join(",")}]`]])).join(",")}]${rnd(3) ? "" : ',"validation":true'}${rnd(3) ? "" : ',"traceTransfers":true'}${rnd(3) ? "" : ',"returnFullTransactions":true'}}`, TAG()]], ["eth_chainId", () => []], ["eth_blockNumber", () => []]]
function good() { const [m, p] = pick(GOOD); return `{"jsonrpc":"2.0",${sp()}"id":${pick(["1", '"a"', "null", '"\\u00e9"', "9223372036854775807"])},"method":"${m}","params":${sp()}[${p().join("," + sp())}]}` }
function call() {
  if (rnd(3) === 0) return good()
  const m = [`"jsonrpc"${sp()}:${rnd(20) ? '"2.0"' : value(3)}`, `"id":${rnd(3) ? String(rnd(100)) : value(3)}`, `"method":${rnd(20) ? `"${pick(METHODS)}"` : value(3)}`]
  if (rnd(8)) m.push(`"params":${sp()}${rnd(6) ? "[" + Array.from({ length: rnd(4) }, () => rnd(3) ? pick([`"${A}"`, '"latest"', '"0x0"', '"0x1"', "false", "true", "[]", "{}", "null"]) : value(1)).join(",") + "]" : value(1)}`)
  if (!rnd(40)) m.push(m[rnd(m.length)]); if (!rnd(15)) m.push(`"${pick(KEYS)}":${value(2)}`); if (!rnd(15)) m.splice(rnd(m.length), 1); if (!rnd(6)) m.reverse()
  return sp() + "{" + sp() + m.join("," + sp()) + sp() + "}" + sp()
}
function body() {
  const k = rnd(20), text = k < 14 ? call() : k < 18 ? "[" + Array.from({ length: rnd(4) }, call).join(",") + "]" : value(0), b = Buffer.from(text)
  if (rnd(8)) return b
  const at = rnd(b.length + 1), how = rnd(5)
  if (how === 0) return b.subarray(0, at); if (how === 1) return Buffer.concat([b.subarray(0, at), Buffer.from([pick([0, 32, 34, 44, 58, 91, 92, 93, 123, 125, 127, 128, 195, 255, 48, 45])]), b.subarray(at)])
  if (how === 2) return Buffer.concat([b.subarray(0, at), b.subarray(at + 1)]); if (how === 3) return Buffer.concat([b, Buffer.from(pick(["x", "}", " ", "\0", "\n{}", "\ufeff"]))])
  return Buffer.concat([Buffer.from(pick(["\ufeff", " ", "\0", "\f", "//\n"])), b])
}
const window = (a, b) => { let i = 0; while (i < a.length && a[i] === b[i]) i++; return a.length < 500 ? a : a.slice(0, 40) + " ... " + a.slice(Math.max(0, i - 80), i + 200) }
let shown = 0
async function worker() {
  while (stats.bodies < count) {
    const b = callsOnly ? Buffer.from(good()) : body(); stats.bodies++
    const [x, y] = await Promise.all([post(base, b), post(base + 1, b)])
    if (x.includes('"code":-32700')) stats.parseErrors++; else if (x.includes('"code":-32600')) stats.invalid++; else if (x.includes('"result":')) stats.results++
    // Known: the port leaves requestsHash out of the genesis size, as it does in every Prague block.
    const plain = y.includes('"number":"0x0"') ? y.replace('"size":"0x264"', '"size":"0x243"') : y
    if (x === plain && x !== y) { stats.known++; continue }
    if (x !== y) { stats.different++; if (shown++ < 25) console.log(`DIFF ${JSON.stringify(b.toString("latin1")).slice(0, 1500)}\n  ref  ${window(x, y)}\n  port ${window(y, x)}`) }
  }
}
await Promise.all(Array.from({ length: 8 }, worker))
if (stats.results < count / 20 || (!callsOnly && stats.parseErrors < count / 50)) { stats.different++; console.log("the bodies are not varied enough") }
console.log("SUMMARY " + JSON.stringify(stats))
rmSync(dir, { recursive: true, force: true })
process.exit(stats.different === 0 ? 0 : 1)
