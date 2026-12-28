import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { once } from "node:events";
import http from "node:http";
import test from "node:test";
import { readinessOptions, rpcCall } from "./artifact_probe.mjs";

const host = "127.0.0.1";
const chain = { jsonrpc: "2.0", method: "eth_chainId", params: [] };

test("readiness probes use one fresh connection per request, never the benchmark pool", async (t) => {
  const observed = [];
  const sockets = new Set();
  const server = http.createServer(async (req, res) => {
    let body = "";
    req.setEncoding("utf8");
    for await (const data of req) body += data;
    observed.push([req.method, req.url, req.headers.connection, Number(req.headers["content-length"]), body]);
    res.end(body);
  });
  server.on("connection", (socket) => sockets.add(socket));
  t.after(() => server.close());
  server.listen(0, host);
  await once(server, "listening");
  const port = server.address().port;
  for (let i = 0; i < 64; i++) {
    const body = JSON.stringify({ ...chain, id: "λ雪".repeat(i + 1) });
    assert.deepEqual(await rpcCall(port, body), { status: 200, body });
    assert.deepEqual(observed[i], ["POST", "/", "close", Buffer.byteLength(body), body]);
  }
  assert.equal(sockets.size, 64);
});

test("a readiness probe cannot lease or donate a pooled benchmark socket", () => {
  // One transition, for any initial pool size. Connection scheduling and
  // TCP teardown are outside the model and exercised by the loopback test.
  const options = readinessOptions(8545, JSON.stringify({ ...chain, id: 1 }));
  const input = `
    (set-logic QF_LIA)
    (declare-const idle Int)
    (assert (>= idle 0))
    (define-fun shared () Bool ${options.agent !== false})
    (define-fun closes () Bool ${options.headers.connection === "close"})
    (define-fun lease () Int (ite (and shared (> idle 0)) 1 0))
    (define-fun donate () Int (ite (and shared (not closes)) 1 0))
    (define-fun after () Int (+ (- idle lease) donate))
    (check-sat)
    (assert (or (not closes) (> lease 0) (> donate 0) (distinct idle after)))
    (check-sat)
  `;
  const result = spawnSync("z3", ["-in"], { input, encoding: "utf8", timeout: 5000 });
  assert.ifError(result.error);
  assert.equal(result.status, 0, result.stderr);
  assert.deepEqual(result.stdout.trim().split(/\s+/), ["sat", "unsat"]);
});
