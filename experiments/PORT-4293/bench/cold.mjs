// Fresh process -> warmed chain answering a read, measured from process start.
// usage: cold.mjs replay|loadstate|image <zevmDir> <addon> <fixtureDir> <accounts> <blocks>
import { readFileSync } from "node:fs";
import { join } from "node:path";
import { PortableNode, compileRuntime, decodeImage } from "../src/portable-node.mjs";
import { client, contract, openNative, warm } from "./workload.mjs";

const [mode, zevmDir, addon, dir, accounts, blocks] = process.argv.slice(2);
let node;
if (mode === "image") {
  const runtime = await compileRuntime(readFileSync(join(zevmDir, "src/zevm.wasm")));
  node = PortableNode.thaw(runtime, decodeImage(readFileSync(join(dir, "node.zevmimg"))));
} else {
  node = openNative(addon);
  if (mode === "replay") warm(client(node), { accounts: +accounts, blocks: +blocks });
  else client(node)("anvil_loadState", [readFileSync(join(dir, "state.hex"), "utf8")]);
}
const call = client(node);
const slot = Number(BigInt(call("eth_getStorageAt", [contract, "0x0", "latest"])));
const ready = performance.now();
const latest = call("eth_getBlockByNumber", ["latest", false]);
console.log(JSON.stringify({
  ready, slot, block: Number(latest.number), hash: latest.hash,
  logs: call("eth_getLogs", [{ fromBlock: "0x0", toBlock: "latest" }]).length,
}));
