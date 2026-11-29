### in-ram-1round.json

Recorded 2026-11-29T15:19:06.578Z · arm64/darwin · 16 CPUs · storage mode `ram` · 1 rounds per client · prestate 0 extra accounts, 0 extra token holders · load average at start 41.6 / 28.8 / 17.1, at end 50.5 / 34.2 / 20.1.

#### Clients, versions, and machine load per round

Load is the host 1 / 5 / 15 minute load average when each round started.

| Client | Storage | Version | Rounds | Load at round start |
|---|---|---|---:|---|
| zevm (ReleaseFast) | in-ram (none) | zevm/0.1.0 | 1 | 41.6 |
| geth (docker) | on-disk (bind) | Geth/v1.17.11-unstable-6fe8b63d-20261127/linux-arm64/go1.27.4 | 1 | 41.2 |
| reth (docker) | on-disk (bind) | reth/v2.11.0-b9abbcc/aarch64-unknown-linux-gnu | 1 | 51.9 |

#### `engine_newPayloadV3` only

Cell: MGas/s at the median, then median ms and (min-max ms) across rounds. Higher MGas/s is better.

| Workload | Phase | Gas | Txs | zevm (ReleaseFast) [in-ram] | geth (docker) [on-disk] | reth (docker) [on-disk] |
|---|---|---:|---:|---:|---:|---:|
| `compute_keccak_alu` | pre-restart | 25.6M | 10 | **318** · 80.5 ms (80.5-80.5) | **131** · 195 ms (195-195) | **253** · 101 ms (101-101) |
| `erc20_500tx` | pre-restart | 16.7M | 500 | **682** · 24.5 ms (24.5-24.5) | **506** · 33.1 ms (33.1-33.1) | **700** · 23.9 ms (23.9-23.9) |
| `storage_cold_1200slots` | pre-restart | 26.9M | 12 | **2642** · 10.2 ms (10.2-10.2) | **394** · 68.2 ms (68.2-68.2) | **1454** · 18.5 ms (18.5-18.5) |
| `eth_transfers_1000tx` | pre-restart | 21.0M | 1000 | **211** · 99.6 ms (99.6-99.6) | **265** · 79.4 ms (79.4-79.4) | **325** · 64.5 ms (64.5-64.5) |
| `precompile_ecrecover_4k` | pre-restart | 13.0M | 10 | **12** · 1062 ms (1062-1062) | **51** · 257 ms (257-257) | **219** · 59.3 ms (59.3-59.3) |
| `precompile_modexp256_5k` | pre-restart | 8.0M | 10 | **38** · 212 ms (212-212) | **18** · 450 ms (450-450) | **101** · 79.0 ms (79.0-79.0) |
| `precompile_bn254mul_2k` | pre-restart | 12.6M | 10 | **65** · 195 ms (195-195) | **126** · 100 ms (100-100) | **171** · 73.5 ms (73.5-73.5) |
| `erc20_500tx_warm` | pre-restart | 16.7M | 500 | **563** · 29.7 ms (29.7-29.7) | **420** · 39.9 ms (39.9-39.9) | **177** · 94.7 ms (94.7-94.7) |

#### `engine_newPayloadV3` + `engine_forkchoiceUpdatedV3`

Cell: MGas/s at the median, then median ms and (min-max ms) across rounds. Higher MGas/s is better.

| Workload | Phase | Gas | Txs | zevm (ReleaseFast) [in-ram] | geth (docker) [on-disk] | reth (docker) [on-disk] |
|---|---|---:|---:|---:|---:|---:|
| `compute_keccak_alu` | pre-restart | 25.6M | 10 | **283** · 90.5 ms (90.5-90.5) | **125** · 205 ms (205-205) | **248** · 103 ms (103-103) |
| `erc20_500tx` | pre-restart | 16.7M | 500 | **590** · 28.4 ms (28.4-28.4) | **24** · 687 ms (687-687) | **609** · 27.5 ms (27.5-27.5) |
| `storage_cold_1200slots` | pre-restart | 26.9M | 12 | **2195** · 12.2 ms (12.2-12.2) | **40** · 676 ms (676-676) | **1285** · 20.9 ms (20.9-20.9) |
| `eth_transfers_1000tx` | pre-restart | 21.0M | 1000 | **203** · 104 ms (104-104) | **203** · 103 ms (103-103) | **310** · 67.7 ms (67.7-67.7) |
| `precompile_ecrecover_4k` | pre-restart | 13.0M | 10 | **12** · 1063 ms (1063-1063) | **50** · 260 ms (260-260) | **214** · 60.6 ms (60.6-60.6) |
| `precompile_modexp256_5k` | pre-restart | 8.0M | 10 | **38** · 213 ms (213-213) | **18** · 452 ms (452-452) | **99** · 80.5 ms (80.5-80.5) |
| `precompile_bn254mul_2k` | pre-restart | 12.6M | 10 | **62** · 205 ms (205-205) | **124** · 102 ms (102-102) | **151** · 83.5 ms (83.5-83.5) |
| `erc20_500tx_warm` | pre-restart | 16.7M | 500 | **542** · 30.9 ms (30.9-30.9) | **342** · 48.9 ms (48.9-48.9) | **174** · 96.3 ms (96.3-96.3) |

### on-disk-restart-20k-1round.json

Recorded 2026-11-29T15:25:42.763Z · arm64/darwin · 16 CPUs · storage mode `disk` · 1 rounds per client · prestate 20000 extra accounts, 20000 extra token holders · load average at start 37.3 / 34.2 / 21.5, at end 49.2 / 43.4 / 30.0.

#### Clients, versions, and machine load per round

Load is the host 1 / 5 / 15 minute load average when each round started.

| Client | Storage | Version | Rounds | Load at round start |
|---|---|---|---:|---|
| zevm (ReleaseFast) | on-disk (host) | zevm/0.1.0 | 1 | 37.3 |
| geth (docker) | on-disk (volume) | Geth/v1.17.11-unstable-6fe8b63d-20261127/linux-arm64/go1.27.4 | 1 | 36.8 |
| reth (docker) | on-disk (volume) | reth/v2.11.0-b9abbcc/aarch64-unknown-linux-gnu | 1 | 67.9 |
| reth-durable (docker) | on-disk (volume) | reth/v2.11.0-b9abbcc/aarch64-unknown-linux-gnu | 1 | 39.3 |
| nethermind (docker) | on-disk (volume) | Nethermind/v2.2.2+be201120-f/linux-arm64/dotnet10.0.14 | 1 | 39.0 |

#### `engine_newPayloadV3` only

Cell: MGas/s at the median, then median ms and (min-max ms) across rounds. Higher MGas/s is better.

| Workload | Phase | Gas | Txs | zevm (ReleaseFast) [on-disk] | geth (docker) [on-disk] | reth (docker) [on-disk] | reth-durable (docker) [on-disk] | nethermind (docker) [on-disk] |
|---|---|---:|---:|---:|---:|---:|---:|---:|
| `compute_keccak_alu` | pre-restart | 25.6M | 10 | **110** · 232 ms (232-232) | **109** · 234 ms (234-234) | **319** · 80.2 ms (80.2-80.2) | **178** · 144 ms (144-144) | **451** · 56.8 ms (56.8-56.8) |
| `erc20_500tx` | pre-restart | 16.7M | 500 | **101** · 167 ms (167-167) | **224** · 74.7 ms (74.7-74.7) | **522** · 32.1 ms (32.1-32.1) | **383** · 43.7 ms (43.7-43.7) | **281** · 59.6 ms (59.6-59.6) |
| `storage_cold_1200slots` | pre-restart | 26.9M | 12 | **327** · 82.1 ms (82.1-82.1) | **874** · 30.7 ms (30.7-30.7) | **2487** · 10.8 ms (10.8-10.8) | **830** · 32.4 ms (32.4-32.4) | **1159** · 23.2 ms (23.2-23.2) |
| `eth_transfers_1000tx` | pre-restart | 21.0M | 1000 | **460** · 45.7 ms (45.7-45.7) | **371** · 56.6 ms (56.6-56.6) | **480** · 43.7 ms (43.7-43.7) | **655** · 32.0 ms (32.0-32.0) | **472** · 44.5 ms (44.5-44.5) |
| `precompile_ecrecover_4k` | pre-restart | 13.0M | 10 | **17** · 774 ms (774-774) | **42** · 307 ms (307-307) | **167** · 77.7 ms (77.7-77.7) | **197** · 66.1 ms (66.1-66.1) | **19** · 692 ms (692-692) |
| `precompile_modexp256_5k` | pre-restart | 8.0M | 10 | **33** · 246 ms (246-246) | **13** · 596 ms (596-596) | **118** · 67.5 ms (67.5-67.5) | **133** · 60.0 ms (60.0-60.0) | **13** · 631 ms (631-631) |
| `precompile_bn254mul_2k` | pre-restart | 12.6M | 10 | **70** · 180 ms (180-180) | **82** · 153 ms (153-153) | **189** · 66.6 ms (66.6-66.6) | **152** · 83.2 ms (83.2-83.2) | **61** · 206 ms (206-206) |
| `erc20_500tx_warm` | pre-restart | 16.7M | 500 | **318** · 52.6 ms (52.6-52.6) | **321** · 52.2 ms (52.2-52.2) | **669** · 25.0 ms (25.0-25.0) | **886** · 18.9 ms (18.9-18.9) | **434** · 38.6 ms (38.6-38.6) |
| `prestate_accounts_1000tx` | pre-restart | 21.0M | 1000 | **442** · 47.5 ms (47.5-47.5) | **197** · 106 ms (106-106) | **366** · 57.3 ms (57.3-57.3) | **501** · 41.9 ms (41.9-41.9) | **393** · 53.5 ms (53.5-53.5) |
| `prestate_erc20_500tx` | pre-restart | 16.6M | 500 | **343** · 48.5 ms (48.5-48.5) | **144** · 115 ms (115-115) | **467** · 35.6 ms (35.6-35.6) | **683** · 24.4 ms (24.4-24.4) | **338** · 49.2 ms (49.2-49.2) |
| `cold_accounts_1000tx` | post-restart | 21.0M | 1000 | **9** · 2222 ms (2222-2222) | **46** · 453 ms (453-453) | **388** · 54.2 ms (54.2-54.2) | **289** · 72.7 ms (72.7-72.7) | **145** · 145 ms (145-145) |
| `cold_erc20_500tx` | post-restart | 16.6M | 500 | **127** · 131 ms (131-131) | **78** · 214 ms (214-214) | **596** · 27.9 ms (27.9-27.9) | **433** · 38.4 ms (38.4-38.4) | **110** · 152 ms (152-152) |

#### `engine_newPayloadV3` + `engine_forkchoiceUpdatedV3`

Cell: MGas/s at the median, then median ms and (min-max ms) across rounds. Higher MGas/s is better.

| Workload | Phase | Gas | Txs | zevm (ReleaseFast) [on-disk] | geth (docker) [on-disk] | reth (docker) [on-disk] | reth-durable (docker) [on-disk] | nethermind (docker) [on-disk] |
|---|---|---:|---:|---:|---:|---:|---:|---:|
| `compute_keccak_alu` | pre-restart | 25.6M | 10 | **79** · 324 ms (324-324) | **108** · 237 ms (237-237) | **314** · 81.4 ms (81.4-81.4) | **176** · 145 ms (145-145) | **434** · 58.9 ms (58.9-58.9) |
| `erc20_500tx` | pre-restart | 16.7M | 500 | **57** · 295 ms (295-295) | **191** · 87.9 ms (87.9-87.9) | **496** · 33.8 ms (33.8-33.8) | **360** · 46.6 ms (46.6-46.6) | **259** · 64.6 ms (64.6-64.6) |
| `storage_cold_1200slots` | pre-restart | 26.9M | 12 | **176** · 152 ms (152-152) | **808** · 33.2 ms (33.2-33.2) | **2253** · 11.9 ms (11.9-11.9) | **804** · 33.4 ms (33.4-33.4) | **909** · 29.5 ms (29.5-29.5) |
| `eth_transfers_1000tx` | pre-restart | 21.0M | 1000 | **101** · 207 ms (207-207) | **272** · 77.1 ms (77.1-77.1) | **460** · 45.6 ms (45.6-45.6) | **617** · 34.0 ms (34.0-34.0) | **411** · 51.1 ms (51.1-51.1) |
| `precompile_ecrecover_4k` | pre-restart | 13.0M | 10 | **16** · 816 ms (816-816) | **42** · 312 ms (312-312) | **163** · 79.9 ms (79.9-79.9) | **191** · 68.0 ms (68.0-68.0) | **18** · 710 ms (710-710) |
| `precompile_modexp256_5k` | pre-restart | 8.0M | 10 | **29** · 274 ms (274-274) | **13** · 601 ms (601-601) | **116** · 68.6 ms (68.6-68.6) | **131** · 61.2 ms (61.2-61.2) | **13** · 634 ms (634-634) |
| `precompile_bn254mul_2k` | pre-restart | 12.6M | 10 | **34** · 375 ms (375-375) | **78** · 161 ms (161-161) | **186** · 67.6 ms (67.6-67.6) | **149** · 84.4 ms (84.4-84.4) | **61** · 208 ms (208-208) |
| `erc20_500tx_warm` | pre-restart | 16.7M | 500 | **107** · 157 ms (157-157) | **259** · 64.7 ms (64.7-64.7) | **623** · 26.9 ms (26.9-26.9) | **799** · 21.0 ms (21.0-21.0) | **402** · 41.6 ms (41.6-41.6) |
| `prestate_accounts_1000tx` | pre-restart | 21.0M | 1000 | **183** · 115 ms (115-115) | **106** · 198 ms (198-198) | **357** · 58.9 ms (58.9-58.9) | **479** · 43.8 ms (43.8-43.8) | **350** · 60.0 ms (60.0-60.0) |
| `prestate_erc20_500tx` | pre-restart | 16.6M | 500 | **170** · 98.0 ms (98.0-98.0) | **103** · 162 ms (162-162) | **420** · 39.6 ms (39.6-39.6) | **628** · 26.5 ms (26.5-26.5) | **313** · 53.2 ms (53.2-53.2) |
| `cold_accounts_1000tx` | post-restart | 21.0M | 1000 | **9** · 2281 ms (2281-2281) | **40** · 520 ms (520-520) | **373** · 56.4 ms (56.4-56.4) | **281** · 74.9 ms (74.9-74.9) | **114** · 185 ms (185-185) |
| `cold_erc20_500tx` | post-restart | 16.6M | 500 | **106** · 157 ms (157-157) | **72** · 231 ms (231-231) | **550** · 30.3 ms (30.3-30.3) | **411** · 40.5 ms (40.5-40.5) | **105** · 159 ms (159-159) |

#### Cold restart after `prestate_erc20_500tx`

Ready = process start until JSON-RPC answers on the reopened data directory (median, min-max).
Blocks lost = blocks the client had answered VALID for and no longer had after a graceful stop.

| Client | Data location | Page cache dropped | Graceful stop | Ready after restart | Blocks lost | Data size at stop |
|---|---|---|---:|---:|---:|---:|
| zevm (ReleaseFast) | host | no | 50.9 ms | 311 ms (311-311) | 0 | 8.6 MiB |
| geth (docker) | volume | yes | 14079 ms | 29496 ms (29496-29496) | 0 | 290.1 MiB |
| reth (docker) | volume | yes | 6769 ms | 737 ms (737-737) | 0 | 8.9 MiB |
| reth-durable (docker) | volume | yes | 11874 ms | 1533 ms (1533-1533) | 0 | 8.9 MiB |
| nethermind (docker) | volume | yes | 957 ms | 23872 ms (23872-23872) | 0 | 9.9 MiB |

### zevm-profile-on-disk-restart-20k-before-fix.json

Recorded 2026-11-29T15:26:49.009Z · arm64/darwin · 16 CPUs · storage mode `disk` · 1 rounds per client · prestate 20000 extra accounts, 20000 extra token holders · load average at start 47.3 / 43.5 / 30.9, at end 47.4 / 43.6 / 31.0.

#### Clients, versions, and machine load per round

Load is the host 1 / 5 / 15 minute load average when each round started.

| Client | Storage | Version | Rounds | Load at round start |
|---|---|---|---:|---|
| zevm (profiled) | on-disk (host) | zevm/0.1.0 | 1 | 47.3 |

#### Cold restart after `prestate_erc20_500tx`

Ready = process start until JSON-RPC answers on the reopened data directory (median, min-max).
Blocks lost = blocks the client had answered VALID for and no longer had after a graceful stop.

| Client | Data location | Page cache dropped | Graceful stop | Ready after restart | Blocks lost | Data size at stop |
|---|---|---|---:|---:|---:|---:|
| zevm (profiled) | host | no | 28.4 ms | 300 ms (300-300) | 0 | 8.8 MiB |

#### ZEVM stage breakdown (`zevm_telemetry`, first profiled round)

Milliseconds inside `engine_newPayloadV3` block import. Stages are not exclusive of worker threads.

| Workload | Total | stateReplay | sigRecovery | evmExec | hostState | txsRoot | receiptsRoot | storageRoots | stateRoot | persist |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| `compute_keccak_alu` | 135.8 | 0.0 | 0.6 | 104.9 | 0.0 | 0.0 | 0.0 | 0.9 | 28.6 | 0.0 |
| `erc20_500tx` | 93.1 | 0.0 | 5.7 | 1.2 | 0.4 | 2.1 | 0.8 | 72.6 | 7.1 | 1.2 |
| `storage_cold_1200slots` | 8.1 | 0.0 | 0.8 | 1.2 | 0.5 | 0.0 | 0.0 | 2.3 | 2.5 | 0.4 |
| `eth_transfers_1000tx` | 33.9 | 0.0 | 14.4 | 0.0 | 0.0 | 1.6 | 1.5 | 1.1 | 4.8 | 0.2 |
| `precompile_ecrecover_4k` | 555.4 | 0.0 | 0.6 | 513.1 | 0.0 | 0.8 | 0.0 | 2.9 | 37.0 | 0.3 |
| `precompile_modexp256_5k` | 142.0 | 0.0 | 0.6 | 138.1 | 0.0 | 0.0 | 0.0 | 0.7 | 2.1 | 0.0 |
| `precompile_bn254mul_2k` | 328.3 | 0.0 | 0.6 | 317.0 | 0.0 | 0.0 | 0.0 | 0.9 | 8.7 | 0.0 |
| `erc20_500tx_warm` | 17.0 | 0.0 | 8.6 | 1.2 | 0.4 | 1.0 | 0.6 | 1.0 | 2.2 | 0.2 |
| `prestate_accounts_1000tx` | 57.5 | 0.0 | 19.7 | 0.0 | 0.0 | 4.7 | 1.7 | 0.9 | 26.3 | 0.6 |
| `prestate_erc20_500tx` | 17.3 | 0.0 | 6.7 | 1.5 | 0.7 | 1.0 | 0.8 | 2.3 | 2.3 | 0.3 |
| `cold_accounts_1000tx` | 2249.5 | 2093.6 | 269.4 | 822.9 | 9.2 | 1.6 | 7.1 | 141.9 | 888.0 | 2.4 |
| `cold_erc20_500tx` | 119.4 | 0.0 | 7.1 | 1.3 | 0.5 | 2.4 | 0.7 | 49.3 | 55.6 | 0.4 |
