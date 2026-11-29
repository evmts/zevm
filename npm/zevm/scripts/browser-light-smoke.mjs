import assert from "node:assert/strict";
import { createWasmBackend, createWasmLightClient } from "../src/browser.js";
import { beaconResponses, checkpoint, emptyTrie, fixtureTime } from "./browser-light-fixture.mjs";

const request = (id, method, params = []) => ({ jsonrpc: "2.0", id, method, params });
const address = "0x0000000000000000000000000000000000000123";

async function createTransaction(wasm) {
  const node = await createWasmBackend({ wasm, chainId: 1 });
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

export async function testLightClient(wasm) {
  const { raw, hash } = await createTransaction(wasm);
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
