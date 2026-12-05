// Micro-benchmark for the browser reactors under Node's WebAssembly runtime.
// Usage: node npm/zevm/scripts/browser-bench.mjs [path/to/zevm.wasm|zevm-light.wasm] [--json out.json]
//        [--rounds N] [--signer path/to/zevm.wasm]
// Each timed workload asserts its result, and 153 upstream vectors for the BN254 and BLS12-381
// precompiles (0x06-0x08, 0x0b-0x11) must match. Other precompiles are not covered here.
// A light-only reactor (no zevm_node_create) runs the light workloads only; --signer names the
// combined reactor that signs the light smoke's transaction (default: zevm.wasm beside it).
import assert from "node:assert/strict";
import { createHash } from "node:crypto";
import { readFile, writeFile } from "node:fs/promises";
import { dirname, join, resolve } from "node:path";
import { performance } from "node:perf_hooks";
import { createWasmBackend } from "../src/browser.js";
import { createFixtureLightClient, createTransaction, testLightClient } from "./browser-light-smoke.mjs";

const args = process.argv.slice(2);
let wasmPath = new URL("../../../zig-out/npm/browser/zevm.wasm", import.meta.url);
let jsonPath = null;
let signerPath = null;
let rounds = 5;
for (let i = 0; i < args.length; i++) {
  if (args[i] === "--json") jsonPath = args[++i];
  else if (args[i] === "--rounds") rounds = Number(args[++i]);
  else if (args[i] === "--signer") signerPath = args[++i];
  else wasmPath = args[i];
}
assert.ok(Number.isSafeInteger(rounds) && rounds > 0, "--rounds must be a positive integer");

const bytes = await readFile(wasmPath);
const vectors = new URL("../../../.deps/voltaire/packages/voltaire-zig/src/evm/precompiles/vectors/", import.meta.url);
const vector = async (file, name) => {
  const text = await readFile(new URL(file, vectors), "utf8");
  const line = text.split("\n").find((entry) => entry.startsWith(`${name}|`));
  assert.ok(line, `${file} lacks ${name}`);
  const [, input, expected] = line.split("|");
  return { input: `0x${input}`, expected: `0x${expected}` };
};
const median = (values) => values.toSorted((a, b) => a - b)[Math.floor(values.length / 2)];
const word = (hex) => hex.padStart(64, "0");
const precompile = (id) => `0x${id.toString(16).padStart(40, "0")}`;

const compileTimes = [];
let wasm;
for (let i = 0; i < rounds; i++) {
  const start = performance.now();
  wasm = await WebAssembly.compile(bytes);
  compileTimes.push(performance.now() - start);
}

const lightOnly = !WebAssembly.Module.exports(wasm).some(({ name }) => name === "zevm_node_create");
const besideWasm = typeof wasmPath === "string"
  ? join(dirname(resolve(wasmPath)), "zevm.wasm")
  : new URL("zevm.wasm", wasmPath);
const signer = lightOnly ? await WebAssembly.compile(await readFile(signerPath ?? besideWasm)) : wasm;
const results = {};
let vectorCount = 0;
if (!lightOnly) vectorCount = await benchTrusted();

// Light mode: proof-verified reads and EVM execution against the fixture chain.
const transaction = await createTransaction(signer);
const fixture = await createFixtureLightClient(wasm, transaction);
const lightRequest = (method, params) => ({ jsonrpc: "2.0", id: 1, method, params });
const lightCall = (method, params, expected) => async () => {
  const response = JSON.parse(await fixture.rpc(lightRequest(method, params)));
  assert.equal(response.result, expected, `${method}: ${JSON.stringify(response.error)}`);
};
const lightWorkloads = [
  ["light eth_getBalance (account proof verify)", 200,
    lightCall("eth_getBalance", ["0x0000000000000000000000000000000000000123", "latest"], "0x0")],
  ["light eth_call init code (proofs + EVM)", 200,
    lightCall("eth_call", [{ data: "0x602a60005260206000f3" }, "latest"], `0x${word("2a")}`)],
  ["light eth_estimateGas transfer", 100,
    lightCall("eth_estimateGas", [{ to: "0x0000000000000000000000000000000000000123" }, "latest"], "0x5208")],
  ["light eth_sendRawTransaction (decode, sender recovery, relay)", 200,
    lightCall("eth_sendRawTransaction", [transaction.raw], transaction.hash)],
];
try {
  for (const [name, iterations, run] of lightWorkloads) {
    await run();
    const samples = [];
    for (let round = 0; round < rounds; round++) {
      const start = performance.now();
      for (let i = 0; i < iterations; i++) await run();
      samples.push((performance.now() - start) / iterations);
    }
    results[`${name} (ms/op)`] = median(samples);
  }
} finally {
  fixture.close();
}

const lightTimes = [];
for (let round = 0; round < Math.min(rounds, 3); round++) {
  const start = performance.now();
  await testLightClient(wasm, signer);
  lightTimes.push(performance.now() - start);
}
results["light client smoke incl. BLS sync-committee verify (ms)"] = median(lightTimes);
results["WebAssembly.compile (ms)"] = median(compileTimes);

async function benchTrusted() {
  const createTimes = [];
  for (let i = 0; i < rounds; i++) {
    const start = performance.now();
    const probe = await createWasmBackend({ wasm });
    createTimes.push(performance.now() - start);
    probe.close();
  }

  const node = await createWasmBackend({ wasm, chainId: 1 });
  let id = 0;
  const rpc = (method, params = []) => {
    const response = JSON.parse(node.rpc(JSON.stringify({ jsonrpc: "2.0", id: ++id, method, params })));
    assert.equal(response.error, undefined, `${method}: ${JSON.stringify(response.error)}`);
    return response.result;
  };

  // Mainnet activates Prague by timestamp; the pending block then runs every precompile.
  assert.equal(rpc("anvil_setNextBlockTimestamp", ["0x70000000"]), true);

  // 200,000 iterations of PUSH/SWAP/SUB/DUP/JUMPI, then return the counter (zero).
  const loopAddress = "0x00000000000000000000000000000000000b0001";
  rpc("anvil_setCode", [loopAddress, "0x62030d405b6001900380600457" + "60005260206000f3"]);
  const answerAddress = "0x00000000000000000000000000000000000b0002";
  rpc("anvil_setCode", [answerAddress, "0x602a60005260206000f3"]);

  // ECRECOVER input: a transaction signed by the first dev account, checked against that account.
  const [from] = rpc("eth_accounts");
  const digest = `0x${createHash("sha256").update("zevm browser bench").digest("hex")}`;
  const signature = rpc("eth_sign", [from, digest]).slice(2);
  const signedHash = rpc("web3_sha3", [
    `0x${Buffer.concat([Buffer.from("\x19Ethereum Signed Message:\n32"), Buffer.from(digest.slice(2), "hex")]).toString("hex")}`,
  ]);
  const ecrecoverInput = `0x${signedHash.slice(2)}${word(signature.slice(128, 130))}${signature.slice(0, 128)}`;
  const ecrecoverExpected = `0x${word(from.slice(2).toLowerCase())}`;

  const pairing = await vector("eip2537_pairing.txt", "bls_pairing_bilinearity_e(G1,G2)*e(P1,G2)*e(P1+G1,-G2)=1");
  const g1Msm = await vector("eip2537_g1_msm.txt", "bls_g1msm_multiple");
  const bn254Pairing = await vector("eip197_pairing.txt", "jeff1");

  const call = (to, data, expected, gas = "0x1c9c380") => () =>
    assert.equal(rpc("eth_call", [{ to, data, gas }, "pending"]), expected, `eth_call to ${to}`);

  // Every upstream precompile vector must still produce its recorded output.
  let vectorCount = 0;
  for (const [file, address] of [
    ["eip196_add", 6], ["eip196_mul", 7], ["eip197_pairing", 8], ["eip2537_g1_add", 0x0b], ["eip2537_g1_msm", 0x0c],
    ["eip2537_g2_add", 0x0d], ["eip2537_g2_msm", 0x0e], ["eip2537_pairing", 0x0f], ["eip2537_map_fp_to_g1", 0x10],
    ["eip2537_map_fp2_to_g2", 0x11],
  ]) {
    const text = await readFile(new URL(`${file}.txt`, vectors), "utf8");
    for (const line of text.split("\n")) {
      if (!line || line.startsWith("#")) continue;
      const [name, input, expected] = line.split("|");
      assert.equal(rpc("eth_call", [{ to: precompile(address), data: `0x${input}` }, "pending"]), `0x${expected}`, name);
      vectorCount += 1;
    }
  }

  const workloads = [
    ["eth_chainId", 2000, () => assert.equal(rpc("eth_chainId"), "0x1")],
    ["eth_call return 42", 1000, call(answerAddress, "0x", `0x${word("2a")}`)],
    ["eth_call 200k-iteration loop", 5, call(loopAddress, "0x", `0x${word("0")}`)],
    ["ecrecover precompile (secp256k1)", 200, call(precompile(1), ecrecoverInput, ecrecoverExpected)],
    ["BLS12-381 pairing precompile, 3 pairs", 5, call(precompile(0x0f), pairing.input, pairing.expected)],
    ["BLS12-381 G1 MSM precompile", 5, call(precompile(0x0c), g1Msm.input, g1Msm.expected)],
    ["BN254 pairing precompile", 5, call(precompile(8), bn254Pairing.input, bn254Pairing.expected)],
  ];

  for (const [name, iterations, run] of workloads) {
    run();
    const samples = [];
    for (let round = 0; round < rounds; round++) {
      const start = performance.now();
      for (let i = 0; i < iterations; i++) run();
      samples.push((performance.now() - start) / iterations);
    }
    results[`${name} (ms/op)`] = median(samples);
  }
  node.close();

  results["createWasmBackend (ms)"] = median(createTimes);
  return vectorCount;
}

const report = {
  wasm: String(wasmPath), wasm_bytes: bytes.length, light_only: lightOnly, node: process.version, rounds,
  precompile_vectors: vectorCount, results,
};
console.log(`precompile vectors passed: ${vectorCount}`);
for (const [name, value] of Object.entries(results)) console.log(`${name.padEnd(62)} ${value.toFixed(4)}`);
if (jsonPath) await writeFile(jsonPath, `${JSON.stringify(report, null, 2)}\n`);
