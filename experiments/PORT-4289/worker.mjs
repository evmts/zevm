// Runs isolated cases on one thread, taking the next index from a shared counter.
import { parentPort, workerData } from "node:worker_threads";
import { openNative } from "./locate.mjs";
import { client, prepare, runCase } from "./scenario.mjs";
import { openUniverse } from "./universe.mjs";

const { mode, engine, image, native, chain, cases, next } = workerData;
const results = [];
const claim = () => Atomics.add(next, 0, 1);
if (mode === "image") {
  for (let i = claim(); i < cases; i = claim()) {
    const universe = openUniverse(engine, image);
    results.push([i, runCase((request) => universe.rpc(request), chain, i)]);
    universe.close();
  }
} else {
  // Best use of today's addon: prepare once per thread, then snapshot/revert.
  const node = openNative(native);
  const own = prepare(node.rpc, chain.transfers);
  const { call } = client(node.rpc);
  for (let i = claim(); i < cases; i = claim()) {
    const id = call("evm_snapshot");
    results.push([i, runCase(node.rpc, own, i)]);
    call("evm_revert", [id]);
  }
  node.close();
}
parentPort.postMessage(results);
