#!/usr/bin/env node
// Same tasks on every engine this machine can run. On Windows on Arm this is the pending
// hardware measurement; on any other machine it is only a reference for that machine.
//
//   node bench.mjs --app <dir with @evmts/zevm installed> [--addon label=path/to/zevm.node]... [--runs 15]
import { spawnSync } from "node:child_process";
import { existsSync } from "node:fs";
import { cpus } from "node:os";
import { join, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { parseArgs } from "node:util";
import { HASH_LOOP, workload } from "../test/workload.mjs";

const { values: opt } = parseArgs({ options: {
  app: { type: "string" }, addon: { type: "string", multiple: true, default: [] },
  runs: { type: "string", default: "15" }, child: { type: "string" },
} });
const now = () => performance.now();
const quantile = (list, q) => [...list].sort((a, b) => a - b)[Math.min(list.length - 1, Math.floor(list.length * q))];
const round = (n) => Number(n.toPrecision(3));

if (opt.child) {
  const { openNode } = await import("../loader/open-node.mjs");
  const task = async () => {
    const node = await openNode({}, { from: opt.app, engine: opt.child });
    const send = async (method, params = []) => {
      const reply = JSON.parse(await node.rpc(JSON.stringify({ jsonrpc: "2.0", id: 1, method, params })));
      if (reply.error) throw new Error(`${method}: ${reply.error.message}`);
      return reply.result;
    };
    return { node, send };
  };
  const { node, send } = await task();
  const first = await send("eth_call", [{ data: "0x602a60005260206000f3" }, "latest"]);
  const readyMs = performance.now(); // since process start, so it includes Node's own startup
  if (process.env.BENCH_COLD) {
    console.log(JSON.stringify({ readyMs, first }));
    process.exit(0);
  }
  const A = "0x0000000000000000000000000000000000000123", [from] = await send("eth_accounts");
  const loop = (n) => [{ to: A, data: "0x" + n.toString(16).padStart(64, "0"), gas: "0x1c9c380" }, "latest"];
  await send("anvil_setCode", [A, HASH_LOOP]);
  const cases = {
    small_call: [500, () => send("eth_call", [{ data: "0x602a60005260206000f3" }, "latest"])],
    keccak_100k_call: [15, () => send("eth_call", loop(100_000))],
    transfer_and_mine: [200, () => send("eth_sendTransaction", [{ from, to: A.replace("123", "456"), value: "0x1" }])],
  };
  const result = {};
  let digest;
  for (const [name, [count, run]] of Object.entries(cases)) {
    for (let i = 0; i < Math.ceil(count / 5); i++) await run(); // warm-up
    const samples = [];
    for (let i = 0; i < count; i++) {
      const start = now();
      const value = await run();
      samples.push(now() - start);
      if (name.startsWith("keccak")) digest = value;
    }
    result[name] = { p50_ms: round(quantile(samples, 0.5)), p95_ms: round(quantile(samples, 0.95)) };
  }
  await node.close();
  console.log(JSON.stringify({ ...result, digest }));
  process.exit(0);
}

if (!opt.app) throw new Error("--app is required");
const app = resolve(opt.app), self = fileURLToPath(import.meta.url), runs = Number(opt.runs);
const engines = [["installed addon", "native", {}], ...opt.addon.map((a) => {
  const at = a.indexOf("=");
  return [a.slice(0, at), "native", { ZEVM_NATIVE_PATH: resolve(a.slice(at + 1)) }];
}), ["wasm", "wasm", {}]];
const run = (engine, env) => spawnSync(process.execPath, [self, "--app", app, "--child", engine], { env: { ...process.env, ...env }, encoding: "utf8" });

const report = {
  platform: process.platform, arch: process.arch, node: process.version, cpu: cpus()[0]?.model, runs,
  workload_requests: workload().length, engines: {},
};
if (process.platform === "win32") {
  report.machine = process.env.PROCESSOR_ARCHITEW6432 ?? process.env.PROCESSOR_ARCHITECTURE;
  report.vcruntime140_in_system32 = existsSync(join(process.env.SystemRoot, "System32", "vcruntime140.dll"));
}
const loadable = engines.filter(([label, engine, env]) => {
  const probe = run(engine, { ...env, BENCH_COLD: "1" });
  if (probe.status === 0) { report.engines[label] = { loads: true }; return true; }
  const line = probe.stderr.split("\n").find((l) => /Error/.test(l)) ?? `exit ${probe.status ?? probe.signal}`;
  report.engines[label] = { loads: false, error: line.trim().slice(0, 200) };
  return false;
});
const cold = new Map(loadable.map(([label]) => [label, []]));
for (let i = 0; i < runs; i++) // interleaved, so drift hits every engine alike
  for (const [label, engine, env] of loadable) cold.get(label).push(JSON.parse(run(engine, { ...env, BENCH_COLD: "1" }).stdout).readyMs);
let digest;
for (const [label, engine, env] of loadable) {
  const { digest: got, ...warm } = JSON.parse(run(engine, env).stdout);
  digest ??= got;
  if (got !== digest) throw new Error(`${label} disagrees: ${got} != ${digest}`);
  report.engines[label] = { loads: true, first_answer_ms: { p50: round(quantile(cold.get(label), 0.5)), p95: round(quantile(cold.get(label), 0.95)) }, ...warm };
}
console.log(JSON.stringify(report, null, 2));
