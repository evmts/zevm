import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";
import { createWasmBackend } from "../src/browser.js";
import { testLightClient } from "./browser-light-smoke.mjs";

// ZEVM_WASM selects another build of the reactor, such as zig-out/npm/browser/zevm.opt.wasm.
const wasmFile = process.env.ZEVM_WASM ?? new URL("../../../zig-out/npm/browser/zevm.wasm", import.meta.url);
const wasmBytes = await readFile(wasmFile);
const wasm = await WebAssembly.compile(wasmBytes);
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
await testBlobTransaction();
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

// Sends the public execution-apis blob transaction (one blob with its KZG commitment and proof)
// through eth_sendRawTransaction. Acceptance requires the reactor to load its KZG settings and
// verify the proof, and the reactor carries only the verify-only subset of the ceremony file.
async function testBlobTransaction() {
  // Voltaire vendors execution-apis, so this needs no checkout beyond the pinned native dependencies.
  const fixtures = new URL("../../../../voltaire/vendor/execution-apis/tests/", import.meta.url);
  const exchange = await readFile(new URL("eth_sendRawTransaction/send-blob-tx.io", fixtures), "utf8");
  const sent = JSON.parse(exchange.split("\n").find((line) => line.startsWith(">> ")).slice(3));
  const expected = JSON.parse(exchange.split("\n").find((line) => line.startsWith("<< ")).slice(3));
  const sender = "0x1f4924b14f34e24159387c0a4cdbaa32f3ddb0cf";
  const zeroBlobHash = "0x010657f37554c781402a22917dee2f75def7ab966d7b770905398eba3c444014";

  // The ceremony file lists 4096 Lagrange G1, 65 G2, then 4096 monomial G1 points.
  const setup = (await readFile(
    new URL("../../../../voltaire/packages/voltaire-zig/lib/c-kzg-4844/src/trusted_setup.txt", import.meta.url),
    "utf8",
  )).split(/\s+/);
  assert.deepEqual(setup.slice(0, 2), ["4096", "65"]);
  const point = (index) => Buffer.from(setup[2 + index], "hex");
  const [lagrange, g2, monomial] = [0, 4096, 4096 + 65];
  assert.ok(wasmBytes.includes(point(g2 + 1)), "reactor lacks KZG G2[1]");
  assert.ok(wasmBytes.includes(point(g2 + 64)), "reactor lacks KZG G2[64]");
  assert.ok(wasmBytes.includes(point(monomial + 63)), "reactor lacks monomial KZG G1[63]");
  assert.ok(!wasmBytes.includes(point(monomial + 64)), "reactor embeds monomial KZG G1 points past one cell");
  assert.ok(!wasmBytes.includes(point(lagrange)), "reactor embeds the Lagrange KZG setup");

  // The fixture is signed for the execution-apis test chain and pays less than the dev base fee.
  const backend = await createWasmBackend({ wasm, chainId: 3503995874084926 });
  const call = (method, params = []) => {
    const response = JSON.parse(backend.rpc(JSON.stringify({ jsonrpc: "2.0", id: 1, method, params })));
    assert.equal(response.error, undefined, `${method}: ${JSON.stringify(response.error)}`);
    return response.result;
  };
  try {
    assert.equal(call("anvil_setNextBlockBaseFeePerGas", ["0x7"]), true);
    call("anvil_mine", ["0x1"]);
    call("anvil_setBalance", [sender, "0x56bc75e2d63100000"]);
    const started = performance.now();
    assert.equal(call("eth_sendRawTransaction", sent.params), expected.result);
    const elapsed = performance.now() - started;
    const transaction = call("eth_getTransactionByHash", [expected.result]);
    assert.equal(transaction.from, sender);
    assert.deepEqual(transaction.blobVersionedHashes, [zeroBlobHash]);
    call("anvil_mine", ["0x1"]);
    const receipt = call("eth_getTransactionReceipt", [expected.result]);
    assert.equal(receipt.status, "0x1");
    assert.equal(receipt.type, "0x3");
    assert.equal(receipt.blobGasUsed, "0x20000");
    console.log(`browser blob transaction KZG verification passed (${elapsed.toFixed(0)} ms incl. settings load)`);
  } finally {
    backend.close();
  }
}
