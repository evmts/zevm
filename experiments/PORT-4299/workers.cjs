// Registers one addon from many threads at once: <host> workers.cjs <addon> <result.json>
"use strict";
const fs = require("node:fs");
const { Worker, isMainThread, parentPort, workerData } = require("node:worker_threads");
const THREADS = 16;

if (isMainThread) {
  const [, , addon, output] = process.argv;
  const gate = new SharedArrayBuffer(4);
  let ready = 0, right = 0, exited = 0;
  const errors = [];
  for (let i = 0; i < THREADS; i++) {
    const worker = new Worker(__filename, { workerData: { addon, gate } });
    worker.on("message", (message) => {
      if (message === "ready" && ++ready === THREADS) {
        Atomics.store(new Int32Array(gate), 0, 1);
        Atomics.notify(new Int32Array(gate), 0);
      }
      if (message === "0x7a69") right++;
    });
    worker.on("error", (error) => errors.push(error.message));
    worker.on("exit", () => {
      if (++exited < THREADS) return;
      fs.writeFileSync(output, JSON.stringify({ right, threads: THREADS, errors }));
      process.exit(right === THREADS ? 0 : 1);
    });
  }
} else {
  parentPort.postMessage("ready");
  Atomics.wait(new Int32Array(workerData.gate), 0, 0);
  const module = { exports: {} };
  process.dlopen(module, workerData.addon);
  const node = module.exports.nodeCreate('{"chain_id":31337}');
  parentPort.postMessage(JSON.parse(module.exports.nodeRpc(node, '{"jsonrpc":"2.0","id":1,"method":"eth_chainId"}')).result);
  module.exports.nodeDestroy(node);
}
