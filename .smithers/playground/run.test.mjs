import assert from "node:assert/strict"
import { execFileSync } from "node:child_process"
import fs from "node:fs"
import { fileURLToPath } from "node:url"
import { test } from "node:test"
import { runInNewContext } from "node:vm"

const entry = fileURLToPath(new URL("./run.mjs", import.meta.url))
const run = (request) => JSON.parse(execFileSync(process.execPath, [entry, JSON.stringify(request)], {
  encoding: "utf8",
  timeout: 10_000
}))
const example = { method: "debug_traceCall", bytecode: "0x602a60005260206000f3" }
const hasNativeAddon =
  process.env.ZEVM_REQUIRE_NATIVE === "1" ||
  fs.existsSync(new URL("../../zig-out/lib/zevm.node", import.meta.url)) ||
  fs.existsSync(new URL("../../npm/zevm/src/zevm.wasm", import.meta.url))

test("runs an in-memory EVM program and returns its opcode trace", { skip: !hasNativeAddon }, () => {
  const result = run(example)
  assert.equal(result.failed, false)
  assert.equal(result.returnValue, "0x" + "2a".padStart(64, "0"))
  assert.equal(result.gasUsed, 21018)
  assert.deepEqual(result.steps.map((step) => step.op), ["PUSH1", "PUSH1", "MSTORE", "PUSH1", "PUSH1", "RETURN"])
  assert.deepEqual(run({ method: "eth_chainId", gas: 0 }), { result: "0x7a69" })
  assert.deepEqual(run({ method: "eth_blockNumber", gas: 0 }), { result: "0x0" })
})

test("bounds input and refuses arbitrary methods", () => {
  assert.deepEqual(run({ method: "evm_mine" }), { error: "Choose a supported operation" })
  assert.deepEqual(run({ ...example, gas: 0 }), { error: "Set a gas limit between 21000 and 250000" })
  assert.deepEqual(run({ ...example, gas: 250001 }), { error: "Set a gas limit between 21000 and 250000" })
  assert.deepEqual(run({ ...example, bytecode: "0xabc" }), { error: "Enter up to 2048 bytes of hex bytecode" })
})

test("metadata skips empty gas and switching back to a trace restores validation", () => {
  const html = fs.readFileSync(new URL("./index.html", import.meta.url), "utf8")
  const controls = new Map()
  function control(key) {
    if (!controls.has(key)) controls.set(key, {
      value: "0x", querySelector: control, rows: [], replaceChildren() {},
      closest: () => ({ classList: { toggle() {} } }),
      addEventListener(name, fn) { this[name] = fn }, removeEventListener() {}
    })
    return controls.get(key)
  }
  const method = control("method"), gas = control("gas")
  method.value = "debug_traceCall"
  gas.value = ""
  gas.reportValidity = () => gas.value !== ""
  control("form").elements = { method, gas, bytecode: control("bytecode"), calldata: control("calldata") }
  const window = control("window")
  const parent = { postMessage() {} }
  const document = {
    querySelector: control, querySelectorAll: () => [],
    documentElement: { dataset: { smithersNonce: "a".repeat(24) } }
  }
  const sent = []
  const port = { postMessage: message => sent.push(message) }
  runInNewContext(html.match(/<script>([\s\S]*?)<\/script>/)[1], {
    document, parent, window, setTimeout() {}, clearTimeout() {}
  })
  window.message({
    source: parent, origin: "https://smithers.sh", ports: [port],
    data: { jsonrpc: "2.0", id: "playground", result: { flow: "playground/exec" } }
  })
  const click = () => control("#runBtn").click({ isTrusted: true, preventDefault() {} })
  for (const [name, result] of [["eth_blockNumber", "0x0"], ["eth_chainId", "0x7a69"]]) {
    method.value = name
    method.change()
    assert.equal(gas.disabled, true)
    click()
    const { params, id } = sent.shift()
    assert.deepEqual({ ...params }, { method: name })
    port.onmessage({ data: { jsonrpc: "2.0", id, result: { result } } })
    assert.deepEqual(JSON.parse(control("output").textContent), { result })
  }
  method.value = "debug_traceCall"
  method.change()
  assert.equal(gas.disabled, false)
  click()
  assert.equal(sent.length, 0)
  gas.value = "30000"
  click()
  assert.equal(sent[0].params.gas, 30000)
})

test("playground HTML CSP hashes match inline style and script", () => {
  const cspScript = fileURLToPath(new URL("./csp.mjs", import.meta.url))
  const out = execFileSync(process.execPath, [cspScript, "--check"], { encoding: "utf8" })
  assert.match(out, /playground-csp: ok/)
})
