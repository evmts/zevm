// usage: node bench/run.mjs <zevmDir> <addon> <outDir> [accounts] [blocks] [branches] [runs]
import { execFileSync } from "node:child_process";
import { mkdirSync, writeFileSync } from "node:fs";
import { cpus } from "node:os";
import { join } from "node:path";
import { fileURLToPath } from "node:url";
import { encodeImage } from "../src/portable-node.mjs";
import { address, client, ms, openNative, openPortable, percentile, warm } from "./workload.mjs";
import { runPool } from "./pool.mjs";

const [zevmDir, addon, out, accounts = 2000, blocks = 200, branches = 2000, runs = 15] = process.argv.slice(2);
if (!out) throw new Error("usage: run.mjs <zevmDir> <addon> <outDir> [accounts] [blocks] [branches] [runs]");
mkdirSync(out, { recursive: true });
const size = { accounts: +accounts, blocks: +blocks };
const report = { machine: `${process.platform}-${process.arch} ${cpus()[0].model} x${cpus().length}`, node: process.version, size };

const native = openNative(addon), { runtime, node } = await openPortable(zevmDir);
let t = performance.now();
const from = warm(client(native), size);
report.warmNativeMs = ms(performance.now() - t);
t = performance.now();
warm(client(node), size);
report.warmPortableMs = ms(performance.now() - t);
const head = client(native)("eth_getBlockByNumber", ["latest", false]);
if (head.hash !== client(node)("eth_getBlockByNumber", ["latest", false]).hash) throw new Error("backends diverged");

t = performance.now();
const image = node.freeze();
report.freezeMs = ms(performance.now() - t);
const file = encodeImage(image), dump = client(native)("anvil_dumpState");
report.imageBytes = file.length; report.memoryBytes = image.pages * 65536; report.dumpStateBytes = dump.length;
writeFileSync(join(out, "node.zevmimg"), file);
writeFileSync(join(out, "state.hex"), dump);

const cold = fileURLToPath(new URL("./cold.mjs", import.meta.url));
const samples = { replay: [], loadstate: [], image: [] }, last = {};
for (let i = 0; i < +runs; i++) for (const mode of Object.keys(samples)) { // interleaved: the machine may be shared
  last[mode] = JSON.parse(execFileSync(process.execPath, [cold, mode, zevmDir, addon, out, accounts, blocks]));
  samples[mode].push(last[mode].ready);
}
report.coldStart = Object.fromEntries(Object.entries(samples).map(([mode, list]) => [mode, {
  p50Ms: ms(percentile(list, 0.5)), p90Ms: ms(percentile(list, 0.9)), slot: last[mode].slot, block: last[mode].block, logs: last[mode].logs,
  sameHead: last[mode].hash === head.hash,
}]));

// Adverse case for WebAssembly: long, compute-bound calls (10,000 iterations).
const programs = { arithmetic: "0x6127105b60019003806003575f5260205ff3", keccak: "0x6127105b60205f205f52600190038060035760205ff3" };
report.computeMsPerCall = {};
for (const [name, code] of Object.entries(programs)) {
  const row = report.computeMsPerCall[name] = {}, answers = [];
  for (const [backend, target] of [["native", native], ["portable", node]]) {
    const call = client(target), list = [];
    call("anvil_setCode", [address(0xbeef), code]);
    for (let i = 0; i < 60; i++) {
      t = performance.now();
      answers[backend === "native" ? 0 : 1] = call("eth_call", [{ from, to: address(0xbeef), gas: "0x1c9c380" }, "latest"]);
      list.push(performance.now() - t);
    }
    row[backend] = Number(percentile(list, 0.5).toFixed(3));
  }
  if (answers[0] !== answers[1]) throw new Error(`${name} diverged`);
}

report.pool = [];
for (const workers of [1, 2, 4, 8].filter((n) => n <= cpus().length)) for (const mode of ["loadstate", "image"]) {
  const list = [];
  let wrong = 0;
  for (let i = 0; i < 3; i++) {
    const r = await runPool({ workers, mode, addon, dump, runtime, image, total: +branches, from });
    if (r.done !== +branches) throw new Error("lost branches");
    list.push(r.elapsed); wrong += r.wrong;
  }
  report.pool.push({ workers, mode, branchesPerSecond: Math.round(+branches / percentile(list, 0.5) * 1000), wrong });
}
console.log(JSON.stringify(report, null, 1));
