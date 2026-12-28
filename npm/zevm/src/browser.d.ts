export type WasmSource = BufferSource | WebAssembly.Module;

/** Fork names accepted by `zevm_node_create`, case-insensitive. */
export type WasmHardfork =
  | "frontier" | "homestead" | "dao" | "tangerineWhistle" | "spuriousDragon" | "byzantium"
  | "constantinople" | "petersburg" | "istanbul" | "muirGlacier" | "berlin" | "london"
  | "arrowGlacier" | "grayGlacier" | "merge" | "paris" | "shanghai" | "cancun" | "prague"
  | "osaka" | "amsterdam" | "glamsterdam" | "bogota" | "hegota";

export interface WasmPostQuantumOptions {
  /**
   * The node's EIP-8141 capability flag, reported as
   * `postQuantum.enableEip8141` by `zevm_nodeInfo`. It does not enable frame
   * transactions yet: ZEVM rejects frame transactions with every
   * setting. Defaults to on for `bogota` / `hegota`.
   */
  enableEip8141?: boolean;
  /** Opt-in post-quantum precompiles `0x0203` (NTT) and `0x0204` (LeanSphincs). Defaults to off. */
  enablePqPrecompiles?: boolean;
}

export interface WasmForkOptions {
  /** Upstream HTTP(S) JSON-RPC URL. Requests go through `fetch`. */
  url: string;
  /** Expected height. Defaults to latest when no hash is supplied. */
  blockNumber?: number | bigint;
  /** Strict historical replay. Requires eth_getBlockByHash and EIP-1898 state reads. */
  blockHash?: string;
}

export interface WasmBackendOptions {
  chainId?: number;
  /** Activates every fork through this one at genesis. Defaults to Cancun. */
  hardfork?: WasmHardfork;
  postQuantum?: WasmPostQuantumOptions;
  /** Fork upstream state lazily over `fetch`. `anvil_reset` can also enable forking later. */
  fork?: WasmForkOptions;
  /** Used for the wasm asset and upstream fork reads. Defaults to `globalThis.fetch`. */
  fetch?: typeof globalThis.fetch;
  wasm?: WasmSource;
}

export interface WasmBackend {
  /**
   * Runs one JSON-RPC request or batch. Returns synchronously unless the
   * request needs uncached upstream fork data or an earlier request is still
   * fetching; then it returns a promise. Requests run in call order.
   */
  rpc(json: string): string | null | Promise<string | null>;
  close(): void;
}

export function createWasmBackend(options?: WasmBackendOptions): Promise<WasmBackend>;

export type LightNetwork = "mainnet" | "sepolia" | "holesky" | "hoodi";

export interface WasmLightClientOptions {
  network?: LightNetwork;
  /** A URL, a comma-separated list, or an ordered array of up to eight endpoints. */
  consensusRpcUrl: string | readonly string[];
  /** A URL, a comma-separated list, or an ordered array of up to eight endpoints. */
  executionRpcUrl: string | readonly string[];
  checkpoint?: `0x${string}`;
  fetch?: typeof globalThis.fetch;
  /** Defaults to `zevm-light.wasm` next to this module; `zevm.wasm` also works. */
  wasm?: WasmSource;
}

export interface WasmLightStatus {
  status: "syncing" | "synced" | "error";
  ready: boolean;
  network: LightNetwork;
  checkpointSource: "explicit" | "persisted" | "default";
  lastCheckpoint: `0x${string}`;
  optimisticSlot: `0x${string}`;
  safeSlot: `0x${string}`;
  finalizedSlot: `0x${string}`;
}

export interface WasmLightClient {
  sync(): Promise<WasmLightStatus>;
  status(): WasmLightStatus;
  rpc(json: string): Promise<string | null>;
  close(): void;
}

export function createWasmLightClient(options: WasmLightClientOptions): Promise<WasmLightClient>;
