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
    const { blockHash, cacheDir } = fork;
    if (blockHash !== undefined) config.fork_block_hash = blockHash;
    if (cacheDir !== undefined) config.fork_cache_dir = cacheDir;
  }
  if (config.fork_block_hash !== undefined) {
    const hash = config.fork_block_hash;
    if (typeof hash !== "string" || !/^0x[0-9a-fA-F]{64}$/.test(hash)) {
      throw new TypeError("fork.blockHash must be a 32-byte 0x-prefixed hex string");
    }
    if (!config.fork_url) throw new TypeError("fork.blockHash requires an upstream URL");
  }
  if (config.fork_cache_dir !== undefined) {
    const dir = config.fork_cache_dir;
    if (typeof dir !== "string" || !dir.length || dir.includes("\0")) {
      throw new TypeError("fork.cacheDir must be a non-empty path without NUL");
    }
  }
  const height = numericOption(fork?.blockNumber, rest.fork_block_number);
  if (height !== undefined) config.fork_block_number = nonNegativeInteger(height, "fork.blockNumber");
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
  const cache = numericOption(cacheMb, rest.cache_mb);
  if (cache !== undefined) {
    if (!Number.isSafeInteger(cache) || cache < 16 || cache > 0xffffffff) {
      throw new RangeError("cacheMb must be an integer between 16 and 4294967295");
    }
    config.cache_mb = cache;
  }
  const retention = numericOption(historyRetention, rest.history_retention);
  if (retention !== undefined) config.history_retention = nonNegativeInteger(retention, "historyRetention");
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

// JSON turns non-finite numbers into null, which Zig interprets as an omitted option.
// Leave explicit native nulls in the config, but validate whichever number wins.
function numericOption(value, native) {
  return value === undefined ? native ?? undefined : value;
}

function nonNegativeInteger(value, name) {
  const number = typeof value === "bigint" ? Number(value) : value;
  if (!Number.isSafeInteger(number) || number < 0) {
    throw new RangeError(`${name} must be a non-negative safe integer`);
  }
  return number;
}
