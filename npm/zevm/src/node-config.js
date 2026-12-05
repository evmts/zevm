export const DEFAULT_CHAIN_ID = 31337;

// Maps camelCase node options to the `zevm_node_create` config JSON.
// Snake_case keys pass through unchanged; the native side rejects unknown keys.
// `chainId` and `chain_id` name the same option; both set to different values throws.
export function nodeConfigJson(options = {}) {
  if (options === null || typeof options !== "object") throw new TypeError("node options must be an object");
  const { chainId, hardfork, postQuantum, fork, fetch: _fetch, wasm: _wasm, ...rest } = options;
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
  return JSON.stringify(config);
}

function blockNumber(value) {
  const number = typeof value === "bigint" ? Number(value) : value;
  if (!Number.isSafeInteger(number) || number < 0 || (typeof value === "bigint" && BigInt(number) !== value)) {
    throw new RangeError("fork.blockNumber must be a non-negative safe integer");
  }
  return number;
}
