// node tools/transport_history.test.mjs zig-out/bin/zevm
import assert from "node:assert/strict";
import { spawn, spawnSync } from "node:child_process";
import { once } from "node:events";
import { mkdtemp, rm, writeFile } from "node:fs/promises";
import http from "node:http";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import test from "node:test";
import { setTimeout as delay } from "node:timers/promises";
import { getFreePort, rpcCall } from "./artifact_probe.mjs";

const host = "127.0.0.1";
const binary = resolve(process.argv[2] ?? "zig-out/bin/zevm");
const chain = JSON.stringify({ jsonrpc: "2.0", id: 1, method: "eth_chainId", params: [] });

function request(port, { path, method, authority, type }, payload) {
  return new Promise((resolve, reject) => {
    const headers = { host: authority, "content-length": Buffer.byteLength(payload), connection: "close" };
    if (type != null) headers["content-type"] = type;
    const req = http.request({ host, port, agent: false, path, method, headers }, (res) => {
      let body = "";
      res.setEncoding("utf8");
      res.on("data", (chunk) => { body += chunk; });
      res.on("error", reject);
      res.on("end", () => resolve({ status: res.statusCode, body }));
    });
    req.on("error", reject);
    req.setTimeout(5000, () => req.destroy(new Error("HTTP test timeout")));
    req.end(payload);
  });
}

test("trusted CLI honors config precedence and HTTP path, method and media type ordering", async (t) => {
  const cwd = await mkdtemp(join(tmpdir(), "zevm-transport-"));
  t.after(() => rm(cwd, { force: true, recursive: true }));
  const env = { HOME: cwd, PATH: process.env.PATH };
  const port = await getFreePort();
  const config = join(cwd, "config.json");
  await writeFile(config, JSON.stringify({
    rpc: { host, port },
    mode: { trusted: { chainId: 77, blockGasLimit: 9000000 } },
  }));
  for (const flag of ["--chain-id", "--block-gas-limit"]) {
    const result = spawnSync(binary, ["--config", config, flag, "0"], { cwd, env, encoding: "utf8", timeout: 5000 });
    assert.ifError(result.error);
    assert.ok(result.status > 0 && result.signal == null, flag);
    assert.match(result.stderr, /InvalidConfig|invalid config/i);
  }

  const child = spawn(binary, ["--config", config, "--chain-id", "777"], {
    cwd, env, stdio: ["ignore", "ignore", "pipe"],
  });
  let diagnostic = "";
  child.stderr.on("data", (data) => { diagnostic = (diagnostic + data).slice(-2000); });
  const exited = once(child, "exit");
  t.after(async () => {
    if (child.exitCode == null && child.signalCode == null) child.kill("SIGTERM");
    const timer = setTimeout(() => child.kill("SIGKILL"), 5000);
    try {
      const [code] = await exited;
      assert.equal(code, 0, diagnostic);
    } finally {
      clearTimeout(timer);
    }
  });
  const deadline = Date.now() + 10000;
  while (true) {
    assert.equal(child.exitCode, null, diagnostic);
    try {
      const reply = await rpcCall(port, chain);
      assert.equal(reply.status, 200);
      assert.equal(JSON.parse(reply.body).result, "0x309");
      break;
    } catch (err) {
      if (err.code !== "ECONNREFUSED" || Date.now() >= deadline) throw err;
      await delay(20);
    }
  }
  const block = await rpcCall(port, JSON.stringify({
    jsonrpc: "2.0", id: 2, method: "eth_getBlockByNumber", params: ["latest", false],
  }));
  assert.equal(BigInt(JSON.parse(block.body).result.gasLimit), 9000000n);

  // Exercise every combination. Ordinary GETs exclude WebSocket upgrades.
  // A method failure on / must precede Host validation (75ec7af).
  let seed = 0xb05f554;
  const random = () => (seed = (Math.imul(1664525, seed) + 1013904223) >>> 0);
  for (const path of ["/", "/rpc", "/?q=1"]) {
    for (const method of ["GET", "PUT", "POST"]) {
      for (const authority of [host, "localhost", "other.invalid"]) {
        for (const type of [null, "text/plain", "application/jsonx", "application/json", "Application/JSON; charset=utf-8"]) {
          const json = type === "application/json" || type?.startsWith("Application/");
          const status = path !== "/" ? 404 : method !== "POST" ? 405 :
            authority === "other.invalid" ? 400 : !json ? 415 : 200;
          const headers = { path, method, authority, type };
          const actual = await request(port, headers, method === "POST" ? chain : "");
          assert.equal(actual.status, status, JSON.stringify(headers));
          if (status === 200) assert.equal(JSON.parse(actual.body).result, "0x309");
          else assert.equal(actual.body, "");
        }
      }
    }
  }
  for (let i = 0; i < 128; i++) {
    const valid = (random() >>> 30) % 2 === 0;
    const media = [..."application/json"].map((c) => random() >>> 31 ? c.toUpperCase() : c).join("");
    const type = media + (valid ? " ; charset=utf-8" : "-extra");
    const result = await request(port, { path: "/", method: "POST", authority: host, type }, chain);
    assert.equal(result.status, valid ? 200 : 415, type);
  }
});
