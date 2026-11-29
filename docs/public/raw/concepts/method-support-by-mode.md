Use this matrix to choose the right mode. This page is a summary of the normative contract sources in `docs/specs/prd.md` and `docs/specs/json-rpc-contract.md`.
Use JSON-RPC reference pages for exact method signatures, params, payloads, and errors.

## Capability Matrix

| Capability family | Trusted mode | Light mode | Method details |
| --- | --- | --- | --- |
| Core reads (`eth_chainId`, `eth_blockNumber`, account/code/storage/nonce reads, trusted batch storage reads) | yes | yes for the light subset (`eth_chainId` always; proof-backed account/code/storage/nonce reads and `eth_blockNumber` require `ready = true`; proof-backed numeric selectors are limited to block `0` plus the retained verified-history window); trusted batch storage reads are not in the light subset | [Core Reads](../reference/json-rpc/core-reads), [Verified Light-Mode Reads](../reference/json-rpc/verified-light-mode-reads) |
| Simulation and execution testing | yes | proof-backed `eth_call`, `eth_estimateGas`, and `eth_createAccessList` | [Simulation](../reference/json-rpc/simulation), [Unsupported And Deferred](../reference/json-rpc/unsupported-and-deferred) |
| Transaction submission and mining | yes | signed envelope relay with `eth_sendRawTransaction` | [Transactions And Mining](../reference/json-rpc/transactions-and-mining) |
| Fee quotes | yes | `eth_gasPrice`, `eth_maxPriorityFeePerGas`, and `eth_blobBaseFee` | [Core Reads](../reference/json-rpc/core-reads) |
| Compatibility utilities (`web3_*`, `net_*`, `eth_mining`, `eth_syncing`, `eth_protocolVersion`) | yes | no (`-32010`) | [JSON-RPC Overview](../reference/json-rpc/overview) |
| Txpool introspection (`txpool_content`, `txpool_contentFrom`, `txpool_status`, `txpool_inspect`) | yes | no (`-32010`) | [Transactions And Mining](../reference/json-rpc/transactions-and-mining) |
| Block, transaction, receipt, and log queries | yes | authenticated `eth_getBlockByNumber`, `eth_getBlockByHash`, `eth_getTransactionByHash`, `eth_getBlockReceipts`, `eth_getTransactionReceipt`, and `eth_getLogs` | [Blocks, Receipts, And Logs](../reference/json-rpc/blocks-receipts-and-logs) |
| ZEVM trusted namespace (`zevm_*` except `zevm_lightSyncStatus`) | yes | no | [ZEVM Controls](../reference/json-rpc/dev-controls) |
| ZEVM light namespace (`zevm_lightSyncStatus`) | no | yes | [Verified Light-Mode Reads](../reference/json-rpc/verified-light-mode-reads) |
| Trusted compatibility aliases (`anvil_*`, selected `hardhat_*`, selected `evm_*`) | yes | no | [ZEVM Controls](../reference/json-rpc/dev-controls), [Transactions And Mining](../reference/json-rpc/transactions-and-mining) |
| Optional Engine API listener (`engine_*`) | yes, only when enabled at trusted startup | no (`-32010`) | [Trusted-Mode Configuration](../reference/configuration/trusted-mode#engine-api-listener) |
| Filter lifecycle (`eth_newFilter`, `eth_newBlockFilter`, `eth_newPendingTransactionFilter`, `eth_getFilterChanges`, `eth_getFilterLogs`, `eth_uninstallFilter`) | yes | no (`-32010`) | [Blocks, Receipts, And Logs](../reference/json-rpc/blocks-receipts-and-logs) |
| Subscriptions (`eth_subscribe`, `eth_unsubscribe`) | WebSocket only | WebSocket only: `newHeads` and `logs`; `newPendingTransactions` returns `-32010` | [JSON-RPC Overview](../reference/json-rpc/overview) |
| WebSocket transport | Supported | Supported | [JSON-RPC Overview](../reference/json-rpc/overview) |
| Historical tracing | Supported | `-32010` | [Simulation](../reference/json-rpc/simulation) |

## Selector And Readiness Rules

- mode-incompatible methods fail with `-32010`
- compatibility alias acceptance is closed-world: only aliases explicitly enumerated on JSON-RPC reference pages are accepted
- deferred-surface promotion and phase-1 boundary/graduation criteria are canonicalized in [Specs And Process](../reference/specs-and-process#deferred-surface-promotion-and-phase-1-boundary-and-graduation-criteria)
- in light mode, `eth_chainId` is always callable
- in light mode, while `ready = false`, head-dependent calls fail with `-32011`
- in light mode, numeric selectors are limited to block `0` plus the retained verified-history window
- in light mode, numeric selectors outside that retained window fail with `-32602`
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
