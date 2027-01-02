// Checks the Node entry point against a recording stub, so no native build is needed.
import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { mkdtemp, readFile, rm, writeFile } from "node:fs/promises";
import { createRequire } from "node:module";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { fileURLToPath } from "node:url";
import { runInNewContext } from "node:vm";
import { checkFullClientOptions } from "./full-client-options.mjs";

// Isolate process.platform, arch, report and the native module cache.
const selection = fileURLToPath(new URL("./platform-selection.mjs", import.meta.url));
execFileSync(
  process.execPath,
  ["--no-addons", "--no-global-search-paths", selection, ...(process.argv.includes("--prove") ? ["--prove"] : [])],
  { stdio: "inherit" },
);

const dir = await mkdtemp(join(tmpdir(), "zevm-index-smoke-"));
try {
  const stub = join(dir, "zevm.cjs");
  await writeFile(stub, `
exports.configs = [];
exports.lightInitEx = (_network, _beacon, _execution, checkpoint) => ({ checkpoint });
exports.lightGetCheckpoint = handle => handle.checkpoint;
exports.lightShutdown = () => {};
exports.nodeCreate = (json) => { exports.configs.push(JSON.parse(json)); return {}; };
exports.nodeRpc = () => null;
exports.nodeRpcAsync = (handle, request) => {
  if (handle.pending) throw Object.assign(new Error("busy"), { code: "ZEVM_BUSY" });
  handle.pending = true;
  return Promise.resolve(request).finally(() => { handle.pending = false; });
};
exports.nodeDestroy = () => {};
`);
  process.env.ZEVM_NATIVE_PATH = stub;
  const { configs } = createRequire(import.meta.url)(stub);
  const sdk = await import("../src/index.js");

  // A valid checkpoint can originate in a different Node VM context. Preserve
  // the view's offset and length, without treating every typed array as bytes.
  const light = checkpoint => new sdk.LightClient(sdk.ZEVM_NETWORK_MAINNET,
    "https://beacon.invalid", "https://rpc.invalid", { checkpoint });
  const bytes = runInNewContext("Uint8Array.from({ length: 34 }, (_, i) => i).subarray(1, 33)");
  assert.equal(bytes instanceof Uint8Array, false);
  const expectedRoot = "0x0102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f20";
  for (const checkpoint of [bytes, Uint8Array.from(bytes), Buffer.from(bytes), expectedRoot]) {
    const client = light(checkpoint);
    assert.equal(client.getCheckpoint(), expectedRoot);
    client.close();
  }
  assert.throws(() => light(bytes.subarray(1)), /must be 32 bytes/);
  assert.throws(() => light(bytes.fill(0)), /must not be all zeros/);
  assert.throws(() => light(new Uint16Array(32)), /hex string or Uint8Array/);
  assert.throws(() => light(new Uint8ClampedArray(32)), /hex string or Uint8Array/);

  const url = "https://rpc.example/";
  const blockHash = "0x" + "ab".repeat(32);
  new sdk.NativeNode({ fork: { url, blockHash, blockNumber: 42n, cacheDir: "cache" } }).close();
  assert.deepEqual(configs.pop(), {
    chain_id: 31337, fork_url: url, fork_block_hash: blockHash, fork_block_number: 42, fork_cache_dir: "cache",
  });
  for (const bad of [null, 42, "", "0X" + "12".repeat(32), blockHash.slice(0, -1), blockHash + "0"]) {
    assert.throws(() => new sdk.NativeNode({ fork: { url, blockHash: bad } }), /fork.blockHash/);
  }
  assert.throws(() => new sdk.NativeNode({ fork: { url, cacheDir: "bad\0path" } }), /fork.cacheDir/);

  let hashReads = 0;
  let dirReads = 0;
  new sdk.NativeNode({ fork: {
    url,
    get blockHash() { return ++hashReads === 1 ? blockHash : undefined; },
    get cacheDir() { return ++dirReads === 1 ? "cache" : undefined; },
  } }).close();
  assert.deepEqual(configs.pop(), {
    chain_id: 31337, fork_url: url, fork_block_hash: blockHash, fork_cache_dir: "cache",
  });
  assert.equal(hashReads, 1);
  assert.equal(dirReads, 1);

  const defaults = { storage_engine: "flat_lsm", allow_engine_methods: true };
  const overrides = { storage_engine: "legacy_disk", allow_engine_methods: false };
  for (const [name, options, expected] of [
    ["no overrides", {}, defaults],
    ["camelCase overrides", { storageEngine: "legacy_disk", allowEngineMethods: false }, overrides],
    ["snake_case overrides", overrides, overrides],
    ["mixed keys", { ...overrides, storageEngine: undefined }, overrides],
    ["camelCase precedence", { ...overrides, allowEngineMethods: true }, { ...overrides, allow_engine_methods: true }],
    ["explicit false with undefined snake key",
      { storage_engine: "legacy_disk", allow_engine_methods: undefined, allowEngineMethods: false }, overrides],
    ["opposing native overrides",
      { ...defaults, storageEngine: "legacy_disk", allowEngineMethods: false }, overrides],
    ["engine only", { allow_engine_methods: false }, { ...defaults, allow_engine_methods: false }],
    ["storage only", { storage_engine: "legacy_disk" }, { ...defaults, storage_engine: "legacy_disk" }],
    ["undefined camelCase", { storageEngine: undefined, allowEngineMethods: undefined }, defaults],
    ["undefined snake_case", { storage_engine: undefined, allow_engine_methods: undefined }, defaults],
  ]) {
    sdk.createFullClient({ datadir: "/tmp/zevm", ...options }).close();
    assert.deepEqual(configs.pop(), { chain_id: 31337, datadir: "/tmp/zevm", ...expected }, name);
  }

  checkFullClientOptions(sdk.createFullClient, configs);

  // Class accessors and non-enumerable settings are valid FullClientOptions.
  // The path that passes validation must be the path the addon actually sees.
  class Settings {
    get datadir() { return "/tmp/class"; }
    get chainId() { return 42; }
    get storageEngine() { return "legacy_disk"; }
    get allowEngineMethods() { return false; }
    get unrelated() { throw new Error("not a node option"); }
  }
  sdk.createFullClient(Object.freeze(new Settings())).close();
  assert.deepEqual(configs.pop(), { chain_id: 42, datadir: "/tmp/class", ...overrides });
  const settings = Object.create({ chain_id: 7, ...overrides });
  let reads = 0;
  Object.defineProperty(settings, "datadir", { get: () => ++reads === 1 ? "/tmp/hidden" : undefined });
  sdk.createFullClient(settings).close();
  assert.equal(reads, 1);
  assert.deepEqual(configs.pop(), { chain_id: 7, datadir: "/tmp/hidden", ...overrides });
  for (const invalid of [null, undefined, {}, { datadir: "" }, { datadir: 3 }]) {
    assert.throws(() => sdk.createFullClient(invalid), /non-empty datadir/);
  }
  assert.equal(configs.length, 0);

  const node = new sdk.NativeNode();
  const request = '{"jsonrpc":"2.0","id":2,"method":"eth_blockNumber"}';
  const first = node.rpcAsync(request);
  const second = node.rpcAsync(request);
  node.close();
  await assert.rejects(second, { code: "ZEVM_BUSY" });
  assert.equal(await first, request);
  await assert.rejects(node.rpcAsync(request), /closed/);

  // Published declarations must resolve from the root export and name every runtime export.
  const root = new URL("../", import.meta.url);
  const pkg = JSON.parse(await readFile(new URL("package.json", root), "utf8"));
  const entry = pkg.exports["."];
  assert.equal(entry.types, "./src/index.d.ts");
  assert.ok(Object.keys(entry).indexOf("types") < Object.keys(entry).indexOf("default"), "types must precede default");
  assert.ok(pkg.files.includes("src/index.d.ts"), "index.d.ts must be published");
  const declarations = await readFile(new URL("src/index.d.ts", root), "utf8");
  const declared = [...declarations.matchAll(/^export (?:class|const|function) (\w+)/gm)].map(([, name]) => name);
  assert.deepEqual(declared.sort(), Object.keys(sdk).sort());
  console.log("Node entry point smoke passed");
} finally {
  await rm(dir, { recursive: true, force: true });
}
