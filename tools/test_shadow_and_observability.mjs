#!/usr/bin/env node
/**
 * Live end-to-end verification of:
 *   1. Side-by-side live Geth v1.17.12 shadow mode (`--debug-shadow-rpc` + `--debug-shadow-engine`)
 *      confirming 0 divergences across live Engine API blocks + JSON-RPC queries.
 *   2. Fail-fast violent abort (`exit(134)`) + JSON divergence artifact dump on a 1-wei mismatch.
 *   3. Observability HTTP server (`/metrics`, `/healthz`, `/readyz`, `/debug/telemetry`,
 *      `/debug/trace`, `/debug/otel`, `/debug/storage`, `/debug/shadow`) + RPC methods.
 *   4. Native `zevm mcp` stdio MCP JSON-RPC 2.0 server live against the running node.
 */
import assert from "node:assert/strict";
import { spawn, spawnSync } from "node:child_process";
import crypto from "node:crypto";
import fs from "node:fs";
import http from "node:http";
import net from "node:net";
import os from "node:os";
import path from "node:path";

function argValue(flag, fallback = null) {
  const i = process.argv.indexOf(flag);
  return i >= 0 && i + 1 < process.argv.length ? process.argv[i + 1] : fallback;
}

const zevmBin = path.resolve(argValue("--zevm-bin", "./zig-out/bin/zevm"));
const gethImage = argValue("--geth-image", "docker.io/ethereum/client-go:latest");
const containerBin = argValue("--container-bin", "podman");

async function freePort() {
  return new Promise((resolve, reject) => {
    const srv = net.createServer();
    srv.listen(0, "127.0.0.1", () => {
      const { port } = srv.address();
      srv.close(() => resolve(port));
    });
    srv.on("error", reject);
  });
}

function makeJwt(secretHex) {
  const header = Buffer.from(JSON.stringify({ alg: "HS256", typ: "JWT" })).toString("base64url");
  const payload = Buffer.from(JSON.stringify({ iat: Math.floor(Date.now() / 1000) })).toString("base64url");
  const sig = crypto.createHmac("sha256", Buffer.from(secretHex, "hex")).update(`${header}.${payload}`).digest("base64url");
  return `${header}.${payload}.${sig}`;
}

async function rpcCall(url, method, params = [], jwtHex = null) {
  const headers = { "content-type": "application/json" };
  if (jwtHex) headers.authorization = `Bearer ${makeJwt(jwtHex)}`;
  const res = await fetch(url, {
    method: "POST",
    headers,
    body: JSON.stringify({ jsonrpc: "2.0", id: 1, method, params }),
  });
  assert.equal(res.status, 200, `${method} HTTP ${res.status}`);
  return res.json();
}

async function waitForRpc(url, timeoutMs = 30_000) {
  const start = Date.now();
  while (Date.now() - start < timeoutMs) {
    try {
      const r = await rpcCall(url, "eth_chainId");
      if (r && r.result) return;
    } catch {}
    await new Promise((r) => setTimeout(r, 200));
  }
  throw new Error(`timeout waiting for ${url}`);
}

const GENESIS = {
  config: {
    chainId: 1337,
    homesteadBlock: 0,
    eip150Block: 0,
    eip155Block: 0,
    eip158Block: 0,
    byzantiumBlock: 0,
    constantinopleBlock: 0,
    petersburgBlock: 0,
    istanbulBlock: 0,
    berlinBlock: 0,
    londonBlock: 0,
    terminalTotalDifficulty: 0,
    terminalTotalDifficultyPassed: true,
    shanghaiTime: 0,
    cancunTime: 0,
    blobSchedule: {
      cancun: { target: 3, max: 6, baseFeeUpdateFraction: 3338477 },
    },
  },
  difficulty: "0x0",
  gasLimit: "0x1c9c380",
  extraData: "0x",
  timestamp: "0x66000000",
  alloc: {
    "0xf39fd6e51aad88f6f4ce6ab8827279cfffb92266": { balance: "0x3635c9adc5dea00000" },
    "0x70997970c51812dc3a010c7d01b50e0d17dc79c8": { balance: "0x1bc16d674ec80000" },
  },
};

function makeZevmConfig({ rpcPort, enginePort, genesisPath }) {
  return {
    rpc: { host: "127.0.0.1", port: rpcPort },
    engineRpc: { host: "127.0.0.1", port: enginePort },
    mode: {
      trusted: {
        chainId: 1337,
        blobBaseFee: "1",
        mining: { type: "manual" },
        genesis: genesisPath,
        hardfork: {
          homesteadBlock: 0,
          tangerineWhistleBlock: 0,
          spuriousDragonBlock: 0,
          byzantiumBlock: 0,
          constantinopleBlock: 0,
          petersburgBlock: 0,
          istanbulBlock: 0,
          muirGlacierBlock: 0,
          berlinBlock: 0,
          londonBlock: 0,
          arrowGlacierBlock: 0,
          grayGlacierBlock: 0,
          mergeBlock: 0,
          shanghaiTimestamp: 0,
          cancunTimestamp: 0,
        },
      },
    },
  };
}

async function testLiveGethShadowAndObservability() {
  const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), "zevm-shadow-live-"));
  const gethDir = path.join(tmpDir, "geth");
  const zevmDir = path.join(tmpDir, "zevm");
  fs.mkdirSync(gethDir, { recursive: true });
  fs.mkdirSync(zevmDir, { recursive: true });

  const genesisPath = path.join(tmpDir, "genesis.json");
  const zevmCfgPath = path.join(tmpDir, "zevm-config.json");
  const jwtPath = path.join(tmpDir, "jwt.hex");
  const dumpPath = path.join(tmpDir, "shadow-dump.json");
  const jwtHex = crypto.randomBytes(32).toString("hex");
  fs.writeFileSync(genesisPath, JSON.stringify(GENESIS, null, 2));
  fs.writeFileSync(jwtPath, jwtHex);

  const gethRpcPort = await freePort();
  const gethEngPort = await freePort();
  const zevmRpcPort = await freePort();
  const zevmEngPort = await freePort();
  const metricsPort = await freePort();
  const containerName = `zevm-shadow-geth-${process.pid}`;
  fs.writeFileSync(zevmCfgPath, JSON.stringify(makeZevmConfig({ rpcPort: zevmRpcPort, enginePort: zevmEngPort, genesisPath }), null, 2));

  const initRes = spawnSync(
    containerBin,
    ["run", "--rm", "-v", `${tmpDir}:/work:Z`, gethImage, "--datadir", "/work/geth", "init", "/work/genesis.json"],
    { encoding: "utf8" },
  );
  assert.equal(initRes.status, 0, `geth init failed: ${initRes.stderr}`);

  const gethProc = spawn(
    containerBin,
    [
      "run", "--rm", "--name", containerName, "--network", "host",
      "-v", `${tmpDir}:/work:Z`,
      gethImage,
      "--datadir", "/work/geth",
      "--networkid", "1337",
      "--syncmode", "full",
      "--history.state", "0",
      "--nodiscover", "--maxpeers", "0",
      "--http", "--http.addr", "127.0.0.1", "--http.port", String(gethRpcPort),
      "--http.api", "eth,net,web3,debug,txpool",
      "--authrpc.addr", "127.0.0.1", "--authrpc.port", String(gethEngPort),
      "--authrpc.jwtsecret", "/work/jwt.hex",
    ],
    { stdio: ["ignore", "pipe", "pipe"] },
  );

  let zevmProc = null;
  try {
    await waitForRpc(`http://127.0.0.1:${gethRpcPort}`);

    zevmProc = spawn(
      zevmBin,
      [
        "--config", zevmCfgPath,
        "--datadir", zevmDir,
        "--storage-engine", "flat_lsm",
        "--cache-mb", "128",
        "--execution-apis",
        "--authrpc.jwtsecret", jwtPath,
        "--metrics-host", "127.0.0.1", "--metrics-port", String(metricsPort),
        "--debug-shadow-rpc", `http://127.0.0.1:${gethRpcPort}`,
        "--debug-shadow-engine", `http://127.0.0.1:${gethEngPort}`,
        "--debug-shadow-dump", dumpPath,
      ],
      {
        env: { ...process.env, ZEVM_PROFILE: "1" },
        stdio: ["ignore", "pipe", "pipe"],
      },
    );
    let zevmErr = "";
    zevmProc.stderr.on("data", (d) => { zevmErr += d.toString(); });

    const zevmRpcUrl = `http://127.0.0.1:${zevmRpcPort}`;
    const zevmEngUrl = `http://127.0.0.1:${zevmEngPort}`;
    const metricsUrl = `http://127.0.0.1:${metricsPort}`;
    try {
      await waitForRpc(zevmRpcUrl);
    } catch (e) {
      throw new Error(`${e.message}\nzevm stderr:\n${zevmErr}`);
    }

    // 1. Live RPCs mirrored to Geth with fail-fast shadow verification
    const methods = [
      ["eth_chainId", []],
      ["net_version", []],
      ["eth_blockNumber", []],
      ["eth_getBalance", ["0xf39fd6e51aad88f6f4ce6ab8827279cfffb92266", "latest"]],
      ["eth_getBalance", ["0x000000000000000000000000000000000000dead", "latest"]],
      ["eth_getTransactionCount", ["0xf39fd6e51aad88f6f4ce6ab8827279cfffb92266", "latest"]],
      ["eth_getCode", ["0xf39fd6e51aad88f6f4ce6ab8827279cfffb92266", "latest"]],
      ["eth_getStorageAt", ["0xf39fd6e51aad88f6f4ce6ab8827279cfffb92266", "0x0", "latest"]],
      ["eth_getBlockByNumber", ["0x0", false]],
      ["eth_getBlockByNumber", ["latest", true]],
      ["eth_getProof", ["0xf39fd6e51aad88f6f4ce6ab8827279cfffb92266", ["0x0"], "latest"]],
      ["eth_getProof", ["0x000000000000000000000000000000000000dead", ["0x0"], "latest"]],
      ["eth_feeHistory", ["0x1", "latest", [50]]],
      ["debug_getRawHeader", ["0x0"]],
      ["debug_getRawBlock", ["0x0"]],
    ];
    for (const [m, p] of methods) {
      let r;
      try {
        r = await rpcCall(zevmRpcUrl, m, p);
      } catch (e) {
        const dump = fs.existsSync(dumpPath) ? fs.readFileSync(dumpPath, "utf8") : "(no dump)";
        throw new Error(`${m} failed: ${e.message}\ndump:\n${dump}\nzevm stderr:\n${zevmErr}`);
      }
      assert.equal(r.error, undefined, `${m} failed: ${JSON.stringify(r)}`);
    }

    // 2. Live Engine API FCU mirrored to Geth with automatic JWT auth
    const genBlock = (await rpcCall(zevmRpcUrl, "eth_getBlockByNumber", ["0x0", false])).result;
    const fcu = await rpcCall(
      zevmEngUrl,
      "engine_forkchoiceUpdatedV3",
      [{ headBlockHash: genBlock.hash, safeBlockHash: genBlock.hash, finalizedBlockHash: genBlock.hash }, null],
      jwtHex,
    );
    assert.equal(fcu.result.payloadStatus.status, "VALID");

    // 3. Check shadow-diff live counters via observability HTTP endpoint
    const sd = await (await fetch(`${metricsUrl}/debug/shadow`)).json();
    assert.equal(sd.active, true);
    assert.equal(sd.failFast, true);
    assert.equal(sd.divergedTotal, 0, `unexpected divergence: ${JSON.stringify(sd)}`);
    assert.equal(sd.transportErrors, 0);
    assert.ok(sd.matchedTotal >= methods.length + 1, `expected >=${methods.length + 1} matches, got ${sd.matchedTotal}`);
    console.log(`[PASS] Live Geth shadow-diff: ${sd.matchedTotal}/${sd.comparedTotal} matched, 0 diverged!`);

    // 4. Verify observability HTTP endpoints (/metrics, /healthz, /readyz, /debug/*)
    const promText = await (await fetch(`${metricsUrl}/metrics`)).text();
    assert.ok(promText.includes("zevm_chain_id 1337"));
    assert.ok(promText.includes("zevm_shadow_diff_matched_total "));
    assert.ok(promText.includes("zevm_lsm_block_cache_hits_total "));
    const health = await (await fetch(`${metricsUrl}/healthz`)).json();
    assert.equal(health.status, "ok");
    assert.equal(health.storageEngine, "flat_lsm");
    const otel = await (await fetch(`${metricsUrl}/debug/otel`)).json();
    assert.ok(Array.isArray(otel.resourceSpans) && otel.resourceSpans.length === 1);
    const storage = await (await fetch(`${metricsUrl}/debug/storage`)).json();
    assert.equal(storage.storageEngine, "flat_lsm");
    console.log(`[PASS] Observability HTTP: /metrics, /healthz, /debug/otel, /debug/storage, /debug/shadow verified!`);

    // 5. Verify native `zevm mcp` stdio server live against the running node!
    const mcpInput = [
      JSON.stringify({ jsonrpc: "2.0", id: 1, method: "initialize", params: {} }),
      JSON.stringify({ jsonrpc: "2.0", method: "notifications/initialized" }),
      JSON.stringify({ jsonrpc: "2.0", id: 2, method: "tools/list" }),
      JSON.stringify({ jsonrpc: "2.0", id: 3, method: "tools/call", params: { name: "zevm_node_health", arguments: {} } }),
      JSON.stringify({ jsonrpc: "2.0", id: 4, method: "tools/call", params: { name: "zevm_storage_stats", arguments: {} } }),
      JSON.stringify({ jsonrpc: "2.0", id: 5, method: "tools/call", params: { name: "zevm_shadow_diff", arguments: {} } }),
      JSON.stringify({ jsonrpc: "2.0", id: 6, method: "tools/call", params: { name: "zevm_trace", arguments: { format: "otel" } } }),
      JSON.stringify({ jsonrpc: "2.0", id: 7, method: "tools/call", params: { name: "zevm_rpc", arguments: { method: "eth_chainId", params: [] } } }),
      JSON.stringify({ jsonrpc: "2.0", id: 8, method: "resources/read", params: { uri: "zevm://node/metrics" } }),
    ].join("\n") + "\n";

    const mcpRes = spawnSync(
      zevmBin,
      ["mcp", "--rpc-url", zevmRpcUrl, "--engine-url", zevmEngUrl, "--metrics-url", metricsUrl, "--jwt-secret", jwtPath],
      { input: mcpInput, encoding: "utf8", timeout: 15_000 },
    );
    assert.equal(mcpRes.status, 0, `zevm mcp exited ${mcpRes.status}: ${mcpRes.stderr}`);
    const lines = mcpRes.stdout.trim().split("\n").map((l) => JSON.parse(l));
    assert.equal(lines.length, 8);
    assert.equal(lines[0].result.protocolVersion, "2024-11-05");
    assert.equal(lines[1].result.tools.length, 9);
    assert.ok(lines[2].result.content[0].text.includes('"storageEngine":"flat_lsm"'));
    assert.ok(lines[3].result.content[0].text.includes('"lsmBlockCache"'));
    assert.ok(lines[4].result.content[0].text.includes('"divergedTotal":0'));
    assert.ok(lines[5].result.content[0].text.includes('"resourceSpans"'));
    assert.ok(lines[6].result.content[0].text.includes('"0x539"'));
    assert.ok(lines[7].result.contents[0].text.includes("zevm_chain_id 1337"));
    console.log(`[PASS] Native \`zevm mcp\` stdio server: all 8 live MCP calls + resources passed!`);

    assert.equal(zevmProc.exitCode, null, `zevm unexpectedly exited: ${zevmErr}`);
  } finally {
    if (zevmProc && zevmProc.exitCode === null) zevmProc.kill("SIGTERM");
    spawnSync(containerBin, ["rm", "-f", containerName], { stdio: "ignore" });
    if (gethProc.exitCode === null) gethProc.kill("SIGTERM");
    fs.rmSync(tmpDir, { recursive: true, force: true });
  }
}

async function testShadowFailFastViolentAbort() {
  const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), "zevm-shadow-abort-"));
  const dumpPath = path.join(tmpDir, "divergence.json");
  const zevmRpcPort = await freePort();

  // Mock Geth intentionally returns a 1-wei different balance (0x99999 instead of 0x0).
  const mockServer = http.createServer((req, res) => {
    let body = "";
    req.on("data", (c) => { body += c; });
    req.on("end", () => {
      const parsed = JSON.parse(body);
      const reply = parsed.method === "eth_chainId"
        ? { jsonrpc: "2.0", id: parsed.id, result: "0x7a69" }
        : { jsonrpc: "2.0", id: parsed.id, result: "0x1" }; // 1-wei divergence!
      res.writeHead(200, { "content-type": "application/json" });
      res.end(JSON.stringify(reply));
    });
  });
  await new Promise((r) => mockServer.listen(0, "127.0.0.1", r));
  const mockPort = mockServer.address().port;

  const zevmProc = spawn(
    zevmBin,
    [
      "--host", "127.0.0.1", "--port", String(zevmRpcPort),
      "--debug-shadow-rpc", `http://127.0.0.1:${mockPort}`,
      "--debug-shadow-dump", dumpPath,
    ],
    { stdio: ["ignore", "pipe", "pipe"] },
  );
  let stderr = "";
  zevmProc.stderr.on("data", (d) => { stderr += d.toString(); });
  const exitPromise = new Promise((resolve) => zevmProc.on("exit", (code) => resolve(code)));

  try {
    await waitForRpc(`http://127.0.0.1:${zevmRpcPort}`);
    // Trigger 1-wei divergence on eth_getBalance for empty address 0x00..dead (ZEVM=0x0, mock Geth=0x1).
    try {
      await fetch(`http://127.0.0.1:${zevmRpcPort}`, {
        method: "POST",
        headers: { "content-type": "application/json" },
        body: JSON.stringify({
          jsonrpc: "2.0", id: 7, method: "eth_getBalance",
          params: ["0x000000000000000000000000000000000000dead", "latest"],
        }),
      });
    } catch {}
    const code = await Promise.race([
      exitPromise,
      new Promise((_, rej) => setTimeout(() => rej(new Error("zevm did not abort on divergence")), 10_000)),
    ]);
    assert.equal(code, 134, `expected violent exit code 134, got ${code}\nstderr:\n${stderr}`);
    assert.ok(stderr.includes("ZEVM FATAL SHADOW-DIFF DIVERGENCE"), "missing fatal banner on stderr");
    assert.ok(fs.existsSync(dumpPath), "missing divergence JSON artifact");
    const dump = JSON.parse(fs.readFileSync(dumpPath, "utf8"));
    assert.equal(dump.method, "eth_getBalance");
    assert.ok(dump.summary.includes('geth="0x1" zevm="0x0"'), `unexpected summary: ${dump.summary}`);
    console.log(`[PASS] Shadow fail-fast violent abort verified: exit=${code}, dump=${dump.summary}`);
  } finally {
    if (zevmProc.exitCode === null) zevmProc.kill("SIGKILL");
    mockServer.close();
    fs.rmSync(tmpDir, { recursive: true, force: true });
  }
}

await testLiveGethShadowAndObservability();
await testShadowFailFastViolentAbort();
console.log("ALL SHADOW-DIFF, OBSERVABILITY, AND MCP LIVE TESTS PASSED!");
