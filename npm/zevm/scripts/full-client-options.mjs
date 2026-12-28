// cdeadd13: the validated option and the option sent to nodeCreate must
// come from the same read, regardless of the descriptor's location.
import assert from "node:assert/strict";

export function checkFullClientOptions(createFullClient, configs) {
  const common = { datadir: "/tmp/zevm options", hardfork: "cancun" };
  const native = {
    ...common, chain_id: 42, storage_engine: "legacy_disk", allow_engine_methods: false,
    cache_mb: 16, history_retention: 0, era1_dir: "/tmp/era", genesis_alloc_path: "/tmp/genesis",
    fork_url: "https://rpc.example/", fork_block_number: 0,
    enable_eip8141: false, enable_pq_precompiles: true,
  };
  const camel = {
    ...common, chainId: 42, storageEngine: "legacy_disk", allowEngineMethods: false,
    cacheMb: 16, historyRetention: 0, era1Dir: "/tmp/era", genesisAllocPath: "/tmp/genesis",
    fork: { url: "https://rpc.example/", blockNumber: 0 },
    postQuantum: { enableEip8141: false, enablePqPrecompiles: true },
  };
  let seed = 0xcdeadd13;
  for (const values of [native, camel]) {
    for (let trial = 0; trial < 128; trial++) {
      const proto = Object.create(null);
      const options = Object.create(proto);
      const reads = new Map();
      for (const [name, value] of Object.entries(values)) {
        seed = (Math.imul(seed, 1664525) + 1013904223) >>> 0;
        // Cover every placement for each key, then mix placements per option.
        const placement = trial < 4 ? trial : seed >>> 30;
        const owner = placement < 2 ? options : proto;
        Object.defineProperty(owner, name, {
          enumerable: Boolean(placement & 1),
          get() {
            assert.ok(!reads.has(name), name + " was read twice in trial " + trial);
            reads.set(name, value);
            return value;
          },
        });
      }
      Object.defineProperty(proto, "unrelated", {
        enumerable: true,
        get() { throw new Error("unexpected enumeration of inherited settings"); },
      });
      createFullClient(Object.freeze(options)).close();
      assert.equal(reads.size, Object.keys(values).length);
      assert.deepEqual(configs.pop(), native, "trial " + trial);
      assert.equal(configs.length, 0);
    }
  }

  // A bad inherited option must fail before the native stub is reached.
  for (const [key, value, expected] of [
    ["cacheMb", 15, /cacheMb/],
    ["history_retention", -1, /historyRetention/],
    ["chain_id", 0, /chainId/],
    ["fork_block_number", 1.5, /fork.blockNumber/],
  ]) {
    const options = Object.create({ [key]: value });
    options.datadir = common.datadir;
    assert.throws(() => createFullClient(options), expected);
    assert.equal(configs.length, 0);
  }
}
