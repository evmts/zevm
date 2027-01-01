# Changelog

## Unreleased

- Give dev accounts their upstream nonce and code on a fork, with the configured balance. They previously started at nonce 0, so a deployment could target an address that already holds a contract. The first read of a dev account now asks the upstream.
- Keep reading from the upstream after an Engine API forkchoice moves a forked node back to an earlier local block.
- Keep locally mined blocks after a crash with the `flat_lsm` engine. A killed node previously reopened at the last flushed block, up to 128 blocks behind and usually at genesis, without the later blocks, receipts or state.
- Keep dev state overrides such as `anvil_setBalance` when a `flat_lsm` data directory is reopened.
- Trace blocks that ran on dev state overrides correctly. `flat_lsm` returned `NonceMismatch`. `legacy_disk` lost the overrides after a restart.
- Run the KZG point evaluation precompile (`0x0A`) in the browser WASM build. Every valid proof previously failed there and used up the call's gas. The light-client build still lacks it.
- Accept EIP-7702 transactions whose authorization list holds an unusable signature. ZEVM rejected the whole transaction instead of skipping that authorization.
- Return the correct point from BN254 multiplication (`0x07`) for scalars whose second GLV half is negative.
- Deploy contracts of any allowed size on Amsterdam. A 24,576-byte contract needs 37.8 million gas there, but ZEVM rejected every gas limit above 2^24. Gas above that cap now pays for new state (EIP-8037), in native and WASM builds.
- Price Amsterdam transactions with their own base charge, calldata floor, access list costs and authorization costs. Transactions, `eth_call` and `eth_estimateGas` previously paid Osaka intrinsic gas.
- Run eligible local contract batches on Apple GPUs with [experimental Metal execution](./tools/metal/README.md). The block builder uses device gas, status, logs and storage changes, and retries unsupported batches on CPU.
- Keep the data directory and overrides supplied by class getters in `createFullClient`. These settings could previously disappear and leave the node running in memory.
- Reject invalid numeric fork heights, cache sizes and history retention in the JavaScript bindings before JSON encoding can silently select native defaults.
- Export development account storage in slot order for reproducible fixture bytes. Existing v1 files still verify against their original checksums.
- Accept WebAssembly modules compiled in another window in both browser clients and `Uint8Array` checkpoints from another Node.js VM context in `LightClient`.
- Add opt-in [Metal comparisons](./tools/metal/README.md) for local mining and payload previews on Apple silicon. Reuse GPU sessions across growing batches, limit scratch space to the session capacity and overlap GPU work with CPU root computation. Existing CPU builds and configurations are unchanged.
- Keep unrelated contracts' storage slots in the `flat_lsm` read cache when a flush wipes a contract's storage. Previously, one wipe cleared every cached slot.
- Add `--arrival-ms=N` to `bench/cross-client/chain_1000_bench.mjs`. Blocks then arrive at a fixed interval, and the results include queueing latency, start lag, missed deadlines and delivered rate. Runs without the flag are unchanged.
- Speed up JSON-RPC on in-memory development nodes. `eth_call` and `eth_estimateGas` no longer fill about 1,000 unused call frames on each execution, `eth_sendRawTransaction` decodes its payload with the vectorized hex parser, and the first mined block reuses the account trie built at genesis. Responses, state roots and block hashes are unchanged.
- Parse JSON-RPC and Engine API requests without copying unescaped strings. `engine_newPayload` handled full synthetic blocks 3.5% faster in 24 paired runs.
- Recover eight transaction senders at once on x86-64 CPUs with AVX-512 IFMA. Other CPUs and every signature the batch kernel cannot finish use libsecp256k1 as before.
- Use glibc `malloc` as the default allocator of the `zevm` process on glibc Linux. `ZEVM_ALLOCATOR=smp` restores the previous one. A sustained 2,000-block import with 400,000 accounts used less memory and ran faster.

### Windows addon portability

- Use full-width counters and WAL sequences on 32-bit native builds. Keep parallel EVM execution limited to targets with the full Guillotine backend.
- Open `flat_lsm` full nodes on 32-bit native builds, which previously failed with `DataDirUnsupportedMode`. Larger `cacheMb` values, including the 2,048 MiB default, are reduced to 512 MiB there and logged as `fullnode_cache_reduced`.
- Use Winsock for bounded HTTP connections and socket timeouts. Normalize Windows line endings before adapting Guillotine for Zig 0.15.

## 0.3.0

npm `0.2.0` was built from `cb8fb685` and contains only the changes listed under 0.2.0 below. Every change in this section ships on npm for the first time in `0.3.0`, including the full-node work that earlier revisions of this file listed under 0.2.0.

### npm Package
- Add `createFullClient({ datadir, ... })`, a `flat_lsm` full node with Engine API methods enabled.
- `NativeNode` accepts `datadir`, `storageEngine` (`'flat_lsm' | 'legacy_disk'`), `cacheMb`, `historyRetention`, `era1Dir`, `genesisAllocPath`, and `allowEngineMethods`.
- 64-bit native builds execute with Guillotine by default; `win32-ia32-msvc` and WASM keep `guillotine-mini`. Pins move from `guillotine` `884b35d7` to `840f87e6` and `guillotine-mini` `4f409844` to `695bd57a`. The C ABI version stays 1.

### Full Ethereum Execution Client (`flat_lsm`) & Guillotine Default 64-Bit EVM
- Ship the Nethermind-inspired `flat_lsm` full-node storage engine (`--storage-engine flat_lsm --cache-mb <N>`): 12-column `NativeFlatKv` LSM with Bloom filters and leveled background compaction, hashed `FlatDb` state with unfinalized `LayerTree` diff layers and `10,064`-block reverse pre-image history, parallel 16-way `PathTrie` (HalfPath MPT), `DiskChainStore`, and advisory `Prewarmer`.
- Retain a 64-block unfinalized canonical tail in `FlatDb.layers` across periodic flushes (`flushRetainingWindow`) so shallow L1 reorgs execute in O(diff) RAM, and add cryptographically-verified persisted rewind (`rewindPersistedBlock` / FCU-only `beginPersistedRewind` + `rollbackPersistedRewind` with strict finalized-height floor and automatic rollback on validation/ancestry failure) using reverse `.history` pre-images and parallel `PathTrie` `state_root` verification for post-restart reorg recovery.
- Switch the default 64-bit native EVM execution backend from `guillotine-mini` to `evmts/guillotine` (`840f87e6`) with persistent `ReusableEvm` pooling, keeping `guillotine-mini` (`695bd57a`) for 32-bit/WASM targets and opcode-level inspector tracing (`debug_trace*`). Pin `guillotine` in `native-dependencies.json`, `dependency-preflight`, and `ReleaseTuple.guillotineGitRevision`.
- Support full Ethereum Mainnet `eth/69` + `snap/1` streaming state sync (`FlatSnapSink` with zero preimage gap, verified pivot header/body chain, and `DiskHealer`), Engine API V1–V4 (`engine_newPayloadV4`, `engine_forkchoiceUpdatedV4`), and Era1 pre-Merge historical archive import (`--era1-dir`).

### Multi-Chain Comptime Execution Profiles (20 Chains / 35 Networks)
- Add Guillotine-backed comptime execution profiles for 20 EVM chains (35 mainnet and testnet networks) via `--chain <name>`, `--list-chains`, `ChainNode(comptime chain)`, and 8 deduplicated `ExecutionClass` instantiations (`ethereum`, `op_stack`, `polygon`, `monad`, `bsc`, `hyperevm`, `tempo`, `avalanche`) with zero bytes added to `zevm-light.wasm`.
- Enforce strict tracing parity: specialized non-Ethereum execution classes return `error.UnsupportedChainInspector` when an opcode inspector is requested rather than silently falling back to Ethereum rules.

### Observability, Fail-Fast Geth Shadow-Diff, & Agent Tooling (`zevm mcp`)
- Add live fail-fast Geth shadow-diff mode (`--debug-shadow-rpc`, `--debug-shadow-engine`) comparing state roots, receipts, and RPC outputs against a reference Geth node and halting immediately with a structured diff bundle on divergence.
- Add Prometheus metrics (`--metrics-host`, `--metrics-port`), OpenTelemetry OTLP export, per-stage `zevm_telemetry` block execution profiling (including accurate `evmExec` timing inside `guillotine_backend`), Chrome/Perfetto trace export, and the native `zevm mcp` MCP server.

### 4-Layer Formal Verification & Security Hardening
- Expand the 4-layer formal verification stack (`zig build verify-formal`, report committed in `verify/v0.2.0-verification-report.json`): 240 Lean 4.35.0 `ZevmSpec` theorems (including all 55 `ForkchoiceSpec` theorems wired into default `lake build`, 0 `sorry`), 29 Zean Zig-AIR -> Lean 4.35.0 theorems (0 `sorry`), 121 SMT-LIB2 theorems / 201 queries / 90 SHA-256 Zig source-body pins (Bitwuzla + Z3), 35/35 compiled `ReleaseFast` LLVM 20 IR kernel pairs proved equivalent + UB/poison-free, 117 native Zig fuzz targets (`110` `std.testing.fuzz` + `7` `t.fuzz` call sites; `118` entries in `tools/fuzz_ubuntu.sh --list`), and 1,628 audited memory scopes / 43 FFI boundary symbols (`0` issues).
- Harden `FlatDb.ensureKnownTip` (rejecting reads on evicted/unknown tips), enforce fail-closed Era1 ommer ancestry & parent-hash verification, isolate `flat_lsm` `eth_getLogs` strictly onto canonical `DiskChainStore` with bounded in-RAM block retention, restrict legacy post-Cancun header hash fallback strictly to 20-field headers, enforce `ommers_hash` / `transactions_root` / `withdrawals_root` verification on `snap/1` pivot blocks, and eliminate all non-test `unreachable`, `@panic`, `std.debug.print`, and empty `catch {}` in `src/`.

### WASM Size
- `zevm-light.wasm` (`zig build wasm-light`) measures 1,728,391 bytes raw / 461,718 bytes gzip-9 (Zig `ReleaseSmall`, `-Dwasm-opt=false`), or 1,085,203 bytes raw / 451,905 bytes gzip-9 with Binaryen `wasm-opt -Oz` (CI & `release.yml`), with full-node storage, P2P, and multi-chain Guillotine tables comptime-excluded (`light_only_wasm`).

The sections below fix findings from the Rubric B Round 3 review of `77f3998c`.

### Forkchoice Safety & Crash Recovery
- Never lower or clear the finalized block: `NodeRuntime.setEngineFinalityHeads` and `DiskChainStore` keep the stored finalized pointer when a later `forkchoiceUpdated` names an older or zero finalized hash, so the reorg and persisted-rewind floor cannot regress.
- Move canonical head during a deep ancestor backfill only for a `forkchoiceUpdated` that extends the current head with consistent safe/finalized blocks. `newPayload` backfills and reorg backfills validate the whole branch before any canonical pointer moves.
- `node bench/cross-client/chain_1000_bench.mjs --crash-recovery=true` runs the unclean-shutdown case against a real node process: `SIGKILL` after block 300 of the sealed 1,000-block chain, restart, `forkchoiceUpdated` to the pre-crash head. Binary `22c2c6e2…` (`77f3998c`) answers `SYNCING`; binary `a95ed4f8…` (`77116d32`) answers `VALID` in 1.9 s after re-executing 96 blocks.
- Recover from an unclean shutdown without a peer: canonical blocks above the `FlatDb` persisted marker whose state layers were lost are re-executed from `DiskChainStore` on the next `newPayload` or `forkchoiceUpdated`, instead of answering `SYNCING` forever. A reorg after such a restart also clears the stale canonical heights above the new head.
- Make persisted rewind failure-safe: `beginPersistedRewind` rolls back when it fails after a durable step, rollback loads parent headers from disk (multi-block rollback after a cold reopen used to fail with `MissingParentBlock`), and a failed rollback points head at the persisted marker so the node reports only state it holds and heals forward.
- Fix a decoded-block leak and a double free on allocation failure in the rewind snapshot and ancestor walk.
- Refuse to open a `flat_lsm` datadir that belongs to another chain id (`DataDirChainIdMismatch`) or genesis (`DataDirGenesisMismatch`), as the docs state and `legacy_disk` already does. Before, a `--network hoodi` datadir restarted with `--network sepolia` served Hoodi blocks under the Sepolia chain id and reported ready. New datadirs store their chain id; existing datadirs are not modified and keep opening on their own chain.
- Keep a `flat_lsm` datadir openable when the node stops during a `forkchoiceUpdated` that finalizes more than 128 blocks at once, for example after a peer backfill. The finalized pointer used to reach disk before the state it names, and every later start then failed with `FinalizedGapTooLarge`. Such a call now writes head, state and finality in that order. The startup limit is unchanged, and a datadir an earlier build left in that condition is still refused and left untouched.

### Datadir Ownership
- Refuse a second node on one `--datadir`. Two nodes on `legacy_disk`, the default engine, could open the same directory and overwrite each other's commits, so acknowledged blocks were gone after a restart. One node on each engine shared a single `MANIFEST`, after which `flat_lsm` could fail to start with `Corrupt`. Startup now locks `<datadir>/zevm.lock` before it opens a store and fails with `DataDirLocked` while another node holds it. A supervisor that starts the new process before the old one exits must now wait for the exit.

### Historical reads
- Historical queries on a local node now use the actual sender of an impersonated transaction. After a balance, nonce, code or storage override they use the state saved before the next block. These override snapshots live in memory and are lost on restart.

### Amsterdam Execution
- Execute mined Amsterdam transactions with Amsterdam rules on 64-bit native builds. The Guillotine adapter mapped `AMSTERDAM` to Osaka, so with `hardfork: 'amsterdam'`, `'glamsterdam'`, `'bogota'`, or `'hegota'`, `eth_call`, `eth_estimateGas`, and `debug_trace*` followed Amsterdam while mined transactions rejected `SLOTNUM`, `DUPN`, `SWAPN`, and `EXCHANGE` and paid Osaka gas. Amsterdam blocks now run on `guillotine-mini`, serially.
- Emit the `EIP-7708` log for plain ETH transfers and value-bearing calls to overridden precompiles on Amsterdam, on every target including WASM. Balance-only shortcuts skipped the EVM and dropped the log.

### Block Building
- Fix a crash when building a block on `flat_lsm`: `engine_getPayload` computed the preview state root with the request's single-threaded arena, and a block touching 32 or more accounts fans that work out to the thread pool, so workers corrupted the arena (`SIGSEGV` in ReleaseFast, general protection fault in ReleaseSafe). The preview hook now allocates from the node's thread-safe allocator, as the commit path already did; the era1 import hook gets the same change. Binaries `22c2c6e2…` and `a95ed4f8…` both crash within seconds when they build from a gossiped pool; a validating node that never builds is not affected.

### Memory Attribution
- `/metrics` exports `zevm_process_rss_anon_bytes`, `zevm_process_rss_file_bytes`, and `zevm_process_threads` on Linux.
- `ZEVM_HEAP_ACCOUNTING=1` counts the root allocator's live bytes (`zevm_heap_live_bytes`, `zevm_heap_small_live_bytes`, `zevm_heap_small_class_live_bytes`, totals). `ZEVM_ALLOCATOR=c` swaps the root allocator for libc `malloc`. Both are diagnostics and off by default.
- `bench/cross-client/peer_soak.mjs` runs one binary against a steady set of gossiping peers on loopback and judges anonymous resident memory with the pre-declared plateau rule in `soak_stats.mjs`.

### P2P
- Bound each peer's known-transaction set on every insert path (`src/p2p/known_txs.zig`). The announce path added hashes without the 10,000-entry cap the receive path enforced, and with a different allocator.

### JSON-RPC
- `eth_sendRawTransaction` and `eth_sendTransaction` answer `-32000` with a reason (`nonce too low`, `insufficient funds for gas * price + value`, `intrinsic gas too low`, and eight more) for a transaction the sender got wrong, instead of `-32603 Internal error`. Gossiped transactions use the same path: a Mainnet node logged 4,384 error-level `NonceMismatch` lines in 65 minutes before this change.

### Evidence & Provenance
- Log `engine_payload_executed` for every executed block. `capture_mainnet_proof.mjs` (schema v4) derives the final-binary range only from those records, and `verify_mainnet_proof.mjs` checks one record per height against the bundle; for the committed schema-v3 bundle it reports the 18-block final-binary range as not verified.
- `verify_mainnet_proof.mjs` reports one status per claim instead of a single `[PASS]`, and `--release-gate` exits 1 unless final-binary execution, the release binding, and the memory bound are all verified. New checks: the proof's `srcTreeSha256` and `binarySha256` against the tree or binary under release (`--expect-current-tree`, `--expect-binary-sha256`); checkpoints distinct, ascending, and no further apart than an even spread of ten; sampled blocks equal to their bundle rows; strictly increasing timestamps; headline execution counts equal to the checked records. The committed bundle now reads `PASS-WITH-GAPS`: 12 of 5,632 headers are hash-checked, and its `7.18 GiB` memory figure is one sample taken 174 s after process start.
- `capture_mainnet_proof.mjs` writes schema v5: a raw header for every block, and `memory.samples` from the read-only `sample_process_memory.mjs`, which the verifier judges with a four-hour plateau rule.
- `smthrs ci '//...'` runs the evidence tooling tests (`//bench:evidence-tools-test`) and the offline bundle check (`//bench:mainnet-proof-check`).
- `scripts/source-tree-hash.py` hashes every file under `src/`, including the `@embedFile` genesis `.alloc.rlp` inputs, and `--check-embeds` fails when an embedded input is outside the fingerprint.
- `engine_gas_bench.mjs` records `zevmBinarySha256` (it was always `null`: missing `crypto` import and an undefined variable).
- Correct stale Mainnet proof, win-count, fuzz, theorem, SMT, and WASM-size figures in the README, docs, and wiki, and state which binary each benchmark and proof was measured on.

## 0.2.0

### Light Client, WASM, RPC Conformance, & Prague/Osaka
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
