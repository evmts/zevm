ZEVM benchmarks both **end-to-end consensus-verified Engine API + JSON-RPC workloads** against **Nethermind** (primary architectural reference), **Reth**, and **Geth**, and **steady-state native Zig microbenchmarks** for every full-node storage subsystem.

Full raw JSON samples, per-round host loads, min–max spreads, and `zevm_telemetry` stage breakdowns are committed under [`bench/cross-client/results/2026-12-06-fullnode/report.md`](https://github.com/evmts/zevm/blob/main/bench/cross-client/results/2026-12-06-fullnode/report.md).

## Full-Node `flat_lsm` vs Nethermind, Reth & Geth

Recorded `2026-12-06` on bare-metal `x86_64` Linux (48 CPUs, AMD EPYC 7443P) using sealed Geth v1.17.12 `ExecutionPayloadV3` blocks. Every client validates every block's state root, receipts root, and block hash on disk with **0-diff canonical consensus**.

An interactive dark-editorial benchmark dashboard comparing all workloads, per-stage nanosecond flame bars, JSON-RPC throughput, and 0-diff `stateRoot` parity witnesses lives in [`evmts/evm-client-benchmarks`](https://github.com/evmts/evm-client-benchmarks) (`site/public/index.html`).

### Wave-2b On-Disk 12-Workload Suite (`evm-client-benchmarks`, 3-round medians, 0-diff `headStateRoot`)

All 4 clients verified **13/13 `VALID` payloads** to identical `headHash` (`0x20d943e2...af8c75`) and `headStateRoot` (`0xb2602a3a...061dae6`):

| Workload (`newPayload` / `NP+FCU` MGas/s) | ZEVM `flat_lsm` | Nethermind v2.3.0 | Reth v2.11.0 | Geth v1.17.12 |
| --- | ---: | ---: | ---: | ---: |
| `compute_keccak_alu` | **367.8** / **361.6** | 333.5 / 314.0 | 54.5 / 53.7 | 92.2 / 90.6 |
| `erc20_500tx` | **1,056.1** / **868.5** | 153.8 / 152.3 | 178.5 / 173.6 | 297.5 / 111.7 |
| `storage_cold_1200slots` | **3,888.6** / **2,278.3** | 649.5 / 634.4 | 176.7 / 169.2 | 225.9 / 152.2 |
| `eth_transfers_1000tx` | **960.1** / **830.1** | 427.9 / 372.9 | 74.0 / 59.9 | 85.1 / 72.0 |
| `precompile_ecrecover_4k` | **89.4** / **89.0** | 64.7 / 33.5 | 32.8 / 32.7 | 56.3 / 55.5 |
| `precompile_modexp256_5k` | **182.1** / **179.1** | 43.5 / 42.6 | 141.9 / 140.0 | 30.5 / 30.0 |
| `precompile_bn254mul_2k` | 166.5 / 164.6 | **194.2** / **189.3** | 81.7 / 81.3 | 135.5 / 84.2 |
| `erc20_500tx_warm` | **1,044.4** / **872.8** | 336.7 / 295.9 | 391.0 / 358.2 | 99.7 / 88.3 |
| `prestate_accounts_1000tx` | **832.5** / **633.7** | 365.1 / 354.2 | 215.6 / 209.7 | 94.7 / 77.7 |
| `prestate_erc20_500tx` | **969.8** / **728.1** | 307.8 / 286.3 | 214.3 / 207.0 | 364.6 / 321.6 |
| `cold_accounts_1000tx` | **739.8** / **563.9** | 306.0 / 287.9 | 364.5 / 337.0 | 184.8 / 168.5 |
| `cold_erc20_500tx` | **910.3** / **679.4** | 291.8 / 278.4 | 290.2 / 276.9 | 75.8 / 73.2 |
| **12-Workload Geomean** | **601.3** / **496.5** | 222.8 / 199.7 | 145.6 / 138.0 | 115.6 / 92.7 |

ZEVM `flat_lsm` wins **11 of 12** Engine API workloads (**2.70×** Nethermind, **4.13×** Reth, **5.20×** Geth geometric mean on `engine_newPayloadV3`) and **5 of 5** concurrent JSON-RPC workloads:

| Concurrent JSON-RPC (Wave-2b on-disk, 8 workers) | ZEVM `flat_lsm` | Nethermind v2.3.0 | Reth v2.11.0 | Geth v1.17.12 |
| --- | ---: | ---: | ---: | ---: |
| `eth_chainId` | **94,063 RPS** (`71 µs` p50) | 2,225 RPS | 5,664 RPS | 3,889 RPS |
| `eth_getBalance` | **77,183 RPS** (`81 µs` p50) | 1,955 RPS | 3,154 RPS | 2,444 RPS |
| `eth_call_erc20_balanceOf` | **37,872 RPS** (`206 µs` p50) | 1,356 RPS | 2,514 RPS | 2,411 RPS |
| `eth_getBlockByNumber` | **26,669 RPS** (`268 µs` p50) | 3,602 RPS | 1,895 RPS | 997 RPS |
| `eth_getLogs_erc20` | **315 RPS** (`21.6 ms` p50) | 9 RPS | 33 RPS | 18 RPS |

### 20k-Account / 20k-ERC-20-Holder Prestate & Cold Restart (`disk-cold-r2.json`, 2-round medians)

| Workload / Metric | ZEVM `flat_lsm` | Nethermind v2.3.0 | Reth v2.11.0 | Geth v1.17.12 | ZEVM `legacy_disk` |
| --- | ---: | ---: | ---: | ---: | ---: |
| `erc20_500tx` (`newPayload` / `NP+FCU`) | **588** / **508** MGas/s | 227 / 198 MGas/s | 441 / 425 MGas/s | 185 / 138 MGas/s | 565 / 455 MGas/s |
| `erc20_500tx_warm` (`newPayload` / `NP+FCU`) | **522** / **470** MGas/s | 397 / 379 MGas/s | 491 / 462 MGas/s | 162 / 146 MGas/s | 396 / 340 MGas/s |
| `eth_transfers_1000tx` (`newPayload`) | **447** MGas/s | 369 MGas/s | 222 MGas/s | 106 MGas/s | 365 MGas/s |
| `storage_cold_1200slots` (`newPayload`) | **1,891** MGas/s | 547 MGas/s | **2,260** MGas/s | 625 MGas/s | 4,146 MGas/s |
| `prestate_erc20_500tx` (`newPayload`) | **256** MGas/s | 250 MGas/s | 144 MGas/s | 150 MGas/s | 520 MGas/s |
| `cold_accounts_1000tx` post-restart (`newPayload` / `NP+FCU`) | **215** / **190** MGas/s | 98 / 97 MGas/s | 167 / 139 MGas/s | 94 / 87 MGas/s | 145 / 131 MGas/s |
| `cold_erc20_500tx` post-restart (`newPayload` / `NP+FCU`) | **164** / **147** MGas/s | 123 / 100 MGas/s | 69 / 67 MGas/s | 149 / 130 MGas/s | 586 / 427 MGas/s |
| Graceful stop | **57.8 ms** | 855 ms | 2,180 ms | 624 ms | 88.7 ms |
| Cold restart ready (zero-RAM reopen) | **163 ms** | 10,967 ms | 940 ms | 1,168 ms | 437 ms |
| Blocks lost on graceful stop | **0** | 0 | 0 | 0 | 0 |
| On-disk data size at stop | **14.1 MiB** | 11.5 MiB | 9.0 MiB | 290.2 MiB | 8.4 MiB |

Key takeaways vs **Nethermind v2.3.0** (our primary reference architecture):

- **67.3× faster cold restart** (`163 ms` vs `10,967 ms`) and **14.8× faster graceful stop** (`57.8 ms` vs `855 ms`), with **0 blocks lost**.
- **2.59× faster `erc20_500tx`** (`588` vs `227` MGas/s) and **3.45× faster `storage_cold_1200slots`** (`1,891` vs `547` MGas/s).
- **2.19× faster post-restart `cold_accounts_1000tx`** (`215` vs `98` MGas/s — #1 across all 5 clients) and **1.34× faster post-restart `cold_erc20_500tx`** (`164` vs `123` MGas/s, also beating Reth's `69` and Geth's `149`).

### Concurrent JSON-RPC Load (8 keep-alive workers, 2s each)

| Method (`disk-r3.json` 3-round medians / `disk-cold-r2.json` 20k cold-restart) | ZEVM `flat_lsm` | Nethermind v2.3.0 | Reth v2.11.0 | Geth v1.17.12 | ZEVM `legacy_disk` |
| --- | ---: | ---: | ---: | ---: | ---: |
| `eth_chainId` (3-round disk) | **24,110 RPS** (236 µs) | 3,703 RPS | 4,749 RPS | 4,257 RPS | 21,385 RPS |
| `eth_getBalance` (3-round disk) | **24,662 RPS** (159 µs) | 3,520 RPS | 5,125 RPS | 4,675 RPS | 18,925 RPS |
| `eth_call_erc20_balanceOf` (3-round / 20k cold) | **13,130** / **9,655 RPS** | 2,298 / 2,822 RPS | 4,377 / 5,593 RPS | 3,762 / 4,251 RPS | 9,463 / 7,814 RPS |
| `eth_getBlockByNumber` (3-round / 20k cold) | **7,828** / **8,260 RPS** | 2,774 / 3,408 RPS | 3,864 / 5,013 RPS | 1,862 / 2,353 RPS | 6,562 / 6,664 RPS |
| `eth_getLogs_erc20` (3-round disk) | **283 RPS** (21.7 ms) | 277 RPS | 248 RPS | 110 RPS | 247 RPS |

## Native Zig `ReleaseFast` Subsystem Microbenchmarks

Measured with `bench/harness.zig` (`x86_64/linux`, `-Doptimize=ReleaseFast`, 25 samples per benchmark):

| Suite | Benchmark | p50 | Mean | Throughput |
| --- | --- | ---: | ---: | ---: |
| `bench/flat-db` | `read_cache_account_hit` | **33.3 ns** | 33.5 ns | 30.0M ops/s |
| `bench/flat-db` | `codec_account_roundtrip` | **37.7 ns** | 37.8 ns | 26.6M ops/s |
| `bench/flat-db` | `layer_read_depth_8` | **458.6 ns** | 459.2 ns | 2.18M ops/s |
| `bench/flat-db` | `layer_read_depth_32` | **1.81 µs** | 1.81 µs | 554k ops/s |
| `bench/flat-db` | `history_account_at_64blk` | **884.6 ns** | 886.0 ns | 1.13M ops/s |
| `bench/flat-db` | `flush_16_layers_atomic` | **5.42 ms** | 5.71 ms | 184.6 flushes/s |
| `bench/pathtrie` | `path_key_hp_roundtrip` | **285.8 ns** | 286.2 ns | 3.50M ops/s |
| `bench/pathtrie` | `eip1186_prove_and_verify_1k` | **5.50 µs** | 5.49 µs | 181.9k proofs/s |
| `bench/pathtrie` | `apply_10_mutations_over_1k` | **69.64 µs** | 72.66 µs | 14.4k blocks/s |
| `bench/pathtrie` | `apply_100_mutations_over_1k` | **671.75 µs** | 680.24 µs | 1.49k blocks/s |
| `bench/pathtrie` | `apply_500_mutations_over_1k` | **3.36 ms** | 3.36 ms | 298.0 blocks/s |
| `bench/pathtrie` | `parallel_16_storage_tries_x16` | **275.12 µs** | 276.90 µs | 3.63k batches/s |
| `bench/lsm` | `bloom_probe_hit_and_miss` | **22.8 ns** | 22.8 ns | 43.9M probes/s |
| `bench/lsm` | `bloom_build_1024_keys` | **7.90 µs** | 8.12 µs | 126.7k filters/s |
| `bench/lsm` | `kv_get_sstable_hit` | **336.2 ns** | 344.6 ns | 2.97M gets/s |
| `bench/lsm` | `kv_get_sstable_bloom_miss` | **450.0 ns** | 450.0 ns | 2.22M gets/s |
| `bench/lsm` | `kv_write_batch_64_ops` | **43.70 µs** | 45.01 µs | 22.9k batches/s (111.7 MiB/s) |
| `bench/lsm` | `kv_delete_range_128_slots` | **249.03 µs** | 244.73 µs | 4.02k wipes/s |
| `bench/fullnode` | `cold_reopen_o1` | **694.9 ns** | 702.4 ns | 1.44M opens/s |
| `bench/fullnode` | `snap_sink_write_256_accounts` | **33.61 µs** | 38.40 µs | 29.8k chunks/s |
| `bench/fullnode` | `prewarmer_64_accts_64_slots` | **251.20 µs** | 256.34 µs | 3.98k jobs/s |
| `bench/fullnode` | `commit_block_64_dirty_accts` | **1.31 ms** | 1.60 ms | 763.0 blocks/s |

## Differential Parity Gate (`bench/parity`)

`zig build bench-parity` compares every pair of independent ZEVM implementations on identical seeded inputs before it reports any timing. Tolerance is zero: every compared field must be byte-identical.

| Pair | Compared on every run |
| --- | --- |
| Guillotine vs Guillotine Mini (production `Backend` selectors and explicit reusable instances) | Per receipt: status, gas used, cumulative gas, effective gas price, type, blob gas, contract address, every log (address, topics, data), logs bloom. Per block: receipts, transactions, withdrawals and state roots, logs bloom, requests hash, gas totals. |
| `block_builder` full rebuild vs `AccountTrieCache` + `StorageTrieCache`, `IncrementalSecureTrie`, `PathTrie` over `MemPathStore`, `FullNode` over `MemKv`, `FullNode` over the native LSM | State root after every round, and per-account storage roots where the engine exposes them. Rounds include balance, nonce and code updates, slot writes and clears, account deletion, and resurrection with empty storage. |
| `MemKv` vs `NativeFlatKv` | Every key of the key space, every column's full ordered scan, and seeded seek scans after each phase and after each LSM close and reopen. Phases mix batched puts, deletes, same-batch overwrites, empty values, and range deletes; a small memtable forces flushes and compactions. |

The EVM workload is a seeded Prague chain followed by an Osaka chain. Its first block per chain holds one transaction of every kind: transfers (including zero-value to a new account), storage writes and clears, logs, reverts, out-of-gas, an invalid opcode, all precompiles, environment opcodes (`TSTORE`, `BLOBHASH`, `MCOPY`, `BLOBBASEFEE`), `CREATE`, `CREATE2` collisions, same-transaction `SELFDESTRUCT`, nested value calls, and calls into EIP-7702 delegated accounts. Envelopes cover legacy, EIP-2930, EIP-1559, EIP-4844, and EIP-7702 with applied and skipped authorizations.

Run order:

1. **Fail-closed self-check.** Every pair runs again with one side perturbed (one extra wei of genesis balance, one extra wei on an account, or one extra LSM key). Each pair must report at least one mismatch; otherwise the run is void and exits `1`.
2. **Parity gate.** Any mismatch prints the pair, workload, index, field, first differing byte, and both values in hex, writes them to the reports, withholds all timing, and exits `1`. `bench/parity/gate.zig` holds an explicit known-divergence list, empty by default; a listed divergence still prints as `KNOWN DIVERGENCE` and still suppresses timing.
3. **Interleaved timing.** Each round takes one sample of every implementation and rotates which implementation goes first. Cold samples build fresh state and fresh EVM instances in untimed setup; warm samples reuse one state and instance. All implementations use `std.heap.smp_allocator` and the same optimize mode. Reports give samples, min, median, p95, p99, IQR, mean, stddev, CV%, ops/s, and the ratio of medians against the first implementation of each group.
4. **Post-timing re-verification.** The warm (reused) EVM state must reproduce the fresh-run results, and every warm state-root engine must end on the reference root.

```bash
zig build bench-parity -Doptimize=ReleaseFast -- --json-out parity.json --md-out parity.md
zig build bench-parity -Doptimize=ReleaseFast -- --quick              # 2 blocks per chain, 5 samples
zig build bench-parity -Doptimize=ReleaseFast -- --seed 7             # another deterministic workload
zig build bench-parity -Doptimize=ReleaseFast -- --inject-mismatch    # perturbed run; must exit 1
```

The JSON report keeps the `zevm-bench.v1` `benchmarks` array (each entry adds `p25_ns`, `p75_ns`, and `iqr_ns`) and adds `environment`, `parity`, and `timing` members. Apart from timing values, both reports are deterministic for a given seed, build, and machine.

## Reproducing Locally

```bash
# Differential parity gate, then interleaved timing
zig build bench-parity -Doptimize=ReleaseFast

# Subsystem microbenchmarks
zig build bench-flat-db -Doptimize=ReleaseFast
zig build bench-pathtrie -Doptimize=ReleaseFast
zig build bench-lsm -Doptimize=ReleaseFast
zig build bench-fullnode -Doptimize=ReleaseFast

# Cross-client Engine API + 20k cold-restart benchmark (requires Docker or rootless Podman)
node bench/cross-client/engine_gas_bench.mjs \
  --storage=disk --rounds=2 --rpc-secs=2 \
  --accounts=20000 --holders=20000 --cold-workloads=true \
  --restart-after=prestate_erc20_500tx \
  --clients=nethermind,reth,geth,zevm,zevm-flat
```

## Related Pages

- [Storage And Sync Architecture](../concepts/storage-and-sync)
- [Formal Verification And Fuzzing](../concepts/formal-verification-and-fuzzing)
- [Run A Full Node](../quickstart/run-full-node)
