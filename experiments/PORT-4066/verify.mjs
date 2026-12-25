// node verify.mjs <docs source dir> <@evmts/zevm package dir> [--json]
// Runs every runnable documented request and the claims in claims.json against
// a real ZEVM build. Exits 1 when the engine disagrees or a claim went stale.
import fs from "node:fs";
import path from "node:path";
import { pathToFileURL } from "node:url";
import { createSession } from "./engine.mjs";
import { bind, compare, documentedResponse, extractRequests, policyFor } from "./snippets.mjs";

export async function loadEngine(pkg) {
  const { createWasmBackend } = await import(pathToFileURL(path.resolve(pkg, "src/browser.js")).href);
  return { createWasmBackend, wasm: await WebAssembly.compile(fs.readFileSync(path.resolve(pkg, "src/zevm.wasm"))) };
}

export function* readFences(markdown) {
  let heading = "";
  for (const m of markdown.matchAll(/^#{2,3}\s+(.+)$|^```[^\n]*\n([\s\S]*?)\n```/gm)) {
    if (m[1]) heading = m[1]; else yield { heading, code: m[2] };
  }
}

export async function verifyPage(page, markdown, engine) {
  const session = await createSession(engine.createWasmBackend, engine.wasm);
  const rows = [], history = [], cells = [];
  let open;
  for (const { heading, code } of readFences(markdown)) {
    const response = documentedResponse(code);
    if (response) { if (open?.heading === heading) open.documented = response; open = undefined; continue; }
    open = undefined;
    for (const snippet of extractRequests(code)) cells.push(open = { heading, snippet });
  }
  try {
    for (const { heading, snippet, documented } of cells) {
      const request = JSON.parse(snippet.template);
      const row = { page, method: request.method ?? "batch" };
      rows.push(row);
      const { skip } = policyFor(page, heading, request);
      if (skip) { Object.assign(row, { status: "skipped", reason: skip }); continue; }
      const { text, missing } = bind(snippet, history);
      if (missing) { Object.assign(row, { status: "unbound", reason: missing.join() }); continue; }
      const { response, verdict } = await session.run(text, documented);
      history.push({ method: request.method, result: response?.result });
      if (verdict.status === "undocumented") row.status = response?.error ? "ran-with-error" : "ran";
      else Object.assign(row, verdict);
      if (response?.error) row.error = response.error;
    }
  } finally { session.close(); }
  return rows;
}

export async function verifyClaim(claim, markdown, engine) {
  const row = { page: claim.page, claim: claim.quote };
  if (!markdown.includes(claim.quote)) return { ...row, status: "stale" };
  const session = await createSession(engine.createWasmBackend, engine.wasm);
  try {
    const { response } = await session.run(JSON.stringify({ jsonrpc: "2.0", id: 1, ...claim.request }));
    const { differs } = compare({ jsonrpc: "2.0", id: 1, ...claim.expect }, response);
    return { ...row, status: differs.length ? "differs" : "match", differs, ...(differs.length ? { response } : {}) };
  } finally { session.close(); }
}

function* pages(dir, root = dir) {
  for (const entry of fs.readdirSync(dir, { withFileTypes: true }).sort((a, b) => (a.name < b.name ? -1 : 1))) {
    const file = path.join(dir, entry.name);
    // public/ and src/ hold generated mirrors of these pages.
    if (entry.isDirectory()) { if (!["public", "src", "node_modules", "dist"].includes(entry.name)) yield* pages(file, root); }
    else if (/\.mdx?$/.test(entry.name)) yield path.relative(root, file);
  }
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  const [docs, pkg, flag] = process.argv.slice(2);
  if (!pkg) throw new Error("usage: verify.mjs <docs dir> <package dir> [--json]");
  const engine = await loadEngine(pkg);
  const started = performance.now();
  const read = (p) => fs.readFileSync(path.join(docs, p), "utf8");
  const requests = [], claims = [];
  for (const page of pages(docs)) requests.push(...await verifyPage(page.replace(/\.mdx?$/, ""), read(page), engine));
  for (const claim of JSON.parse(fs.readFileSync(new URL("claims.json", import.meta.url), "utf8"))) claims.push(await verifyClaim(claim, read(claim.page), engine));
  const count = (rows) => rows.reduce((all, r) => ({ ...all, [r.status]: (all[r.status] ?? 0) + 1 }), {});
  const summary = { requests: count(requests), claims: count(claims), ms: Math.round(performance.now() - started) };
  if (flag === "--json") console.log(JSON.stringify({ summary, requests, claims }, null, 2));
  else {
    for (const r of [...requests, ...claims]) if (["differs", "stale", "unbound", "ran-with-error"].includes(r.status)) {
      console.log(`${r.status}  ${r.page}  ${r.method ?? r.claim}`);
      for (const d of r.differs ?? []) console.log(`    ${d.path}: documented ${JSON.stringify(d.documented)}, engine ${JSON.stringify(d.got)}`);
      if (r.undocumented?.length) console.log(`    undocumented fields: ${r.undocumented.join(", ")}`);
      if (r.error) console.log(`    engine error ${JSON.stringify(r.error)}`);
    }
    console.log(JSON.stringify(summary));
  }
  if ([...requests, ...claims].some((r) => ["differs", "stale", "unbound"].includes(r.status))) process.exitCode = 1;
}
