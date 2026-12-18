ZEVM is a high-performance, embeddable Ethereum execution and light client written in Zig (`0.15.2`), part of the **Tevm** Ethereum stack. One native Zig core runs as an **Ethereum Full Node**, a **Trustless Light Client**, a **Local Dev / Fork Node**, an 11-platform Node-API addon (`@evmts/zevm`), a browser WebAssembly reactor, a C library (`libzevm`), and a Zig library.

<nav class="zevm-paths" aria-label="Quickstart">
  <a href="/docs/quickstart/installation/">Install ZEVM</a>
  <a href="/docs/quickstart/run-trusted-mode/">Start a dev node</a>
  <a href="/docs/quickstart/run-light-mode/">Run a light client</a>
</nav>

![ZEVM Architecture: Full Node, Trustless Light Client, and Local Dev / Fork / Embedded](/docs/diagrams/architecture-3-modes.svg)

ZEVM serves **three primary operating profiles** (selected via CLI `--mode trusted | light` plus full-node network/Engine/P2P flags):

- **Ethereum Full Node** (`--mode trusted` default + `--network mainnet|sepolia|hoodi`, `--storage-engine flat_lsm`, Engine API v1–v5, devp2p `eth/69` / `eth/68` / `snap/1`): powered by full **Guillotine** on 64-bit native hosts, Nethermind-inspired `FlatDB` + `LayerTree`, HalfPath on-disk `PathTrie`, 12-column pure-Zig `NativeFlatKv` LSM with lock-free background compaction, 16-way zero-compaction L4 `BulkShardWriter`, 32-worker strict bottom-up `DiskHealer`, `Era1` pre-Merge import, Prometheus/OTel observability, live Geth fail-fast shadow-diff mode, and `zevm mcp`.
- **Trustless Light Client** (`--mode light`): Helios-class read-only, proof-backed, consensus-anchored client verifying BLS sync committees and EIP-1186 MPT proofs, with **0 bytes** of full-node code compiled into `zevm-light.wasm` (`441 KiB` gzip).
- **Local Dev / Fork / Embedded Node** (`--mode trusted`): Anvil/Hardhat/Tevm-compatible local devnet and upstream `--fork-url` / `--fork-follow` node (`2.45 ms` CLI cold start), plus `@evmts/zevm`, `libzevm`, `ape-zevm`, and Zig `ExEx`.

## Verified Confidence & Performance Highlights

| Pillar | Verified Status | Details |
| --- | --- | --- |
| **Ethereum Conformance** | **37,724 / 37,724 (100%)** Cancun + Prague `GeneralStateTests` · **18,444 / 18,444 (100%)** `zig build verify` external fixtures | Plus `DifficultyTests` (18,598), `TransactionTests` (2,966), `BlockchainTests` (1,142), `EOFTests` (343), `RLPTests` (55), `TrieTests` (25), `ABITests` (2) |
| **Live Ethereum Mainnet Sync** | **436.5M accounts synced** (`501 GiB` disk) · **5,632 consecutive canonical blocks** (`#26575620..#26581251`, 12/12 header checkpoints) · up to `177.4 MGas/s` live tip | Paired live with `Lighthouse/v8.3.3` (`is_syncing: false`, `is_optimistic: false`, `el_offline: false`, `sync_distance: 0`). Memory: `7.18 GiB` RSS 174 s after a restart; an earlier long-running build peaked at `20.34 GiB` `VmHWM` — verify via `verify_mainnet_proof.mjs --online` |
| **Multi-Chain Profiles (20 Chains / 35 Networks)** | Zero-cost comptime EVM execution profiles (`--chain`, `--list-chains`, `ChainNode(.monad)`) across 20 Guillotine chains | 8 deduplicated `ExecutionClass` instantiations (`14.8 MB` CLI, **0 bytes** in `zevm-light.wasm`) — see [Multi-Chain Execution Profiles](./concepts/multi-chain) |
| **Full-Node Benchmarks vs Nethermind, Reth & Geth** | **634.2 MGas/s** 12-workload geomean (**1.18×** Nethermind, **1.12×** Geth, `0.56×` Reth `1,126.5`) · **25.13 s** 1,000-block mixed workload, 4th of 4 clients (`666.3 MiB` kernel `VmHWM`, lowest of 4) | Beats both Nethermind & Geth on **8/12** Engine API `newPayloadV3` workloads and **4/5** RPC methods (`91,273 RPS` `eth_chainId` #1), and Reth on 0/12, plus **#1 Warm-OS restart (`187.5 ms`)**; commit `77116d32` — see [Benchmarks](./reference/benchmarks) |
| **4-Layer Formal Verification** | **283 Lean 4 theorems** (254 `ZevmSpec` + 29 Zean, 0 `sorry`) · **121 SMT-LIB2 theorems** (201 Bitwuzla+Z3 queries, 90 SHA-256 pins) · **35/35 LLVM 20 IR kernel pairs PROVED** | Run with `zig build verify-formal` (report in `verify/verification-report-77116d32.json`) — see [Formal Verification And Fuzzing](./concepts/formal-verification-and-fuzzing) |
| **Fuzzing & Havoc** | **117 native `std.testing.fuzz` targets** + **348,464** multi-threaded havoc iterations (0 crashes/leaks) | Leak-checked under `std.testing.allocator` + Linux LLVM coverage-guided `--fuzz` |

> ZEVM is under active development. Osaka state fixtures and Hive `engine`/`consensus` simulators are not yet wired into CI. Check [ZEVM release notes](https://github.com/evmts/zevm/releases) and [Lighthouse Backpressure Audit](https://zevm.sh/docs/audit/) for live status.

## Choose Your Path

| I want to... | Start here |
| --- | --- |
| **Run an Ethereum Full Node** (Mainnet/Sepolia/Hoodi, `flat_lsm`, Lighthouse/Prysm/Lodestar, `snap/1`) | [Run A Full Node](./quickstart/run-full-node) |
| Understand the Full Node architecture (`FlatDB`, `PathTrie`, `NativeFlatKv`, `DiskHealer`) | [Full Node Architecture](./concepts/full-node) · [Storage And Sync Architecture](./concepts/storage-and-sync) |
| Monitor with Prometheus/Grafana/Perfetto/OTel or run **Live Geth Shadow-Diff** | [Observability, Tracing & Shadow Diff](./quickstart/observability-and-shadow-diff) |
| Connect AI agents via **`zevm mcp`** (10 tools, 6 resources) & `skills/zevm/SKILL.md` | [Native MCP Server & Agent Skill](./quickstart/mcp-and-agent-skill) |
| Configure every full-node CLI flag, JSON key, and environment variable | [Full-Node Configuration](./reference/configuration/full-node) |
| Install from npm (`@evmts/zevm`) or build the `zevm` CLI from source | [Installation](./quickstart/installation) |
| Run the proof-backed, consensus-anchored Trustless Light Client | [Run Light Mode](./quickstart/run-light-mode) |
| Start a local Anvil/Hardhat-compatible dev node or upstream fork | [Run Trusted Mode](./quickstart/run-trusted-mode) · [Forked Dev Node](./quickstart/forked-dev-node) |
| Compare Engine API, cold-restart, RPC, and subsystem benchmarks vs Nethermind/Reth/Geth | [Benchmarks](./reference/benchmarks) |
| Inspect 4-layer Lean/SMT/LLVM-IR/Zean proofs and 117 fuzz targets | [Formal Verification And Fuzzing](./concepts/formal-verification-and-fuzzing) |
| View live Uphill Lighthouse scores across all 7 categories | [Lighthouse Backpressure Audit](https://zevm.sh/docs/audit/) |
| Inspect interactive Changeset Review artifacts (ZEVM + Guillotine showcase) | [Changeset Review Artifact](./reference/changeset-review) |
| See how ZEVM fits with Voltaire, Guillotine, `ape-zevm`, Tevm, and Stax | [The Tevm Stack](./concepts/tevm-stack) |
| Fix full-node sync, JWT, startup, configuration, or RPC issues | [Troubleshooting](./quickstart/troubleshooting) |

## Full-Node Sync & Execution At A Glance

ZEVM's `snap/1` streaming sync downloads state across 16 parallel nibble shards (`0x0..0xf`), builds on-disk `PathTrie` nodes straight into level-4 SSTables via `BulkShardWriter`, and converges to exact pivot state-root parity with a barrier-free 32-worker strict bottom-up `DiskHealer`:

![ZEVM snap/1 Streaming Sync and 32-Worker DiskHealer Pipeline](/docs/diagrams/snap-sync-pipeline.gif)

## Current Public Contract & Installation

For normative scope and operator contracts, route to canonical sources instead of restated checklists:

- product/runtime and JSON-RPC contract boundaries: [Canonical Specs](./reference/canonical-specs)
- startup/config precedence and operator contract: [Configuration Overview](./reference/configuration/overview) · [Full-Node Configuration](./reference/configuration/full-node)
- deferred-surface promotion and boundary/graduation criteria: [Specs And Process](./reference/specs-and-process#deferred-surface-promotion-and-phase-1-boundary-and-graduation-criteria)

The CLI is source-built: [Installation](./quickstart/installation) builds it with one command (`bash tools/build.sh -Doptimize=ReleaseFast`). The release workflow publishes the `@evmts/zevm` npm package (Node-API addons for 11 platforms and browser WebAssembly modules) and release metadata; it publishes no CLI binaries, C ABI libraries, or container images. For release/build metadata routing, see [Release Metadata And Behavior Deltas](#release-metadata-and-behavior-deltas).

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

- [Full Node Architecture](./concepts/full-node)
- [Runtime Modes](./concepts/runtime-modes)
- [Storage And Sync Architecture](./concepts/storage-and-sync)
- [P2P Sync](./concepts/p2p-sync)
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

- [Configuration Overview](./reference/configuration/overview)
- [Full-Node Configuration](./reference/configuration/full-node)
- [Trusted-Mode Configuration](./reference/configuration/trusted-mode)
- [Light-Mode Configuration](./reference/configuration/light-mode)
- [JSON-RPC Overview](./reference/json-rpc/overview)
- [Core Reads](./reference/json-rpc/core-reads)
- [Managed Dev Wallet (Trusted Mode)](./reference/json-rpc/managed-dev-wallet)
- [Simulation](./reference/json-rpc/simulation)
- [Transactions And Mining](./reference/json-rpc/transactions-and-mining)
- [Blocks, Receipts, And Logs](./reference/json-rpc/blocks-receipts-and-logs)
- [ZEVM Controls](./reference/json-rpc/dev-controls)
- [Verified Light-Mode Reads](./reference/json-rpc/verified-light-mode-reads)
- [Unsupported And Deferred](./reference/json-rpc/unsupported-and-deferred)
