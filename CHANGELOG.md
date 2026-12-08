# Changelog

## Unreleased

### Storage Lookahead (off by default)
- `--storage-lookahead` (`mode.trusted.storageLookahead`) prefetches, during `flat_lsm` Engine API block import, the storage slots that Guillotine bytecode analysis predicts for upcoming transactions: fixed slots, calldata- and caller-keyed mapping slots, array elements selected by a stored index, and slots behind forwarding proxies and EIP-7702 delegation. Predicted `SSTORE` targets are prefetched too, labelled write or read-write.
- Advisory only: workers call `KvBackend.get` and nothing else. Gas, warm/cold access, receipts, state roots and errors are identical with the flag on or off (`src/node/runtime_lookahead_test.zig` imports the same blocks both ways, including a committed SSTORE-only write, a reverted one and an out-of-gas transaction).
- Bounded: 2 workers, 48 transactions ahead, 24 slots per transaction, 8,192 table entries and 64 plan extractions per block, about 6 MiB allocated once. One physical read per account and slot per block.
- A storage-read observer on `HostAdapter` hands the value an executing read returned to a worker when that value selects further slots and differs from the prefetched one.
- `zevm_storageStats` and `/debug/storage` gain `storageLookahead`: per-source counts of hints issued, real block-cache misses, hints ready before demand, late hints, plus worker CPU, I/O time and importer-thread wait.
- Compiles in only when the pinned Guillotine exports `storage_plan` (`prewarm.lookahead_supported`). At the current pin (`840f87e6`) the feature is compiled out and the flag logs `storage_lookahead_unavailable`; it turns on when `native-dependencies.json` moves to a Guillotine revision that has it. `build.zig` gains two Zig 0.15 staging rewrites that newer Guillotine needs; they match nothing at the current pin. Moving the pin to Guillotine `main` also needs its two new chains (`robinhood`, `robinhood_testnet`) in `src/chains.zig`, which this change does not add.
- No performance claim yet: the matched mainnet payload benchmark has not been run. See [Storage Lookahead](docs/reference/storage-lookahead.mdx).

Fixes found by the Rubric B Round 3 review of `77f3998c`. npm `0.2.0` was published on 2026-12-06 and does not contain them.

### Forkchoice Safety & Crash Recovery
- Never lower or clear the finalized block: `NodeRuntime.setEngineFinalityHeads` and `DiskChainStore` keep the stored finalized pointer when a later `forkchoiceUpdated` names an older or zero finalized hash, so the reorg and persisted-rewind floor cannot regress.
- Move canonical head during a deep ancestor backfill only for a `forkchoiceUpdated` that extends the current head with consistent safe/finalized blocks. `newPayload` backfills and reorg backfills validate the whole branch before any canonical pointer moves.
- `node bench/cross-client/chain_1000_bench.mjs --crash-recovery=true` runs the unclean-shutdown case against a real node process: `SIGKILL` after block 300 of the sealed 1,000-block chain, restart, `forkchoiceUpdated` to the pre-crash head. Binary `22c2c6e2…` (`77f3998c`) answers `SYNCING`; binary `a95ed4f8…` (`77116d32`) answers `VALID` in 1.9 s after re-executing 96 blocks.
- Recover from an unclean shutdown without a peer: canonical blocks above the `FlatDb` persisted marker whose state layers were lost are re-executed from `DiskChainStore` on the next `newPayload` or `forkchoiceUpdated`, instead of answering `SYNCING` forever. A reorg after such a restart also clears the stale canonical heights above the new head.
- Make persisted rewind failure-safe: `beginPersistedRewind` rolls back when it fails after a durable step, rollback loads parent headers from disk (multi-block rollback after a cold reopen used to fail with `MissingParentBlock`), and a failed rollback points head at the persisted marker so the node reports only state it holds and heals forward.
- Fix a decoded-block leak and a double free on allocation failure in the rewind snapshot and ancestor walk.

### Receipts Root
- Compute the receipts root incrementally. `buildBlockWithOptions` and Engine API import feed each receipt to `ReceiptRootStream` (`src/receipt_root_stream.zig`) when its transaction is accepted, in canonical order, instead of encoding and hashing every receipt after the last transaction. The root and logs bloom are byte-identical to `computeReceiptsRoot` and `aggregateLogsBloom`; Debug builds assert that on every block.
- Engine API imports of 32 or more transactions hash receipts on one long-lived worker thread while later transactions execute. The queue is bounded, an invalid payload cancels the stream before the import returns, and the root is finished and compared with the header before the payload reports `VALID`. `NodeRuntime.receipt_root_strategy` selects `whole_block`, `inline_stream`, or `overlapped` (default).
- `src/ordered_trie.zig` adds a streaming Merkle Patricia Trie builder for ascending keys and an `RLP(index)` adapter that holds value 0 until its key `0x80` sorts (after indexes 1..127).
- `zig build bench-receipt-root -- --compare | --mainnet <jsonl> | --engine` compares whole-block, inline, worker-overlapped, and end-of-block parallel hashing. `bench/receipt-root/fetch_mainnet_receipts.mjs` captures real receipts with their header roots.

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

### Light Client, WASM, RPC Conformance, & Prague/Osaka
- Add `zevm-light.wasm`, a light-client-only browser reactor (`zig build wasm-light`): 1,728,391 bytes raw / 461,718 bytes gzip-9 (Zig `ReleaseSmall`, `-Dwasm-opt=false`), or 1,085,203 bytes raw / 451,905 bytes gzip-9 with Binaryen `wasm-opt -Oz` (CI & `release.yml`), with full-node storage, P2P, and multi-chain Guillotine tables comptime-excluded (`light_only_wasm`).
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
