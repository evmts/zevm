# Cross-client benchmark results for commit `77116d32`

Measured `2026-12-07T23:53Z` to `2026-12-08T00:04Z` on `nyc-01` (x86_64 Linux, 48 threads, AMD EPYC 7443P 24-Core Processor). ZEVM binary SHA-256 `a95ed4f84f3224ae5d4554efb6990de24d524dd922d0535cd8aabf87fca075e3`, built `ReleaseFast` from commit `77116d32f5c51184ced227516c0a25e4eb13e5fd` (`srcTreeSha256` `dd6968ab…`). All clients ran on `--network host` (`host-loopback`). Every client returned `VALID` for every payload and ended on the same head hash and state root. Load average during the run: 10 to 6.92.

Client versions: ZEVM `flat_lsm` `zevm/0.2.0`; Nethermind `Nethermind/v2.3.0+8b187c8c-f/linux-x64/dotnet11.0.0`; Reth `reth/v2.11.0-b9abbcc/x86_64-unknown-linux-gnu`; Geth `Geth/v1.17.12-unstable-91bc0a94-20261205/linux-amd64/go1.27.4`.

The `2026-12-07-v0.2.0` directory holds the earlier run on binary `7f8b4639…` (commit `2ecd0f53`), taken on a busier host (load average 14 to 23). Do not mix the two tables.

## Summary

| Measure | ZEVM `flat_lsm` | Nethermind | Reth | Geth | ZEVM rank |
|---|---:|---:|---:|---:|---:|
| 1,000-block wall clock (s, lower is better) | 25.13 | 13.34 | 11.48 | 19.96 | 4 of 4 |
| 1,000-block throughput (MGas/s) | 592.6 | 1,116.2 | 1,296.7 | 746.1 | 4 of 4 |
| 1,000-block peak RSS (MiB, lower is better) | 666.3 | 3,016.8 | 1,361.9 | 751.5 | 1 of 4 |
| 12-workload `newPayloadV3` geomean (MGas/s) | 634.2 | 535.9 | 1,126.5 | 566.5 | 2 of 4 |
| 12-workload `newPayload + FCU` geomean (MGas/s) | 526.6 | 511.8 | 1,067.5 | 490.6 | 2 of 4 |
| Warm-OS restart to ready (ms, lower is better) | 187.5 | 6,245.2 | 305.4 | 387.3 | 1 of 4 |

- **1,000 consecutive blocks:** ZEVM is the slowest of the four clients: 2.19× the wall-clock time of Reth, 1.88× Nethermind, 1.26× Geth. It has the lowest peak memory.
- **12 single-block workloads:** ZEVM's `newPayloadV3` geomean is 1.18× Nethermind and 1.12× Geth, and 0.56× Reth. ZEVM beats Nethermind on 9/12, Geth on 9/12, both on 8/12, and Reth on 0/12. It ranks 2nd on 8, 3rd on 2, and 4th on 2 workloads; it is never 1st.
- **Weakest area:** precompile-heavy blocks. ZEVM is last on `precompile_ecrecover_4k` and `precompile_bn254mul_2k`.
- **Restart:** ZEVM is ready first after a warm-OS restart; all clients lost 0 blocks.

## 1,000-block mixed workload

384,400 transactions, 14.89 GGas, 10,000-account prestate, on disk. Head state root `0x62c5dbad4e5094bcca354c33add2a1fe6c438c74fa60043547b87b3974e94de8` on all four clients (5/5 checkpoints each).

| Client | Wall s | Avg ms/block | p50 ms | p99 ms | MGas/s | Peak RSS MiB | Disk MiB | Ready ms |
|---|---:|---:|---:|---:|---:|---:|---:|---:|
| Reth | 11.48 | 11.48 | 9.70 | 32.09 | 1,296.7 | 1,361.9 | 134.9 | 257.3 |
| Nethermind | 13.34 | 13.34 | 10.51 | 40.56 | 1,116.2 | 3,016.8 | 265.2 | 5,416.5 |
| Geth | 19.96 | 19.96 | 18.51 | 57.30 | 746.1 | 751.5 | 899.9 | 561.3 |
| ZEVM `flat_lsm` | 25.13 | 25.13 | 20.09 | 57.33 | 592.6 | 666.3 | 447.5 | 124.8 |

ZEVM spends 5.75 s of its 25.13 s in `forkchoiceUpdated` (Geth 3.43 s, Reth 0.61 s, Nethermind 0.48 s).

## 12-workload `engine_newPayloadV3` throughput (MGas/s, 3-round medians)

20,000 prestate accounts, 20,000 ERC-20 holders, graceful stop and warm-OS restart after `prestate_erc20_500tx`.

| Workload | Gas | ZEVM `flat_lsm` | Nethermind | Reth | Geth | ZEVM rank |
|---|---:|---:|---:|---:|---:|---:|
| `compute_keccak_alu` | 25.6M | 423.9 | 210.3 | 642.0 | 327.7 | 2 |
| `erc20_500tx` | 16.7M | 1,035.0 | 402.2 | 1,715.6 | 963.5 | 2 |
| `storage_cold_1200slots` | 26.9M | 4,036.0 | 2,091.4 | 4,474.4 | 2,619.1 | 2 |
| `eth_transfers_1000tx` | 21.0M | 1,078.1 | 866.4 | 1,785.9 | 1,062.2 | 2 |
| `precompile_ecrecover_4k` | 13.0M | 91.3 | 368.6 | 429.8 | 138.1 | 4 |
| `precompile_modexp256_5k` | 8.0M | 184.9 | 388.8 | 352.0 | 63.6 | 3 |
| `precompile_bn254mul_2k` | 12.6M | 171.1 | 860.0 | 537.2 | 585.4 | 4 |
| `erc20_500tx_warm` | 16.7M | 1,169.2 | 415.6 | 2,108.7 | 1,255.0 | 3 |
| `prestate_accounts_1000tx` | 21.0M | 874.1 | 612.1 | 1,304.5 | 588.7 | 2 |
| `prestate_erc20_500tx` | 16.6M | 998.2 | 537.5 | 1,607.0 | 787.2 | 2 |
| `cold_accounts_1000tx` | 21.0M | 797.5 | 449.4 | 963.6 | 597.7 | 2 |
| `cold_erc20_500tx` | 16.6M | 944.3 | 483.4 | 1,371.0 | 696.9 | 2 |
| **Geomean** | | **634.2** | 535.9 | 1,126.5 | 566.5 | 2 |

## Warm-OS restart (page cache retained)

| Client | Ready ms | Graceful stop ms | Blocks lost |
|---|---:|---:|---:|
| ZEVM `flat_lsm` | 187.5 | 51.1 | 0 |
| Reth | 305.4 | 2,286.5 | 0 |
| Geth | 387.3 | 1,548.4 | 0 |
| Nethermind | 6,245.2 | 428.2 | 0 |

## JSON-RPC load (8 keep-alive workers, 2 s each, requests per second)

| Method | ZEVM `flat_lsm` | Nethermind | Reth | Geth | ZEVM rank |
|---|---:|---:|---:|---:|---:|
| `eth_chainId` | 91,273 | 48,366 | 86,692 | 49,460 | 1 |
| `eth_getBalance` | 81,622 | 44,784 | 58,926 | 45,390 | 1 |
| `eth_call_erc20_balanceOf` | 38,352 | 31,953 | 50,339 | 36,726 | 2 |
| `eth_getBlockByNumber` | 28,149 | 39,195 | 43,099 | 14,380 | 3 |
| `eth_getLogs_erc20` | 179 | 173 | 160 | 140 | 1 |

## Unclean shutdown recovery (`kill -9`)

Real node process on a scratch datadir, the same sealed 1,000-block chain, finality lagging head by 96 blocks as on Mainnet. The node is sent `SIGKILL` after block 300, restarted on the same datadir with no peer, and sent `forkchoiceUpdated` to the pre-crash head.

| Binary | Commit | Head after restart | Blocks without state | `forkchoiceUpdated` to pre-crash head | Head state root | 50 more blocks |
|---|---|---:|---:|---|---|---|
| `22c2c6e2…` | `77f3998c` | 204 | 96 | **`SYNCING`** (1 ms); the check sends one call and stops | not reached | not reached |
| `a95ed4f8…` | `77116d32` | 204 | 96 | **`VALID`** in 1,865 ms | matches | imported |

```bash
node bench/cross-client/chain_1000_bench.mjs --crash-recovery=true --crash-at=300 [--zevm-bin=<path>]
```

Raw data: [`crash-recovery-a95ed4f8.json`](./crash-recovery-a95ed4f8.json), [`crash-recovery-22c2c6e2.json`](./crash-recovery-22c2c6e2.json).

## Reproduce

```bash
node bench/cross-client/chain_1000_bench.mjs --blocks=1000 --accounts=10000 --holders=2000 \
  --clients=zevm-flat,nethermind,reth,geth
node bench/cross-client/engine_gas_bench.mjs --storage=disk --rounds=3 --rpc-secs=2 \
  --accounts=20000 --holders=20000 --cold-workloads=true --restart-after=prestate_erc20_500tx \
  --clients=nethermind,reth,geth,zevm,zevm-flat,zevm-flat-profile
```

Raw data: [`chain-1000-results.json`](./chain-1000-results.json), [`disk-cold-r3.json`](./disk-cold-r3.json). The 1,000 blocks were re-sealed for this run (same schedule, transaction count, and gas as the earlier run; different block hashes).
