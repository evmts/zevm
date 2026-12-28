Light mode verifies Ethereum execution data against Beacon sync-committee commitments through Fulu. It can simulate calls and relay already-signed transactions.

Native startup takes `network`, `consensusRpcUrl`, and `executionRpcUrl`, plus optional checkpoint controls (`checkpoint`, `checkpointDir`, `maxCheckpointAgeSeconds`, `strictCheckpointAge`). The supported networks are `mainnet`, `sepolia`, `holesky`, and `hoodi`. The selected network supplies the chain ID and expected genesis validators root.

## Supported Surface

- `zevm_lightSyncStatus`, `eth_chainId`, and `eth_blockNumber`
- `eth_getBalance`, `eth_getCode`, `eth_getStorageAt`, and `eth_getTransactionCount` via state proofs
- `eth_call`, `eth_estimateGas`, and `eth_createAccessList` via local EVM execution over verified state
- `eth_getBlockByNumber`, `eth_getBlockByHash`, `eth_getTransactionByHash`, `eth_getBlockReceipts`, `eth_getTransactionReceipt`, and `eth_getLogs` over authenticated data from verified history
- `eth_gasPrice`, `eth_maxPriorityFeePerGas`, and `eth_blobBaseFee` for fee quotes, and `eth_feeHistory` over up to 64 verified headers
- `eth_subscribe` and `eth_unsubscribe` over WebSocket for `newHeads` and `logs`, sent as consensus sync verifies each new head
- `eth_sendRawTransaction` for relay via the configured execution endpoint

Method-level support and exact alias handling are defined in:

- [Verified Light-Mode Reads](../reference/json-rpc/verified-light-mode-reads)
- [ZEVM Controls](../reference/json-rpc/dev-controls)
- [Transactions And Mining](../reference/json-rpc/transactions-and-mining)

## Browser WASM

Import `createWasmLightClient` from `@evmts/zevm/browser` and supply Beacon and execution endpoints that permit browser requests from your origin. The reactor verifies BLS signatures and execution proofs in WASM. JavaScript uses standard `fetch()` to fulfill the reactor's HTTP requests. If the Beacon endpoint sends its consensus version only as a header, its CORS policy must expose `Eth-Consensus-Version`. By default the client fetches `zevm-light.wasm` (about 452 KB gzip), which contains light mode only; pass `{ wasm }` to use `zevm.wasm` instead.

`consensusRpcUrl` and `executionRpcUrl` each accept a single URL, a comma-separated list, or an ordered array of up to eight HTTP(S) URLs. Each URL's query parameters stay with that provider. Beacon sync and verified execution reads can fall back to another endpoint. A transaction submission uses the active execution endpoint once per request.

```js
import { createWasmLightClient } from "@evmts/zevm/browser";

const client = await createWasmLightClient({
  network: "mainnet",
  consensusRpcUrl,
  executionRpcUrl,
  checkpoint,
});
try {
  await client.sync();
  const status = client.status();
  const response = await client.rpc(JSON.stringify({
    jsonrpc: "2.0", id: 1, method: "eth_blockNumber", params: [],
  }));
} finally {
  client.close();
}
```

## Readiness Model

`zevm_lightSyncStatus` is the readiness control point for light mode.

Operational guidance:

- poll `zevm_lightSyncStatus` until `ready = true` and `status = "synced"` before treating head-dependent methods as serviceable
- `ready` is non-monotonic: after `ready = true`, ZEVM can transition back to `ready = false` if `status` leaves `synced` or slot coherence no longer holds (`finalizedSlot <= safeSlot <= optimisticSlot`)
- `eth_chainId` is available before readiness
- while not ready, head-dependent methods return `-32011`
- `error` recovers without a restart: ZEVM re-syncs from the last verified finalized checkpoint with bounded exponential backoff (1 second doubling to 60 seconds)
- if status remains `error`, every configured endpoint is failing or serving unverifiable data: verify `network`, `consensusRpcUrl`, `executionRpcUrl`, and checkpoint inputs
- `consensusRpcUrl` and `executionRpcUrl` each accept a comma-separated fallback list; a failed or unverifiable response moves the request to the next URL, and every response is verified
- `zevm_lightSyncStatus` observability uses slot fields `optimisticSlot`, `safeSlot`, and `finalizedSlot`; while ready, expect `finalizedSlot <= safeSlot <= optimisticSlot`

Canonical readiness/proof contract:

- [Readiness And Proof Rules](../reference/json-rpc/verified-light-mode-reads#readiness-and-proof-rules)
- [`zevm_lightSyncStatus` Result](../reference/json-rpc/verified-light-mode-reads#zevm_lightsyncstatus-result)

Head-dependent methods use these error codes.

- `-32011`: light mode is still syncing or lacks coherent verified heads
- `-32014`: proof verification failed at an otherwise supported selector
- `-32015`: malformed data from upstream proof source

## Selector Model

In light mode:

| Tag or selector | Meaning |
| --- | --- |
| `latest` | latest verified optimistic execution head |
| `safe` | consensus-anchored safe head |
| `finalized` | consensus-finalized head |
| `earliest` | block `0` |
| numeric quantity | block `0`, retained verified-history block, or, for `eth_getBlockByNumber`, an older block verified by an EIP-2935 proof |
| `pending` | unsupported |

Numeric selectors accept retained verified history plus genesis (`0`); `eth_getBlockByNumber` also accepts a block outside retained history when an EIP-2935 proof against the latest verified state verifies its hash.
For exact accepted-set and error behavior, see [Retained-history numeric selector contract](../reference/json-rpc/verified-light-mode-reads#retained-history-numeric-selector-contract).

## Checkpoint Selection (Startup)

Startup checkpoint precedence:

1. CLI checkpoint (`--checkpoint`), when provided
2. Config checkpoint (`mode.light.checkpoint`), when set
3. Persisted startup checkpoint input (`checkpointDir/checkpoint`)
4. Baked default checkpoint for the selected network

Operational notes:

- ZEVM writes each newly verified finalized checkpoint to `checkpointDir/checkpoint` atomically, so a restart resumes from the latest verified root
- baked defaults are release/build-specific and can rotate
- `checkpointSource` in `zevm_lightSyncStatus` reports which startup source won precedence

Canonical startup/checkpoint contract:

- [Checkpoint Selection Precedence](../reference/configuration/light-mode#checkpoint-selection-precedence)
- [Persisted Checkpoint Startup-Input Contract](../reference/configuration/light-mode#persisted-checkpoint-startup-input-contract)

For detailed internal semantics (checkpoint-age policy, persisted-checkpoint handling, and readiness transitions), see [`docs/specs/internal/light-mode-semantics.md`](https://github.com/evmts/zevm/blob/main/docs/specs/internal/light-mode-semantics.md).

## Where To Go Next

- Quickstart: [Run Light Mode](../quickstart/run-light-mode)
- Quickstart: [Installation](../quickstart/installation)
- Reference: [Light-Mode Configuration](../reference/configuration/light-mode)
- Reference: [Verified Light-Mode Reads](../reference/json-rpc/verified-light-mode-reads)
- Reference: [Core Reads](../reference/json-rpc/core-reads)
- Reference: [Unsupported And Deferred](../reference/json-rpc/unsupported-and-deferred)

## Related Pages

- [Runtime Modes](./runtime-modes)
- [Method Support By Mode](./method-support-by-mode)
