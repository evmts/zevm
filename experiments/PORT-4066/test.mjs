// ZEVM_PKG=<@evmts/zevm package dir> node --test test.mjs
import assert from "node:assert/strict";
import test from "node:test";
import { createSession } from "./engine.mjs";
import { bind, compare, extractRequests, policyFor } from "./snippets.mjs";
import { loadEngine, verifyClaim, verifyPage } from "./verify.mjs";

const engine = await loadEngine(process.env.ZEVM_PKG);
const A = "0xf39Fd6e51aad88F6F4ce6aB8827279cffFb92266";
const rpc = (method, params = [], id = 1) => JSON.stringify({ jsonrpc: "2.0", id, method, params });
const curl = (data, { url = "http://127.0.0.1:8545", verb = "-X POST", type = "application/json" } = {}) =>
  `curl -s ${verb} ${url} \\\n  -H 'content-type: ${type}' \\\n  --data ${data}`;
const pageOf = (request, response) => `## Example\n\n\`\`\`json\n${request}\n\`\`\`\n\n\`\`\`json\n${JSON.stringify(response)}\n\`\`\`\n`;

test("reads curl and JSON requests, including shell variables", () => {
  assert.equal(extractRequests(curl(`'${rpc("eth_chainId")}'`))[0].template, rpc("eth_chainId"));
  const [receipt] = extractRequests(`TX_HASH=0x... # from above\n\n${curl(`'{"jsonrpc":"2.0","id":5,"method":"eth_getTransactionReceipt","params":["'"$TX_HASH"'"]}'`)}`);
  assert.deepEqual(receipt.vars, ["TX_HASH"]);
  assert.deepEqual(bind(receipt, []), { missing: ["TX_HASH"] });
  assert.equal(JSON.parse(bind(receipt, [{ method: "eth_sendTransaction", result: "0xab" }]).text).params[0], "0xab");
});

test("HTTP transport examples and remote endpoints are never offered as runnable", () => {
  const data = `'${rpc("eth_chainId")}'`;
  assert.equal(extractRequests(curl(data, { url: "http://127.0.0.1:8545/rpc" })).length, 0);
  assert.equal(extractRequests(curl(data, { url: "https://rpc.example" })).length, 0);
  assert.equal(extractRequests(curl(data, { type: "text/plain" })).length, 0);
  assert.equal(extractRequests(curl(data, { verb: "-X GET" })).length, 0);
  assert.equal(extractRequests('{"mode":{"trusted":{}}}').length, 0);
  assert.equal(extractRequests("null").length, 0);
});

test("light-mode and full-node examples are skipped rather than answered by a dev chain", () => {
  assert.ok(policyFor("quickstart/run-light-mode/", "", {}).skip);
  assert.ok(policyFor("quickstart/run-trusted-mode", "7. Use A Public Network Preset (Optional)", {}).skip);
  assert.equal(policyFor("quickstart/run-trusted-mode", "2. Verify Baseline RPC", {}).skip, undefined);
});

test("placeholders match shapes, not anything", () => {
  assert.equal(compare({ hash: "0x..." }, { hash: "0xabc", extra: 1 }).differs.length, 0);
  assert.deepEqual(compare({ hash: "0x..." }, { hash: "0xabc", extra: 1 }).undocumented, ["extra"]);
  assert.equal(compare({ hash: "0x..." }, { hash: null }).differs.length, 1);
  assert.equal(compare([1], [1, 2]).differs.length, 1);
  assert.equal(compare({ a: 1 }, {}).differs.length, 1);
  assert.equal(compare({ a: 1 }, null).differs.length, 1);
});

test("a correct example passes and a wrong documented answer is caught", async () => {
  const good = { jsonrpc: "2.0", id: 1, result: "0x7a69" };
  assert.equal((await verifyPage("p", pageOf(rpc("eth_chainId"), good), engine))[0].status, "match");
  for (const bad of [{ ...good, result: "0x1" }, { ...good, id: 2 }, { jsonrpc: "2.0", id: 1, error: { code: -32601, message: "..." } }]) {
    assert.equal((await verifyPage("p", pageOf(rpc("eth_chainId"), bad), engine))[0].status, "differs");
  }
});

test("a wrong engine is caught", async () => {
  const broken = { ...engine, createWasmBackend: async (options) => {
    const node = await engine.createWasmBackend(options);
    return { rpc: (text) => node.rpc(text).replace("0x7a69", "0x1"), close: () => node.close() };
  } };
  const page = pageOf(rpc("eth_chainId"), { jsonrpc: "2.0", id: 1, result: "0x7a69" });
  assert.equal((await verifyPage("p", page, broken))[0].status, "differs");
});

test("a claim goes stale when its sentence leaves the page", async () => {
  const claim = { page: "p", quote: "returns `0x7a69`", request: { method: "eth_chainId", params: [] }, expect: { result: "0x7a69" } };
  assert.equal((await verifyClaim(claim, "eth_chainId returns `0x7a69`.", engine)).status, "match");
  assert.equal((await verifyClaim(claim, "eth_chainId returns `0x1`.", engine)).status, "stale");
});

test("session state carries across requests, and moved-on state is not called a difference", async () => {
  const session = await createSession(engine.createWasmBackend, engine.wasm);
  const documented = { jsonrpc: "2.0", id: 1, result: "0x0" };
  assert.equal((await session.run(rpc("eth_blockNumber"), documented)).verdict.status, "match");
  const sent = await session.run(rpc("eth_sendTransaction", [{ from: A, to: "0x70997970C51812dc3A010C7d01b50e0d17dc79C8", value: "0x1" }]));
  const receipt = (await session.run(rpc("eth_getTransactionReceipt", [sent.response.result]))).response.result;
  assert.equal(receipt.status, "0x1");
  const later = await session.run(rpc("eth_blockNumber"), documented);
  assert.equal(later.response.result, "0x1");
  assert.equal(later.verdict.status, "match-other-state");
  session.close();
});

test("a recorded session replays identically, and a tampered one does not", async () => {
  const session = await createSession(engine.createWasmBackend, engine.wasm);
  await session.run(rpc("eth_sendTransaction", [{ from: A, to: "0x70997970C51812dc3A010C7d01b50e0d17dc79C8", value: "0x5" }]));
  const { response } = await session.run(rpc("eth_getBlockByNumber", ["latest", true]));
  assert.equal(response.result.transactions[0].value, "0x5"); // the transaction really was mined
  const requests = session.transcript(), expected = JSON.stringify(response);
  await new Promise((r) => setTimeout(r, 1100)); // block time must not come from the clock
  const other = await createSession(engine.createWasmBackend, engine.wasm);
  assert.equal((await other.replay(requests, expected)).identical, true);
  assert.equal((await other.replay([requests[0].replace('"0x5"', '"0x6"'), requests[1]], expected)).identical, false);
  session.close(); other.close();
});

test("no request leaves the machine, even when one asks to fork", async () => {
  const original = globalThis.fetch;
  let calls = 0;
  globalThis.fetch = async () => { calls += 1; throw new Error("network used"); };
  const session = await createSession(engine.createWasmBackend, engine.wasm);
  try {
    await session.run(rpc("anvil_reset", [{ forking: { jsonRpcUrl: "https://rpc.example" } }])).catch(() => {});
    await session.run(rpc("eth_getBalance", ["0x00000000000000000000000000000000000000aa", "latest"])).catch(() => {});
    assert.equal(calls, 0);
  } finally { globalThis.fetch = original; session.close(); }
});
