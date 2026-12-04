ZEVM is a Zig Ethereum client with two runtime modes:

- **Trusted mode**: a writable execution node — either a local dev chain, a forked dev node, or a disk-backed full node driven by the Engine API and devp2p (`eth/68`, `eth/69`, `snap/1`).
- **Light mode**: a read-only, proof-backed, consensus-anchored client for execution reads.

Forking is trusted-mode configuration, not a separate runtime mode.

> ZEVM is under active development. For version-specific behavior, check the [ZEVM release notes](https://github.com/evmts/zevm/releases) and the reference pages in this docs site.

## Current Public Contract

For current scope, route to canonical sources instead of restated checklists:

- product/runtime and JSON-RPC contract boundaries: [Canonical Specs](./reference/canonical-specs)
- startup/config precedence and operator contract: [Configuration Overview](./reference/configuration/overview)
- deferred-surface promotion and boundary/graduation criteria: [Specs And Process](./reference/specs-and-process#deferred-surface-promotion-and-phase-1-boundary-and-graduation-criteria)

The CLI is source-built: [Installation](./quickstart/installation) builds it with one command. The release workflow publishes the `@evmts/zevm` npm package (Node-API addons for 11 platforms and the browser WebAssembly module) and release metadata; it publishes no CLI binaries, C ABI libraries, or container images. Byte-identical reproducible-build guarantees, signing/notarization, and installer UX are out of scope.
For release/build metadata routing, see [Release Metadata And Behavior Deltas](#release-metadata-and-behavior-deltas).

## Choose Your Path

| I want to... | Start here |
| --- | --- |
| Install from npm or build the CLI from source | [Installation](./quickstart/installation) |
| Run a disk-backed full node (Engine API + P2P + snap/full sync) | [Run A Full Node](./quickstart/run-full-node) |
| Understand FlatDB storage, PathTrie, and bounded RAM | [Storage And Sync Architecture](./concepts/storage-and-sync) |
| Start a local trusted dev node | [Run Trusted Mode](./quickstart/run-trusted-mode) |
| Start trusted mode against an upstream fork | [Forked Dev Node](./quickstart/forked-dev-node) |
| Run the proof-backed, consensus-anchored light client | [Run Light Mode](./quickstart/run-light-mode) |
| Jump to authoritative contract source files | [Canonical Specs](./reference/canonical-specs) |
| Follow docs-first update order and release/qualification policy | [Specs And Process](./reference/specs-and-process) |
| Reproduce release metadata and operator provenance | [Release Metadata Runbook](./reference/release-metadata-runbook) |
| Check behavior changes by release | [ZEVM Release Notes (GitHub)](https://github.com/evmts/zevm/releases) |
| Fix startup, configuration, or RPC issues | [Troubleshooting](./quickstart/troubleshooting) |

## Canonical Specs And Process

- contract-source index page: [Canonical Specs](./reference/canonical-specs)
- process/policy page: [Specs And Process](./reference/specs-and-process)
- active public contract sources: [`docs/specs/prd.md`](https://github.com/evmts/zevm/blob/main/docs/specs/prd.md) and [`docs/specs/json-rpc-contract.md`](https://github.com/evmts/zevm/blob/main/docs/specs/json-rpc-contract.md)
- contract-affecting changes are docs-first: update the canonical spec sources first, then land implementation/docs updates that match
- docs-first process contract: [`docs/specs/docs-first-process.md`](https://github.com/evmts/zevm/blob/main/docs/specs/docs-first-process.md)
- for release-specific behavior deltas, use [ZEVM Release Notes](https://github.com/evmts/zevm/releases)

## Learn The Runtime Model

- [Runtime Modes](./concepts/runtime-modes)
- [Trusted Mode](./concepts/trusted-mode)
- [Light Mode](./concepts/light-mode)
- [State Fork And Snapshots](./concepts/state-fork-and-snapshots)
- [Method Support By Mode](./concepts/method-support-by-mode)
- [Architecture And Upstream Ownership](./concepts/architecture-and-upstream-ownership)

## Release Metadata And Behavior Deltas

For exact release/build pins and baked defaults, use [Release Metadata Runbook](./reference/release-metadata-runbook); use runtime `zevm_lightSyncStatus` as an audit signal only. For behavior deltas by release, use [ZEVM Release Notes](https://github.com/evmts/zevm/releases).

## JSON-RPC And Configuration Reference

Normative source ownership:
- [`docs/specs/prd.md`](https://github.com/evmts/zevm/blob/main/docs/specs/prd.md)
- [`docs/specs/json-rpc-contract.md`](https://github.com/evmts/zevm/blob/main/docs/specs/json-rpc-contract.md)
- [Canonical Specs](./reference/canonical-specs)
- [Specs And Process](./reference/specs-and-process)

- [JSON-RPC Overview](./reference/json-rpc/overview)
- [Core Reads](./reference/json-rpc/core-reads)
- [Managed Dev Wallet (Trusted Mode)](./reference/json-rpc/managed-dev-wallet)
- [Simulation](./reference/json-rpc/simulation)
- [Transactions And Mining](./reference/json-rpc/transactions-and-mining)
- [Blocks, Receipts, And Logs](./reference/json-rpc/blocks-receipts-and-logs)
- [ZEVM Controls](./reference/json-rpc/dev-controls)
- [Verified Light-Mode Reads](./reference/json-rpc/verified-light-mode-reads)
- [Unsupported And Deferred](./reference/json-rpc/unsupported-and-deferred)
- [Configuration Overview](./reference/configuration/overview)
- [Trusted-Mode Configuration](./reference/configuration/trusted-mode)
- [Light-Mode Configuration](./reference/configuration/light-mode)
