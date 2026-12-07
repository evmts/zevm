---
title: Formal Verification, Fuzzing & Conformance
tags: [lean4, fuzzing, conformance, testing, uphill]
---

# Formal Verification, Fuzzing & Conformance

See [[Overview]], [[Execution-Engine]], and [[Smithers-Factory-and-Trust]].

ZEVM combines a Guillotine-grade **4-layer formal verification stack**, **117 native coverage-guided fuzz targets** + a multi-threaded havoc fuzzer, official Ethereum test suites, and continuous Lighthouse-style Uphill scoring.

## 4-Layer Formal Verification (`zig build verify-formal`)

1. **Layer 1 — Lean 4 Reference Specification (`spec/lean/`, `ZevmSpec`):**
   - **254 machine-checked theorems** across consensus math (`ConsensusMath.lean`), single-frame EVM/MODEXP/CLZ semantics (`Evm.lean`), RLP/transaction/hex-prefix encoding (`RlpTx.lean`), FlatDB/LayerTree/History (`FlatDb.lean`), PathTrie/HalfPath/EIP-1186 (`PathTrie.lean`), NativeFlatKv LSM/Bloom/WAL (`Lsm.lean`), Pre-Merge/DAO/Era1 (`PreMerge.lean`), and P2P `eth/69`/ForkId/SnapSync (`P2pSnap.lean`), built with `--wfail`.
   - `#print axioms` audit confirms **zero `sorry` and zero unproved `axiom` declarations** across all `ZevmSpec` modules.
   - `tools/lean_diff_fuzz.zig` (`zig build diff-fuzz-lean -Doptimize=ReleaseSafe`) runs differential fuzzing comparing the compiled Lean 4 reference binary against Zig execution across 11 domains (**110,000 vectors, 0 divergences**).
2. **Layer 2 — Bit-Precise Dual-Solver SMT-LIB2 (`verify/smt/run_smt_suite.py`):**
   - **121 theorems** (201 queries including vacuity checks) verified on **both Bitwuzla and Z3** across EIP-1559, EIP-4844/7918 blob fees, EIP-7623 calldata floor, FlatDB/History, PathTrie/HalfPath, LSM Bloom/WAL/Compaction, Pre-Merge/DAO, P2P `eth/69`/ForkId, Era1 e2store, and 2048-bit LogsBloom.
   - `verify/smt/model_pins.json` guards **90 modeled Zig functions** with SHA-256 source-body hashes so specification drift fails immediately.
3. **Layer 3 — Compiled `ReleaseFast` LLVM 20 SSA IR Verification (`verify/llvm/llvm_ir_verify.py`):**
   - Compiles **28 real ZEVM production kernels** (`verify/zig/verify_exports.zig`) at `-OReleaseFast` to LLVM 20 bitcode/IR and proves Alive2 poison/UB-freedom and bit-exact equivalence against formal specifications on **both Bitwuzla and Z3** (`28/28 PROVED`).
4. **Layer 4 — Zean Zig-AIR → Lean 4.35.0 Operational Semantics (`verify/zean/`, `verify/lean/ZevmZean/`):**
   - Translates 6 Zig-AIR programs via `Compiler.ZigAir.Scalar` (`okcontract/zean` v0.2.1) and proves **29 theorems** (8 main operational-semantics proofs, 0 `sorry`, `#print axioms` audited) directly over lowered Zig-AIR instructions.

## Coverage-Guided Fuzzing & Havoc Campaign

- **117 native fuzz targets** (110 `std.testing.fuzz` + 7 `t.fuzz`) across `src/fuzz/`, `tools/c_abi_fuzz_test.zig`, and `src/safety_rpc_fuzz_test.zig` covering FlatDB/LayerTree/History, PathTrie/EIP-1186, NativeFlatKv LSM/WAL/SSTable/Compaction, DiskChainStore reorgs, Era1 e2store, SnapSync `FlatSnapSink`, P2P `eth/69`/ForkId, Pre-Merge/DAO, consensus, EVM execution, MPT/KZG proofs, JSON-RPC, Engine API, light client sync, CLI/config, and C ABI.
- Multi-threaded leak-checked havoc harness (`zig build fuzz-campaign -Doptimize=ReleaseSafe`, verified at **348,464 leak-checked iterations, 0 crashes/leaks** across `nyc-01` and `nyc-02`).
- Run deterministically everywhere via `zig build fuzz -Doptimize=ReleaseSafe` and live LLVM coverage-guided on Linux via `tools/fuzz_ubuntu.sh`.

## Official Ethereum Test Suites

- `zig build verify -Doptimize=ReleaseFast` passes **18,444 / 18,444 (100.00%)** `external-verify` fixtures (18,162 Frontier–Cancun legacy-state tests, execution-spec-tests, RLP, and full Hive `ethereum/rpc-compat` transcripts).
- `zig build verify-latest-state` passes **37,724 / 37,724 (100.00%)** `GeneralStateTests` (19,732/19,732 Cancun, 17,992/17,992 Prague), regression-guarded by `tools/latest_fork_state_baseline.json`.
- `zig build verify-fast -Doptimize=ReleaseSafe` runs all unit/integration/fuzz-corpus tests plus `BlockchainTests` (**1,142/1,142**), `DifficultyTests` (**18,598/18,598**), `TransactionTests` (**2,966/2,966**), `EOFTests` (**343/343**), `RLPTests` (**55/55**), `TrieTests` (**25/25**), `ABITests` (**2/2**), `c-smoke`, and `arch-purity-check`.

## Continuous Lighthouse Backpressure

`.agents/uphill/uphill.yaml` scores 7 categories (`safety`, `style`, `footprint`, `verification`, `documentation`, `conformance`, `factory`) and `tools/audit_report.mjs` renders the interactive Lighthouse report published to `https://zevm.sh/docs/audit/`.
