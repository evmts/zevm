export const DEFAULT_CHAIN_ID = 31337;

// Maps camelCase node options to the `zevm_node_create` config JSON.
// Snake_case keys pass through unchanged; the native side rejects unknown keys.
// `chainId` and `chain_id` name the same option; both set to different values throws.
export function nodeConfigJson(options = {}) {
  if (options === null || typeof options !== "object") throw new TypeError("node options must be an object");
  const {
    chainId,
    hardfork,
    postQuantum,
    fork,
    datadir,
    storageEngine,
    cacheMb,
    historyRetention,
    era1Dir,
    genesisAllocPath,
    allowEngineMethods,
    fetch: _fetch,
    wasm: _wasm,
    ...rest
  } = options;
  const config = { ...rest };
  if (chainId !== undefined && rest.chain_id !== undefined && chainId !== rest.chain_id) {
    throw new RangeError("chainId and chain_id disagree");
  }
  const resolvedChainId = chainId ?? rest.chain_id ?? DEFAULT_CHAIN_ID;
  if (!Number.isSafeInteger(resolvedChainId) || resolvedChainId < 1) {
    throw new RangeError("chainId must be a positive safe integer");
  }
  config.chain_id = resolvedChainId;
  if (hardfork !== undefined) {
    if (typeof hardfork !== "string" || hardfork.length === 0) throw new TypeError("hardfork must be a fork name");
    config.hardfork = hardfork;
  }
  if (postQuantum !== undefined) {
    if (postQuantum === null || typeof postQuantum !== "object") throw new TypeError("postQuantum must be an object");
    for (const [key, field] of [["enableEip8141", "enable_eip8141"], ["enablePqPrecompiles", "enable_pq_precompiles"]]) {
      const value = postQuantum[key];
      if (value === undefined) continue;
      if (typeof value !== "boolean") throw new TypeError(`postQuantum.${key} must be a boolean`);
      config[field] = value;
    }
  }
  if (fork !== undefined) {
    if (fork === null || typeof fork !== "object") throw new TypeError("fork must be an object");
    const url = new URL(fork.url);
    if (!["http:", "https:"].includes(url.protocol)) throw new TypeError("fork.url must be an HTTP(S) URL");
    config.fork_url = url.href;
    if (fork.blockNumber !== undefined) config.fork_block_number = blockNumber(fork.blockNumber);
  }
  if (datadir !== undefined) {
    if (typeof datadir !== "string" || datadir.length === 0) throw new TypeError("datadir must be a non-empty path");
    config.datadir = datadir;
  }
  if (storageEngine !== undefined) {
    if (storageEngine !== "flat_lsm" && storageEngine !== "legacy_disk") {
      throw new TypeError("storageEngine must be 'flat_lsm' or 'legacy_disk'");
    }
    config.storage_engine = storageEngine;
  }
  if (cacheMb !== undefined) {
    if (!Number.isSafeInteger(cacheMb) || cacheMb < 16) throw new RangeError("cacheMb must be an integer >= 16");
    config.cache_mb = cacheMb;
  }
  if (historyRetention !== undefined) {
    const ret = typeof historyRetention === "bigint" ? Number(historyRetention) : historyRetention;
    if (!Number.isSafeInteger(ret) || ret < 0) throw new RangeError("historyRetention must be a non-negative integer");
    config.history_retention = ret;
  }
  if (era1Dir !== undefined) {
    if (typeof era1Dir !== "string" || era1Dir.length === 0) throw new TypeError("era1Dir must be a non-empty path");
    config.era1_dir = era1Dir;
  }
  if (genesisAllocPath !== undefined) {
    if (typeof genesisAllocPath !== "string" || genesisAllocPath.length === 0) {
      throw new TypeError("genesisAllocPath must be a non-empty path");
    }
    config.genesis_alloc_path = genesisAllocPath;
  }
  if (allowEngineMethods !== undefined) {
    if (typeof allowEngineMethods !== "boolean") throw new TypeError("allowEngineMethods must be a boolean");
    config.allow_engine_methods = allowEngineMethods;
  }
  return JSON.stringify(config);
}

function blockNumber(value) {
  const number = typeof value === "bigint" ? Number(value) : value;
  if (!Number.isSafeInteger(number) || number < 0 || (typeof value === "bigint" && BigInt(number) !== value)) {
    throw new RangeError("fork.blockNumber must be a non-negative safe integer");
  }
  return number;
}
