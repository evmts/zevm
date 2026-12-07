Trusted mode (`--mode trusted`, the default) is ZEVM's writable execution runtime. It powers both **Ethereum Full Nodes** (`--network mainnet|sepolia|hoodi`, `--storage-engine flat_lsm`, Engine API v1–v5, devp2p `eth/69`/`eth/68`/`snap/1`) and **Local Dev / Fork Nodes** (writable Anvil/Hardhat/Tevm devnets and upstream `--fork-url` overlays).

> Normative sources: [`docs/specs/prd.md`](https://github.com/evmts/zevm/blob/main/docs/specs/prd.md) and [`docs/specs/json-rpc-contract.md`](https://github.com/evmts/zevm/blob/main/docs/specs/json-rpc-contract.md).
>
> For dedicated full-node architecture and deployment guides, see [Full Node Architecture](./full-node) and [Run A Full Node](../quickstart/run-full-node).

## Full-Node And Local Dev Capabilities

Trusted mode owns local execution and state transitions across two operating profiles:

### 1. Ethereum Full Node Profile

Activated via `--network`, `--storage-engine flat_lsm`, `--engine-port`, and `--p2p-port` (documented in [Full-Node Configuration](../reference/configuration/full-node)):

| Capability | Enabled by |
| --- | --- |
| Persistent Nethermind-inspired `flat_lsm` storage (`FlatDB`, `LayerTree`, `PathTrie`, 12-col `NativeFlatKv` LSM) | `--datadir`, `--storage-engine flat_lsm`, `--cache-mb`, `--history-retention` |
| Engine API listener (`V1`–`V6`) for Consensus Layer clients (Lighthouse, Prysm, Lodestar, Nimbus, Teku) | `--engine-port`, `--engine-host`, `--authrpc.jwtsecret` |
| devp2p (`discv4`, RLPx v4, `eth/69`, `eth/68`, `snap/1` streaming sync + 32-worker bottom-up `DiskHealer`) | `--p2p-port`, `--bootnodes`, `--max-peers`, `--snap`, `--sync-mode`, `--fork-policy` |
| Public network genesis, fork & EIP-7892 BPO blob schedule, `era1` import, and bootnodes | `--network mainnet\|sepolia\|hoodi`, `--era1-dir` |
| Prometheus/OTel observability, live Geth fail-fast shadow-diff, and `zevm mcp` | `--metrics-host`, `--metrics-port`, `--debug-shadow-rpc`, `--debug-shadow-engine` |

Enabling `--engine-port` (or binding `--host` non-loopback) automatically disables dev-only RPC mutators (`anvil_*`, `hardhat_*`, `evm_*`, `tevm_*`, `testing_*`, and mutating `zevm_*`).

### 2. Local Dev / Fork Profile

Default when launched without `--network` or `--engine-port`:

- core reads against local state
- simulation and execution testing (`eth_call`, `eth_estimateGas`, `eth_createAccessList`, `eth_simulateV1`, `testing_buildBlockV1`)
- transaction submission and mining (`auto`, `manual`, `interval`)
- canonical block, receipt, and log queries (including `eth_getLogs`)
- snapshots, revert, impersonation, state mutation, and time controls
- optional fork-backed reads (`--fork-url`, `--fork-block-number`, `--fork-follow`) with a local writable overlay
- filter lifecycle methods (`eth_newFilter`, `eth_newBlockFilter`, `eth_newPendingTransactionFilter`, `eth_getFilterChanges`, `eth_getFilterLogs`, `eth_uninstallFilter`) and WebSocket `eth_subscribe`
- historical tracing with `debug_traceTransaction`, `debug_traceBlockByNumber`, `debug_traceBlockByHash`, and `debug_traceCall`

Trusted mode also ships one exact deterministic managed dev-wallet contract. For mnemonic, derivation root, full address/key set, and signing behavior, see [Managed Dev Wallet (Trusted Mode)](../reference/json-rpc/managed-dev-wallet).

## Naming And Alias Policy

- Canonical ZEVM controls use `zevm_*`
- Trusted mode accepts a fixed compatibility-alias set under `anvil_*`, selected `hardhat_*`, and selected `evm_*`
- Compatibility aliases are trusted-mode only

Compatibility alias acceptance is closed-world: only aliases explicitly enumerated on JSON-RPC reference pages are accepted.

Public docs should name `zevm_*` first, with aliases treated as compatibility inputs.

## Trusted Config Shape

```json
{
  "mode": {
    "trusted": {
      "chainId": 31337,
      "mining": { "type": "auto" },
      "fork": null
    }
  }
}
```

Resolved unions:

- `mode.trusted.mining`: `{ "type": "auto" }`, `{ "type": "manual" }`, or `{ "type": "interval", "blockTime": <seconds> }`
- `mode.trusted.fork`: `null`, `{ "url": "https://..." }`, or `{ "url": "https://...", "blockNumber": <u64> }`

## Trusted Block Tags

| Tag | Meaning |
| --- | --- |
| `latest` | current local head |
| `pending` | alias of `latest` |
| `safe` | alias of `latest` |
| `finalized` | alias of `latest` |
| `earliest` | block `0` |
| numeric quantity | exact local block number |

`pending`, `safe`, and `finalized` in trusted mode do not imply consensus finality.

## Where To Go Next

- Quickstart: [Run Trusted Mode](../quickstart/run-trusted-mode)
- Quickstart: [Forked Dev Node](../quickstart/forked-dev-node)
- Reference: [Trusted-Mode Configuration](../reference/configuration/trusted-mode)
- Reference: [Core Reads](../reference/json-rpc/core-reads)
- Reference: [Managed Dev Wallet (Trusted Mode)](../reference/json-rpc/managed-dev-wallet)
- Reference: [Simulation](../reference/json-rpc/simulation)
- Reference: [Transactions And Mining](../reference/json-rpc/transactions-and-mining)
- Reference: [Blocks, Receipts, And Logs](../reference/json-rpc/blocks-receipts-and-logs)
- Reference: [ZEVM Controls](../reference/json-rpc/dev-controls)

## Related Pages

- [Runtime Modes](./runtime-modes)
- [State Fork And Snapshots](./state-fork-and-snapshots)
- [Method Support By Mode](./method-support-by-mode)
