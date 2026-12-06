ZEVM applies the same 4-layer formal verification, coverage-guided fuzzing, and multi-threaded havoc testing discipline used in **Guillotine** across its full-node storage engine (`FlatDB`, `PathTrie`, `NativeFlatKv`, `DiskChainStore`), consensus rules, pre-Merge/DAO transitions, P2P `eth/69` + `snap/1` wire layers, and EVM execution host.

Run the entire 4-layer formal verification stack with one command:

```bash
zig build verify-formal
```

## 4-Layer Formal Verification Stack

| Layer | Engine & Location | Scope Verified | Result |
| --- | --- | --- | --- |
| **1. Lean 4 Specification** | `spec/lean/` (`ZevmSpec`, `--wfail`) | Consensus math, single-frame EVM/MODEXP/CLZ, RLP/tx/HP encoding, FlatDB/LayerTree/History, PathTrie/HalfPath/EIP-1186, LSM Bloom/WAL, Pre-Merge/DAO/Era1, P2P `eth/69`/ForkId/SnapSync | **185 theorems**, 0 `sorry`, 0 custom axioms (`#print axioms` audited) + **110,000 Zig↔Lean differential vectors** (0 divergences) |
| **2. Bit-Precise Dual-Solver SMT-LIB2** | `verify/smt/run_smt_suite.py` + `verify/smt/model_pins.json` | EIP-1559, EIP-4844/7918 blob fees, EIP-7623 calldata floor, FlatDB/History, PathTrie/HalfPath, LSM Bloom/WAL/Compaction, Pre-Merge/DAO, P2P `eth/69`/ForkId, Era1 e2store, 2048-bit LogsBloom | **77 theorems** (**232 / 232** queries incl. vacuity checks) PASS on **both Bitwuzla and Z3**; **46 SHA-256 Zig source-body pins** guard against spec drift |
| **3. Compiled `ReleaseFast` LLVM 20 IR** | `verify/llvm/llvm_ir_verify.py` + `verify/zig/verify_exports.zig` | Real ZEVM production kernels compiled at `-OReleaseFast` to LLVM 20 SSA IR — Alive2 poison/UB-freedom + bit-exact equivalence against formal specs | **28 / 28 kernels PROVED** on **both Bitwuzla and Z3** |
| **4. Zean Zig-AIR → Lean 4.35.0** | `verify/zean/` + `verify/lean/ZevmZean/` (`okcontract/zean` v0.2.1) | Direct operational-semantics proofs over lowered Zig-AIR instructions (`Compiler.ZigAir.Scalar`) for 6 ZEVM client programs | **29 theorems** (8 main operational-semantics proofs), 0 `sorry`, `#print axioms` audited |

Individual layers can also be run directly:

```bash
zig build verify-lean
zig build diff-fuzz-lean -Doptimize=ReleaseSafe
zig build verify-smt
zig build verify-ir
zig build verify-zean
```

## 116 Native Fuzz Targets & Multi-Threaded Havoc Campaign

ZEVM ships **116 native `std.testing.fuzz` targets** across `src/fuzz/`, `src/safety_rpc_fuzz_test.zig`, and `tools/c_abi_fuzz_test.zig` covering:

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
