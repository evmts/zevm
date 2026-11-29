This page lists surfaces intentionally outside the current public ZEVM contract.

## Unsupported Public Surface

Not part of the current contract:

- Debug tracers other than the default struct logger and historical `callTracer`. See [Simulation](./simulation).
- WebSocket subscription topics other than `newHeads`, `logs`, and `newPendingTransactions`.

### Integrator Error Boundaries

- Unknown JSON-RPC method names return `-32601`.
- Supported methods unavailable in the active mode return `-32010`.
- HTTP requests to `eth_subscribe` or `eth_unsubscribe` return `-32601`.

### Deferred light-mode simulation target

- `eth_call` (deferred light-mode proof-backed target; trusted-only in phase 1)

### Current mode-gated simulation behavior

- `eth_call`, `eth_estimateGas`, `eth_createAccessList`, `eth_simulateV1`, and `testing_buildBlockV1` are trusted-only methods in phase 1
- in light mode, well-formed requests to those methods return JSON-RPC `-32010` (unsupported in active mode)

### Mode-gated trusted-only read extensions

- `eth_accounts`, `eth_coinbase`, `eth_gasPrice`, `eth_maxPriorityFeePerGas`, `eth_blobBaseFee`, `eth_feeHistory`, `eth_getProof`, and `eth_getStorageValues` are trusted-only
- in light mode, well-formed requests to those methods return JSON-RPC `-32010` (unsupported in active mode)

### Mode-gated trusted-only compatibility utilities

- `rpc_modules`, `web3_clientVersion`, `web3_sha3`, `net_version`, `net_listening`, `net_peerCount`, `eth_mining`, `eth_hashrate`, `eth_getWork`, `eth_submitWork`, `eth_submitHashrate`, `eth_syncing`, `eth_protocolVersion`, `txpool_content`, `txpool_contentFrom`, `txpool_status`, and `txpool_inspect` are trusted-only compatibility methods
- `debug_getBadBlocks`, `debug_getRawBlock`, `debug_getRawHeader`, `debug_getRawReceipts`, and `debug_getRawTransaction` are trusted-only debug/raw inspection methods
- in light mode, well-formed requests to those methods return JSON-RPC `-32010` (unsupported in active mode)

### Optional Engine API listener

- Engine API methods are trusted-only and belong to the optional trusted-mode Engine API listener, which requires an HS256 JWT bearer token
- get-payload methods report unknown payload ids with `-38001`; new-payload methods validate request shape, import locally valid payloads, and return spec payload status values

### Error-mapping summary

- deferred/out-of-contract method inventories on this page map to JSON-RPC `-32601`
- mode-gated method families listed on this page map to JSON-RPC `-32010` when called in an unsupported active mode

## Deferred Trusted Helpers

No trusted helper methods are deferred in the current trusted-mode contract.

## Notes For Integrators

- The methods on this page have no published request/response contract in ZEVM docs.
- Clients should treat them as unavailable unless canonical spec sources are updated through the docs-first process to promote them into supported surface.
- Normative source ownership lives in [`docs/specs/prd.md`](https://github.com/evmts/zevm/blob/main/docs/specs/prd.md) and [`docs/specs/json-rpc-contract.md`](https://github.com/evmts/zevm/blob/main/docs/specs/json-rpc-contract.md).
- Canonical promotion/boundary criteria: [Specs And Process](../specs-and-process#deferred-surface-promotion-and-phase-1-boundary-and-graduation-criteria).

## Docs-First Tracking

- Canonical deferred-surface promotion criteria and phase-1 boundary/graduation criteria: [Specs And Process](../specs-and-process#deferred-surface-promotion-and-phase-1-boundary-and-graduation-criteria)
- Process gate for promotions/contract changes: [`docs/specs/docs-first-process.md` (Change Rules, Review Gate)](https://github.com/evmts/zevm/blob/main/docs/specs/docs-first-process.md#change-rules)
- Canonical promotion targets (normative contract docs): [`docs/specs/prd.md`](https://github.com/evmts/zevm/blob/main/docs/specs/prd.md), [`docs/specs/json-rpc-contract.md`](https://github.com/evmts/zevm/blob/main/docs/specs/json-rpc-contract.md)
- Deferred-promotion rationale/history is recorded in [`docs/specs/maintainer-decisions.md`](https://github.com/evmts/zevm/blob/main/docs/specs/maintainer-decisions.md), while page-level source/anchor tracking for this surface is maintained in [`docs/specs/page-ownership.md`](https://github.com/evmts/zevm/blob/main/docs/specs/page-ownership.md#page-map)

## Related Pages

- [JSON-RPC Overview](./overview)
- [Verified Light-Mode Reads](./verified-light-mode-reads)
- [Simulation](./simulation)
- [Transactions And Mining](./transactions-and-mining)
