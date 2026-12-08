ZEVM applies the same 4-layer formal verification, coverage-guided fuzzing, and multi-threaded havoc testing discipline used in **Guillotine** across its full-node storage engine (`FlatDB`, `PathTrie`, `NativeFlatKv`, `DiskChainStore`), consensus rules, pre-Merge/DAO transitions, P2P `eth/69` + `snap/1` wire layers, and EVM execution host. Machine-verifiable release evidence and tool versions are committed in [`verify/verification-report-77116d32.json`](https://github.com/evmts/zevm/blob/main/verify/verification-report-77116d32.json).

Run the entire 4-layer formal verification stack with one command:

```bash
zig build verify-formal
```

## 4-Layer Formal Verification Stack

| Layer | Engine & Location | Scope Verified | Verified v0.2.0 Result |
| --- | --- | --- | --- |
| **1. Lean 4 Specification** | `spec/lean/ZevmSpec/` (`lake build`, Lean `4.35.0`) | Consensus math (53), Forkchoice (69, including finality monotonicity over any Engine API call sequence; wired into default `lake build` & `Audit.lean`), single-frame EVM/MODEXP/CLZ (41), FlatDB/LayerTree/History (24), P2P `eth/69`/ForkId/SnapSync (22), PathTrie/HalfPath/EIP-1186 (18), LSM Bloom/WAL (16), RLP/tx encoding (11) | **254 theorems**, 0 `sorry`, 0 custom axioms (`#print axioms` audited) + **110,000 Zig↔Lean differential vectors** (0 divergences) |
| **2. Bit-Precise Dual-Solver SMT-LIB2** | `verify/smt/run_smt_suite.py` + `verify/smt/model_pins.json` | EIP-1559, EIP-4844/7918 blob fees, EIP-7623 calldata floor, FlatDB/History, PathTrie/HalfPath, LSM Bloom/WAL/Compaction, DiskChainStore reorg sweep, Pre-Merge/DAO, P2P `eth/69`/ForkId, Era1 e2store, TxPool ordering, Engine API framing | **121 theorems** (**201 / 201** queries = 121 theorem proofs + 80 vacuity checks) PASS on **Bitwuzla `0.11.1` / Z3 `5.4.1`**; **90 SHA-256 Zig source-body pins** guard against spec drift |
| **3. Compiled `ReleaseFast` LLVM 20 IR** | `verify/llvm/llvm_ir_verify.py` + `verify/zig/verify_exports.zig` | Real ZEVM production kernels (`70` `export fn`s) compiled at `-OReleaseFast` to LLVM 20 SSA IR — poison/UB-freedom + bit-exact equivalence against formal specs | **35 / 35 kernel pairs PROVED** (equivalence + UB/poison-free) on **Bitwuzla** |
| **4. Zean Zig-AIR → Lean 4** | `verify/zean/` + `verify/lean/ZevmZean/` (`okcontract/zean`, Lean `4.35.0`) | Direct operational-semantics proofs over lowered Zig-AIR instructions (`Compiler.ZigAir.Scalar`) for ZEVM client programs (`ClientOps/Proofs.lean`: 8 public theorems + 21 private helpers) | **29 declarations (8 public theorems)**, 0 `sorry`, 0 custom axioms (`#print axioms` audited) |

### Formal Scope Boundary

- **Formally proved**: Pure mathematical, consensus-rule, fee/difficulty, RLP/E2Store framing, `FlatDb` layer/history indexing, `PathTrie` nibble/HP encoding, `NativeFlatKv` LSM block/bloom/compaction, txpool ordering, and Engine API framing kernels across the four layers above (bound by 90 SHA-256 source pins and 35 compiled LLVM 20 IR pairs).
- **Verified by differential, live-network, and allocator-leak suites**: Stateful EVM opcode/precompile execution via upstream `evmts/guillotine` (64-bit default) and `evmts/guillotine-mini` (32-bit/WASM + tracing), live Ethereum Mainnet block execution against Lighthouse CL, Geth differential state-root/receipt-root equivalence, P2P snap-sync and devp2p networking, and full memory-leak freedom across **2,428+ `ReleaseSafe` tests** under `std.testing.allocator` plus **1,630 audited memory scopes / 43 FFI boundary symbols** in `MEMORY.md` (`0` issues).

Individual layers can also be run directly:

```bash
zig build verify-lean
zig build diff-fuzz-lean -Doptimize=ReleaseSafe
zig build verify-smt
zig build verify-ir
zig build verify-zean
python3 scripts/check-memory-audit.py --stats
```

## 117 Native Fuzz Targets & Multi-Threaded Havoc Campaign

ZEVM ships **117 native Zig fuzz targets** (`110` `std.testing.fuzz` + `7` `t.fuzz` call sites: `114` in `src/` + `3` in `tools/`; `118` entries listed by `tools/fuzz_ubuntu.sh --list`) across `src/fuzz/`, `src/safety_rpc_fuzz_test.zig`, and `tools/c_abi_fuzz_test.zig` covering:

- **Full-node storage & trie**: `FlatDB` + `LayerTree` + reverse history differential parity against Voltaire `StateManager`, `PathTrie` HalfPath + EIP-1186 proofs, `NativeFlatKv` 12-column LSM (WAL crash/truncation, SSTable v2 binary search, Bloom zero-false-negatives, leveled compaction, chunked `deleteRange`, `pin()` snapshots), `DiskChainStore` reorgs & `BLOCKHASH` window.
- **Sync, P2P & archives**: `Era1` e2store TLV & Snappy decoding, `FlatSnapSink` range verification & pivot adoption, `eth/69` `Status69` / `BlockRangeUpdate`, EIP-2124 `ForkId`, RLPx framing, pre-Merge difficulty & EIP-779 DAO transition.
- **Execution, RPC, Light Client & C ABI**: EVM & transaction processing, KZG blobs, JSON-RPC / Engine API payload validation, beacon sync-committee light proofs, CLI/config/genesis parsers, and public C ABI boundaries.

```bash
# Deterministic corpus + property suite under std.testing.allocator leak checks
zig build fuzz -Doptimize=ReleaseSafe
zig build fuzz -Dfuzz-filter="flat"

# Multi-threaded leak-checked havoc campaign (verified at 348,464 iters, 0 crashes/leaks)
zig build fuzz-campaign -Doptimize=ReleaseSafe -- --iters 5000 --threads 4

# Linux LLVM coverage-guided --fuzz across all targets
./tools/fuzz_ubuntu.sh --optimize ReleaseSafe --seconds 30 --jobs 8
```

## Official Ethereum Conformance Suites

| Suite | Command | Verified Result | Notes |
| --- | --- | ---: | --- |
| `GeneralStateTests` (Cancun + Prague) | `zig build verify-latest-state -Doptimize=ReleaseFast` | **37,724 / 37,724 (100%)** | 19,732 Cancun + 17,992 Prague; per-category floors in `tools/latest_fork_state_baseline.json` |
| `external-verify` (Legacy Frontier–Cancun, EEST, RLP, Hive `rpc-compat`) | `zig build verify -Doptimize=ReleaseFast` | **18,444 / 18,444 (100%)** | 0 failed, 0 quarantined, 5.98 s, 70 MiB max RSS |
| `DifficultyTests` | `zig build difficulty-tests` | **18,598 / 18,598 (100%)** | Frontier through GrayGlacier |
| `TransactionTests` | `zig build transaction-tests` | **2,966 / 2,966 (100%)** | All pinned vectors |
| `BlockchainTests` | `zig build blockchain-tests` | **1,142 / 1,142 (100%)** | Merge–Prague `NoProof` (`Ethash` PoW, `*To*` transitions, and Osaka classified out of scope) |
| `EOFTests` | `zig build eof-tests` | **343 / 343 (100%)** | Static EOF1 container/stack validation |
| `RLPTests` / `TrieTests` / `ABITests` | `zig build verify-fast -Doptimize=ReleaseSafe` | **55 / 25 / 2 (100%)** | `ABITests` has 1 documented exclusion (`GithubWikiTest`: `uint32[]`/`bytes10`) |
| Light WASM Isolation | `zig build wasm-light` | **0 full-node symbols** | Full-node storage/P2P comptime-excluded from `zevm-light.wasm` |

## Related Pages

- [Benchmarks](../reference/benchmarks)
- [Storage And Sync Architecture](./storage-and-sync)
- [CI And Release Gates](../reference/ci-and-release-gates)
- [Lighthouse Backpressure Audit](https://zevm.sh/docs/audit/)
