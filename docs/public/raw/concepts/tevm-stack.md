ZEVM sits at the execution-node layer of the **Tevm (`evmts/*`)** Ethereum stack: it composes pinned native primitives and EVM engines underneath, and serves CLI operators, language plugins, TypeScript runtimes, and full-stack apps above.

```text
  App Frameworks & Apps
    Stax (stack.tevm.sh)  ·  Tevm Games (games.tevm.sh)
                          │
  Execution Nodes & Language Plugins
    ZEVM (zevm.sh)  ◄───  ape-zevm (Python/Ape)  ·  Tevm (tevm.sh)  ·  tevm-effect
                          │
  EVM Engines (src/evm_backend.zig)
    Guillotine (64-bit native default)  ·  guillotine-mini (32-bit/WASM & opcode tracing)
                          │
  Primitives & Cryptography
    Voltaire (voltaire.tevm.sh)
```

## What ZEVM Builds On

All three upstream native repositories are pinned by immutable 40-hex commit SHAs in [`native-dependencies.json`](https://github.com/evmts/zevm/blob/main/native-dependencies.json) and provisioned into `.deps/` by `tools/checkout-native.sh`:

| Project | Role inside ZEVM |
| --- | --- |
| **[Voltaire](https://voltaire.tevm.sh)** ([`evmts/voltaire`](https://github.com/evmts/voltaire)) | Ethereum primitives, `StateBackend` vtable, `JournaledState` / snapshot foundations, fork backend, RLP/ABI codecs, DAO constants, and native cryptography (Keccak, secp256k1, BLS12-381, BN254, KZG) |
| **[Guillotine](https://guillotine.tevm.sh)** ([`evmts/guillotine`](https://github.com/evmts/guillotine)) | High-performance Zig EVM engine embedded as ZEVM's default 64-bit native execution backend (`-Devm-backend=guillotine`, bytecode fusion, dispatch, EIP-161 `consensus_touched`) |
| **[guillotine-mini](https://mini.tevm.sh)** ([`evmts/guillotine-mini`](https://github.com/evmts/guillotine-mini)) | Spec-first minimal Zig reference EVM embedded as ZEVM's default backend for 32-bit/WASM builds (`zevm.wasm`, `zevm-light.wasm`), opcode-level inspector tracing (`debug_trace*`), and `eth_simulateV1` transfer tracing |

See [Architecture And Upstream Ownership](./architecture-and-upstream-ownership) for the exact ownership boundary between ZEVM and these three upstream repositories.

## What Builds On ZEVM

| Project | Layer | Integration with ZEVM |
| --- | --- | --- |
| **[`ape-zevm`](https://github.com/evmts/ape-zevm)** | Python / ApeWorX provider | Manages local and forked `zevm` processes for Ape contracts and tests with pooled HTTP JSON-RPC, snapshots, state/time controls, `flat_lsm` persistence, and observability options |
| **[Tevm](https://tevm.sh)** ([`evmts/tevm`](https://github.com/evmts/tevm)) | TypeScript Ethereum node | Runs in Browser, Bun, Deno, and Node.js; consumes `@evmts/zevm` (`NativeNode` and `@evmts/zevm/browser` WASM) as its native execution backend |
| **[`tevm-effect`](https://github.com/evmts/tevm-effect)** | Effect-native TypeScript | Effect-TS Ethereum node and services powered by ZEVM (`flat_lsm`) and Voltaire |
| **[Stax](https://stack.tevm.sh)** ([`evmts/stax`](https://github.com/evmts/stax)) | App framework & wallet browser | Local-first, agentic full-stack Ethereum framework, Simulator Studio, and trustless wallet browser built on the Tevm stack |
| **[Tevm Games](https://games.tevm.sh)** ([`evmts/tevm-games`](https://github.com/evmts/tevm-games)) | Flagship app | Local-first browser arcade with Zig games and verifiable state channels on Base |

## Cross-Client Benchmarks

Full-client Ethereum benchmarking across Geth, Reth, Nethermind, Besu, Erigon, Ethrex, and ZEVM lives alongside the stack in:

- [`evmts/evm-client-benchmarks`](https://github.com/evmts/evm-client-benchmarks) — full-client cross-client benchmark harness and published results
- [`evmts/benchmark-methodology`](https://github.com/evmts/benchmark-methodology) — shared methodology and fairness disclosures

ZEVM's in-repo Engine API, cold-restart, and subsystem benchmarks are summarized in [Benchmarks](../reference/benchmarks).

## Contributor Tooling (Not A Runtime Dependency)

Development, cached incremental CI, Uphill backpressure audits, and PR review artifacts for `evmts/zevm` run on [Smithers](https://smithers.sh/evmts/zevm) (`docs/reference/smithers-factory`). Smithers is contributor/CI tooling for maintaining the repository and is not a runtime dependency for operating or embedding ZEVM.

## Related Pages

- [Architecture And Upstream Ownership](./architecture-and-upstream-ownership)
- [Storage And Sync Architecture](./storage-and-sync)
- [Installation](../quickstart/installation)
- [Benchmarks](../reference/benchmarks)
