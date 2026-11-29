import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";
import { createWasmBackend } from "../src/browser.js";
import { testLightClient } from "./browser-light-smoke.mjs";

const wasm = await WebAssembly.compile(await readFile(new URL("../../../zig-out/npm/browser/zevm.wasm", import.meta.url)));
const wasiFunctions = new Set([
  "clock_time_get", "fd_close", "fd_fdstat_get", "fd_filestat_get", "fd_pwrite",
  "fd_prestat_get", "fd_prestat_dir_name", "fd_read", "fd_seek", "fd_write", "path_open", "proc_exit",
]);
for (const { module, name, kind } of WebAssembly.Module.imports(wasm)) {
  assert.equal(kind, "function");
  assert.ok(
    module === "wasi_snapshot_preview1" && wasiFunctions.has(name) ||
    module === "env" && ["js_opcode_callback", "js_precompile_callback"].includes(name),
    `Unexpected ZEVM WASM import: ${module}.${name}`,
  );
}
const node = await createWasmBackend({ wasm });
const other = await createWasmBackend({ wasm, chainId: 1 });
const address = "0x0000000000000000000000000000000000000123";
const request = (method, params = []) => ({ jsonrpc: "2.0", id: 42, method, params });
const rpc = (method, params) => JSON.parse(node.rpc(JSON.stringify(request(method, params))));
const otherRpc = (method, params) => JSON.parse(other.rpc(JSON.stringify(request(method, params))));
const precompileVectors = "../../../.deps/voltaire/packages/voltaire-zig/src/evm/precompiles/vectors/";
try {
  assert.equal(rpc("eth_chainId").result, "0x7a69");
  assert.equal(otherRpc("eth_chainId").result, "0x1");
  assert.equal(node.rpc(JSON.stringify({ jsonrpc: "2.0", method: "anvil_setCode", params: [address, "0x602a60005260206000f3"] })), null);
  assert.equal(rpc("eth_call", [{ to: address }, "latest"]).result, "0x" + "00".repeat(31) + "2a");
  assert.equal(otherRpc("eth_getCode", [address, "latest"]).result, "0x");
  const batch = JSON.parse(node.rpc(JSON.stringify([
    request("eth_chainId"),
    request("debug_traceTransaction", ["0x" + "00".repeat(32)]),
    request("debug_traceUnsupported", []),
  ])));
  assert.equal(batch[0].result, "0x7a69");
  assert.equal(batch[1].error.code, -32000);
  assert.equal(batch[2].error.code, -32601);
  const filterId = rpc("eth_newBlockFilter").result;
  assert.match(filterId, /^0x[0-9a-f]+$/i);
  assert.equal(rpc("eth_uninstallFilter", [filterId]).result, true);
  const trace = rpc("debug_traceCall", [{ to: address }, "latest"]).result;
  assert.equal(trace.failed, false);
  assert.ok(Array.isArray(trace.structLogs) && trace.structLogs.length > 0);
  assert.equal(JSON.parse(node.rpc("{")).error.code, -32700);
  assert.equal(otherRpc("anvil_setNextBlockTimestamp", ["0x70000000"]).result, true);
  for (const [name, id] of [["g1_add", "0b"], ["g1_msm", "0c"], ["g2_add", "0d"], ["g2_msm", "0e"]]) {
    const vectors = await readFile(new URL(`${precompileVectors}eip2537_${name}.txt`, import.meta.url), "utf8");
    const [, data, expected] = vectors.split("\n").find((line) => line && !line.startsWith("#")).split("|");
    const result = otherRpc("eth_call", [{ to: `0x${"00".repeat(19)}${id}`, data: `0x${data}` }, "pending"]);
    assert.equal(result.result, `0x${expected}`, name);
  }
} finally {
  node.close();
  node.close();
  other.close();
}
assert.throws(() => node.rpc("{}"), /closed/);
console.log("browser reactor execution smoke passed");
await testLightClient(wasm);
console.log("browser light-client sync, proof and mutation replay smoke passed");
