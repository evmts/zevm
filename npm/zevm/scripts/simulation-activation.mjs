// Run from a checkout with ZEVM_NATIVE_PATH and ZEVM_WASM pointing at the candidate.
// For a historical control, pass --control /path/to/node_modules/@evmts/zevm 0.2.0.
// Control discrepancies are reported separately and never relax the candidate checks.
import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";
import { resolve } from "node:path";
import { pathToFileURL } from "node:url";

const [mode, directory, pin, ...extra] = process.argv.slice(2);
const control = mode === "--control";
assert.ok(mode === undefined || (control && directory && pin && !extra.length), "expected --control PACKAGE_DIR VERSION");
const root = control ? pathToFileURL(resolve(directory) + "/") : new URL("../", import.meta.url);
const manifest = JSON.parse(await readFile(new URL("package.json", root), "utf8"));
assert.equal(manifest.name, "@evmts/zevm");
if (control) {
  assert.equal(manifest.version, pin);
  delete process.env.ZEVM_NATIVE_PATH; // load the control's own optional platform package
} else {
  assert.ok(process.env.ZEVM_NATIVE_PATH && process.env.ZEVM_WASM, "set ZEVM_NATIVE_PATH and ZEVM_WASM");
  process.env.ZEVM_NATIVE_PATH = resolve(process.env.ZEVM_NATIVE_PATH);
}
const { NativeNode } = await import(new URL("src/index.js", root));
const { createWasmBackend } = await import(new URL("src/browser.js", root));
const wasm = await WebAssembly.compile(await readFile(control ? new URL("src/zevm.wasm", root) : process.env.ZEVM_WASM));
const build = { cohort: control ? "control" : "candidate", version: manifest.version };

const from = "0xf39fd6e51aad88f6f4ce6ab8827279cfffb92266";
const to = "0x" + "12".repeat(20);
const child = "56".repeat(20);
const word = n => n.toString(16).padStart(64, "0");
const answer = "0x" + word(42);
const ret = "60005260206000f3";
const add = "6002602801" + ret;
const copy = "602a6000526020600060205e60206020f3";
const clear = "6001600055600060005500";
const optional = "6020602060006000600073" + child + "5af160005260406000f3";
const cases = [
  { fork: "berlin", name: "legacy", code: add, result: answer, type: "0x0" },
  { fork: "berlin", name: "access", code: add, result: answer, type: "0x1", fields: { accessList: [] } },
  { fork: "shanghai", name: "mcopy", code: copy, error: -32015, gas: 500000 },
  { fork: "cancun", name: "mcopy", code: copy, result: answer, gas: 21036 },
  { fork: "osaka", name: "refund", code: clear, gas: 34570, peak: 43212 },
  { fork: "osaka", name: "floor", code: clear, fields: { data: "0x" + "ff".repeat(1000) }, gas: 61000 },
  { fork: "osaka", name: "revert", code: "60006000fd", fields: { gas: "0x520e" }, error: 3, gas: 21006 },
  { fork: "osaka", name: "child", code: optional, result: "0x" + word(1) + word(42) },
  { fork: "osaka", name: "number", code: "4360005500" },
  { fork: "osaka", name: "transfer", code: "", fields: { value: "0x1" } },
  { fork: "amsterdam", name: "transfer", code: "", fields: { value: "0x1" } },
];

let total = 0;
let differences = 0;
let id = 0;
for (const backend of ["native", "wasm"]) {
  for (const hardfork of new Set(cases.map(item => item.fork))) {
    const options = { hardfork, chainId: 31337 };
    const node = backend === "native" ? new NativeNode(options) : await createWasmBackend({ ...options, wasm });
    async function rpc(method, params) {
      const request = { jsonrpc: "2.0", method, params, id: ++id };
      const reply = JSON.parse(await node.rpc(JSON.stringify(request)));
      assert.equal(reply.id, request.id);
      if (reply.error) throw new Error(method + " " + JSON.stringify(reply.error));
      return reply.result;
    }
    async function setCode(address, hex) {
      await rpc("anvil_setCode", [address, "0x" + hex]);
      assert.equal(await rpc("eth_getCode", [address, "latest"]), "0x" + hex);
    }
    try {
      for (const item of cases.filter(test => test.fork === hardfork)) {
        if (item.name === "child") await setCode("0x" + child, "6000545060015450602a" + ret);
        await setCode(to, item.code);
        const tx = { from, to, gas: "0x7a120", ...item.fields };
        let plain;
        for (const traceTransfers of [false, true]) {
          const row = { ...build, backend, hardfork, test: item.name, traceTransfers,
            requestedType: tx.type ?? (tx.accessList ? "auto-access" : "auto"), evaluator: null };
          total++;
          try {
            const simulate = async flags => (await rpc("eth_simulateV1", [{
              blockStateCalls: [{ calls: [tx] }], returnFullTransactions: true, traceTransfers, ...flags,
            }, "latest"]))[0];
            const block = await simulate();
            const call = block.calls[0];
            if (!traceTransfers) plain = block.hash;
            Object.assign(row, { type: block.transactions[0].type, status: call.status, result: call.returnData,
              gas: Number(call.gasUsed), peak: Number(call.maxUsedGas), error: call.error?.code,
              logs: call.logs.map(log => log.address), evaluator: call.zevmEvaluator ?? null });
            assert.equal(row.type, item.type ?? "0x2");
            assert.equal(row.status, item.error ? "0x0" : "0x1");
            assert.equal(row.error, item.error);
            assert.equal(row.result, item.result ?? "0x");
            if (item.error === 3) assert.equal(call.error.data, "0x");
            if (item.gas) assert.equal(row.gas, item.gas);
            assert.equal(row.peak, item.peak ?? row.gas);
            assert.equal(Number(block.gasUsed), row.gas);
            const protocol = "0x" + "ff".repeat(19) + "fe";
            const synthetic = "0x" + "ee".repeat(20);
            const expected = hardfork === "amsterdam" ? [protocol] : traceTransfers ? [synthetic] : [];
            assert.deepEqual(row.logs, item.name === "transfer" ? expected : []);
            // Synthetic transfers never enter the header commitments.
            if (traceTransfers && plain) assert.equal(block.hash, plain);
            if (item.name === "child") {
              assert.equal(await rpc("eth_call", [tx, "latest"]), item.result);
              row.estimate = await rpc("eth_estimateGas", [tx, "latest"]);
              row.replay = await rpc("eth_call", [{ ...tx, gas: row.estimate }, "latest"]);
              // The least gas for parent success leaves this optional child out of gas.
              assert.equal(row.replay, "0x" + word(0) + word(0));
            }
            if (!control || item.name === "number") {
              const observed = await simulate({ zevmTrace: true });
              const { zevmInspection, zevmEvaluator, ...unchanged } = observed.calls[0];
              row.evaluator = zevmEvaluator ?? null;
              if (!control) {
                assert.equal(call.zevmEvaluator, undefined);
                assert.ok(["guillotine", "guillotine_mini", "transfer", "precompile_override", "external"].includes(zevmEvaluator),
                  "missing or unknown ZEVM evaluator");
              }
              assert.equal(observed.hash, block.hash);
              assert.deepEqual(unchanged, call);
              if (item.name === "number") {
                // Supported Mini executions provide both fields. Native Guillotine
                // can omit them when transfer collection is disabled.
                if (backend === "wasm" || traceTransfers || zevmInspection) {
                  assert.equal(zevmInspection.callTrace.to, to);
                  assert.equal(zevmInspection.callTrace.gasUsed, call.gasUsed);
                  const written = zevmInspection.stateDiff.post[to].storage["0x" + word(0)];
                  assert.equal(written, "0x" + word(1));
                  assert.equal(Number(observed.number), 1);
                  row.written = written;
                }
              }
            }
            assert.equal(BigInt(await rpc("eth_getStorageAt", [to, "0x0", "latest"])), 0n);
          } catch (error) {
            row.difference = error.message;
            differences++;
          }
          console.log(JSON.stringify(row));
        }
      }
    } finally {
      node.close();
    }
  }
}
assert.equal(total, 4 * cases.length);
console.log(JSON.stringify({ ...build, total, differences }));
if (!control && differences > 0) process.exitCode = 1;
