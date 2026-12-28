// End-to-end crash recovery for the shipped CLI: a real `zevm --datadir`
// process, driven over HTTP JSON-RPC, killed and restarted on the same files.
//
//   zig build && node --test tools/cli_datadir_recovery.test.mjs
//
// ZEVM_BIN selects another binary. Without it the test skips when zig-out/ has
// no build, because `node --test` cannot produce one.
import assert from "node:assert/strict";
import { spawn } from "node:child_process";
import { existsSync } from "node:fs";
import { mkdir, mkdtemp, rm } from "node:fs/promises";
import { createServer } from "node:net";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";
import { test } from "node:test";
import { fileURLToPath } from "node:url";

const root = dirname(dirname(fileURLToPath(import.meta.url)));
const binary = process.env.ZEVM_BIN ?? join(root, "zig-out/bin/zevm");
const skip = !process.env.ZEVM_BIN && !existsSync(binary) ? `no binary at ${binary}; run \`zig build\`` : false;

const CHAIN_ID = 31337;
const STEP_TIMEOUT_MS = 30_000;
const SENDER = "0xf39fd6e51aad88f6f4ce6ab8827279cfffb92266";
const RECIPIENT = "0x00000000000000000000000000000000000000b0";
// Constructor: SSTORE(0, 42), LOG0, return runtime `SSTORE(1, 7); LOG0; STOP`.
const INIT_CODE = "0x602a60005560006000a06a600760015560006000a000600052600b6015f3";
const RUNTIME_CODE = "0x600760015560006000a000";
// CREATE address of SENDER at nonce 0.
const CONTRACT = "0x5fbdb2315678afecb367f032d93f642f64180aa3";

async function freePort() {
  const server = createServer();
  await new Promise((resolve, reject) => server.once("error", reject).listen(0, "127.0.0.1", resolve));
  const { port } = server.address();
  await new Promise((resolve) => server.close(resolve));
  return port;
}

function launch(sandbox, port, chainId) {
  const args = ["--host", "127.0.0.1", "--port", String(port), "--chain-id", String(chainId), "--datadir", sandbox.datadir, "--storage-engine", sandbox.engine];
  // A private HOME and cwd keep default datadirs and secrets out of the developer's files.
  const env = { PATH: process.env.PATH, HOME: sandbox.home };
  const child = spawn(binary, args, { cwd: sandbox.home, env, stdio: ["ignore", "ignore", "pipe"] });
  const node = { child, url: `http://127.0.0.1:${port}`, stderr: "" };
  child.stderr.setEncoding("utf8").on("data", (chunk) => (node.stderr = (node.stderr + chunk).slice(-16_384)));
  node.exited = new Promise((resolve, reject) => {
    child.once("error", reject);
    child.once("close", (code, signal) => resolve({ code, signal }));
  });
  node.exited.catch(() => {});
  sandbox.children.push(child);
  return node;
}

async function exitOf(node) {
  let timer;
  const late = new Promise((_, reject) => {
    timer = setTimeout(() => reject(new Error(`zevm still running\n${node.stderr}`)), STEP_TIMEOUT_MS);
  });
  try {
    return await Promise.race([node.exited, late]);
  } finally {
    clearTimeout(timer);
  }
}

async function stop(node, signal) {
  node.child.kill(signal);
  return exitOf(node);
}

async function rpc(node, method, ...params) {
  const response = await fetch(node.url, {
    method: "POST",
    headers: { "content-type": "application/json" },
    body: JSON.stringify({ jsonrpc: "2.0", id: 1, method, params }),
    signal: AbortSignal.timeout(STEP_TIMEOUT_MS),
  });
  const body = await response.json();
  assert.equal(body.error, undefined, `${method}: ${JSON.stringify(body.error)}`);
  return body.result;
}

async function start(sandbox) {
  const node = launch(sandbox, await freePort(), CHAIN_ID);
  const deadline = Date.now() + STEP_TIMEOUT_MS;
  while (Date.now() < deadline) {
    if (node.child.exitCode !== null || node.child.signalCode !== null) break;
    try {
      assert.equal(Number(await rpc(node, "eth_chainId")), CHAIN_ID);
      return node;
    } catch (error) {
      if (!(error instanceof TypeError)) throw error; // fetch reports a closed port as TypeError
      await new Promise((resolve) => setTimeout(resolve, 50));
    }
  }
  throw new Error(`zevm did not serve ${node.url}\n${node.stderr}`);
}

/** Everything a client can read back about the chain, as raw JSON-RPC results. */
async function observe(node, hashes) {
  const head = await rpc(node, "eth_blockNumber");
  const blocks = [];
  for (let n = 0; n <= Number(head); n++) {
    blocks.push(await rpc(node, "eth_getBlockByNumber", `0x${n.toString(16)}`, true));
  }
  const receipts = [];
  for (const hash of hashes) receipts.push(await rpc(node, "eth_getTransactionReceipt", hash));
  return {
    head,
    blocks,
    receipts,
    logs: await rpc(node, "eth_getLogs", { fromBlock: "0x0", toBlock: "latest" }),
    code: await rpc(node, "eth_getCode", CONTRACT, "latest"),
    slots: [
      await rpc(node, "eth_getStorageAt", CONTRACT, "0x0", "latest"),
      await rpc(node, "eth_getStorageAt", CONTRACT, "0x1", "latest"),
    ],
    proof: await rpc(node, "eth_getProof", CONTRACT, ["0x0", "0x1"], "latest"),
    recipient: await rpc(node, "eth_getBalance", RECIPIENT, "latest"),
    sender: await rpc(node, "eth_getBalance", SENDER, "latest"),
    nonce: await rpc(node, "eth_getTransactionCount", SENDER, "latest"),
  };
}

const send = (node, tx) => rpc(node, "eth_sendTransaction", { from: SENDER, gas: "0x30000", ...tx });

for (const engine of ["legacy_disk", "flat_lsm"]) test(`zevm --storage-engine ${engine} keeps acknowledged blocks across crashes and a refused start`, { skip }, async (t) => {
  const base = await mkdtemp(join(tmpdir(), "zevm-cli-recovery-"));
  const sandbox = { home: join(base, "home"), datadir: join(base, "data"), engine, children: [] };
  t.after(async () => {
    for (const child of sandbox.children) child.kill("SIGKILL");
    await rm(base, { recursive: true, force: true, maxRetries: 5 });
  });
  await mkdir(sandbox.home);

  // Build three automined blocks: deploy, contract call, value transfer.
  let node = await start(sandbox);
  const hashes = [
    await send(node, { data: INIT_CODE }),
    await send(node, { to: CONTRACT }),
    await send(node, { to: RECIPIENT, value: "0x1234" }),
  ];
  const committed = await observe(node, hashes);
  assert.equal(committed.head, "0x3");
  assert.deepEqual(committed.receipts.map((r) => r.status), ["0x1", "0x1", "0x1"]);
  assert.equal(committed.logs.length, 2);
  assert.equal(committed.code, RUNTIME_CODE);
  assert.deepEqual(committed.slots.map(Number), [42, 7]);
  assert.equal(committed.recipient, "0x1234");
  assert.equal(committed.nonce, "0x3");

  // Crash: no shutdown handler runs, so only committed batches survive.
  assert.deepEqual(await stop(node, "SIGKILL"), { code: null, signal: "SIGKILL" });
  node = await start(sandbox);
  assert.deepEqual(await observe(node, hashes), committed, "state after SIGKILL");
  assert.deepEqual(await stop(node, "SIGKILL"), { code: null, signal: "SIGKILL" });

  // Operator error: another chain id must fail startup and leave the datadir usable.
  const refused = launch(sandbox, await freePort(), CHAIN_ID + 1);
  assert.deepEqual(await exitOf(refused), { code: 1, signal: null }, refused.stderr);
  assert.match(refused.stderr, /ChainIdMismatch/);
  node = await start(sandbox);
  assert.deepEqual(await observe(node, hashes), committed, "state after a refused start");

  // Durability boundary: crash as soon as the node acknowledges a transaction.
  hashes.push(await send(node, { to: RECIPIENT, value: "0x1" }));
  assert.deepEqual(await stop(node, "SIGKILL"), { code: null, signal: "SIGKILL" });
  node = await start(sandbox);
  const extended = await observe(node, hashes);
  assert.equal(extended.head, "0x4");
  assert.deepEqual(extended.blocks.slice(0, 4), committed.blocks);
  assert.equal(extended.blocks[4].parentHash, committed.blocks[3].hash);
  assert.equal(extended.receipts[3].status, "0x1");
  assert.equal(extended.recipient, "0x1235");
  assert.equal(extended.nonce, "0x4");

  // A clean shutdown exits 0 and preserves the same view.
  assert.deepEqual(await stop(node, "SIGTERM"), { code: 0, signal: null }, node.stderr);
  node = await start(sandbox);
  assert.deepEqual(await observe(node, hashes), extended, "state after SIGTERM");
});
