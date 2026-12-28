ZEVM powers **three distinct deployment profiles** from one pure-Zig codebase, controlled at startup by two explicit CLI `--mode` values (`trusted` and `light`):

![ZEVM Architecture: Full Node, Trustless Light Client, and Local Dev / Fork / Embedded](/docs/diagrams/architecture-3-modes.svg)

> Normative sources: [`docs/specs/prd.md`](https://github.com/evmts/zevm/blob/main/docs/specs/prd.md) and [`docs/specs/json-rpc-contract.md`](https://github.com/evmts/zevm/blob/main/docs/specs/json-rpc-contract.md).

| Profile | CLI `--mode` | Typical Startup Flags | What It Runs |
| --- | --- | --- | --- |
| **Ethereum Full Node** | `trusted` (default) | `--network mainnet\|sepolia\|hoodi`, `--storage-engine flat_lsm`, `--sync-mode snap\|full`, `--engine-port 8551`, `--p2p-port 30303`, `--metrics-port 6060` | Disk-backed execution client with Guillotine EVM, `FlatDB`+`PathTrie`+`NativeFlatKv` LSM, Engine API v1–v5 + Consensus Client pairing, devp2p `eth/69`/`eth/68`/`snap/1`, and dev mutators automatically disabled |
| **Trustless Light Client** | `light` | `--mode light`, `--network mainnet\|sepolia\|holesky\|hoodi`, `--consensus-rpc-url`, `--execution-rpc-url` | Read-only Helios-class consensus-anchored client verifying BLS sync committees and EIP-1186 MPT proofs; runs natively or as `zevm-light.wasm` (`0 bytes` of full-node code) |
| **Local Dev / Fork / Embedded** | `trusted` (default) | `zevm` (or `--fork-url`, `--fork-follow`, `--mining`, `--datadir`, `@evmts/zevm`, `libzevm`) | Writable Anvil/Hardhat/Tevm-compatible local devnet, upstream fork overlay with rebase replay, or embedded N-API / WASM / C ABI / Zig node |

Forking and full-node operation are configurations inside `--mode trusted`, not separate `--mode` enum values.

## Startup Selection

The CLI `--mode` selector is resolved from startup inputs in this order:

1. Explicit CLI selector: `--mode trusted` or `--mode light` (must match the config file branch when one is supplied; a mismatch is rejected as invalid config)
2. Otherwise, the config file branch (`mode.trusted` or `mode.light`)
3. Otherwise, the `trusted` default

Within `trusted`, adding `--network`, `--storage-engine flat_lsm`, `--engine-port`, or `--p2p-port` activates full-node capabilities. Enabling `--engine-port` (or binding `--host` to a non-loopback address) automatically disables dev-only RPC mutators (`anvil_*`, `hardhat_*`, `evm_*`, `tevm_*`, `testing_*`, and mutating `zevm_*`).

Light-mode operator-facing startup inputs are `network`, `consensusRpcUrl`, and `executionRpcUrl`, with optional checkpoint controls (`checkpoint`, `checkpointDir`, `maxCheckpointAgeSeconds`, `strictCheckpointAge`). Proof-source internals are not user-configurable in the public contract.

## Profile & Mode Boundary

| Surface | Full Node (`trusted` + Engine API / P2P) | Local Dev / Fork Node (`trusted`, loopback, no Engine API) | Trustless Light Client (`light`) |
| --- | --- | --- | --- |
| Core reads (`eth_chainId`, `eth_blockNumber`, account/code/storage/nonce, `eth_getProof`, `eth_feeHistory`) | yes (disk-backed `flat_lsm` + reverse-diff history) | yes (in-memory, fork overlay, or `--datadir`) | proof-backed subset (`eth_chainId`, `eth_blockNumber`, account/code/storage/nonce, `eth_feeHistory` over verified headers; `eth_getProof` returns `-32010`) |
| Simulation & tracing (`eth_call`, `eth_estimateGas`, `eth_createAccessList`, `eth_simulateV1`, `debug_trace*`) | yes (local + historical pre-images) | yes | `eth_call`, `eth_estimateGas`, `eth_createAccessList` over verified state (`eth_simulateV1`, `debug_trace*` return `-32010`) |
| Transactions & txpool | yes (P2P gossip + `eth_sendRawTransaction` + `txpool_*`) | yes (managed dev wallet + auto/manual/interval mining) | signed transaction relay via `eth_sendRawTransaction` (`txpool_*` returns `-32010`) |
| Blocks, receipts, logs, filters & WS `eth_subscribe` | yes (`newHeads`, `logs`, `newPendingTransactions`) | yes (`newHeads`, `logs`, `newPendingTransactions`) | verified blocks, tx lookups, receipts, `eth_getLogs`, WS `newHeads` + `logs` (`newPendingTransactions` returns `-32010`) |
| Engine API (`engine_*` on JWT `:8551`) | **yes** (`V1`–`V6`, CL-driven head + ancestor backfill) | off unless enabled | no (`-32010`; `--engine-*` rejected at startup) |
| devp2p & `snap/1` (`:30303`) | **yes** (`eth/69`, `eth/68`, `snap/1` sync & serving) | opt-in | no (P2P flags rejected at startup) |
| Observability server (`--metrics-port :6060`) | **yes** (`/metrics`, `/healthz`, `/readyz`, `/debug/*`) | yes | yes (reports `light_client_not_synced` until ready) |
| Read-only observability RPCs (`zevm_telemetry`, `zevm_storageStats`, `zevm_syncStatus`, `zevm_chromeTrace`, `zevm_otelTrace`, `zevm_shadowDiffStatus`) | yes on loopback `--host` | yes on loopback `--host` | yes on loopback `--host` |
| Dev mutators & aliases (`anvil_*`, `hardhat_*`, `evm_*`, `tevm_*`, mutating `zevm_*`) | **disabled** (`-32601` when Engine API or non-loopback `--host` is active) | **yes** (loopback only) | no (`-32010`) |
| Light readiness/status (`zevm_lightSyncStatus`) | no (`-32010`) | no (`-32010`) | **yes** |

Methods unavailable in the active mode fail with `-32010`.

Compatibility alias acceptance in local dev mode is closed-world: accepted aliases are exactly those listed in the `Accepted aliases` columns on [ZEVM Controls](../reference/json-rpc/dev-controls#methods), [Submission Methods](../reference/json-rpc/transactions-and-mining#submission-methods), [Mining And Txpool Methods](../reference/json-rpc/transactions-and-mining#mining-and-txpool-methods), [Time And Block-Environment Methods](../reference/json-rpc/transactions-and-mining#time-and-block-environment-methods), and [Fork-Source Methods](../reference/json-rpc/transactions-and-mining#fork-source-methods).

## Selector Semantics

| Tag or selector | Trusted mode (Full Node & Dev/Fork) | Light mode |
| --- | --- | --- |
| `latest` | current canonical local head | latest verified optimistic execution head |
| `pending` | alias of `latest` | unsupported (`-32010`) |
| `safe` | alias of `latest` on public RPC (Engine API tracks CL `safeBlockHash` in forkchoice) | consensus-anchored safe head |
| `finalized` | alias of `latest` on public RPC (Engine API tracks CL `finalizedBlockHash` in forkchoice) | consensus-finalized head |
| `earliest` | block `0` | block `0` |
| numeric quantity | exact local block number (past blocks served via `flat_lsm` reverse-diff history) | block `0`, or an exact block inside the retained verified-history window |

In light mode:

- `eth_chainId` is always callable
- `ready = true` can be reached only after `status` transitions to `synced` and ZEVM has accepted verified optimistic (`latest`), safe (`safe`), and finalized (`finalized`) heads with `finalized <= safe <= latest`
- while `ready = false`, head-dependent requests fail with `-32011`
- numeric selectors outside block `0` and the retained verified-history window fail with `-32602`

## Where To Go Next

- Quickstart: [Run A Full Node](../quickstart/run-full-node)
- Quickstart: [Run Light Mode](../quickstart/run-light-mode)
- Quickstart: [Run Trusted Mode](../quickstart/run-trusted-mode) · [Forked Dev Node](../quickstart/forked-dev-node)
- Architecture: [Full Node Architecture](./full-node) · [Storage And Sync Architecture](./storage-and-sync)
- Reference: [Full-Node Configuration](../reference/configuration/full-node) · [Configuration Overview](../reference/configuration/overview)
- Reference: [JSON-RPC Overview](../reference/json-rpc/overview) · [Method Support By Mode](./method-support-by-mode)
