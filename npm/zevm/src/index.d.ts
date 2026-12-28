export const ZEVM_NETWORK_MAINNET: 0;
export const ZEVM_NETWORK_SEPOLIA: 1;
export const ZEVM_NETWORK_HOLESKY: 2;
export const ZEVM_NETWORK_HOODI: 3;
export const ZEVM_STATUS_NOT_SYNCED: 0;
export const ZEVM_STATUS_SYNCING: 1;
export const ZEVM_STATUS_SYNCED: 2;

export function abiVersion(): number;
export function version(): string;
export function errorMessage(code: number): string;
/** Returns null for an unknown network. */
export function networkName(network: number): string | null;

export interface LightClientOptions {
  /** Trusted 32-byte beacon block root. Defaults to the network's built-in checkpoint. */
  checkpoint?: string | Uint8Array | null;
  /** Fail the first `syncStep` when the checkpoint is too old. */
  strictCheckpointAge?: boolean;
}

export class LightClient {
  constructor(
    network: number,
    beaconRpcUrl: string,
    executionRpcUrl: string,
    options?: LightClientOptions | null,
  );
  /** Latest verified finalized checkpoint as a 0x-prefixed hex string. */
  getCheckpoint(): string;
  syncStep(): number;
  status(): number;
  lastError(): string;
  getBalance(address: string, blockNumber?: number | bigint): string;
  getTransactionCount(address: string, blockNumber?: number | bigint): bigint;
  getCode(address: string, blockNumber?: number | bigint): Uint8Array;
  getStorage(address: string, slot: string, blockNumber?: number | bigint): string;
  close(): void;
}

/** Fork names are case-insensitive; unknown names fail node creation. */
export type Hardfork =
  | "frontier" | "homestead" | "dao" | "tangerineWhistle" | "spuriousDragon" | "byzantium"
  | "constantinople" | "petersburg" | "istanbul" | "muirGlacier" | "berlin" | "london"
  | "arrowGlacier" | "grayGlacier" | "merge" | "paris" | "shanghai" | "cancun" | "prague"
  | "osaka" | "amsterdam" | "glamsterdam" | "bogota" | "hegota"
  | (string & {});

export interface NativeNodeOptions {
  /** Defaults to 31337. */
  chainId?: number;
  /** Activates every fork through this one at genesis. Defaults to Cancun. */
  hardfork?: Hardfork;
  postQuantum?: { enableEip8141?: boolean; enablePqPrecompiles?: boolean };
  /** Forks upstream state lazily. Defaults to latest when no block is supplied. */
  fork?: {
    url: string;
    blockNumber?: number | bigint;
    /** Strict historical replay. Requires eth_getBlockByHash and EIP-1898 state reads. */
    blockHash?: string;
    /** Native-only disk cache for pinned upstream reads. */
    cacheDir?: string;
  };
  datadir?: string;
  storageEngine?: "flat_lsm" | "legacy_disk";
  cacheMb?: number;
  historyRetention?: number | bigint;
  era1Dir?: string;
  genesisAllocPath?: string;
  allowEngineMethods?: boolean;

  // Native spellings of the options above. When both are set, camelCase wins, except that
  // conflicting chain IDs throw.
  chain_id?: number;
  enable_eip8141?: boolean;
  enable_pq_precompiles?: boolean;
  fork_url?: string;
  fork_block_number?: number;
  fork_block_hash?: string;
  fork_cache_dir?: string;
  storage_engine?: "flat_lsm" | "legacy_disk";
  cache_mb?: number;
  history_retention?: number;
  era1_dir?: string;
  genesis_alloc_path?: string;
  allow_engine_methods?: boolean;
}

export interface FullClientOptions extends NativeNodeOptions {
  datadir: string;
}

/** An isolated native execution node. Call `close` to release native memory. */
export class NativeNode {
  constructor(config?: NativeNodeOptions);
  /** Returns a UTF-8 account fixture for this version of ZEVM. Omits history. */
  exportDevState(): string;
  /** Starts a fresh, independent chain at block zero from a saved fixture. */
  static fromDevState(text: string): NativeNode;
  /** Copies the current dev accounts to a fresh node without changing this node. */
  branch(): NativeNode;
  /** Runs one JSON-RPC request or batch synchronously. Notifications return null. */
  rpc(request: string): string | null;
  /**
   * Runs a request on the libuv thread pool. While it is pending, `rpc` throws and
   * another `rpcAsync` rejects with code `ZEVM_BUSY`.
   */
  rpcAsync(request: string): Promise<string | null>;
  close(): void;
}

/** Creates a persistent node. Defaults to `flat_lsm` storage with Engine methods enabled. */
export function createFullClient(options: FullClientOptions): NativeNode;
