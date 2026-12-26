// Boundary behaviour of npm/zevm/src/browser-fetch.js, which answers every
// upstream request of the browser reactor. The reactor reads its negative
// statuses as -2 timeout, -1 response too large, and 0 network failure
// (readResponse in src/browser_http.zig). Timers are mocked, so nothing waits.
import assert from "node:assert/strict";
import test from "node:test";
import { fetchExchange } from "../npm/zevm/src/browser-fetch.js";

const TIMEOUT = -2;
const TOO_LARGE = -1;
const NETWORK_FAILED = 0;

const descriptor = (overrides = {}) => ({
  method: "POST",
  url: "https://rpc.example/",
  headers: [],
  body: "{}",
  max_response_bytes: 8,
  idle_timeout_ms: 100,
  total_timeout_ms: 250,
  ...overrides,
});
const flush = () => new Promise((resolve) => setImmediate(resolve));

// An upstream whose body is written by the test, one chunk at a time.
function upstream(status = 200) {
  const state = { cancelled: false, signal: undefined };
  const body = new ReadableStream({
    start(controller) { state.controller = controller; },
    cancel() { state.cancelled = true; },
  });
  state.fetch = async (_url, { signal }) => {
    state.signal = signal;
    return new Response(body, { status });
  };
  state.send = async (...bytes) => {
    state.controller.enqueue(Uint8Array.from(bytes));
    await flush();
  };
  return state;
}

// Starts an exchange and records its outcome without awaiting it.
async function start(t, fetcher, overrides, lifecycle = new AbortController()) {
  t.mock.timers.enable({ apis: ["setTimeout"] });
  const run = { settled: false };
  run.done = fetchExchange(fetcher, descriptor(overrides), lifecycle.signal);
  const settle = () => { run.settled = true; };
  run.done.then(settle, settle);
  run.advance = async (ms) => {
    t.mock.timers.tick(ms);
    await flush();
  };
  await flush();
  return run;
}

function assertFailure(response, status) {
  assert.equal(response.status, status);
  assert.equal(response.body.byteLength, 0, "a failed exchange must not expose a partial body");
  assert.deepEqual(response.headers, []);
}

test("a body that stalls times out one idle period after its last chunk", async (t) => {
  const server = upstream();
  const run = await start(t, server.fetch);
  await run.advance(60);
  await server.send(1, 2);
  await run.advance(99);
  assert.equal(run.settled, false, "a chunk restarts the idle period");
  await run.advance(1);
  assert.equal(run.settled, true, "the exchange must not outlive the idle period");
  assertFailure(await run.done, TIMEOUT);
  assert.equal(server.signal.aborted, true);
  assert.equal(server.cancelled, true, "the abandoned download must be cancelled");
});

test("a trickling body is still bounded by the total timeout", async (t) => {
  const server = upstream();
  const run = await start(t, server.fetch);
  for (const byte of [1, 2, 3]) {
    await run.advance(80);
    await server.send(byte);
  }
  assert.equal(run.settled, false);
  await run.advance(10);
  assert.equal(run.settled, true, "progress must not extend the total timeout");
  assertFailure(await run.done, TIMEOUT);
  assert.equal(server.cancelled, true);
});

test("a slow body that keeps progressing arrives whole and in order", async (t) => {
  const server = upstream();
  const run = await start(t, server.fetch);
  await run.advance(80);
  await server.send(1, 2, 3);
  await run.advance(80);
  await server.send(4);
  await run.advance(80);
  server.controller.close();
  await flush();
  assert.equal(run.settled, true);
  const response = await run.done;
  assert.equal(response.status, 200);
  assert.deepEqual([...response.body], [1, 2, 3, 4]);
  await run.advance(1000);
  assert.equal(server.signal.aborted, false, "a finished exchange must leave no armed timer");
});

test("a fetch that ignores its abort signal still times out", async (t) => {
  let signal;
  const run = await start(t, (_url, init) => {
    signal = init.signal;
    return new Promise(() => {});
  });
  await run.advance(99);
  assert.equal(run.settled, false);
  await run.advance(1);
  assert.equal(run.settled, true);
  assertFailure(await run.done, TIMEOUT);
  assert.equal(signal.aborted, true);
});

test("the response limit counts all chunks and is inclusive", async (t) => {
  const exact = upstream();
  const run = await start(t, exact.fetch);
  await exact.send(1, 2, 3, 4, 5);
  await exact.send(6, 7, 8);
  exact.controller.close();
  const accepted = await run.done;
  assert.equal(accepted.status, 200);
  assert.deepEqual([...accepted.body], [1, 2, 3, 4, 5, 6, 7, 8]);

  const over = upstream();
  const rejected = fetchExchange(over.fetch, descriptor(), new AbortController().signal);
  await over.send(1, 2, 3, 4, 5);
  await over.send(6, 7, 8, 9);
  assertFailure(await rejected, TOO_LARGE);
  assert.equal(over.cancelled, true, "the rest of an oversized body must not be downloaded");

  // Hosts whose Response has no stream take the arrayBuffer path.
  const buffered = async () => ({ status: 200, arrayBuffer: async () => new ArrayBuffer(9) });
  assertFailure(await fetchExchange(buffered, descriptor(), new AbortController().signal), TOO_LARGE);
});

test("transport failures are distinct from upstream HTTP errors", async (t) => {
  t.mock.timers.enable({ apis: ["setTimeout"] });
  const { signal } = new AbortController();
  const broken = upstream();
  const reset = fetchExchange(broken.fetch, descriptor(), signal);
  await broken.send(1, 2);
  broken.controller.error(new TypeError("connection reset"));
  assertFailure(await reset, NETWORK_FAILED);
  const offline = async () => { throw new TypeError("offline"); };
  assertFailure(await fetchExchange(offline, descriptor(), signal), NETWORK_FAILED);
  // An opaque response reports status 0 and carries no usable answer.
  assertFailure(await fetchExchange(async () => Response.error(), descriptor(), signal), NETWORK_FAILED);

  const busy = await fetchExchange(async () => new Response("busy", { status: 503 }), descriptor(), signal);
  assert.equal(busy.status, 503);
  assert.equal(new TextDecoder().decode(busy.body), "busy");
});

test("closing the client rejects an exchange instead of answering it", async (t) => {
  const closed = new Error("client closed");
  const lifecycle = new AbortController();
  const server = upstream();
  const run = await start(t, server.fetch, {}, lifecycle);
  await server.send(1, 2);
  lifecycle.abort(closed);
  await assert.rejects(run.done, (error) => error === closed);
  assert.equal(server.signal.aborted, true);
  assert.equal(server.cancelled, true);

  let fetches = 0;
  const count = async () => { fetches += 1; return new Response("{}"); };
  await assert.rejects(fetchExchange(count, descriptor(), lifecycle.signal), (error) => error === closed);
  assert.equal(fetches, 0, "a closed client must not reach the network");
});
