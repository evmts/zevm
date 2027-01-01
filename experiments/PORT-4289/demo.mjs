// node demo.mjs save chain.zevm    prepare a chain and write it to a file
// node demo.mjs open chain.zevm    reopen it anywhere and run one case on it
// node demo.mjs quick chain.zevm   the same, tuned for a process that then exits
import { readFileSync, writeFileSync } from "node:fs";
import { locateNative, locateWasm, openNative } from "./locate.mjs";
import { prepare, runCase } from "./scenario.mjs";
import { createUniverse, decodeImage, encodeImage, loadEngine, openUniverse } from "./universe.mjs";

const [mode, file, count = "200"] = process.argv.slice(2);
const started = performance.now();
let digest;
if (mode === "save") {
  const universe = createUniverse(loadEngine(locateWasm()));
  const chain = prepare((request) => universe.rpc(request), Number(count));
  const bytes = encodeImage(universe.capture());
  writeFileSync(file, bytes);
  writeFileSync(`${file}.json`, JSON.stringify(chain));
  digest = `${bytes.length} bytes`;
} else if (mode === "open" || mode === "quick") {
  const chain = JSON.parse(readFileSync(`${file}.json`, "utf8"));
  const universe = openUniverse(loadEngine(locateWasm(), { shortLived: mode === "quick" }), decodeImage(readFileSync(file)));
  digest = runCase((request) => universe.rpc(request), chain, 7);
} else if (mode === "replay") {
  const node = openNative(locateNative());
  digest = runCase(node.rpc, prepare(node.rpc, Number(count)), 7);
} else {
  throw new Error("usage: node demo.mjs save|open|quick|replay <file> [transfers]");
}
console.log(JSON.stringify({ mode, runtime: process.versions.bun ? "bun" : "node", host: `${process.platform}-${process.arch}`, ms: +(performance.now() - started).toFixed(1), digest }));
