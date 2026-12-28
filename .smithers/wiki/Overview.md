---
title: ZEVM Overview
tags: [overview, index, zevm, smithers]
---

# ZEVM Overview

ZEVM (`evmts/zevm`) is an embeddable Zig Ethereum execution and proof-backed light-client node built on pinned sources of Voltaire (`evmts/voltaire`), full Guillotine (`evmts/guillotine`, default 64-bit native EVM backend), and Guillotine Mini (`evmts/guillotine-mini`, default for 32-bit/WASM and opcode-level inspector tracing). It exposes one shared native core through a CLI binary, a C ABI (`include/zevm.h`), Node-API bindings (`@evmts/zevm` across 11 platforms), and a browser WebAssembly build.

## Runtime Modes

1. **Trusted mode** (`src/node/runtime.zig`): writable local dev and fork node with deterministic dev accounts, mining controls, transaction pool, snapshots, Hardhat `console.log` capture, ExEx event streams, and rebase fork following.
2. **Light mode** (`src/consensus_sync.zig`, `src/light_proof.zig`): proof-backed, consensus-anchored read-only client verifying beacon sync committees and Merkle Patricia Trie proofs before trusting remote RPC data.

Forking is a trusted-mode configuration, not a separate runtime mode.

## Wiki Map

- [[Architecture]]: layered Zig architecture, native dependency pins, and pluggable EVM backend seam
- [[Execution-Engine]]: transaction pipeline, block builder, state database, and hardfork schedule
- [[Fusaka-and-Osaka]]: Osaka/Fusaka EIPs, blob schedules, and Prague/Osaka genesis system contracts
- [[JSON-RPC-and-Engine-API]]: JSON-RPC dispatch, Engine API JWT auth, and Hive `rpc-compat` parity
- [[Beacon-Light-Client]]: sync-committee BLS verification, checkpoints, and MPT state proofs
- [[P2P-Sync]]: multi-peer block download, snap/1 serving and state sync, Engine ancestor backfill
- [[ExEx-and-Rebase-Fork]]: Execution Extensions event streams and upstream-following rebase forks
- [[Formal-Verification-and-Fuzzing]]: 4-layer formal verification (254 `ZevmSpec` + 29 Zean Lean 4 theorems with 0 `sorry`, 121 SMT-LIB2 theorems / 90 SHA-256 pins, 28 LLVM 20 IR kernels), 110k differential fuzz vectors, and 116 native Zig fuzz targets
- [[Native-Bindings-and-Releases]]: C ABI, N-API 11-platform matrix, WASM, and reproducible release tuples
- [[Smithers-Factory-and-Trust]]: Smithers Cloud factory, shared cache trust boundary, Lighthouse backpressure, and MCP auth
- [[Mythical-History]]: clean architectural evolution of ZEVM from initial prototype to native Zig `0.3.0` (`flat_lsm` full client)

## The Tevm Stack

ZEVM sits at the execution-node layer of the Tevm (`evmts/*`) Ethereum stack:

- **Builds on:** Voltaire (`evmts/voltaire`), full Guillotine (`evmts/guillotine`), and Guillotine Mini (`evmts/guillotine-mini`), pinned in `native-dependencies.json`.
- **Powers:** `evmts/ape-zevm` (ApeWorX Python provider), `evmts/tevm` (`https://tevm.sh`), `evmts/tevm-effect`, `evmts/stax` (`https://stack.tevm.sh`), `evmts/tevm-games` (`https://games.tevm.sh`), and `evmts/evm-client-benchmarks`.
- **Contributor CI:** Smithers (`https://smithers.sh/evmts/zevm`) operates CI, backpressure audits, and PR review tooling for maintaining `evmts/zevm` and is not a runtime dependency.

## Live Surfaces

- **Coding Factory:** https://smithers.sh/evmts/zevm
- **Public MCP Server:** https://smithers.sh/evmts/zevm/mcp
- **Documentation & `llms.txt`:** https://zevm.sh/docs and https://zevm.sh/docs/llms.txt
- **Lighthouse Backpressure Audit:** https://zevm.sh/docs/audit/
- **GitHub Mirror:** https://github.com/evmts/zevm
