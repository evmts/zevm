Use this matrix to choose the right ZEVM profile (**Full Node**, **Local Dev / Fork Node**, or **Trustless Light Client**). This page summarizes the normative contract sources in `docs/specs/prd.md` and `docs/specs/json-rpc-contract.md`.
Use JSON-RPC reference pages for exact method signatures, params, payloads, and errors.

## Capability Matrix

| Capability family | Full Node (`trusted` + `--engine-port` / P2P) | Local Dev / Fork (`trusted`, loopback, no Engine API) | Trustless Light Client (`--mode light`) | Method details |
| --- | --- | --- | --- | --- |
| Core reads (`eth_chainId`, `eth_blockNumber`, account/code/storage/nonce, `eth_getProof`, `eth_getStorageValues`) | yes (disk-backed `flat_lsm` + reverse-diff history) | yes | proof-backed subset (`eth_chainId` always; `eth_blockNumber` + account/code/storage/nonce require `ready = true`; `eth_getProof` and `eth_getStorageValues` return `-32010`) | [Core Reads](../reference/json-rpc/core-reads), [Verified Light-Mode Reads](../reference/json-rpc/verified-light-mode-reads) |
| Simulation & execution testing (`eth_call`, `eth_estimateGas`, `eth_createAccessList`, `eth_simulateV1`, `testing_buildBlockV1`) | yes (except `testing_buildBlockV1` disabled when Engine API active) | yes | proof-backed `eth_call`, `eth_estimateGas`, `eth_createAccessList` (`eth_simulateV1`, `testing_buildBlockV1` return `-32010`) | [Simulation](../reference/json-rpc/simulation), [Unsupported And Deferred](../reference/json-rpc/unsupported-and-deferred) |
| Transaction submission & mining | `eth_sendRawTransaction` + P2P gossip (CL drives blocks) | yes (managed dev wallet + auto/manual/interval mining) | signed envelope relay via `eth_sendRawTransaction` | [Transactions And Mining](../reference/json-rpc/transactions-and-mining) |
| Fee quotes (`eth_gasPrice`, `eth_maxPriorityFeePerGas`, `eth_blobBaseFee`, `eth_feeHistory`) | yes | yes | yes (up to 64 verified headers) | [Core Reads](../reference/json-rpc/core-reads) |
| Compatibility utilities (`web3_*`, `net_*`, `eth_mining`, `eth_syncing`, `eth_protocolVersion`, `admin_nodeInfo`) | yes | yes | no (`-32010`) | [JSON-RPC Overview](../reference/json-rpc/overview) |
| Txpool introspection (`txpool_content`, `txpool_contentFrom`, `txpool_status`, `txpool_inspect`) | yes | yes | no (`-32010`) | [Transactions And Mining](../reference/json-rpc/transactions-and-mining) |
| Block, transaction, receipt, and log queries | yes | yes | authenticated `eth_getBlockByNumber`, `eth_getBlockByHash`, `eth_getTransactionByHash`, `eth_getBlockReceipts`, `eth_getTransactionReceipt`, `eth_getLogs` | [Blocks, Receipts, And Logs](../reference/json-rpc/blocks-receipts-and-logs) |
| Engine API (`engine_newPayloadV1`–`V5`, `engine_forkchoiceUpdatedV1`–`V4`, `engine_getPayloadV1`–`V6`, bodies, blobs) | **yes** (JWT-authenticated `:8551`) | opt-in | no (`-32010`) | [Full-Node Configuration](../reference/configuration/full-node#engine-api-flags-consensus-layer-pairing), [Trusted-Mode Configuration](../reference/configuration/trusted-mode#engine-api-listener) |
| Read-only observability RPCs (`zevm_telemetry`, `zevm_chromeTrace`, `zevm_otelTrace`, `zevm_storageStats`, `zevm_syncStatus`, `zevm_shadowDiffStatus`) | yes on loopback `--host` (or via `--metrics-port`) | yes on loopback `--host` | yes on loopback `--host` | [Observability, Tracing & Shadow Diff](../quickstart/observability-and-shadow-diff) |
| Dev controls & compatibility aliases (`anvil_*`, `hardhat_*`, `evm_*`, `tevm_*`, mutating `zevm_*`) | **disabled** (`-32601` when Engine API or non-loopback `--host` is active) | **yes** (loopback only) | no (`-32010`) | [ZEVM Controls](../reference/json-rpc/dev-controls), [Transactions And Mining](../reference/json-rpc/transactions-and-mining) |
| Light readiness/status (`zevm_lightSyncStatus`) | no (`-32010`) | no (`-32010`) | **yes** | [Verified Light-Mode Reads](../reference/json-rpc/verified-light-mode-reads) |
| Filter lifecycle (`eth_newFilter`, `eth_newBlockFilter`, `eth_newPendingTransactionFilter`, `eth_getFilterChanges`, `eth_getFilterLogs`, `eth_uninstallFilter`) | yes | yes | no (`-32010`) | [Blocks, Receipts, And Logs](../reference/json-rpc/blocks-receipts-and-logs) |
| Subscriptions (`eth_subscribe`, `eth_unsubscribe`) | WebSocket: `newHeads`, `logs`, `newPendingTransactions` | WebSocket: `newHeads`, `logs`, `newPendingTransactions` | WebSocket: `newHeads`, `logs` (`newPendingTransactions` returns `-32010`) | [JSON-RPC Overview](../reference/json-rpc/overview) |
| Historical tracing (`debug_traceTransaction`, `debug_traceBlockBy*`, `debug_traceCall`) | yes (struct, `callTracer`, `prestateTracer`) | yes | no (`-32010`) | [Simulation](../reference/json-rpc/simulation) |

## Selector And Readiness Rules

- mode-incompatible methods fail with `-32010`
- compatibility alias acceptance is closed-world: only aliases explicitly enumerated on JSON-RPC reference pages are accepted
- deferred-surface promotion and phase-1 boundary/graduation criteria are canonicalized in [Specs And Process](../reference/specs-and-process#deferred-surface-promotion-and-phase-1-boundary-and-graduation-criteria)
- in light mode, `eth_chainId` is always callable
- in light mode, while `ready = false`, head-dependent calls fail with `-32011`
- in light mode, numeric selectors are limited to block `0` plus the retained verified-history window, except that `eth_getBlockByNumber` also accepts an older block whose hash is verified by an EIP-2935 history proof
- in light mode, all other numeric selectors outside that retained window fail with `-32602`
- in light mode, execution queries require a verified commitment for each requested block
- trusted-mode `pending`, `safe`, and `finalized` are aliases of `latest`
- light-mode `safe` and `finalized` are consensus-anchored heads

## Where To Go Next

- Concept: [Runtime Modes](./runtime-modes)
- Concept: [Trusted Mode](./trusted-mode)
- Concept: [Light Mode](./light-mode)
- Quickstart: [Run Trusted Mode](../quickstart/run-trusted-mode)
- Quickstart: [Forked Dev Node](../quickstart/forked-dev-node)
- Reference: [Canonical Specs And Docs-First Process](../reference/specs-and-process)
- Reference: [Configuration Overview](../reference/configuration/overview)
