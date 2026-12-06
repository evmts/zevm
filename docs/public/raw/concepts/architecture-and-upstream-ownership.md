ZEVM is an integration shell. It does not re-own upstream execution internals.

## Layered Composition

ZEVM composes upstream layers and keeps ownership boundaries explicit:

| Layer | Primary owner | Role in ZEVM |
| --- | --- | --- |
| Execution foundations | `voltaire` | Ethereum primitives, `StateBackend` vtable, `JournaledState`/snapshot foundations, fork backend, DAO constants, and cryptographic primitives |
| Native 64-bit EVM engine | `guillotine` | Default high-performance 64-bit native EVM backend (EIP-161 `consensus_touched`, bytecode fusion, dispatch) |
| Portable / tracing EVM engine | `guillotine-mini` | 32-bit/WASM default interpreter, opcode-level inspector tracing (`debug_trace*`), and `eth_simulateV1` transfer tracing |
| Full-node storage & sync | ZEVM (`src/flat/`, `src/pathtrie/`, `src/lsm/`, `src/chainstore/`, `src/snapsync/`, `src/era/`, `src/prewarm/`) | Nethermind-inspired 12-column pure-Zig LSM (`NativeFlatKv`), hashed `FlatDB` + `LayerTree`, HalfPath on-disk `PathTrie`, `DiskChainStore`, `FlatSnapSink`, `Era1`, and advisory `Prewarmer` — enforced OS-free by `arch-purity-check` and 0-byte excluded from `zevm-light.wasm` |
| Host adapter bridge | ZEVM composition over upstream APIs | Bridges ZEVM JSON-RPC/Engine/runtime context into upstream host/execution interfaces and maps results back into ZEVM method contracts |
| Product/runtime shell | ZEVM | CLI/config, mode selection, lifecycle, HTTP/WS JSON-RPC & JWT Engine API transport/dispatch, devp2p (`eth/69`, `eth/68`, `snap/1`), mode gating, checkpoint wiring, and canonical `zevm_*` controls |

## Ownership Boundary

Voltaire owns execution primitives and shared Ethereum foundations, including:

- JSON-RPC types
- state manager, journal, and snapshot foundations
- fork backend and blockchain data structures
- cryptographic and execution-layer primitives

`guillotine` owns:

- default 64-bit native EVM execution engine (`-Devm-backend=guillotine`)
- bytecode fusion, dispatch scheduling, and EIP-161 `consensus_touched` semantics

`guillotine-mini` owns:

- 32-bit/WASM default EVM interpreter (`-Devm-backend=guillotine-mini`)
- execution host integration
- opcode-level inspector tracing substrate (`debug_trace*`, `eth_simulateV1`)

ZEVM owns product-surface composition and runtime operations, including:

- CLI/config parsing and mode selection
- runtime composition and lifecycle
- HTTP JSON-RPC transport and dispatch
- mode-aware routing and gating
- checkpoint wiring and light readiness reporting
- canonical naming for ZEVM nonstandard controls (`zevm_*`)

Execution internals remain upstream-owned: ZEVM composes these components but does not re-specify or override EVM/state-transition semantics, proof-generation internals, or interpreter behavior.
Behavior changes or defects in those internals are owned by upstream projects; ZEVM owns integration behavior at the product/runtime shell boundary.

## Contract Boundary

- ZEVM concept docs define mode boundaries and selector behavior
- JSON-RPC reference pages define exact method-level contracts
- trusted compatibility aliases (`anvil_*`, selected `hardhat_*`, selected `evm_*`) are compatibility inputs, not canonical naming

## Where To Go Next

- Concept: [The Tevm Stack](./tevm-stack)
- Concept: [Runtime Modes](./runtime-modes)
- Concept: [Method Support By Mode](./method-support-by-mode)
- Quickstart: [Run Trusted Mode](../quickstart/run-trusted-mode)
- Reference: [JSON-RPC Overview](../reference/json-rpc/overview)
