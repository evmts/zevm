// Runs workload.cjs for every host x addon pair and prints one row each.
//
//   node hosts.mjs --host node=C:\node\node.exe --host app=C:\app\app.exe \
//     --addon published=a.node --addon grafted=b.node [--addon wasm=zevm.wasm --browser browser.js]
//     [--rounds 5] [--json out.json] [--runner path/to/wine64]
//
// Host order rotates every round so drift does not favour one addon.
// --runner wraps each host (Wine on Linux). Timings under a runner compare
// addons with each other; they are not Windows timings.
import { spawnSync } from "node:child_process";
import { mkdtempSync, readFileSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { basename, dirname, join, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { parseArgs } from "node:util";

const many = { type: "string", multiple: true, default: [] };
const { values } = parseArgs({ options: {
  host: many, addon: many, browser: { type: "string" }, runner: { type: "string" },
  rounds: { type: "string", default: "1" }, json: { type: "string" }, calls: { type: "string", default: "200" },
} });
const pairs = (list) => list.map((item) => [item.slice(0, item.indexOf("=")), resolve(item.slice(item.indexOf("=") + 1))]);
const hosts = pairs(values.host), addons = pairs(values.addon);
if (!hosts.length || !addons.length) throw new Error("pass at least one --host name=path and one --addon name=path");
const here = dirname(fileURLToPath(import.meta.url));
const scratch = mkdtempSync(join(tmpdir(), "zevm-hosts-"));
const native = (path) => (values.runner ? `Z:${path.replaceAll("/", "\\")}` : path);
const rows = [];

for (let round = 0; round < Number(values.rounds); round++) {
  for (const [host, exe] of hosts) {
    for (let i = 0; i < addons.length; i++) {
      const [label, addon] = addons[(i + round) % addons.length];
      const output = join(scratch, `${host}-${label}-${round}.json`);
      const args = [native(join(here, "workload.cjs")), native(addon), native(resolve(values.browser ?? here)), native(output), values.calls];
      if (/^deno(\.exe)?$/i.test(basename(exe))) args.unshift("run", "-A");
      const [command, ...rest] = values.runner ? [resolve(values.runner), exe, ...args] : [exe, ...args];
      const run = spawnSync(command, rest, {
        env: { ...process.env, ELECTRON_RUN_AS_NODE: "1" }, stdio: "ignore", timeout: 120_000, cwd: scratch,
      });
      let result = {};
      try { result = JSON.parse(readFileSync(output, "utf8")); } catch { /* the host died before writing */ }
      const ok = result.stage === "done" && run.status === 0;
      const outcome = ok ? "ok" : result.error ? `error: ${result.error}` : `CRASH in ${result.stage ?? "startup"} (exit ${run.status ?? run.signal})`;
      rows.push({ ...result, round, host, label, ok, outcome });
    }
  }
}

const median = (list) => list.sort((a, b) => a - b)[list.length >> 1];
console.log("host\taddon\tok\tready ms\ttransfer ms\tsmall call us\tcompute ms\tdigest\toutcome");
for (const [host] of hosts) for (const [label] of addons) {
  const own = rows.filter((row) => row.host === host && row.label === label);
  const good = own.filter((row) => row.ok);
  const cell = (key) => (good.length ? median(good.map((row) => row[key])).toFixed(2) : "-");
  console.log([host, label, `${good.length}/${own.length}`, cell("readyMs"), cell("transferMs"), cell("callUs"), cell("computeMs"),
    [...new Set(good.map((row) => row.digest))].join(",") || "-", [...new Set(own.map((row) => row.outcome))].join("; ").slice(0, 110)].join("\t"));
}
if (values.json) writeFileSync(values.json, JSON.stringify(rows, null, 1));
