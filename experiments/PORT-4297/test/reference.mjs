// Writes requests.jsonl and the reference responses from the installed native addon.
//   node reference.mjs <app-dir with @evmts/zevm installed> <out-dir>
import { writeFileSync } from "node:fs";
import { createRequire } from "node:module";
import { join, resolve } from "node:path";
import { pathToFileURL } from "node:url";
import { workload } from "./workload.mjs";

const [app, out] = process.argv.slice(2).map((p) => resolve(p));
const { NativeNode } = await import(pathToFileURL(createRequire(join(app, "x.js")).resolve("@evmts/zevm")));
const node = new NativeNode(), lines = workload();
writeFileSync(join(out, "requests.jsonl"), lines.join("\n"));
writeFileSync(join(out, "responses.json"), JSON.stringify(lines.map((l) => node.rpc(l))));
node.close();
