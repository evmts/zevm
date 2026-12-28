// Upstreams that answer and then misbehave, driven through the real reactor.
// The clock is mocked, so a 30-second timeout takes no wall time.
import assert from "node:assert/strict";
import { mock } from "node:test";
import { createWasmBackend, createWasmLightClient } from "../src/browser.js";
import { beaconResponses, checkpoint, emptyTrie, fixtureTime } from "./browser-light-fixture.mjs";

const MIB = 1024 * 1024;
const ACCOUNT = "0x0000000000000000000000000000000000000123";
const OTHER_ACCOUNT = "0x0000000000000000000000000000000000000456";
const request = (id, method, params = []) => JSON.stringify({ jsonrpc: "2.0", id, method, params });
const flush = () => new Promise((resolve) => setImmediate(resolve));

// Runs `promise` to completion while advancing the mocked clock.
async function settle(promise, limitSeconds = 120) {
  let settled = false;
  const done = () => { settled = true; };
  promise.then(done, done);
  for (let elapsed = 0; elapsed < limitSeconds; elapsed += 1) {
    for (let turn = 0; turn < 20 && !settled; turn += 1) await flush();
    if (settled) return promise;
    mock.timers.tick(1000);
  }
  await flush();
  assert.ok(settled, `still pending after ${limitSeconds} seconds of upstream silence`);
  return promise;
}

// Each kind starts a successful response and never completes it.
function misbehave(kind, streams) {
  const stream = { sent: 0, cancelled: false };
  streams.push(stream);
  return new Response(new ReadableStream({
    pull(controller) {
      if (kind === "stalled" && stream.sent > 0) return new Promise(() => {});
      const chunk = kind === "stalled" ? new TextEncoder().encode('{"jsonrpc":"2.0",') : new Uint8Array(MIB);
      stream.sent += chunk.byteLength;
      controller.enqueue(chunk);
      // Bounds the damage if the reader ignores the response limit.
      if (stream.sent > 64 * MIB) controller.close();
    },
    cancel() { stream.cancelled = true; },
  }));
}

async function testForkRecovery(wasm, kind) {
  const streams = [];
  let failing = false;
  const node = await createWasmBackend({
    wasm,
    fork: { url: "https://rpc.example/", blockNumber: 100 },
    async fetch(_url, init) {
      if (failing) return misbehave(kind, streams);
      const { id, method } = JSON.parse(init.body);
      const result = { eth_getBalance: "0x2a", eth_getTransactionCount: "0x7", eth_getCode: "0x" }[method];
      return Response.json(result === undefined
        ? { jsonrpc: "2.0", id, error: { code: -32601, message: "method not found" } }
        : { jsonrpc: "2.0", id, result });
    },
  });
  try {
    // Load the fork block first, so the failure below hits the account read itself.
    const balance = (id, account) =>
      settle(Promise.resolve(node.rpc(request(id, "eth_getBalance", [account, "latest"]))));
    assert.equal(JSON.parse(await balance(0, OTHER_ACCOUNT)).result, "0x2a");

    failing = true;
    const read = node.rpc(request(1, "eth_getBalance", [ACCOUNT, "latest"]));
    const queued = node.rpc(request(2, "eth_chainId"));
    const failed = JSON.parse(await settle(read));
    assert.equal(failed.id, 1);
    assert.ok(failed.error, `${kind}: an unknown balance must be an error, not ${failed.result}`);
    assert.ok(streams.length > 0);
    assert.ok(streams.every(({ cancelled }) => cancelled), `${kind}: abandoned downloads must be cancelled`);
    assert.deepEqual(JSON.parse(await settle(queued)), { jsonrpc: "2.0", id: 2, result: "0x7a69" });

    // The failure is not cached: the same node reads the account once the upstream recovers.
    failing = false;
    assert.deepEqual(JSON.parse(await balance(3, ACCOUNT)), { jsonrpc: "2.0", id: 3, result: "0x2a" });
  } finally {
    node.close();
  }
}

async function testLightFallback(wasm, raw, kind) {
  const streams = [];
  const calls = [];
  let submissions = 0;
  const client = await createWasmLightClient({
    wasm, checkpoint,
    consensusRpcUrl: ["https://beacon.example/primary", "https://beacon.example/backup"],
    executionRpcUrl: ["https://rpc.example/primary", "https://rpc.example/backup"],
    async fetch(input, init) {
      const url = new URL(input);
      calls.push(url.pathname.split("/")[1]);
      const rpc = init.method === "POST" ? JSON.parse(init.body) : undefined;
      if (rpc?.method === "eth_sendRawTransaction") {
        submissions += 1;
        return misbehave(kind, streams);
      }
      if (url.pathname.startsWith("/primary")) return misbehave(kind, streams);
      if (rpc === undefined) {
        const name = Object.keys(beaconResponses).find((key) => url.pathname.split("/").includes(key));
        return Response.json(beaconResponses[name], { headers: { "Eth-Consensus-Version": "fulu" } });
      }
      return Response.json({
        jsonrpc: "2.0", id: rpc.id, result: {
          address: ACCOUNT, balance: "0x0", nonce: "0x0", accountProof: [], storageProof: [],
          storageHash: emptyTrie,
          codeHash: "0xc5d2460186f7233c927e7db2dcc703c0e500b653ca82273b7bfad8045d85a470",
        },
      });
    },
  });
  try {
    assert.equal((await settle(client.sync())).ready, true, `${kind}: sync must use the backup beacon endpoint`);
    assert.equal(calls[0], "primary");
    assert.ok(calls.includes("backup"));

    calls.length = 0;
    const balance = JSON.parse(await settle(client.rpc(request(1, "eth_getBalance", [ACCOUNT, "latest"]))));
    assert.deepEqual(balance, { jsonrpc: "2.0", id: 1, result: "0x0" });
    assert.deepEqual(calls, ["primary", "backup"]);

    // The endpoint may have relayed the transaction before it went quiet, so
    // the outcome is reported and the transaction is not submitted again.
    const relay = JSON.parse(await settle(client.rpc(request(2, "eth_sendRawTransaction", [raw]))));
    assert.ok(relay.error, `${kind}: an unconfirmed submission must be an error`);
    assert.equal(submissions, 1);

    assert.ok(streams.every(({ cancelled }) => cancelled), `${kind}: abandoned downloads must be cancelled`);
  } finally {
    client.close();
  }
}

export async function testUpstreamFailures(wasm, raw) {
  mock.timers.enable({ apis: ["setTimeout"] });
  const dateNow = Date.now;
  Date.now = () => fixtureTime;
  try {
    for (const kind of ["stalled", "oversized"]) {
      await testForkRecovery(wasm, kind);
      await testLightFallback(wasm, raw, kind);
    }
  } finally {
    Date.now = dateNow;
    mock.timers.reset();
  }
}
