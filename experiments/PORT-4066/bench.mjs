// node bench.mjs <original dist> <live copy> <playwright package dir> [chrome path]
// Drives real Chrome over both builds with identical pages: page cost, first
// answer under network and CPU limits, repeat latency, reader tasks, failures.
// ONLY=checks skips the timed sections, ONLY=load runs just the first; SHOTS=<dir> saves screenshots.
import fs from "node:fs";
import http from "node:http";
import path from "node:path";
import { createRequire } from "node:module";
import { gzipSync } from "node:zlib";

const [original, live, playwright, executablePath] = process.argv.slice(2);
const { chromium } = createRequire(import.meta.url)(path.resolve(playwright));
const TYPES = { ".html": "text/html", ".js": "text/javascript", ".mjs": "text/javascript", ".css": "text/css", ".wasm": "application/wasm", ".json": "application/json", ".svg": "image/svg+xml" };

function serve(root) {
  const cache = new Map();
  let breakWasm = false;
  const server = http.createServer((req, res) => {
    let file = path.join(root, path.normalize(decodeURIComponent(new URL(req.url, "http://x").pathname)).replace(/^\/docs/, ""));
    if (fs.existsSync(file) && fs.statSync(file).isDirectory()) file = path.join(file, "index.html");
    if (!file.startsWith(path.resolve(root)) || !fs.existsSync(file) || (breakWasm && file.endsWith(".wasm"))) return res.writeHead(404).end();
    if (!cache.has(file)) cache.set(file, gzipSync(fs.readFileSync(file), { level: 9 }));
    res.writeHead(200, { "content-type": TYPES[path.extname(file)] ?? "application/octet-stream", "content-encoding": "gzip", "cache-control": "max-age=600" }).end(cache.get(file));
  });
  return new Promise((r) => server.listen(0, "127.0.0.1", () => r({ url: `http://127.0.0.1:${server.address().port}/docs/`, close: () => server.close(), setBroken: (v) => { breakWasm = v; } })));
}

const pick = (list, q) => [...list].sort((a, b) => a - b)[Math.min(list.length - 1, Math.floor(list.length * q))];
const round = (n) => Math.round(n * 10) / 10;
const NETWORKS = { // latency ms, bytes/s (Chrome DevTools presets)
  "unthrottled": null,
  "fast4g": { latency: 165, downloadThroughput: 9e6 / 8 * 0.9, uploadThroughput: 1.5e6 / 8 * 0.9 },
  "slow4g": { latency: 562.5, downloadThroughput: 1.6e6 / 8 * 0.9, uploadThroughput: 750e3 / 8 * 0.9 },
};
const browser = await chromium.launch(executablePath ? { executablePath } : {});
const [a, b] = [await serve(path.resolve(original)), await serve(path.resolve(live))];
const out = { chrome: browser.version() };

async function open(url, { network, cpu = 1, viewport } = {}) {
  const context = await browser.newContext({ viewport: viewport ?? { width: 1280, height: 900 } });
  const page = await context.newPage();
  const cdp = await context.newCDPSession(page);
  const seen = { bytes: 0, foreign: [], errors: [] };
  page.on("request", (r) => { if (!r.url().startsWith("http://127.0.0.1") && !/^(data|blob):/.test(r.url())) seen.foreign.push(r.url()); });
  page.on("pageerror", (e) => seen.errors.push(e.message));
  await cdp.send("Network.enable");
  cdp.on("Network.loadingFinished", (e) => { seen.bytes += e.encodedDataLength; });
  if (cpu > 1) await cdp.send("Emulation.setCPUThrottlingRate", { rate: cpu });
  await page.goto(url, { waitUntil: "networkidle" });
  // Throttle after load; service the worker's target too, since it downloads the engine.
  if (network) {
    const conditions = { offline: false, ...network };
    await cdp.send("Network.emulateNetworkConditions", conditions);
    await cdp.send("Target.setAutoAttach", { autoAttach: true, waitForDebuggerOnStart: true, flatten: false });
    let id = 0;
    cdp.on("Target.attachedToTarget", async ({ sessionId }) => {
      const send = (method, params = {}) => cdp.send("Target.sendMessageToTarget", { sessionId, message: JSON.stringify({ id: ++id, method, params }) });
      await send("Network.enable");
      await send("Network.emulateNetworkConditions", conditions);
      await send("Runtime.runIfWaitingForDebugger");
    });
  }
  return { page, context, seen };
}
const cell = (page, i) => page.locator(".zl:not(.zl-shared)").nth(i);
async function press(page, i) {
  const started = performance.now();
  await cell(page, i).locator(".zl-run").click();
  await cell(page, i).locator(".zl-status[data-state]:not([data-state=''])").waitFor({ timeout: 60_000 });
  return performance.now() - started;
}
const result = async (page, i) => JSON.parse(await cell(page, i).locator(".zl-output").innerText());

if (process.env.ONLY !== "checks") {
// 1. What a reader who never presses Run pays.
const loads = { original: [], candidate: [] };
for (let i = 0; i < 30; i++) {
  // Interleaved, with the order swapped each round, so drift hits both equally.
  const sites = [["original", a], ["candidate", b]];
  for (const [name, site] of i % 2 ? sites.reverse() : sites) {
    const { page, context, seen } = await open(`${site.url}reference/json-rpc/core-reads/`);
    const lcp = await page.evaluate(() => new Promise((r) => new PerformanceObserver((l) => r(l.getEntries().at(-1).startTime)).observe({ type: "largest-contentful-paint", buffered: true })));
    const shift = await page.evaluate(() => new Promise((r) => { let sum = 0; new PerformanceObserver((l) => l.getEntries().forEach((e) => { sum += e.value; })).observe({ type: "layout-shift", buffered: true }); setTimeout(() => r(sum), 100); }));
    if (i > 0) loads[name].push({ bytes: seen.bytes, lcp, shift }); // round 0 warms the browser
    await context.close();
  }
}
out.pageLoad = Object.fromEntries(Object.entries(loads).map(([name, rows]) => [name, {
  transferBytes: pick(rows.map((r) => r.bytes), 0.5), lcpMsMedian: round(pick(rows.map((r) => r.lcp), 0.5)), lcpMsP90: round(pick(rows.map((r) => r.lcp), 0.9)), layoutShiftMax: Math.max(...rows.map((r) => r.shift)),
}]));
if (process.env.ONLY === "load") { console.log(JSON.stringify(out, null, 2)); process.exit(); }

// 2. First answer from a cold cache, then repeats on the same page.
out.firstAnswerMs = {};
for (const [network, limits] of Object.entries(NETWORKS)) for (const cpu of [1, 4]) {
  const first = [], repeat = [];
  for (let i = 0; i < 5; i++) {
    const { page, context } = await open(`${b.url}reference/json-rpc/core-reads/`, { network: limits, cpu });
    first.push(await press(page, 0));
    if (i === 0) for (let k = 0; k < 40; k++) repeat.push(await press(page, 0));
    await context.close();
  }
  out.firstAnswerMs[`${network}, CPU ${cpu}x slower`] = { median: Math.round(pick(first, 0.5)), max: Math.round(Math.max(...first)), repeatP50: round(pick(repeat, 0.5)), repeatP95: round(pick(repeat, 0.95)) };
}

}

// 3. Reader tasks. A static page answers through a matching example or through a
// sentence that settles the case; the last column names that sentence and says
// whether the engine agrees with it.
const A = "0xf39Fd6e51aad88F6F4ce6aB8827279cffFb92266", B = "0x70997970C51812dc3A010C7d01b50e0d17dc79C8";
const TASKS = [
  ["reference/json-rpc/core-reads/", "documented balance example", "eth_getBalance", [A, "latest"], (r) => r.result === "0x21e19e0c9bab2400000"],
  ["reference/json-rpc/core-reads/", "balance of an unfunded address", "eth_getBalance", ["0x00000000000000000000000000000000000000aa", "latest"], (r) => r.result === "0x0"],
  ["reference/json-rpc/core-reads/", "finalized on a dev node", "eth_getBalance", [A, "finalized"], (r) => r.error?.code === -32602, ["alias of latest", "wrong"]],
  ["reference/json-rpc/simulation/", "gas for a call to 0x01", "eth_estimateGas", [{ from: A, to: "0x0000000000000000000000000000000000000001", data: "0x" }], (r) => r.result === "0x5dc0"],
  ["reference/json-rpc/simulation/", "gas for a plain transfer", "eth_estimateGas", [{ from: A, to: B, value: "0x1" }], (r) => r.result === "0x5208"],
  ["reference/json-rpc/simulation/", "bytecode that returns 42", "eth_call", [{ data: "0x602a60005260206000f3" }, "latest"], (r) => BigInt(r.result) === 42n],
  ["reference/json-rpc/simulation/", "bytecode that reverts", "eth_call", [{ data: "0x60006000fd" }, "latest"], (r) => r.error?.code === 3, ["a revert returns error code 3", "right"]],
  ["reference/json-rpc/simulation/", "misspelled field", "eth_call", [{ to: B, colour: "0x1" }, "latest"], (r) => r.error?.code === -32602, ["any field not listed above returns -32602", "right"]],
];
out.tasks = [];
for (const [slug, task, method, params, right, prose] of TASKS) {
  const request = JSON.stringify({ jsonrpc: "2.0", id: 1, method, params });
  const { page, context } = await open(b.url + slug);
  const count = await page.locator(".zl").count();
  let index = 0;
  for (let i = 0; i < count; i++) if ((await cell(page, i).locator("textarea").inputValue()).includes(method)) { index = i; break; }
  await cell(page, index).locator("summary").click();
  await cell(page, index).locator("textarea").fill(request);
  await press(page, index);
  const candidate = right(await result(page, index));
  await context.close();
  // Static answer: a documented request with these exact params, and the response printed after it.
  const { documentedResponse, extractRequests } = await import("./snippets.mjs");
  const { page: plain, context: plainContext } = await open(a.url + slug);
  const codes = await plain.locator("button[data-code]").evaluateAll((n) => n.map((e) => e.dataset.code.replaceAll("\u007f", "\n")));
  const at = codes.findIndex((c) => { const r = extractRequests(c)[0]; if (!r) return false; const q = JSON.parse(r.template); return q.method === method && JSON.stringify(q.params) === JSON.stringify(params); });
  const printed = at >= 0 ? documentedResponse(codes[at + 1] ?? "") : undefined;
  const text = await plain.locator(".sl-markdown-content").innerText();
  if (prose && !text.includes(prose[0])) throw new Error(`Sentence not found on ${slug}: ${prose[0]}`);
  const fallback = prose?.[1] ?? "no answer";
  await plainContext.close();
  out.tasks.push({ task, originalPage: printed ? (right(printed) ? "right" : "wrong") : fallback, recordedOutputs: at >= 0 ? "right" : fallback, candidate: candidate ? "right" : "wrong" });
}

// 4. Dependent steps, shared sessions, failure handling.
const flow = {};
{
  const { page, context, seen } = await open(`${b.url}quickstart/run-trusted-mode/`);
  const count = await page.locator(".zl").count();
  let receipt = -1;
  for (let i = 0; i < count; i++) if ((await cell(page, i).locator("textarea").inputValue()).includes("eth_getTransactionReceipt")) receipt = i;
  await press(page, receipt); // nothing else has been run
  flow.receiptWithoutRunningEarlierSteps = (await result(page, receipt)).result?.status === "0x1";
  await cell(page, receipt).getByText("Copy link").click();
  await page.waitForFunction(() => document.querySelector("[data-link]"));
  const link = await page.locator("[data-link]").getAttribute("data-link");
  flow.linkCharacters = link.length;
  const { page: other, context: otherContext } = await open(link);
  await other.locator(".zl-shared .zl-run").click();
  await other.locator(".zl-shared .zl-status[data-state]").waitFor();
  flow.sharedLinkReproduces = (await other.locator(".zl-shared .zl-status").innerText()).startsWith("Reproduced");
  await otherContext.close();
  const { page: damaged, context: damagedContext } = await open(link.slice(0, -20));
  flow.damagedLinkRefused = (await damaged.locator(".zl-shared").innerText()).includes("damaged");
  await damagedContext.close();
  flow.foreignRequests = seen.foreign.length;
  flow.pageErrors = seen.errors.length;
  await context.close();
}
{
  const { page, context } = await open(`${b.url}reference/json-rpc/core-reads/`);
  b.setBroken(true);
  await press(page, 0);
  flow.failedDownloadMessage = await cell(page, 0).locator(".zl-status").innerText();
  b.setBroken(false);
  await press(page, 0);
  flow.recoversAfterFailedDownload = (await cell(page, 0).locator(".zl-status").innerText()).includes("Matches");
  await context.setOffline(true);
  await press(page, 0);
  flow.worksOffline = (await cell(page, 0).locator(".zl-status").innerText()).includes("Matches");
  await cell(page, 0).locator("summary").click();
  await cell(page, 0).locator("textarea").fill("{oops");
  await press(page, 0);
  flow.badJsonMessage = await cell(page, 0).locator(".zl-status").innerText();
  await context.close();
}
{ // Endless loop bytecode: the page must stay responsive while the call burns its gas.
  const { page, context } = await open(`${b.url}reference/json-rpc/simulation/`);
  await press(page, 0);
  await cell(page, 0).locator("summary").click();
  await cell(page, 0).locator("textarea").fill(JSON.stringify({ jsonrpc: "2.0", id: 1, method: "eth_call", params: [{ data: "0x5b600056" }, "latest"] }));
  await page.evaluate(() => { window.gap = 0; let last = performance.now(); const tick = (t) => { window.gap = Math.max(window.gap, t - last); last = t; requestAnimationFrame(tick); }; requestAnimationFrame(tick); });
  const wall = await press(page, 0);
  flow.endlessLoop = { wallMs: Math.round(wall), longestFrameGapMs: round(await page.evaluate(() => window.gap)), status: (await cell(page, 0).locator(".zl-status").innerText()).slice(0, 160) };
  await context.close();
}
for (const [name, slug, viewport] of [["phone", "reference/json-rpc/simulation/", { width: 360, height: 740 }], ["light mode page", "quickstart/run-light-mode/", undefined]]) {
  const { page, context } = await open(b.url + slug, { viewport });
  if (name === "phone") { await press(page, 0); flow.phoneSidewaysScrollPx = await page.evaluate(() => document.documentElement.scrollWidth - innerWidth); }
  else flow.lightPage = { runnable: await page.locator(".zl").count(), explained: await page.locator(".zl-skip").count() };
  if (process.env.SHOTS) { if (name === "phone") await cell(page, 0).scrollIntoViewIfNeeded(); await page.screenshot({ path: path.join(process.env.SHOTS, `${name.replaceAll(" ", "-")}.png`) }); }
  await context.close();
}
out.flow = flow;
console.log(JSON.stringify(out, null, 2));
await browser.close(); a.close(); b.close();
