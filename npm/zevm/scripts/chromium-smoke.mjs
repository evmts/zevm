import assert from "node:assert/strict";
import { spawn } from "node:child_process";
import { mkdtemp, readFile, rm } from "node:fs/promises";
import { createServer } from "node:http";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { once } from "node:events";
import { beaconResponses, checkpoint, emptyTrie, fixtureTime } from "./browser-light-fixture.mjs";

const loader = await readFile(new URL("../src/browser.js", import.meta.url));
const fetchBridge = await readFile(new URL("../src/browser-fetch.js", import.meta.url));
const nodeConfig = await readFile(new URL("../src/node-config.js", import.meta.url));
const wasm = await readFile(new URL("../../../zig-out/npm/browser/zevm.wasm", import.meta.url));
const lightWasm = await readFile(new URL("../../../zig-out/npm/browser/zevm-light.wasm", import.meta.url));
const result = Promise.withResolvers();
const page = `<script type="module">
try {
  const {createWasmBackend, createWasmLightClient} = await import('/browser.js');
  const node = await createWasmBackend();
  const request = JSON.stringify({jsonrpc:"2.0", id:7, method:"eth_call",
    params:[{data:"0x602a60005260206000f3"}, "latest"]});
  const trusted = JSON.parse(node.rpc(request));
  node.close();
  const light = await createWasmLightClient({
    consensusRpcUrl: location.origin + "/beacon",
    executionRpcUrl: location.origin + "/execution",
    checkpoint: ${JSON.stringify(checkpoint)},
  });
  Date.now = () => ${fixtureTime};
  try {
    const status = await light.sync();
    const verified = JSON.parse(await light.rpc(request));
    await fetch('/result', {method:'POST', body:JSON.stringify({trusted, verified, ready:status.ready})});
  } finally {
    light.close();
  }
} catch (error) { await fetch('/result', {method:'POST', body:JSON.stringify({error:String(error)})}); }
</script>`;
const server = createServer(async (req, res) => {
  if (req.method === "POST" && ["/result", "/execution"].includes(req.url)) {
    const chunks = [];
    for await (const chunk of req) chunks.push(chunk);
    const body = Buffer.concat(chunks).toString();
    if (req.url === "/result") {
      res.end();
      result.resolve(body);
      return;
    }
    const request = JSON.parse(body);
    if (request.method !== "eth_getProof") {
      res.writeHead(400).end();
      return;
    }
    res.writeHead(200, { "Content-Type": "application/json" }).end(JSON.stringify({
      jsonrpc: "2.0",
      id: request.id,
      result: {
        balance: "0x0", nonce: "0x0", accountProof: [], storageProof: [],
        storageHash: emptyTrie,
        codeHash: "0xc5d2460186f7233c927e7db2dcc703c0e500b653ca82273b7bfad8045d85a470",
      },
    }));
    return;
  }
  if (req.url.startsWith("/beacon/")) {
    const pathname = new URL(req.url, "http://localhost").pathname;
    const name = Object.keys(beaconResponses).find((key) => pathname.split("/").includes(key));
    if (name) {
      res.writeHead(200, { "Content-Type": "application/json", "Eth-Consensus-Version": "fulu" })
        .end(JSON.stringify(beaconResponses[name]));
    } else {
      res.writeHead(404).end();
    }
    return;
  }
  const files = {
    "/": ["text/html", page],
    "/browser.js": ["text/javascript", loader],
    "/browser-fetch.js": ["text/javascript", fetchBridge],
    "/node-config.js": ["text/javascript", nodeConfig],
    "/zevm.wasm": ["application/wasm", wasm],
    // createWasmLightClient's default asset.
    "/zevm-light.wasm": ["application/wasm", lightWasm],
  };
  const file = files[req.url];
  if (file) res.writeHead(200, { "Content-Type": file[0] }).end(file[1]);
  else res.writeHead(404).end();
});
const profile = await mkdtemp(join(tmpdir(), "zevm-chromium-"));
server.listen(0, "127.0.0.1");
await once(server, "listening");
const browser = spawn(process.env.CHROME_BIN || "google-chrome", ["--headless", "--disable-dev-shm-usage", "--disable-gpu", "--no-sandbox", "--no-first-run", "--user-data-dir=" + profile, `http://127.0.0.1:${server.address().port}/`], { stdio: "ignore" });
const exit = once(browser, "exit");
browser.on("error", result.reject);
browser.on("exit", (code) => result.reject(new Error("Chromium exited: " + code)));
const timeout = setTimeout(() => result.reject(new Error("Browser eth_call timed out")), 60000);
try {
  const call = { jsonrpc: "2.0", id: 7, result: "0x" + "00".repeat(31) + "2a" };
  assert.deepEqual(JSON.parse(await result.promise), { trusted: call, verified: call, ready: true });
  console.log("Chromium verified the Fulu sync update and executed eth_call in trusted and light WASM");
} finally {
  clearTimeout(timeout);
  browser.kill();
  await exit.catch(() => {});
  server.closeAllConnections();
  server.close();
  await rm(profile, { recursive: true, force: true, maxRetries: 4 });
}
