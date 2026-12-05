import assert from "node:assert/strict";
import { createWasmBackend, createWasmLightClient } from "../src/browser.js";
import { beaconResponses, checkpoint, emptyTrie, fixtureTime } from "./browser-light-fixture.mjs";

const request = (id, method, params = []) => ({ jsonrpc: "2.0", id, method, params });
const address = "0x0000000000000000000000000000000000000123";

// `signerWasm` must carry the trusted dev node (zevm.wasm); the light-only reactor cannot sign.
async function createTransaction(signerWasm) {
  const node = await createWasmBackend({ wasm: signerWasm, chainId: 1 });
  const rpc = (method, params) => JSON.parse(node.rpc(JSON.stringify(request(1, method, params)))).result;
  try {
    const [from] = rpc("eth_accounts");
    const raw = rpc("eth_signTransaction", [{ from, to: address, gas: "0x5208", gasPrice: "0x1", nonce: "0x0" }]);
    assert.match(raw, /^0x[0-9a-f]+$/);
    return { raw, hash: rpc("web3_sha3", [raw]) };
  } finally {
    node.close();
  }
}

export async function testLightClient(wasm, signerWasm = wasm) {
  const { raw, hash } = await createTransaction(signerWasm);
  const calls = [];
  let transient = true;
  let corruptSignature = true;
  let failAdvance = false;
  let dropRelayResponse = false;
  let callAssertion;
  const options = {
    wasm, checkpoint, network: "mainnet",
    consensusRpcUrl: "https://consensus.example/apikey?provider=value",
    executionRpcUrl: "https://execution.example/rpc?key=value",
    async fetch(input, init) {
      const url = new URL(input);
      try {
        assert.equal(init.headers.get("accept"), "application/json");
        assert.equal(init.redirect, "error");
        assert.ok(init.signal instanceof AbortSignal);
        if (init.method === "GET") {
          assert.equal(url.origin, "https://consensus.example");
          assert.equal(url.searchParams.get("provider"), "value");
          assert.match(url.pathname, /^\/apikey\/eth\/v1\/beacon\//);
          const name = Object.keys(beaconResponses).find((key) => url.pathname.split("/").includes(key));
          assert.ok(name, url.pathname);
          calls.push(name);
          if (name === "headers" || name === "bootstrap") assert.ok(url.pathname.endsWith(checkpoint));
          if (name === "updates") assert.equal(url.searchParams.get("count"), "1");
          if (name === "finality_update" && transient) {
            transient = false;
            return new Response("temporarily unavailable", { status: 503 });
          }
          if (name === "optimistic_update" && failAdvance) {
            failAdvance = false;
            return new Response("temporarily unavailable", { status: 503 });
          }
          const response = structuredClone(beaconResponses[name]);
          if (name === "optimistic_update" && corruptSignature) {
            corruptSignature = false;
            response.data.sync_aggregate.sync_committee_signature = "0xc0" + "00".repeat(95);
          }
          const headers = name === "bootstrap" ? { "Eth-Consensus-Version": "fulu" } : undefined;
          return Response.json(response, { headers });
        }

        assert.equal(init.method, "POST");
        assert.equal(url.href, options.executionRpcUrl);
        assert.equal(init.headers.get("content-type"), "application/json");
        const rpc = JSON.parse(init.body);
        calls.push(rpc.method);
        let result;
        if (rpc.method === "eth_sendRawTransaction") {
          assert.deepEqual(rpc.params, [raw]);
          if (dropRelayResponse) {
            dropRelayResponse = false;
            return Promise.reject(new Error("connection lost after submission"));
          }
          result = hash;
        } else {
          assert.equal(rpc.method, "eth_getProof");
          assert.equal(rpc.params[0], address);
          assert.deepEqual(rpc.params[1], []);
          result = {
            address, balance: "0x0", nonce: "0x0", accountProof: [], storageProof: [],
            storageHash: emptyTrie,
            codeHash: "0xc5d2460186f7233c927e7db2dcc703c0e500b653ca82273b7bfad8045d85a470",
          };
        }
        return Response.json({ jsonrpc: "2.0", id: rpc.id, result });
      } catch (error) {
        callAssertion ??= error;
        throw error;
      }
    },
  };
  const client = await createWasmLightClient(options);
  const dateNow = Date.now;
  Date.now = () => fixtureTime;
  const initialCalls = ["bootstrap", "genesis", "headers", "updates", "finality_update"];
  try {
    assert.equal(client.status().status, "syncing");
    assert.equal(client.status().lastCheckpoint, checkpoint);
    assert.deepEqual(calls, []);
    await assert.rejects(client.sync(), /UnexpectedHttpStatus/);
    assert.equal(client.status().status, "error");
    assert.equal(client.status().lastCheckpoint, checkpoint);
    assert.deepEqual(calls.splice(0), initialCalls);

    await assert.rejects(client.sync(), /InvalidSignature/);
    assert.equal(client.status().ready, false);
    assert.deepEqual(calls.splice(0), [...initialCalls, "optimistic_update"]);

    const ready = await client.sync();
    assert.equal(ready.ready, true);
    assert.equal(ready.status, "synced");
    assert.equal(ready.network, "mainnet");
    assert.equal(ready.checkpointSource, "explicit");
    assert.equal(ready.lastCheckpoint, checkpoint);
    assert.ok(BigInt(ready.optimisticSlot) > BigInt(ready.finalizedSlot));
    assert.deepEqual(ready, client.status());
    assert.deepEqual(calls.splice(0), [...initialCalls, "optimistic_update"]);

    failAdvance = true;
    await assert.rejects(client.sync(), /UnexpectedHttpStatus/);
    assert.deepEqual(ready, client.status());
    assert.deepEqual(calls.splice(0), ["finality_update", "optimistic_update"]);
    assert.deepEqual(ready, await client.sync());
    assert.deepEqual(calls.splice(0), ["finality_update", "optimistic_update", "updates"]);

    const batch = [
      request(undefined, "eth_sendRawTransaction", [raw]),
      request(2, "eth_getBalance", [address, "latest"]),
      request(3, "eth_sendRawTransaction", [raw]),
      request(4, "eth_getTransactionCount", [address, "latest"]),
      request(5, "eth_blockNumber"),
    ];
    const response = JSON.parse(await client.rpc(JSON.stringify(batch)));
    assert.deepEqual(response.map(({ id, result }) => [id, result]), [[2, "0x0"], [3, hash], [4, "0x0"], [5, "0x2b"]]);
    assert.deepEqual(calls.splice(0), ["eth_sendRawTransaction", "eth_getProof", "eth_sendRawTransaction", "eth_getProof"]);

    dropRelayResponse = true;
    const ambiguous = JSON.parse(await client.rpc(JSON.stringify([batch[2], batch[1]])));
    assert.ok(ambiguous[0].error);
    assert.equal(ambiguous[1].result, "0x0");
    assert.deepEqual(calls.splice(0), ["eth_sendRawTransaction", "eth_getProof"]);
    assert.equal(await client.rpc(JSON.stringify(request(undefined, "eth_chainId"))), null);
  } finally {
    client.close();
    client.close();
    Date.now = dateNow;
    if (callAssertion) throw callAssertion;
  }
  assert.throws(() => client.status(), /closed/);
  await assert.rejects(client.rpc("{}"), /closed/);
  await assert.rejects(client.sync(), /closed/);

  const started = Promise.withResolvers();
  const closing = await createWasmLightClient({
    ...options,
    fetch(_url, { signal }) {
      started.resolve(signal);
      return new Promise(() => {});
    },
  });
  const queued = closing.sync();
  const signal = await started.promise;
  const nextRpc = closing.rpc(JSON.stringify(request(1, "eth_chainId")));
  closing.close();
  await Promise.all([assert.rejects(queued, /closed/), assert.rejects(nextRpc, /closed/)]);
  assert.equal(signal.aborted, true);

  await testEndpointFallback(wasm, raw);
}

async function testEndpointFallback(wasm, raw) {
  const calls = [];
  const options = {
    wasm, checkpoint,
    consensusRpcUrl: ["https://beacon.example/primary?key=first", "https://beacon.example/backup/?key=second"],
    executionRpcUrl: "https://rpc.example/primary?key=first, https://rpc.example/backup?key=second",
    async fetch(input, init) {
      const url = new URL(input);
      calls.push({ path: url.pathname, query: [...url.searchParams], method: init.method });
      if (init.method === "GET") {
        const version = url.pathname.startsWith("/primary") ? "unknown" : "fulu";
        const name = Object.keys(beaconResponses).find((key) => url.pathname.split("/").includes(key));
        return Response.json(beaconResponses[name], { headers: { "Eth-Consensus-Version": version } });
      }
      if (url.pathname === "/primary") return new Response(null, { status: 503 });
      const rpc = JSON.parse(init.body);
      if (rpc.method === "eth_sendRawTransaction") throw new Error("connection lost after submission");
      const result = {
        address, balance: "0x0", nonce: "0x0", accountProof: [], storageProof: [],
        storageHash: emptyTrie,
        codeHash: "0xc5d2460186f7233c927e7db2dcc703c0e500b653ca82273b7bfad8045d85a470",
      };
      return Response.json({ jsonrpc: "2.0", id: rpc.id, result });
    },
  };
  await assert.rejects(createWasmLightClient({
    ...options, consensusRpcUrl: Array(9).fill("https://beacon.example"),
  }), /eight/);
  await assert.rejects(createWasmLightClient({
    ...options, executionRpcUrl: "https://rpc.example, https://user:secret@backup.example",
  }), /credentials/);

  const client = await createWasmLightClient(options);
  const dateNow = Date.now;
  Date.now = () => fixtureTime;
  try {
    assert.equal((await client.sync()).ready, true);
    assert.ok(calls[0].path.startsWith("/primary/eth/v1/beacon/"));
    assert.deepEqual(calls[0].query, [["key", "first"]]);
    assert.ok(calls.slice(1).every(({ path }) => path.startsWith("/backup/eth/v1/beacon/")));
    for (const { path, query } of calls.slice(1)) {
      const params = new Map(query);
      assert.equal(params.get("key"), "second");
      assert.equal(query.filter(([name]) => name === "key").length, 1);
      if (path.endsWith("/updates")) assert.equal(params.get("count"), "1");
    }
    calls.length = 0;

    const batch = [
      request(1, "eth_getBalance", [address, "latest"]),
      request(2, "eth_getTransactionCount", [address, "latest"]),
      request(3, "eth_sendRawTransaction", [raw]),
    ];
    const result = JSON.parse(await client.rpc(JSON.stringify(batch)));
    assert.deepEqual(result.map(({ result, error }) => result ?? error.code), ["0x0", "0x0", -32603]);
    assert.deepEqual(calls.map(({ path }) => path), ["/primary", "/backup", "/backup", "/backup"]);
    assert.deepEqual(calls.map(({ query }) => query), [
      [["key", "first"]], [["key", "second"]], [["key", "second"]], [["key", "second"]],
    ]);
    assert.ok(calls.every(({ method }) => method === "POST"));
  } finally {
    Date.now = dateNow;
    client.close();
  }
}

// Light RPCs that must behave identically on zevm.wasm and zevm-light.wasm.
// Every upstream account is empty and every block or transaction lookup misses,
// so the transcript covers proof verification, EVM execution (including
// precompiles), and each method's error path.
const word = (hex) => hex.padStart(64, "0");
const precompile = (id) => `0x${id.toString(16).padStart(40, "0")}`;
export const lightMethodRequests = [
  request(1, "zevm_lightSyncStatus"),
  request(2, "eth_chainId"),
  request(3, "eth_blockNumber"),
  request(4, "eth_getBalance", [address, "latest"]),
  request(5, "eth_getTransactionCount", [address, "latest"]),
  request(6, "eth_getCode", [address, "latest"]),
  request(7, "eth_getStorageAt", [address, "0x0", "latest"]),
  // Init code that returns 42.
  request(8, "eth_call", [{ data: "0x602a60005260206000f3" }, "latest"]),
  request(9, "eth_call", [{ to: precompile(2), data: "0x" }, "latest"]),
  request(10, "eth_call", [{ to: precompile(4), data: "0xdeadbeef" }, "latest"]),
  request(11, "eth_call", [{ to: precompile(1), data: `0x${"00".repeat(128)}` }, "latest"]),
  request(12, "eth_call", [{ to: precompile(6), data: `0x${word("1")}${word("2")}${word("1")}${word("2")}` }, "latest"]),
  request(13, "eth_call", [{ to: precompile(0x0a), data: "0x" }, "latest"]),
  request(14, "eth_estimateGas", [{ to: address, value: "0x0" }, "latest"]),
  request(15, "eth_createAccessList", [{ to: address, data: "0x" }, "latest"]),
  request(16, "eth_gasPrice"),
  request(17, "eth_maxPriorityFeePerGas"),
  request(18, "eth_blobBaseFee"),
  request(19, "eth_getBlockByNumber", ["latest", false]),
  request(20, "eth_getBlockByHash", [`0x${"11".repeat(32)}`, true]),
  request(21, "eth_getBlockReceipts", ["latest"]),
  request(22, "eth_getTransactionByHash", [`0x${"22".repeat(32)}`]),
  request(23, "eth_getTransactionReceipt", [`0x${"22".repeat(32)}`]),
  request(24, "eth_getLogs", [{ fromBlock: "latest", toBlock: "latest", address }]),
  request(25, "eth_simulateV1", [{ blockStateCalls: [] }, "latest"]),
  request(26, "engine_exchangeCapabilities", [[]]),
  request(27, "debug_traceCall", [{ to: address }, "latest"]),
  request(28, "anvil_mine", ["0x1"]),
  request(29, "zevm_noSuchMethod"),
];

// A light client whose upstreams serve the fixture beacon chain, empty accounts,
// and no blocks or transactions. Call `close()` to restore `Date.now`.
export async function createFixtureLightClient(wasm, { hash }) {
  const upstream = [];
  const client = await createWasmLightClient({
    wasm, checkpoint, network: "mainnet",
    consensusRpcUrl: "https://consensus.example/",
    executionRpcUrl: "https://execution.example/",
    async fetch(input, init) {
      const url = new URL(input);
      if (init.method === "GET") {
        const name = Object.keys(beaconResponses).find((key) => url.pathname.split("/").includes(key));
        upstream.push(name ?? url.pathname);
        if (!name) return new Response("not found", { status: 404 });
        const headers = name === "bootstrap" ? { "Eth-Consensus-Version": "fulu" } : undefined;
        return Response.json(beaconResponses[name], { headers });
      }
      const rpc = JSON.parse(init.body);
      upstream.push(rpc.method);
      let result = null;
      if (rpc.method === "eth_getProof") {
        result = {
          address: rpc.params[0], balance: "0x0", nonce: "0x0", accountProof: [], storageProof: [],
          storageHash: emptyTrie,
          codeHash: "0xc5d2460186f7233c927e7db2dcc703c0e500b653ca82273b7bfad8045d85a470",
        };
        if (rpc.params[1].length > 0) {
          result.storageProof = rpc.params[1].map((key) => ({ key, value: "0x0", proof: [] }));
        }
      } else if (rpc.method === "eth_sendRawTransaction") {
        result = hash;
      }
      return Response.json({ jsonrpc: "2.0", id: rpc.id, result });
    },
  });
  const dateNow = Date.now;
  Date.now = () => fixtureTime;
  const status = await client.sync().catch((error) => {
    Date.now = dateNow;
    client.close();
    throw error;
  });
  return {
    status,
    upstream,
    rpc: (entry) => client.rpc(JSON.stringify(entry)),
    close() {
      Date.now = dateNow;
      client.close();
    },
  };
}

export async function lightMethodTranscript(wasm, transaction) {
  const fixture = await createFixtureLightClient(wasm, transaction);
  try {
    const responses = [];
    for (const entry of [...lightMethodRequests, request(30, "eth_sendRawTransaction", [transaction.raw])]) {
      responses.push(JSON.parse(await fixture.rpc(entry)));
    }
    return { status: fixture.status, responses, upstream: fixture.upstream };
  } finally {
    fixture.close();
  }
}

export { createTransaction };
