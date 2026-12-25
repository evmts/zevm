// node bench.mjs [--runs 5]
// Compares three ways to hand 16 tests their own copy of a prepared chain, and
// the speed of the chain once it runs. Set ZEVM_NATIVE_PATH to the addon for
// this host (on FreeBSD: node_modules/@evmts/zevm-freebsd-x64/zevm.node).
import assert from "node:assert/strict";
import { createRequire } from "node:module";
import { release } from "node:os";
import { parseArgs } from "node:util";
import { Core, decodeImage, encodeImage } from "./chain-image.mjs";
import { LOOP, address, build, observe, word } from "./workload.mjs";

const { values } = parseArgs({ options: { runs: { type: "string", default: "5" } } });
const runs = Number(values.runs);
const COPIES = 16;
const native = process.env.ZEVM_NATIVE_PATH && createRequire(import.meta.url)(process.env.ZEVM_NATIVE_PATH);
const core = Core.load();
const clock = (work) => { const at = performance.now(); const value = work(); return [performance.now() - at, value]; };
const summary = (samples) => {
  const sorted = samples.toSorted((a, b) => a - b);
  const round = (n) => Number(n.toFixed(3));
  return { median: round(sorted[sorted.length >> 1]), min: round(sorted[0]), max: round(sorted.at(-1)) };
};
class Native {
  constructor() { this.handle = native.nodeCreate('{"chain_id":31337}'); }
  call(method, params = []) {
    const reply = JSON.parse(native.nodeRpc(this.handle, JSON.stringify({ jsonrpc: "2.0", id: 1, method, params })));
    if (reply.error) throw new Error(reply.error.message);
    return reply.result;
  }
  close() { native.nodeDestroy(this.handle); }
}
const caller = (chain) => (method, params) => chain.call(method, params);
const poke = (chain, fixture, i) =>
  chain.call("eth_sendTransaction", [{ from: fixture.from, to: fixture.deployed[0], data: word(i), gas: "0x100000" }]);

function fanout(size) {
  const samples = { nativeReplay: [], nativeLoadState: [], image: [] };
  const report = {};
  // Each method makes 16 usable chains, each with one transaction of its own.
  const measure = (name, make) => {
    const [ms, chains] = clock(() => Array.from({ length: COPIES }, (_, i) => {
      const [chain, fixture] = make();
      poke(chain, fixture, i);
      return chain;
    }));
    samples[name].push(ms);
    chains.forEach((chain) => chain.close());
  };
  for (let run = 0; run < runs; run++) {
    const chain = core.boot();
    const fixture = build(caller(chain), size);
    const before = observe(caller(chain), fixture, size);
    const image = chain.image();
    const copy = core.resume(image);
    assert.deepEqual(observe(caller(copy), fixture, size), before);
    if (native) {
      measure("nativeReplay", () => { const node = new Native(); return [node, build(caller(node), size)]; });
      const source = new Native();
      const original = build(caller(source), size);
      const dump = source.call("anvil_dumpState");
      measure("nativeLoadState", () => { const node = new Native(); node.call("anvil_loadState", [dump]); return [node, original]; });
      const loaded = new Native();
      loaded.call("anvil_loadState", [dump]);
      report.nativeLoadStateKeeps = {
        height: `${Number(loaded.call("eth_blockNumber"))} of ${Number(source.call("eth_blockNumber"))}`,
        receipts: `${original.hashes.filter((hash) => loaded.call("eth_getTransactionReceipt", [hash])).length} of ${original.hashes.length}`,
        contracts: original.deployed.every((to) =>
          loaded.call("eth_getStorageAt", [to, "0x0", "latest"]) === source.call("eth_getStorageAt", [to, "0x0", "latest"])),
      };
      loaded.close();
      source.close();
    }
    measure("image", () => [core.resume(image), fixture]);
    const [encodeMs, bytes] = clock(() => encodeImage(image));
    const [restoreMs] = clock(() => core.resume(decodeImage(bytes)));
    const [captureMs] = clock(() => chain.image());
    for (const [name, value] of Object.entries({ encodeMs, restoreMs, captureMs })) (samples[name] ??= []).push(value);
    report.imageKeeps = { height: before.height, receipts: before.receipts.filter(Boolean).length };
    report.fileBytes = bytes.length;
    report.memoryBytes = image.size;
    report.copiedBytes = image.data.length;
  }
  for (const [name, list] of Object.entries(samples)) if (list.length) report[name] = summary(list);
  return report;
}

function running() {
  const tasks = {
    loop420kSteps: (chain) => chain.call("eth_call", [{ to: address(1), gas: "0x1c9c380" }, "latest"]),
    sendTransaction: (chain, from) => chain.call("eth_sendTransaction", [{ from, to: address(2), value: "0x1" }]),
    getBalance: (chain, from) => chain.call("eth_getBalance", [from, "latest"]),
  };
  const report = {};
  for (const [name, make] of Object.entries({ ...(native && { native: () => new Native() }), wasm: () => core.boot() })) {
    const [startMs, chain] = clock(make);
    const [from] = chain.call("eth_accounts");
    chain.call("anvil_setCode", [address(1), LOOP]);
    report[name] = { startMs: Number(startMs.toFixed(3)) };
    for (const [task, work] of Object.entries(tasks)) {
      for (let i = 0; i < 50; i++) work(chain, from);
      report[name][task] = summary(Array.from({ length: 200 }, () => clock(() => work(chain, from))[0]));
    }
    chain.close();
  }
  return report;
}
console.log(JSON.stringify({
  host: `${process.platform}-${process.arch} ${release()} node ${process.version}`,
  native: Boolean(native), copies: COPIES, runs, unit: "ms",
  typical: fanout({ contracts: 5, blocks: 50, accounts: 50 }),
  small: fanout({ contracts: 1, blocks: 1, accounts: 0 }),
  large: fanout({ contracts: 20, blocks: 400, accounts: 2000 }),
  running: running(),
}, null, 2));
