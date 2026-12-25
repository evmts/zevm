// Config files: which ones each executable accepts, and what the started nodes report.
//   node test/config.mjs REFERENCE_BINARY PORT_BINARY BASE_PORT
import { spawn } from "node:child_process"
import { mkdtempSync, rmSync, writeFileSync } from "node:fs"
import { createServer } from "node:http"
import { resolve } from "node:path"

const binaries = process.argv.slice(2, 4).map((x) => resolve(x)), base = Number(process.argv[4]), dir = mkdtempSync((process.env.TMPDIR ?? "/tmp") + "/config-"), stats = { files: 0, accepted: 0, refused: 0, different: 0, known: 0, unsupported: 0 }, live = new Set()
for (const s of ["SIGTERM", "SIGINT"]) process.on(s, () => process.exit(1))
process.on("exit", () => { for (const n of live) n.kill("SIGKILL") })
writeFileSync(dir + "/jwt", "44".repeat(32)); writeFileSync(dir + "/genesis.json", JSON.stringify({ alloc: { "0x00000000000000000000000000000000000000aa": { balance: "0x5" } } }))
// An endpoint that refuses everything: enough for a light node to start.
const dead = createServer((q, r) => { r.writeHead(500); r.end() }); await new Promise((ok) => dead.listen(base, "127.0.0.1", ok)); const url = "http://127.0.0.1:" + base
const sleep = (ms) => new Promise((ok) => setTimeout(ok, ms))
const ask = async (port, method, params = []) => { const r = await fetch("http://127.0.0.1:" + port, { method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify({ jsonrpc: "2.0", id: 1, method, params }) }); return r.text() }
const QUESTIONS = [["eth_chainId"], ["eth_coinbase"], ["eth_gasPrice"], ["eth_maxPriorityFeePerGas"], ["eth_blobBaseFee"], ["eth_getBalance", ["0xf39fd6e51aad88f6f4ce6ab8827279cfffb92266", "latest"]], ["eth_getBalance", ["0x00000000000000000000000000000000000000aa", "latest"]], ["eth_getBlockByNumber", ["latest", false]], ["zevm_getAutomine"], ["zevm_getIntervalMining"], ["zevm_nodeInfo"], ["eth_config"], ["zevm_syncStatus"], ["zevm_lightSyncStatus"], ["eth_call", [{}, "latest"]], ["eth_blockNumber"]]
/** "refused", or the answers of the node; `ports` are the RPC and engine ports to ask. */
async function outcome(binary, text, args, port, engine) {
  const file = `${dir}/${port}.json`; writeFileSync(file, text.replaceAll("RPC_PORT", String(port)).replaceAll("ENGINE_PORT", String(port + 2000)).replaceAll("$DIR", dir).replaceAll("$URL", url))
  const n = spawn(binary, ["--config", file, ...args.map((a) => a.replaceAll("RPC_PORT", String(port)).replaceAll("ENGINE_PORT", String(port + 2000)).replaceAll("$DIR", dir).replaceAll("$URL", url))], { cwd: dir, env: { PATH: process.env.PATH, HOME: dir }, stdio: ["ignore", "ignore", "pipe"] })
  live.add(n); let code = null, err = ""; n.on("exit", (c) => { code = c }); n.stderr.on("data", (d) => { err += d })
  try {
    for (let i = 0; i < 400; i++) {
      if (code !== null) return { answers: "refused", err }
      try { await ask(port, "eth_chainId"); break } catch { await sleep(20) }
      if (i === 399) return { answers: "silent", err }
    }
    const out = []; for (const [m, p] of QUESTIONS) out.push(m + " " + (await ask(port, m, p)).replace(/"(uptimeSeconds|residentMemoryBytes)":[0-9]+|"timestamp":"0x[0-9a-f]+"|"hash":"0x[0-9a-f]+"/g, ""))
    if (engine) out.push("engine " + await fetch("http://127.0.0.1:" + (port + 2000), { method: "POST", headers: { "content-type": "application/json" }, body: "{}" }).then((r) => r.status, () => "closed"))
    return { answers: out.join("\n"), err }
  } finally { n.kill("SIGKILL"); live.delete(n) }
}
const file = (trusted, top = {}) => JSON.stringify({ rpc: { port: 0 }, mode: { trusted }, ...top }).replace('"port":0', '"port":RPC_PORT')
const light = (o, top = {}) => JSON.stringify({ rpc: { port: 0 }, mode: { light: { consensusRpcUrl: "$URL", executionRpcUrl: "$URL", ...o } }, ...top }).replace('"port":0', '"port":RPC_PORT')
const jobs = [], add = (label, text, args = [], engine = false) => jobs.push([label, text, args, engine]), P = ["--port", "RPC_PORT"]
add("empty", file({})); add("all fees", file({ chainId: 7, coinbaseIndex: 3, initialBalance: "12345", gasPrice: "9", baseFee: "8", blobBaseFee: "7", maxPriorityFeePerGas: "6", blockGasLimit: 9000000 }))
add("options win", file({ chainId: 7, coinbaseIndex: 3, initialBalance: "12345", gasPrice: "9", baseFee: "8", blobBaseFee: "7", maxPriorityFeePerGas: "6", blockGasLimit: 9000000 }), ["--chain-id", "8", "--coinbase-index", "1", "--initial-balance", "5", "--gas-price", "4", "--base-fee", "3", "--blob-base-fee", "2", "--max-priority-fee-per-gas", "1", "--block-gas-limit", "8000000"])
for (const [k, good, bad] of [["chainId", [1, 18446744073709551615n], [0, -1, 1.5, "1", null, 18446744073709551616n, true]], ["coinbaseIndex", [0, 9], [10, 255, 256, "1", null]], ["initialBalance", ["0", "+5", "1_000", "00012", "-0", (2n ** 256n - 1n).toString()], ["", "0x5", "-1", "_1", "1_", (2n ** 256n).toString(), 5, null, " 1"]], ["gasPrice", ["0"], [1]], ["baseFee", ["0"], [1]], ["blobBaseFee", ["1"], [1]], ["maxPriorityFeePerGas", ["0"], [1]], ["blockGasLimit", [21000], [0, "1", null]], ["genesis", [null, "$DIR/genesis.json", "genesis.json"], ["$DIR/none", 1, {}]], ["chainRlp", [null], [1, "$DIR/none"]], ["inMemory", [true, false], [1, "true", null]], ["fork", [null], [{}, [], "x", { url: 1 }, { url: "$URL", x: 1 }, { url: "$URL", blockNumber: "1" }, { url: "$URL", follow: 1 }, { url: "$URL", blockNumber: 1 }, { url: "$URL" }, { url: "ftp://x" }]], ["network", [], ["mainnet", "x", "holesky", 1, null]], ["nope", [], [1, null]], ["hardfork", [{}, { shanghaiTimestamp: 0 }], [null, 1, [], { x: 1 }, { shanghaiTimestamp: 5, cancunTimestamp: 1 }]], ["chain", [null], ["nope", 1]], ["datadir", [null], [1]], ["storageEngine", [], ["x", null]], ["syncMode", [], ["x", null]], ["cacheMb", [], [1, 4294967296n, "1"]], ["era1Dir", [null], [1]], ["bootnodes", [null], [1]], ["p2pPort", [], [65536, "1"]], ["maxPeers", [], [4294967296n]], ["p2p", [], [1, { x: 1 }, { snap: 1 }, { forkPolicy: "x" }]], ["engineSyncFallbackRpc", [null], [1]], ["executionFixtureRpcDir", [null], [1]]]) {
  const text = (v) => file({ [k]: "@" }).replace('"@"', typeof v === "bigint" ? String(v) : JSON.stringify(v))
  if (k === "network" ) { add("network with memory", file({ network: "sepolia", inMemory: true })); add("network and chain", file({ network: "sepolia", inMemory: true, chainId: 1 })); add("network and own chain", file({ network: "sepolia", inMemory: true, chainId: 11155111 })); add("network and genesis", file({ network: "sepolia", inMemory: true, genesis: "$DIR/genesis.json" })); add("network and fork", file({ network: "sepolia", inMemory: true, hardfork: {} })); add("network option", file({ inMemory: true, network: "sepolia" }), ["--network", "hoodi"]); add("network and mining", file({ network: "sepolia", inMemory: true, mining: { type: "auto" } })); add("memory option", file({ network: "hoodi" }), ["--in-memory"]) }
  for (const v of k === "network" ? bad.slice(1) : [...good, ...bad]) add(`${k} ${typeof v === "bigint" ? v : JSON.stringify(v)}`, text(v))
}
for (const m of [{ type: "auto" }, { type: "manual" }, { type: "interval", blockTime: 30 }, { type: "interval" }, { type: "interval", blockTime: 0 }, { type: "auto", blockTime: 1 }, { type: "x" }, {}, { blockTime: 3 }, { type: "manual", x: 1 }, null, "auto", { type: null }]) { add("mining " + JSON.stringify(m), file({ mining: m })); add("mining option over " + JSON.stringify(m), file({ mining: m }), ["--mining", "manual"]); add("block time over " + JSON.stringify(m), file({ mining: m }), ["--block-time", "9"]) }
add("interval option", file({ mining: { type: "manual" } }), ["--mining", "interval", "--block-time", "40"])
for (const rpc of [{}, { port: 1.5 }, { port: 65536 }, { port: "1" }, { port: null }, { host: "127.0.0.1" }, { host: " " }, { host: "" }, { host: 1 }, { host: null }, { x: 1 }, null, [], "x", { jwtSecretFile: "$DIR/jwt" }]) { add("rpc " + JSON.stringify(rpc), JSON.stringify({ rpc, mode: { trusted: {} } }), P) }
for (const engineRpc of [{ port: 0 }, { port: 0, jwtSecretFile: "$DIR/jwt" }, { port: 0, jwtSecretFile: null }, { port: 0, jwtSecretFile: "$DIR/none" }, { port: 0, jwtSecretFile: " " }, { port: 0, jwtSecretFile: 1 }, { port: 0, host: "127.0.0.1" }, { port: 0, host: "" }, { port: 65536 }, { x: 1 }, null, 1]) add("engineRpc " + JSON.stringify(engineRpc), file({}, { engineRpc }).replace('"port":0', '"port":ENGINE_PORT'), [], true)
add("engine option", file({}, { engineRpc: { port: 1, jwtSecretFile: "$DIR/none" } }), ["--engine-port", "ENGINE_PORT", "--authrpc.jwtsecret", "$DIR/jwt"], true)
for (const text of ["", "{", "[]", "1", "null", "{}", '{"mode":{}}', '{"mode":1}', '{"mode":{"x":{}}}', '{"mode":{"trusted":{},"light":{}}}', '{"mode":{"trusted":null}}', '{"mode":{"trusted":[]}}', '{"mode":{"trusted":{}},"x":1}', '{"rpc":{}}', '{"mode":{"trusted":{}},"mode":{"trusted":{}}}', '{"mode":{"trusted":{"chainId":1,"chainId":1}}}', ' {"mode" : { "trusted" : { } } } ', '{"mode":{"trusted":{}}}x']) add("text " + text, text, P)
add("light", light({})); add("light all", light({ network: "sepolia", checkpoint: "0x" + "ab".repeat(32), checkpointDir: "$DIR/c", maxCheckpointAgeSeconds: 5, strictCheckpointAge: false })); for (const n of ["mainnet", "sepolia", "holesky", "hoodi", "x", 1]) add("light network " + n, light({ network: n }))
for (const [k, l] of [["checkpoint", [null, "0x12", "ab".repeat(32), 1, "0X" + "ab".repeat(32)]], ["consensusRpcUrl", [1, null, "", "x", ",", "ftp://x", "$URL,$URL", "x,x,x,x,x,x,x,x,x"]], ["executionRpcUrl", [1, null, "", "x", ",", "x,x,x,x,x,x,x,x", "x,x,x,x,x,x,x,x,x"]], ["checkpointDir", [1, null]], ["maxCheckpointAgeSeconds", ["1", -1, null]], ["strictCheckpointAge", [1, null]], ["x", [1]]]) for (const v of l) add(`light ${k} ${JSON.stringify(v)}`, light({ [k]: v }))
add("light without url", '{"mode":{"light":{}}}', P); add("light url option", '{"mode":{"light":{}}}', [...P, "--consensus-rpc-url", "$URL", "--execution-rpc-url", "$URL", "--network", "hoodi"]); add("light with engine", light({}, { engineRpc: {} })); add("light with engine option", light({}), ["--engine-port", "ENGINE_PORT"]); add("light with trusted option", light({}), ["--chain-id", "5"]); add("trusted with light option", file({}), ["--checkpoint-dir", "$DIR"]); add("mode agrees", light({}), ["--mode", "light"]); add("mode disagrees", light({}), ["--mode", "trusted"]); add("other disagrees", file({}), ["--mode", "light", "--consensus-rpc-url", "$URL"])
// Valid settings of parts that this port does not have: it must refuse them, not ignore them.
const MISSING = [["chain", "ethereum"], ["datadir", "$DIR/data"], ["storageEngine", "flat_lsm"], ["syncMode", "full"], ["cacheMb", 64], ["era1Dir", "$DIR"], ["bootnodes", "enode://x"], ["p2pPort", 30303], ["maxPeers", 5], ["p2p", {}], ["engineSyncFallbackRpc", "$URL"], ["executionFixtureRpcDir", "$DIR"]]
let next = base + 10
const missing = MISSING.map(([k, v]) => [k, file({ [k]: v })]), total = jobs.length
async function worker() {
  for (let j; (j = jobs.shift()) !== undefined;) {
    const [label, text, args, engine] = j, port = next; next += 2
    const [a, b] = await Promise.all([outcome(binaries[0], text, args, port, engine), outcome(binaries[1], text, args, port + 1, engine)])
    stats.files++; stats[a.answers === "refused" ? "refused" : "accepted"]++
    if (a.answers === b.answers) continue
    // With an upstream node that fails, Zig calls eth_call reverted; the port reports the failure.
    if (a.answers.replace('"code":3,"message":"execution reverted"', '"code":-32603,"message":"Internal error"') === b.answers && text.includes("$URL") && text.includes("trusted")) { stats.known++; continue }
    stats.different++
    const x = a.answers.split("\n"), y = b.answers.split("\n"), i = x.findIndex((l, k) => l !== y[k])
    console.log(`DIFF ${label}\n  ref  ${x[i]?.slice(0, 260)} ${a.err.slice(0, 160)}\n  port ${y[i]?.slice(0, 260)} ${b.err.slice(0, 160)}`)
  }
}
await Promise.all([worker(), worker(), worker(), worker()])
for (const [k, text] of missing) { const r = await outcome(binaries[1], text, [], next++, false); if (r.answers === "refused" && r.err.includes("not supported by this port")) stats.unsupported++; else { stats.different++; console.log("NOT REFUSED " + k) } }
if (stats.files !== total || stats.accepted < 40) { stats.different++; console.log("too few files were accepted") }
console.log("SUMMARY " + JSON.stringify(stats))
rmSync(dir, { recursive: true, force: true })
process.exit(stats.different === 0 ? 0 : 1)
