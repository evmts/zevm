// node build.mjs <astro dist> <@evmts/zevm package dir> <new output dir>
// Writes a side-by-side copy of the built docs with live examples. The input
// site and package are only read.
import { createHash } from "node:crypto";
import fs from "node:fs";
import path from "node:path";
import { gzipSync } from "node:zlib";

const [dist, pkg, out] = process.argv.slice(2).map((p) => path.resolve(p));
if (!out) throw new Error("usage: build.mjs <dist> <package dir> <output dir>");
if (fs.existsSync(out)) throw new Error(`${out} already exists; pass a new directory`);
fs.cpSync(dist, out, { recursive: true });
const live = path.join(out, "live"), engine = path.join(live, "engine");
fs.mkdirSync(engine, { recursive: true });
for (const f of ["live.js", "live.css", "snippets.mjs", "engine.mjs", "worker.js"]) fs.copyFileSync(new URL(f, import.meta.url), path.join(live, f));
for (const f of ["browser.js", "browser-fetch.js", "node-config.js", "zevm.wasm"]) fs.copyFileSync(path.join(pkg, "src", f), path.join(engine, f));
const wasm = fs.readFileSync(path.join(engine, "zevm.wasm"));
const { version } = JSON.parse(fs.readFileSync(path.join(pkg, "package.json"), "utf8"));
fs.writeFileSync(path.join(engine, "engine.json"), JSON.stringify({ version, sha256: createHash("sha256").update(wasm).digest("hex") }));

let pages = 0;
for (const file of fs.readdirSync(out, { recursive: true })) {
  if (!file.endsWith(".html")) continue;
  const target = path.join(out, file), html = fs.readFileSync(target, "utf8");
  // Only pages with a JSON-RPC example pay for the script.
  if (!html.includes("sl-markdown-content") || !/data-code="[^"]*jsonrpc/.test(html)) continue;
  fs.writeFileSync(target, html.replace("</head>", '<script type="module" src="/docs/live/live.js"></script></head>'));
  pages += 1;
}
const gz = (f) => gzipSync(fs.readFileSync(path.join(live, f)), { level: 9 }).length;
console.log(JSON.stringify({ pages, version, beforeRunGzipBytes: gz("live.js") + gz("live.css") + gz("snippets.mjs"),
  onRunGzipBytes: gz("worker.js") + gz("engine.mjs") + gz("engine/browser.js") + gz("engine/browser-fetch.js") + gz("engine/node-config.js") + gz("engine/zevm.wasm") }));
