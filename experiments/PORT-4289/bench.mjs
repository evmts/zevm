// node bench.mjs [transfers=200] [cases=64] [threads=cores] [rounds=7]
// Compares today's platform addon with universe images on identical input and
// fails if any strategy produces a different result. Prints one JSON document.
import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { mkdtempSync, statSync } from "node:fs";
import { availableParallelism, cpus } from "node:os";
import { join } from "node:path";
import { fileURLToPath } from "node:url";
import { locateNative, locateWasm, openNative } from "./locate.mjs";
import { runCases } from "./pool.mjs";
import { client, prepare, runCase } from "./scenario.mjs";
import { createUniverse, encodeImage, loadEngine, openUniverse } from "./universe.mjs";

const [transfers = 200, cases = 64, threads = availableParallelism(), rounds = 7] = process.argv.slice(2).map(Number);
const native = locateNative();
if (!native) throw new Error("the platform addon for this host is not installed, so there is no baseline");
const nativeRpc = openNative(native);
const engine = loadEngine(locateWasm());

const median = (values) => values.toSorted((a, b) => a - b)[values.length >> 1];
const stat = (values) => ({ median: +median(values).toFixed(2), min: +Math.min(...values).toFixed(2), max: +Math.max(...values).toFixed(2) });
async function time(count, task) {
  const values = [];
  let result;
  for (let i = 0; i < count; i += 1) {
    const started = performance.now();
    result = await task(i);
    values.push(performance.now() - started);
  }
  return [stat(values), result];
}

const report = {
  host: { platform: process.platform, arch: process.arch, cpu: cpus()[0]?.model, cores: cpus().length, node: process.version },
  input: { transfers, cases, threads, rounds },
  ms: {},
};

// 1. Reaching the prepared chain.
const universe = createUniverse(engine);
const chain = prepare((request) => universe.rpc(request), transfers);
let image;
[report.ms.captureImage, image] = await time(rounds, () => universe.capture());
report.image = { fileBytes: encodeImage(image).length, pageBytes: image.data.length };
[report.ms.nativeReplay] = await time(rounds, () => {
  const node = openNative(native);
  assert.deepEqual(prepare(node.rpc, transfers), chain);
  node.close();
});
[report.ms.openImage] = await time(rounds * 3, () => openUniverse(engine, image).close());

// 2. The addon's own export: fast, but does it keep the history?
const source = openNative(native);
prepare(source.rpc, transfers);
let restored;
[report.ms.nativeDumpAndLoad, restored] = await time(rounds, () => {
  const node = openNative(native);
  client(node.rpc).call("anvil_loadState", [client(source.rpc).call("anvil_dumpState")]);
  return node;
});
const restoredClient = client(restored.rpc);
report.nativeDumpKeeps = {
  blockNumber: Number(restoredClient.call("eth_blockNumber")),
  receipt: restoredClient.call("eth_getTransactionReceipt", [chain.last]) !== null,
  logs: restoredClient.call("eth_getLogs", [{ fromBlock: "0x0", toBlock: "latest" }]).length,
};

// 3. A fresh process, as test runners start one per file.
const file = join(mkdtempSync(join(process.cwd(), "bench-")), "chain.zevm");
const demo = fileURLToPath(new URL("./demo.mjs", import.meta.url));
const child = (...args) => {
  const out = spawnSync(process.execPath, [demo, ...args, String(transfers)], { encoding: "utf8" });
  assert.equal(out.status, 0, out.stderr);
  return JSON.parse(out.stdout).digest;
};
child("save", file);
let viaImage;
let viaReplay;
[report.ms.processNativeReplay, viaReplay] = await time(rounds, () => child("replay", file));
[report.ms.processOpenImage, viaImage] = await time(rounds, () => child("open", file));
let viaQuick;
[report.ms.processOpenImageQuick, viaQuick] = await time(rounds, () => child("quick", file));
assert.equal(viaQuick, viaReplay);
assert.equal(viaImage, viaReplay, "image process and native process disagree");

// 4. Many isolated cases across threads.
const job = { engine, image, native, chain, cases, threads };
let expected;
let actual;
[report.ms.casesNativeRevert, expected] = await time(rounds, () => runCases({ ...job, mode: "native" }));
[report.ms.casesImage, actual] = await time(rounds, () => runCases({ ...job, mode: "image" }));
assert.deepEqual(actual, expected, "image cases and native cases disagree");
assert.equal(new Set(actual).size, cases);

// 5. Live branches: this many independent chains open at the same time.
const live = Math.min(cases, 64);
const [branchTime, branches] = await time(1, () => Array.from({ length: live }, () => openUniverse(engine, image)));
branches.forEach((branch, i) => assert.equal(runCase((request) => branch.rpc(request), chain, i), expected[i]));
report.ms[`open${live}LiveBranches`] = branchTime.median;
report.ms[`native${live}LiveBranchesByReplay`] = (await time(1, () => {
  for (let i = 0; i < live; i += 1) prepare(openNative(native).rpc, transfers);
}))[0].median;

// 6. Adverse case: pure interpretation, 200,000 loop iterations.
const loop = JSON.stringify({ jsonrpc: "2.0", id: 1, method: "eth_call", params: [{ data: "0x62030d405b6001900380600457602a60005260206000f3", gas: "0x1c9c380" }, "latest"] });
const run = (send) => {
  const reply = JSON.parse(send(loop));
  assert.equal(BigInt(reply.result), 42n, JSON.stringify(reply.error));
};
run(nativeRpc.rpc);
for (let i = 0; i < 20; i += 1) run((request) => universe.rpc(request));
[report.ms.loopNative] = await time(rounds, () => run(nativeRpc.rpc));
[report.ms.loopWasm] = await time(rounds, () => run((request) => universe.rpc(request)));

report.files = { addonBytes: statSync(native).size, wasmBytes: statSync(locateWasm()).size };
report.identicalResults = true;
console.log(JSON.stringify(report, null, 2));
