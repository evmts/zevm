import { Worker } from "node:worker_threads";

/** Runs `cases` isolated cases on `threads` threads; returns digests in order. */
export async function runCases({ threads, ...job }) {
  const next = new Int32Array(new SharedArrayBuffer(4));
  const parts = await Promise.all(Array.from({ length: threads }, () => new Promise((resolve, reject) => {
    const worker = new Worker(new URL("./worker.mjs", import.meta.url), { workerData: { ...job, next } });
    worker.once("message", resolve);
    worker.once("error", reject);
  })));
  return parts.flat().sort((a, b) => a[0] - b[0]).map(([, digest]) => digest);
}
