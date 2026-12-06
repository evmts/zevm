ZEVM is an embeddable Ethereum execution and light client written in Zig (`0.15.2`), part of the **Tevm** Ethereum stack. One native core runs as a CLI full node, a local dev/fork node, an 11-platform Node-API addon (`@evmts/zevm`), a browser WebAssembly reactor, a C library (`libzevm`), and a Zig library.

It has two runtime modes:

- **Trusted mode**: a writable execution node powered by full **Guillotine** on 64-bit native hosts — running as a local dev chain, a forked dev node, or a disk-backed full node (`--storage-engine flat_lsm`) with Nethermind-inspired `FlatDB`, HalfPath on-disk `PathTrie`, 12-column pure-Zig `NativeFlatKv` LSM, Engine API, `Era1` import, and devp2p (`eth/69`, `eth/68`, `snap/1`).
- **Light mode**: a read-only, proof-backed, consensus-anchored client for execution reads with **0 bytes** of full-node code compiled into `zevm-light.wasm`.

Forking is trusted-mode configuration, not a separate runtime mode.

## Verified Confidence & Performance Highlights

| Pillar | Verified Status | Details |
| --- | --- | --- |
| **Ethereum Conformance** | **37,724 / 37,724 (100%)** Cancun + Prague `GeneralStateTests` · **18,444 / 18,444 (100%)** `zig build verify` external fixtures | Plus `DifficultyTests` (18,598), `TransactionTests` (2,966), `BlockchainTests` (1,142), `EOFTests` (343), `RLPTests` (55), `TrieTests` (25), `ABITests` (2) |
| **4-Layer Formal Verification** | **214 Lean 4 theorems** (0 `sorry`) · **77 SMT-LIB2 theorems** (232 Bitwuzla+Z3 queries, 46 SHA-256 pins) · **28 LLVM 20 IR kernels PROVED** | Run with `zig build verify-formal` — see [Formal Verification And Fuzzing](./concepts/formal-verification-and-fuzzing) |
| **Fuzzing & Havoc** | **116 native `std.testing.fuzz` targets** + **348,464** multi-threaded havoc iterations (0 crashes/leaks) | Leak-checked under `std.testing.allocator` + Linux LLVM coverage-guided `--fuzz` |
| **Full-Node Benchmarks vs Nethermind** | **163 ms cold restart** (67× faster than Nethermind's 10.97 s, **0 blocks lost**) · **588 MGas/s** `erc20_500tx` · **215 MGas/s** post-restart `cold_accounts_1000tx` (#1 fastest) | Full tables vs Nethermind v2.3.0, Reth v2.11.0, and Geth v1.17.12 in [Benchmarks](./reference/benchmarks) |

> ZEVM is under active development. Public-network end-to-end sync soak tests and Osaka state fixtures are not yet in CI. Check [ZEVM release notes](https://github.com/evmts/zevm/releases) and [Lighthouse Backpressure Audit](https://zevm.sh/docs/audit/) for live status.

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
| Run a disk-backed full node (`flat_lsm`, Engine API, P2P, snap/full sync) | [Run A Full Node](./quickstart/run-full-node) |
| Understand FlatDB storage, HalfPath PathTrie, and pure-Zig LSM | [Storage And Sync Architecture](./concepts/storage-and-sync) |
| Inspect 4-layer Lean/SMT/LLVM-IR/Zean proofs and 116 fuzz targets | [Formal Verification And Fuzzing](./concepts/formal-verification-and-fuzzing) |
| Compare Engine API, cold-restart, RPC, and subsystem benchmarks vs Nethermind | [Benchmarks](./reference/benchmarks) |
| Start a local trusted dev node | [Run Trusted Mode](./quickstart/run-trusted-mode) |
| Start trusted mode against an upstream fork | [Forked Dev Node](./quickstart/forked-dev-node) |
| Run the proof-backed, consensus-anchored light client | [Run Light Mode](./quickstart/run-light-mode) |
| View live Uphill Lighthouse scores across all 7 categories | [Lighthouse Backpressure Audit](https://zevm.sh/docs/audit/) |
| Inspect interactive Changeset Review artifacts (ZEVM + Guillotine showcase) | [Changeset Review Artifact](./reference/changeset-review) |
| See how ZEVM fits with Voltaire, Guillotine, `ape-zevm`, Tevm, and Stax | [The Tevm Stack](./concepts/tevm-stack) |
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

## The Tevm Stack

ZEVM sits at the execution-node layer of the **Tevm (`evmts/*`)** stack:

- **Builds on:** [Voltaire](https://voltaire.tevm.sh) (`evmts/voltaire`) primitives & native crypto, [Guillotine](https://guillotine.tevm.sh) (`evmts/guillotine`, default 64-bit native EVM), and [guillotine-mini](https://mini.tevm.sh) (`evmts/guillotine-mini`, 32-bit/WASM & opcode tracing).
- **Powers:** [`ape-zevm`](https://github.com/evmts/ape-zevm) (ApeWorX Python provider), [Tevm](https://tevm.sh) (`evmts/tevm`), [`tevm-effect`](https://github.com/evmts/tevm-effect), [Stax](https://stack.tevm.sh) (`evmts/stax`), [Tevm Games](https://games.tevm.sh) (`evmts/tevm-games`), and [`evm-client-benchmarks`](https://github.com/evmts/evm-client-benchmarks).

See [The Tevm Stack](./concepts/tevm-stack) for full architecture and ownership details.

## Learn The Runtime Model

- [Runtime Modes](./concepts/runtime-modes)
- [Trusted Mode](./concepts/trusted-mode)
- [Light Mode](./concepts/light-mode)
- [State Fork And Snapshots](./concepts/state-fork-and-snapshots)
- [Method Support By Mode](./concepts/method-support-by-mode)
- [The Tevm Stack](./concepts/tevm-stack)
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
