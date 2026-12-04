# Changelog

## Unreleased

- Add `zevm-light.wasm`, a light-client-only browser reactor (`zig build wasm-light`): 1,110,492
  bytes raw, 463,145 gzip, 367,795 brotli, down from 3,064,148 / 829,450 / 622,684 for the
  combined reactor it replaces as `createWasmLightClient`'s default. The `light_only_wasm` build
  option comptime-removes trusted mode. `zevm.wasm` shrinks to 1,847,838 / 750,127 / 586,016:
  `wasm` and `wasm-light` run Binaryen `wasm-opt -Oz` when it is on `PATH`, minus single-caller
  inlining and `remove-unused-brs`, which slowed the 200k-iteration `eth_call` loop from 2.9 ms
  to 7.2 ms in V8. libsecp256k1 uses the 10x26 field on WASM (133 KiB to 30 KiB of code; sender
  recovery 2x faster), links no libc `printf`, and the browser roots discard `std.log` records
  the loader never showed. Fix `zig build wasm-opt`, which passed `-o<path>` as one argument
  that Binaryen rejects.
- Shrink the browser reactor's embedded tables. libsecp256k1 uses `ECMULT_WINDOW_SIZE=10`
  on WASM (32 KiB instead of 1 MiB; override with `-Dwasm-ecmult-window`), and blob and cell
  KZG proof verification builds verify-only settings from 9,312 bytes of the ceremony file
  instead of loading all 399,456 bytes and the FK20 proving tables. Native builds are unchanged.
  `zig build wasm-opt` also writes `zevm.opt.wasm` through an optional Binaryen `-Oz` pass.
- Light mode serves `eth_subscribe` and `eth_unsubscribe` over WebSocket for `newHeads` and
  `logs`. Each notification is built from data authenticated against a Beacon-verified
  block hash. `newPendingTransactions` returns `-32010` in light mode, which has no
  transaction pool. Valid light subscription requests previously returned `-32010`.
- A native light node follows the verified head in the background once per slot and
  recovers from `status = "error"` without a restart: it re-syncs from the last verified
  finalized checkpoint with bounded exponential backoff (1 to 60 seconds).
- `--consensus-rpc-url` and `--execution-rpc-url` each accept a comma-separated fallback
  list of up to 8 URLs. A failed or unverifiable response moves the request to the next
  URL. Every response is verified.
- Light mode answers `eth_feeHistory` from parent-hash-verified headers and
  receipt-verified rewards, for up to 64 blocks. It previously returned `-32010`.
- The light-mode docs now state that each verified finalized checkpoint is written
  atomically to `checkpointDir/checkpoint` and that a restart resumes from it.
- Omit `totalDifficulty` from block responses to match the execution-apis `Block`
  schema. Hive `ethereum/rpc-compat` requires an exact match and failed 11 block
  transcripts on the extra field. The external verifier now signs its Engine API
  `engine_forkchoiceUpdatedV3` request with the default JWT secret.
- Record each Hardhat `console.log` call once when `eth_sendTransaction` omits `gas`.
  The gas estimate it ran first recorded every call a second time. The internal gas
  estimates of `eth_signTransaction` and `eth_createAccessList` now record nothing, so
  their calls no longer surface in the next `tevm_drainConsoleLogs`.
- Install the canonical EIP-4788, EIP-2935, EIP-7002, and EIP-7251 system contract
  bytecode (nonce 1, empty storage) in every node-owned local/dev genesis. Mining a
  Prague or Osaka block on a dev or mainnet-configured chain previously failed with
  `MissingSystemContractCode`. Explicit `--genesis` files and forked state remain
  unchanged, and Prague/Osaka blocks without system contract code remain invalid.
  **The devnet genesis state root and block hash change.**
- Populate `requests_hash` directly on mined Prague/Osaka `BlockHeader`s and execute
  canonical EIP-4788 and EIP-2935 bytecode via `SYSTEM_ADDRESS` when deployed.

## 0.1.0

- Report `0.1.0` from the native `version()` export; it reported `0.0.0`. `npm-smoke` now fails when the addon and package versions differ.
- Add npm metadata to `@evmts/zevm`: repository, homepage, bugs, keywords, and `engines.node >= 22.12.0`, the first Node 22 release that loads this ES module through `require()`.
- Ship the repository `LICENSE` in the main and platform packages.
- Add `npm run verify:release`, which checks that the package, platform packages, optional dependencies, `build.zig.zon`, the native version, and an optional `v<version>` tag agree. `publish:all` runs it first.
- `publish:all` lists every platform package without a staged addon, publishes prereleases under their prerelease dist-tag instead of `latest`, and adds `--provenance` in GitHub Actions.
- Always return canonical `difficulty` and `totalDifficulty` quantities in block responses, including zero-valued dev blocks.
- Embed the execution node through the C ABI and JavaScript Node-API bindings.
- Execute using adjacent Voltaire and Guillotine Mini sources, with immutable CI pins.
- Support serialized native JSON-RPC, fork state resolution, deployment, state editing,
  mining, receipts, filters, and bounded opcode tracing for the TEVM host.
- Remove the EthereumJS implementation and all owned TypeScript source.
- Preserve constructor output and structured execution failure diagnostics.

This is a breaking replacement for the old EthereumJS re-export package.
