export type WasmSource = BufferSource | WebAssembly.Module;

export interface WasmBackendOptions {
  chainId?: number;
  wasm?: WasmSource;
}

export interface WasmBackend {
  rpc(json: string): string | null;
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
