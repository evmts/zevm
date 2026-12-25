// N isolated what-if branches of one warmed chain across worker threads.
import { Worker, isMainThread, parentPort, workerData } from "node:worker_threads";
import { PortableNode } from "../src/portable-node.mjs";
import { branch, client, openNative } from "./workload.mjs";

if (!isMainThread) {
  const { mode, addon, dump, runtime, image, next, total, from } = workerData;
  const node = mode === "image" ? PortableNode.thaw(runtime, image) : openNative(addon);
  const call = client(node);
  if (mode === "loadstate") call("anvil_loadState", [dump]);
  const counter = new Int32Array(next);
  let wrong = 0, done = 0;
  for (let n; (n = Atomics.add(counter, 0, 1)) < total; done++) if (branch(call, from, n) !== n * 1000 + 1) wrong++;
  parentPort.postMessage({ wrong, done });
}

export async function runPool({ workers, ...data }) {
  const next = new SharedArrayBuffer(4), start = performance.now();
  const results = await Promise.all(Array.from({ length: workers }, () => new Promise((resolve, reject) => {
    const worker = new Worker(new URL(import.meta.url), { workerData: { ...data, next } });
    worker.once("message", resolve);
    worker.once("error", reject);
  })));
  return {
    elapsed: performance.now() - start,
    wrong: results.reduce((sum, r) => sum + r.wrong, 0), done: results.reduce((sum, r) => sum + r.done, 0),
  };
}
