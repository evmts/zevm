# ZEVM v0.2.0 Cross-Client Benchmark Report (`2026-12-07`, `--network host`, Kernel `VmHWM`)

Recorded `2026-12-07` on bare-metal `nyc-01` (`x86_64` Linux, 48 threads, AMD EPYC 7443P 24-Core Processor, 251.6 GiB RAM) against **ZEVM `v0.2.0`** (`ReleaseFast`, SHA-256 `7f8b4639e015a03e231e063e26f7fa4f75fed3dd8f1e1f889174ce052fdaf3ad`), **Reth `v2.11.0-b9abbcc`**, **Nethermind `v2.3.0+8b187c8c-f`**, and **Geth `v1.17.12-unstable-91bc0a94-20261205`**.

## Fairness & Provenance Disclosures

- **Identical loopback transport (`--network host`):** All containerized clients (Nethermind, Reth, Geth) run under Linux `--network host` (`host-loopback`), eliminating rootless Podman published-port proxy overhead so HTTP/Engine API RPC latency is directly comparable to native host ZEVM.
- **Kernel `VmHWM` peak memory:** 1,000-block peak memory reports Linux kernel `VmHWM` from `/proc/<pid>/status` alongside periodic sampled `VmRSS`.
- **Both accumulated Engine API time and continuous wall-clock time** are recorded in `chain-1000-results.json`.
- **Warm-OS Restart labeling:** `disk-cold-r3.json` performs a graceful stop and reopen after `prestate_erc20_500tx` with `pageCacheDropped: false` (rootless containers cannot drop kernel page cache), so restarts are explicitly labeled **Warm-OS Restart (Page Cache Retained)**.
- **Per-client cache & persistence defaults:**
  - `zevm-flat`: `--storage-engine flat_lsm --cache-mb 2048` (1,000-block) / `1024` (Wave-2b), synchronous `flushTo` finalized `durable=true`
  - `nethermind`: default HalfPath RocksDB + .NET GC heap + parallel tx prewarming
  - `reth`: default MDBX memory-mapped DB + in-memory engine block buffer + parallel tx prewarming + precompile result cache
  - `geth`: default `--state.scheme=path --cache 4096`

## 1. 1,000-Block Consecutive Mixed-Workload Suite (`../chain-1000-results.json`)

- **Chain:** 1,000 Geth-sealed blocks, `384,400` EIP-1559 transactions, `14.89 GGas`, 10,000-account / 2,000-holder prestate (`genesisHash: 0xbd6f67808d7e...`, `headHash: 0x0604b3d34ac0...`, `headStateRoot: 0x62c5dbad4e50...`).
- **0-Diff Consensus:** All 4 clients verified `5/5` canonical `stateRoot` checkpoints (`#100`, `#250`, `#500`, `#750`, `#1000`) with zero mismatches.

| Client | Engine API Wall (Continuous) | Avg ms/blk | p50 / p99 ms | Engine API MGas/s | Peak `VmHWM` (Sampled RSS) | Final Disk | Ready | 0-Diff |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | :---: |
| **Reth v2.11.0** | **13.84 s** (14.39 s) | 13.84 ms | 12.04 / 41.18 ms | **1,076.0** | 1,275.7 MiB (1,244.9) | **134.9 MiB** | 362 ms | 5/5 |
| **Nethermind v2.3.0 (HalfPath)** | **14.27 s** (14.85 s) | 14.27 ms | 12.54 / **38.53 ms** | 1,043.3 | 2,949.0 MiB (2,949.0) | 261.8 MiB | 6,152 ms | 5/5 |
| **Geth v1.17.12** | **21.53 s** (22.07 s) | 21.53 ms | 19.93 / 70.14 ms | 691.6 | **755.7 MiB** (753.7) | 899.9 MiB | 649 ms | 5/5 |
| **ZEVM `flat_lsm` v0.2.0** | **29.25 s** (29.26 s) | 29.25 ms | 23.50 / 59.72 ms | 509.2 | 810.1 MiB (701.2) | 447.6 MiB | **181 ms** | 5/5 |

*(Engine API MGas/s uses accumulated Engine API wall time as denominator; over continuous wall-clock time the rates are Reth `1,035`, Nethermind `1,003`, Geth `675`, ZEVM `509 MGas/s`.)*

## 2. 12-Workload 20k-Prestate + Warm-OS Restart Suite (`disk-cold-r3.json`, 3-Round Medians)

Host loadavg: `[23.47, 16.20, 14.71]` start -> `[13.96, 15.52, 14.92]` end on 48 threads.

| Workload (`newPayload` / `NP+FCU` MGas/s) | ZEVM `flat_lsm` | Nethermind v2.3.0 | Reth v2.11.0 | Geth v1.17.12 | ZEVM `legacy_disk` |
| --- | ---: | ---: | ---: | ---: | ---: |
| `compute_keccak_alu` | 391.3 / 385.7 | 274.1 / 271.2 | **493.9** / **487.5** | 252.4 / 249.6 | 396.8 / 391.6 |
| `erc20_500tx` | 1,028.4 / 835.9 | 328.9 / 319.7 | **1,457.0** / **1,375.1** | 793.1 / 629.7 | 1,225.2 / 831.8 |
| `storage_cold_1200slots` | 3,504.8 / 2,069.9 | 1,785.9 / 1,693.4 | **3,513.5** / **3,210.4** | 2,258.7 / 2,152.6 | 4,192.1 / 1,998.6 |
| `eth_transfers_1000tx` | 1,010.1 / 876.1 | 720.7 / 660.0 | **1,559.5** / **1,389.4** | 1,143.8 / 832.9 | 1,326.5 / 888.0 |
| `precompile_ecrecover_4k` | 84.4 / 83.9 | 296.7 / 289.7 | **402.9** / **396.5** | 132.9 / 132.0 | 83.4 / 83.0 |
| `precompile_modexp256_5k` | 177.5 / 173.8 | 315.1 / 302.0 | **321.6** / **314.9** | 58.5 / 58.2 | 168.2 / 165.2 |
| `precompile_bn254mul_2k` | 163.1 / 161.1 | 482.0 / 468.1 | 478.4 / 470.3 | **618.1** / **599.1** | 158.2 / 156.5 |
| `erc20_500tx_warm` | 1,046.1 / 845.7 | 431.4 / 422.8 | **1,600.8** / **1,513.5** | 1,019.5 / 787.4 | 1,280.7 / 862.0 |
| `prestate_accounts_1000tx` | 788.8 / 541.1 | 521.2 / 506.0 | **968.8** / **904.2** | 546.3 / 470.2 | 1,130.6 / 638.2 |
| `prestate_erc20_500tx` | 835.8 / 563.2 | 393.2 / 381.3 | **1,310.1** / **1,198.5** | 738.4 / 573.9 | 1,120.0 / 652.9 |
| `cold_accounts_1000tx` | 639.1 / 458.7 | 358.3 / 348.3 | **685.3** / **651.4** | 488.8 / 442.0 | 203.4 / 176.9 |
| `cold_erc20_500tx` | 713.4 / 508.9 | 378.4 / 369.4 | **871.8** / **726.8** | 677.2 / 570.8 | 1,096.3 / 649.3 |
| **12-Workload Geomean** | **566.6** / **456.8** | 446.4 / 431.5 | **903.7** / **847.0** | 513.8 / 450.3 | 599.8 / 439.0 |

### Warm-OS Restart (Page Cache Retained, `pageCacheDropped: false`) & Graceful Shutdown

| Metric (`disk-cold-r3.json`) | ZEVM `flat_lsm` | Nethermind v2.3.0 | Reth v2.11.0 | Geth v1.17.12 | ZEVM `legacy_disk` |
| --- | ---: | ---: | ---: | ---: | ---: |
| Graceful stop | **103.9 ms** | 477.8 ms | 2,392.3 ms | 1,507.5 ms | 30.8 ms |
| Warm-OS restart ready | **212.2 ms** | 6,270.8 ms | 331.4 ms | 411.2 ms | 233.9 ms |
| Blocks lost on graceful stop | **0** | 0 | 0 | 0 | 0 |
| On-disk data size at stop | 14.1 MiB | 11.5 MiB | **9.0 MiB** | 290.2 MiB | 8.4 MiB |

### Concurrent JSON-RPC (8 Keep-Alive Workers, 2s Each, `--network host`)

| Method (`disk-cold-r3.json` / `disk-r3.json`) | ZEVM `flat_lsm` | Nethermind v2.3.0 | Reth v2.11.0 | Geth v1.17.12 |
| --- | ---: | ---: | ---: | ---: |
| `eth_chainId` | **72,995** / **66,546 RPS** | 41,664 / 41,991 RPS | 55,023 / 49,595 RPS | 43,933 / 40,922 RPS |
| `eth_getBalance` | **70,840** / **67,872 RPS** | 41,134 / 42,514 RPS | 50,862 / 52,381 RPS | 40,822 / 29,283 RPS |
| `eth_call_erc20_balanceOf` | 34,088 / 31,316 RPS | 23,370 / 27,708 RPS | **48,414** / **48,201 RPS** | 31,776 / 23,797 RPS |
| `eth_getBlockByNumber` | 28,893 / **23,394 RPS** | 18,045 / 19,503 RPS | **33,959** / 22,122 RPS | 12,628 / 8,508 RPS |
| `eth_getLogs_erc20` | 176 / 692 RPS | **181** / **783 RPS** | 170 / 688 RPS | 140 / 347 RPS |

## 3. 8-Workload On-Disk Suite (`disk-r3.json`, 3-Round Medians)

Host loadavg: `[19.23, 16.44, 15.26]` start -> `[15.66, 16.00, 15.39]` end on 48 threads.

- **8-Workload `newPayloadV3` Geomean:** Reth `770.6` > ZEVM `flat_lsm` **`498.6`** (**1.07×** Nethermind `466.8`, **1.22×** Geth `408.1`).
- ZEVM `flat_lsm` leads all 4 full-node clients on `storage_cold_1200slots` (`3,664.1` vs Reth `3,578.7`, Geth `1,791.4`, Nethermind `1,681.9`), `eth_chainId` (`66,546 RPS`), `eth_getBalance` (`67,872 RPS`), and `eth_getBlockByNumber` (`23,394 RPS`), and edges Reth by `0.9%` within sample spread on `erc20_500tx` `newPayloadV3` (`1,074.9` vs Reth `1,065.1`, while Reth leads `NP+FCU` `980.5` vs `908.0`).
- **`zevm_telemetry` stage attribution verified (`zevm-flat-profile`):** `compute_keccak_alu` `evmExec = 63.55 ms (98.4%)`, `precompile_ecrecover_4k` `evmExec = 160.66 ms (99.4%)`, `storage_cold_1200slots` `evmExec = 2.59 ms (39.8%)`, `erc20_500tx` `evmExec = 1.43 ms (9.7%)`.
