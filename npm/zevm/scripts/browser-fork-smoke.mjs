// End-to-end check of in-browser forking: zevm.wasm reads upstream state
// lazily through `fetch` from a local mock JSON-RPC server.
import assert from "node:assert/strict";
import { createServer } from "node:http";
import { readFile } from "node:fs/promises";
import { createWasmBackend } from "../src/browser.js";

const wasmFile = process.env.ZEVM_WASM ?? new URL("../../../zig-out/npm/browser/zevm.wasm", import.meta.url);
const wasm = await WebAssembly.compile(await readFile(wasmFile));

const FORK_BLOCK = 100;
const FUNDED = "0x00000000000000000000000000000000000000aa";
const CONTRACT = "0x00000000000000000000000000000000000000cc";
// PUSH1 0 SLOAD PUSH1 0 MSTORE PUSH1 32 PUSH1 0 RETURN: returns slot 0.
const CODE = "0x60005460005260206000f3";
const SLOT0 = "0x" + "00".repeat(31) + "2a";

const served = [];
const requests = [];
const blockTags = new Set();
const ZERO32 = "0x" + "00".repeat(32);
const MOCK_BLOCK_100 = {
  number: "0x64",
  hash: "0x" + "11".repeat(32),
  parentHash: "0x" + "22".repeat(32),
  timestamp: "0x6553f100",
  gasLimit: "0x1c9c380",
  gasUsed: "0x0",
  baseFeePerGas: "0x3b9aca00",
  miner: "0x" + "00".repeat(20),
  difficulty: "0x0",
  mixHash: ZERO32,
  nonce: "0x0000000000000000",
  stateRoot: ZERO32,
  transactionsRoot: ZERO32,
  receiptsRoot: ZERO32,
  sha3Uncles: ZERO32,
  logsBloom: "0x" + "00".repeat(256),
  extraData: "0x",
  size: "0x0",
  totalDifficulty: "0x0",
  uncles: [],
  transactions: [],
  withdrawals: [],
  withdrawalsRoot: ZERO32,
  blobGasUsed: "0x0",
  excessBlobGas: "0x0",
  parentBeaconBlockRoot: ZERO32,
};
function answer({ id, method, params }) {
  served.push(method);
  requests.push({ method, params });
  const address = typeof params?.[0] === "string" ? params[0].toLowerCase() : "";
  const tag = method === "eth_getBlockByNumber" ? params?.[0] : params?.at(-1);
  if (typeof tag === "string") blockTags.add(tag);
  const result = {
    eth_chainId: "0x7a69",
    eth_blockNumber: "0x64",
    eth_getBlockByNumber: MOCK_BLOCK_100,
    eth_getBlockByHash: params?.[0] === MOCK_BLOCK_100.hash ? MOCK_BLOCK_100 : null,
    eth_getBalance: address === FUNDED ? "0xde0b6b3a7640000" : "0x0",
    eth_getTransactionCount: address === FUNDED ? "0x7" : "0x0",
    eth_getCode: address === CONTRACT ? CODE : "0x",
    eth_getStorageAt: address === CONTRACT ? SLOT0 : "0x0",
  }[method];
  // No eth_getProof: the node falls back to the scalar reads above.
  if (result === undefined) return { jsonrpc: "2.0", id, error: { code: -32601, message: "method not found" } };
  return { jsonrpc: "2.0", id, result };
}

const server = createServer((req, res) => {
  let body = "";
  req.on("data", (chunk) => { body += chunk; });
  req.on("end", () => {
    const request = JSON.parse(body);
    const response = Array.isArray(request) ? request.map(answer) : answer(request);
    res.writeHead(200, { "content-type": "application/json" });
    res.end(JSON.stringify(response));
  });
});
await new Promise((resolve) => server.listen(0, "127.0.0.1", resolve));
const url = `http://127.0.0.1:${server.address().port}/`;

let fetches = 0;
const countingFetch = (...args) => {
  fetches += 1;
  return fetch(...args);
};

const request = (method, params = []) => JSON.stringify({ jsonrpc: "2.0", id: 1, method, params });
async function rpc(node, method, params) {
  const response = JSON.parse(await node.rpc(request(method, params)));
  if (response.error) throw new Error(`${method}: ${response.error.message}`);
  return response.result;
}

const forked = await createWasmBackend({ wasm, fork: { url, blockNumber: FORK_BLOCK }, fetch: countingFetch });
const plain = await createWasmBackend({ wasm, fetch: countingFetch });
const quantum = await createWasmBackend({ wasm, hardfork: "bogota", postQuantum: { enablePqPrecompiles: true } });
try {
  // First read: rpc returns a promise and fetches upstream through `fetch`.
  const pending = forked.rpc(request("eth_getBalance", [FUNDED, "latest"]));
  assert.ok(pending instanceof Promise);
  assert.equal(JSON.parse(await pending).result, "0xde0b6b3a7640000");
  assert.ok(fetches > 0);
  assert.deepEqual([...blockTags], ["0x64"]);

  // Cached: the same read is synchronous and fetches nothing.
  const before = fetches;
  const cached = forked.rpc(request("eth_getBalance", [FUNDED, "latest"]));
  assert.equal(typeof cached, "string");
  assert.equal(JSON.parse(cached).result, "0xde0b6b3a7640000");
  assert.equal(fetches, before);

  assert.equal(await rpc(forked, "eth_getStorageAt", [CONTRACT, "0x0", "latest"]), SLOT0);
  assert.equal(await rpc(forked, "eth_getCode", [CONTRACT, "latest"]), CODE);
  assert.equal(await rpc(forked, "eth_call", [{ to: CONTRACT }, "latest"]), SLOT0);
  const afterCall = served.length;
  assert.equal(JSON.parse(forked.rpc(request("eth_call", [{ to: CONTRACT }, "latest"]))).result, SLOT0);
  assert.equal(served.length, afterCall);

  // Requests run in call order; later calls wait behind a fetching one.
  const fresh = "0x00000000000000000000000000000000000000dd";
  const ordered = [];
  const slow = Promise.resolve(forked.rpc(request("eth_getBalance", [fresh, "latest"]))).then(() => ordered.push("first"));
  const queued = forked.rpc(request("eth_chainId"));
  assert.ok(queued instanceof Promise);
  await Promise.all([slow, Promise.resolve(queued).then(() => ordered.push("second"))]);
  assert.deepEqual(ordered, ["first", "second"]);

  // A state write on forked state, then a transaction to the forked contract.
  const [dev] = await rpc(forked, "eth_accounts");
  assert.equal(await rpc(forked, "anvil_setBalance", [dev, "0xffffffffffffffffffff"]), true);
  assert.match(await rpc(forked, "eth_sendTransaction", [{ from: dev, to: CONTRACT, value: "0x5" }]), /^0x[0-9a-f]{64}$/);
  assert.equal(await rpc(forked, "eth_blockNumber"), "0x65");
  assert.equal(await rpc(forked, "eth_getBalance", [CONTRACT, "latest"]), "0x5");

  // anvil_reset enables forking on a local node.
  assert.equal(await rpc(plain, "eth_getCode", [CONTRACT, "latest"]), "0x");
  await rpc(plain, "anvil_reset", [{ forking: { jsonRpcUrl: url, blockNumber: FORK_BLOCK } }]);
  assert.equal(await rpc(plain, "eth_getCode", [CONTRACT, "latest"]), CODE);

  // Fresh unpinned browser fork hydrates upstream height before non-probed RPCs run once.
  const unpinned = await createWasmBackend({ wasm, fork: { url }, fetch: countingFetch });
  try {
    assert.equal(await rpc(unpinned, "eth_newBlockFilter"), "0x1");
    assert.equal(await rpc(unpinned, "eth_blockNumber"), "0x64");
  } finally {
    unpinned.close();
  }

  // Upstream failures surface as JSON-RPC errors, not hangs.
  const offline = await createWasmBackend({
    wasm,
    fork: { url, blockNumber: FORK_BLOCK },
    fetch: async () => { throw new TypeError("offline"); },
  });
  try {
    const failed = JSON.parse(await offline.rpc(request("eth_getBalance", [FUNDED, "latest"])));
    assert.ok(failed.error, "an unreachable upstream must produce a JSON-RPC error");
  } finally {
    offline.close();
  }

  // Hash-only startup must carry the same object through every paused
  // proof, code and scalar fallback request. No number-only retry.
  const blockHash = MOCK_BLOCK_100.hash;
  const strict = await createWasmBackend({ wasm, fork: { url, blockHash, cacheDir: "ignored" }, fetch: countingFetch });
  try {
    const start = requests.length;
    assert.equal(await rpc(strict, "eth_blockNumber"), "0x64");
    assert.equal(await rpc(strict, "eth_getBalance", [FUNDED, "latest"]), "0xde0b6b3a7640000");
    assert.equal(await rpc(strict, "eth_call", [{ to: CONTRACT }, "latest"]), SLOT0);
    const [header, ...reads] = requests.slice(start);
    assert.deepEqual(header, { method: "eth_getBlockByHash", params: [blockHash, false] });
    for (const method of ["eth_getProof", "eth_getCode", "eth_getStorageAt", "eth_getBalance", "eth_getTransactionCount"]) {
      assert.ok(reads.some((read) => read.method === method), method);
    }
    for (const read of reads) {
      assert.deepEqual(read.params.at(-1), { blockHash, requireCanonical: false }, read.method);
    }
    assert.equal((await rpc(strict, "zevm_nodeInfo")).fork.blockHash, blockHash);
    await rpc(strict, "anvil_reset", [{ forking: { jsonRpcUrl: url, blockHash: ZERO32, blockNumber: FORK_BLOCK } }]);
    const missing = JSON.parse(await strict.rpc(request("eth_getBalance", [FUNDED, "latest"])));
    assert.equal(missing.error?.code, -32016);
    assert.equal(missing.error?.message, "ForkBlockUnavailable");
  } finally {
    strict.close();
  }

  // hardfork and postQuantum reach the reactor.
  const info = await rpc(quantum, "zevm_nodeInfo");
  assert.equal(info.hardFork, "amsterdam");
  assert.deepEqual(info.postQuantum, { enableEip8141: true, enablePqPrecompiles: true });
  const ntt = await rpc(quantum, "eth_call", [{ to: "0x0000000000000000000000000000000000000203", data: "0x0000" + "00".repeat(1024) }, "latest"]);
  assert.equal(ntt, "0x" + "00".repeat(1024));
  await assert.rejects(createWasmBackend({ wasm, hardfork: "atlantis" }), /initialization failed/);
  await assert.rejects(createWasmBackend({ wasm, fork: { url: "ftp://example.com" } }), /HTTP\(S\)/);
  await assert.rejects(createWasmBackend({ wasm, postQuantum: { enableEip8141: "yes" } }), /boolean/);

  forked.close();
  assert.throws(() => forked.rpc(request("eth_chainId")), /closed/);
  console.log(`browser fork smoke ok: ${served.length} upstream reads over ${fetches} fetches`);
} finally {
  forked.close();
  plain.close();
  quantum.close();
  server.close();
}
