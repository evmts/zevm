### bench/cross-client/results/2026-12-03-ship/ram-r3.json

Recorded 2026-12-04T06:57:20.394Z · arm64/darwin · 16 CPUs · storage mode `ram` · 3 rounds per client · prestate 0 extra accounts, 0 extra token holders · load average at start 7.2 / 7.5 / 7.2, at end 14.1 / 10.6 / 8.5.

#### Clients, versions, and machine load per round

Load is the host 1 / 5 / 15 minute load average when each round started.

| Client | Storage | Version | Rounds | Load at round start |
|---|---|---|---:|---|
| zevm (ReleaseFast) | in-ram (none) | zevm/0.1.0 | 3 | 7.2, 7.4, 7.4 |
| zevm (docker) | in-ram (none) | zevm/0.1.0 | 3 | 7.6, 7.6, 7.8 |
| reth (docker) | on-disk (bind) | reth/v2.11.0-b9abbcc/aarch64-unknown-linux-gnu | 3 | 7.8, 8.7, 9.2 |
| reth-serial (docker) | on-disk (bind) | reth/v2.11.0-b9abbcc/aarch64-unknown-linux-gnu | 3 | 9.5, 9.3, 9.8 |
| geth (docker) | on-disk (bind) | Geth/v1.17.12-unstable-074dcec3-20261204/linux-arm64/go1.27.4 | 3 | 17.4, 16.0, 15.2 |
| nethermind (docker) | on-disk (bind) | Nethermind/v2.3.0+8b187c8c-fit/linux-arm64/dotnet11.0.0 | 3 | 15.2, 14.9, 14.2 |

#### `engine_newPayloadV3` only

Cell: MGas/s at the median, then median ms and (min-max ms) across rounds. Higher MGas/s is better.

| Workload | Phase | Gas | Txs | zevm (ReleaseFast) [in-ram] | zevm (docker) [in-ram] | reth (docker) [on-disk] | reth-serial (docker) [on-disk] | geth (docker) [on-disk] | nethermind (docker) [on-disk] |
|---|---|---:|---:|---:|---:|---:|---:|---:|---:|
| `compute_keccak_alu` | pre-restart | 25.6M | 10 | **606** · 42.2 ms (41.4-43.5) | **496** · 51.5 ms (50.9-52.7) | **568** · 45.1 ms (44.8-47.9) | **566** · 45.2 ms (42.1-47.6) | **281** · 91.2 ms (90.2-93.9) | **173** · 148 ms (123-161) |
| `erc20_500tx` | pre-restart | 16.7M | 500 | **2221** · 7.5 ms (7.5-7.6) | **1935** · 8.7 ms (8.3-10.2) | **1950** · 8.6 ms (7.6-10.1) | **1262** · 13.3 ms (8.3-14.0) | **694** · 24.1 ms (20.8-71.7) | **333** · 50.3 ms (39.7-56.5) |
| `storage_cold_1200slots` | pre-restart | 26.9M | 12 | **9888** · 2.7 ms (2.6-2.7) | **9448** · 2.8 ms (2.8-2.9) | **5602** · 4.8 ms (3.8-4.9) | **4848** · 5.5 ms (5.2-6.3) | **1899** · 14.1 ms (13.9-17.1) | **1409** · 19.1 ms (14.0-21.5) |
| `eth_transfers_1000tx` | pre-restart | 21.0M | 1000 | **2125** · 9.9 ms (9.7-10.0) | **1937** · 10.8 ms (10.5-14.7) | **1680** · 12.5 ms (11.1-12.5) | **1696** · 12.4 ms (12.0-16.3) | **921** · 22.8 ms (20.6-24.3) | **626** · 33.6 ms (31.1-42.4) |
| `precompile_ecrecover_4k` | pre-restart | 13.0M | 10 | **103** · 126 ms (124-127) | **101** · 128 ms (127-129) | **479** · 27.1 ms (20.7-31.3) | **103** · 126 ms (126-127) | **143** · 91.0 ms (90.6-103) | **265** · 49.0 ms (33.2-69.3) |
| `precompile_modexp256_5k` | pre-restart | 8.0M | 10 | **164** · 48.7 ms (48.6-49.1) | **172** · 46.5 ms (46.3-46.6) | **336** · 23.8 ms (20.9-24.5) | **110** · 72.8 ms (72.0-73.4) | **52** · 154 ms (153-165) | **263** · 30.4 ms (27.1-41.5) |
| `precompile_bn254mul_2k` | pre-restart | 12.6M | 10 | **167** · 75.4 ms (75.3-75.6) | **168** · 75.0 ms (75.0-75.3) | **505** · 25.0 ms (18.2-27.3) | **111** · 113 ms (113-114) | **344** · 36.6 ms (34.4-39.6) | **443** · 28.4 ms (26.5-31.1) |
| `erc20_500tx_warm` | pre-restart | 16.7M | 500 | **2294** · 7.3 ms (7.2-8.4) | **2110** · 7.9 ms (7.9-8.4) | **2051** · 8.2 ms (7.6-10.0) | **2090** · 8.0 ms (7.1-10.3) | **1008** · 16.6 ms (12.0-18.5) | **427** · 39.2 ms (38.5-45.5) |

#### `engine_newPayloadV3` + `engine_forkchoiceUpdatedV3`

Cell: MGas/s at the median, then median ms and (min-max ms) across rounds. Higher MGas/s is better.

| Workload | Phase | Gas | Txs | zevm (ReleaseFast) [in-ram] | zevm (docker) [in-ram] | reth (docker) [on-disk] | reth-serial (docker) [on-disk] | geth (docker) [on-disk] | nethermind (docker) [on-disk] |
|---|---|---:|---:|---:|---:|---:|---:|---:|---:|
| `compute_keccak_alu` | pre-restart | 25.6M | 10 | **600** · 42.6 ms (41.6-43.8) | **491** · 52.1 ms (51.3-53.1) | **561** · 45.6 ms (45.5-48.5) | **554** · 46.2 ms (42.7-48.1) | **273** · 93.7 ms (92.2-95.0) | **171** · 149 ms (124-163) |
| `erc20_500tx` | pre-restart | 16.7M | 500 | **2070** · 8.1 ms (8.0-8.4) | **1775** · 9.4 ms (9.1-11.0) | **1678** · 10.0 ms (8.7-10.9) | **1202** · 13.9 ms (9.4-15.2) | **333** · 50.3 ms (31.6-77.7) | **321** · 52.1 ms (40.8-57.9) |
| `storage_cold_1200slots` | pre-restart | 26.9M | 12 | **8622** · 3.1 ms (3.0-3.2) | **8266** · 3.2 ms (3.2-3.4) | **5072** · 5.3 ms (4.3-5.7) | **4235** · 6.3 ms (5.8-6.8) | **1813** · 14.8 ms (14.6-18.3) | **1321** · 20.3 ms (16.2-23.1) |
| `eth_transfers_1000tx` | pre-restart | 21.0M | 1000 | **2005** · 10.5 ms (10.3-10.6) | **1800** · 11.7 ms (11.3-15.5) | **1539** · 13.6 ms (12.3-13.8) | **1548** · 13.6 ms (12.6-17.5) | **743** · 28.3 ms (26.9-88.1) | **584** · 35.9 ms (35.0-45.3) |
| `precompile_ecrecover_4k` | pre-restart | 13.0M | 10 | **103** · 126 ms (124-127) | **101** · 129 ms (128-129) | **468** · 27.8 ms (21.4-31.9) | **103** · 127 ms (127-127) | **140** · 92.8 ms (92.0-104) | **257** · 50.5 ms (35.5-71.3) |
| `precompile_modexp256_5k` | pre-restart | 8.0M | 10 | **163** · 49.0 ms (48.8-49.4) | **171** · 46.8 ms (46.6-47.0) | **329** · 24.3 ms (21.5-25.2) | **109** · 73.5 ms (72.6-74.0) | **51** · 155 ms (154-165) | **253** · 31.6 ms (28.1-42.9) |
| `precompile_bn254mul_2k` | pre-restart | 12.6M | 10 | **167** · 75.7 ms (75.5-75.9) | **167** · 75.3 ms (75.3-75.8) | **494** · 25.5 ms (18.8-27.9) | **111** · 114 ms (114-115) | **311** · 40.6 ms (38.0-51.3) | **423** · 29.8 ms (27.4-32.7) |
| `erc20_500tx_warm` | pre-restart | 16.7M | 500 | **2107** · 7.9 ms (7.8-9.0) | **1905** · 8.8 ms (8.7-9.3) | **1863** · 9.0 ms (8.9-11.2) | **1816** · 9.2 ms (8.3-12.0) | **843** · 19.9 ms (15.6-26.5) | **402** · 41.6 ms (39.5-47.1) |

#### JSON-RPC concurrent load (8 keep-alive connections)

Cell: median requests per second (min-max across rounds), then median p50 latency.

| Method | zevm (ReleaseFast) [in-ram] | zevm (docker) [in-ram] | reth (docker) [on-disk] | reth-serial (docker) [on-disk] | geth (docker) [on-disk] | nethermind (docker) [on-disk] |
|---|---:|---:|---:|---:|---:|---:|
| `eth_chainId` | **108,191** (104,441-110,245) · 69 µs | **38,283** (37,158-38,608) · 199 µs | **36,173** (35,526-36,282) · 214 µs | **36,244** (36,204-36,531) · 213 µs | **26,609** (25,106-27,462) · 263 µs | **19,506** (18,200-21,852) · 380 µs |
| `eth_getBalance` | **107,812** (96,888-110,558) · 69 µs | **37,845** (37,460-38,377) · 201 µs | **28,475** (28,331-28,791) · 273 µs | **28,587** (26,252-28,793) · 271 µs | **25,720** (20,663-26,270) · 279 µs | **19,914** (17,019-20,251) · 385 µs |
| `eth_call_erc20_balanceOf` | **53,073** (50,354-56,782) · 87 µs | **32,532** (30,980-32,971) · 232 µs | **26,196** (26,029-26,347) · 297 µs | **26,105** (24,167-26,625) · 297 µs | **18,148** (17,331-20,957) · 351 µs | **17,857** (13,363-18,561) · 411 µs |
| `eth_getBlockByNumber` | **3,615** (3,398-3,729) · 820 µs | **2,843** (2,825-2,844) · 2779 µs | **19,661** (18,437-20,288) · 374 µs | **19,848** (16,645-20,220) · 367 µs | **7,660** (7,189-9,576) · 687 µs | **19,159** (18,374-20,178) · 377 µs |
| `eth_getLogs_erc20` | **1,119** (1,012-1,233) · 4474 µs | **1,058** (1,042-1,059) · 7392 µs | **2,091** (1,948-2,145) · 3615 µs | **1,799** (1,623-1,944) · 4258 µs | **237** (235-264) · 32487 µs | **1,487** (1,318-1,765) · 5140 µs |

### bench/cross-client/results/2026-12-03-ship/disk-cold-r3.json

Recorded 2026-12-04T07:03:13.379Z · arm64/darwin · 16 CPUs · storage mode `disk` · 3 rounds per client · prestate 20000 extra accounts, 20000 extra token holders · load average at start 12.9 / 10.6 / 8.6, at end 12.3 / 12.0 / 9.9.

#### Clients, versions, and machine load per round

Load is the host 1 / 5 / 15 minute load average when each round started.

| Client | Storage | Version | Rounds | Load at round start |
|---|---|---|---:|---|
| zevm (ReleaseFast) | on-disk (host) | zevm/0.1.0 | 3 | 12.9, 13.0, 12.1 |
| zevm (docker) | on-disk (volume) | zevm/0.1.0 | 3 | 11.5, 11.2, 13.5 |
| zevm (profiled) | on-disk (host) | zevm/0.1.0 | 3 | 14.0, 13.6, 13.6 |
| reth (docker) | on-disk (volume) | reth/v2.11.0-b9abbcc/aarch64-unknown-linux-gnu | 3 | 13.6, 12.9, 13.3 |
| reth-durable (docker) | on-disk (volume) | reth/v2.11.0-b9abbcc/aarch64-unknown-linux-gnu | 3 | 13.3, 16.3, 15.1 |
| reth-serial (docker) | on-disk (volume) | reth/v2.11.0-b9abbcc/aarch64-unknown-linux-gnu | 3 | 14.6, 14.2, 14.5 |
| geth (docker) | on-disk (volume) | Geth/v1.17.12-unstable-074dcec3-20261204/linux-arm64/go1.27.4 | 3 | 13.1, 12.0, 12.3 |
| nethermind (docker) | on-disk (volume) | Nethermind/v2.3.0+8b187c8c-fit/linux-arm64/dotnet11.0.0 | 3 | 11.3, 11.3, 11.5 |

#### `engine_newPayloadV3` only

Cell: MGas/s at the median, then median ms and (min-max ms) across rounds. Higher MGas/s is better.

| Workload | Phase | Gas | Txs | zevm (ReleaseFast) [on-disk] | zevm (docker) [on-disk] | reth (docker) [on-disk] | reth-durable (docker) [on-disk] | reth-serial (docker) [on-disk] | geth (docker) [on-disk] | nethermind (docker) [on-disk] |
|---|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| `compute_keccak_alu` | pre-restart | 25.6M | 10 | **546** · 46.9 ms (45.3-47.6) | **469** · 54.5 ms (54.5-54.6) | **566** · 45.2 ms (44.0-45.4) | **522** · 49.0 ms (47.0-49.5) | **591** · 43.3 ms (42.0-46.0) | **282** · 90.9 ms (86.3-95.2) | **205** · 125 ms (73.7-162) |
| `erc20_500tx` | pre-restart | 16.7M | 500 | **1471** · 11.4 ms (11.3-51.1) | **1330** · 12.6 ms (11.8-13.9) | **1472** · 11.4 ms (10.4-11.8) | **1287** · 13.0 ms (10.5-14.2) | **1665** · 10.1 ms (8.8-10.1) | **915** · 18.3 ms (17.8-19.3) | **335** · 50.0 ms (42.4-61.4) |
| `storage_cold_1200slots` | pre-restart | 26.9M | 12 | **4635** · 5.8 ms (5.6-43.4) | **4167** · 6.4 ms (6.4-6.5) | **4886** · 5.5 ms (5.4-6.2) | **5730** · 4.7 ms (4.4-5.5) | **4817** · 5.6 ms (5.3-5.9) | **2207** · 12.2 ms (9.5-12.7) | **1359** · 19.8 ms (17.5-28.3) |
| `eth_transfers_1000tx` | pre-restart | 21.0M | 1000 | **1465** · 14.3 ms (13.1-47.7) | **1450** · 14.5 ms (14.3-18.6) | **1611** · 13.0 ms (12.8-14.2) | **1690** · 12.4 ms (11.1-14.0) | **1486** · 14.1 ms (10.3-14.6) | **988** · 21.2 ms (19.6-22.8) | **642** · 32.7 ms (31.5-37.3) |
| `precompile_ecrecover_4k` | pre-restart | 13.0M | 10 | **100** · 130 ms (128-132) | **99** · 132 ms (132-132) | **457** · 28.4 ms (28.0-29.8) | **510** · 25.5 ms (23.1-28.7) | **102** · 127 ms (127-128) | **136** · 95.3 ms (93.6-115) | **294** · 44.2 ms (39.9-50.7) |
| `precompile_modexp256_5k` | pre-restart | 8.0M | 10 | **154** · 52.0 ms (51.9-52.4) | **160** · 50.0 ms (49.9-50.2) | **315** · 25.3 ms (19.7-26.3) | **347** · 23.0 ms (18.5-24.0) | **110** · 72.6 ms (72.5-73.0) | **51** · 158 ms (147-167) | **258** · 30.9 ms (25.7-48.3) |
| `precompile_bn254mul_2k` | pre-restart | 12.6M | 10 | **159** · 79.1 ms (78.9-79.3) | **161** · 78.4 ms (78.3-78.5) | **497** · 25.4 ms (22.9-26.1) | **596** · 21.1 ms (21.1-21.7) | **110** · 114 ms (114-114) | **362** · 34.8 ms (33.7-35.7) | **524** · 24.0 ms (15.5-43.5) |
| `erc20_500tx_warm` | pre-restart | 16.7M | 500 | **1548** · 10.8 ms (10.5-12.0) | **1379** · 12.1 ms (12.0-13.3) | **1720** · 9.7 ms (8.4-11.6) | **1628** · 10.3 ms (8.1-11.2) | **2167** · 7.7 ms (6.8-8.5) | **887** · 18.9 ms (13.5-20.2) | **400** · 41.8 ms (34.0-53.0) |
| `prestate_accounts_1000tx` | pre-restart | 21.0M | 1000 | **1360** · 15.4 ms (14.8-18.5) | **1260** · 16.7 ms (16.4-18.2) | **1384** · 15.2 ms (15.2-23.5) | **1225** · 17.1 ms (17.0-20.2) | **1626** · 12.9 ms (12.4-14.0) | **485** · 43.3 ms (42.1-53.6) | **432** · 48.6 ms (37.0-66.1) |
| `prestate_erc20_500tx` | pre-restart | 16.6M | 500 | **1392** · 12.0 ms (11.5-12.1) | **1281** · 13.0 ms (13.0-13.0) | **1675** · 9.9 ms (9.3-14.6) | **1525** · 10.9 ms (10.8-11.1) | **1734** · 9.6 ms (9.5-11.1) | **659** · 25.3 ms (21.1-28.5) | **336** · 49.5 ms (42.3-50.1) |
| `cold_accounts_1000tx` | post-restart | 21.0M | 1000 | **277** · 75.8 ms (74.7-76.2) | **259** · 81.0 ms (78.7-83.7) | **999** · 21.0 ms (19.6-24.1) | **826** · 25.4 ms (25.4-30.6) | **1045** · 20.1 ms (19.3-22.1) | **418** · 50.3 ms (48.1-50.3) | **291** · 72.1 ms (69.2-72.5) |
| `cold_erc20_500tx` | post-restart | 16.6M | 500 | **1399** · 11.9 ms (11.7-12.4) | **1249** · 13.3 ms (13.2-13.3) | **1350** · 12.3 ms (11.8-13.0) | **1277** · 13.0 ms (11.2-13.8) | **1372** · 12.1 ms (11.6-13.6) | **576** · 28.9 ms (28.8-29.6) | **343** · 48.5 ms (48.0-49.9) |

#### `engine_newPayloadV3` + `engine_forkchoiceUpdatedV3`

Cell: MGas/s at the median, then median ms and (min-max ms) across rounds. Higher MGas/s is better.

| Workload | Phase | Gas | Txs | zevm (ReleaseFast) [on-disk] | zevm (docker) [on-disk] | reth (docker) [on-disk] | reth-durable (docker) [on-disk] | reth-serial (docker) [on-disk] | geth (docker) [on-disk] | nethermind (docker) [on-disk] |
|---|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| `compute_keccak_alu` | pre-restart | 25.6M | 10 | **468** · 54.7 ms (52.2-56.0) | **417** · 61.4 ms (59.1-62.1) | **559** · 45.8 ms (44.5-46.1) | **515** · 49.7 ms (47.5-50.1) | **581** · 44.1 ms (42.7-46.8) | **278** · 92.1 ms (87.1-96.3) | **203** · 126 ms (75.5-163) |
| `erc20_500tx` | pre-restart | 16.7M | 500 | **730** · 22.9 ms (22.5-78.3) | **763** · 21.9 ms (21.0-22.6) | **1331** · 12.6 ms (11.1-12.6) | **1173** · 14.3 ms (11.8-15.5) | **1491** · 11.2 ms (10.1-11.4) | **693** · 24.2 ms (22.6-24.5) | **328** · 51.0 ms (44.7-64.7) |
| `storage_cold_1200slots` | pre-restart | 26.9M | 12 | **1529** · 17.6 ms (17.3-56.8) | **1707** · 15.7 ms (15.6-15.9) | **4381** · 6.1 ms (6.1-7.0) | **4896** · 5.5 ms (5.0-6.3) | **4264** · 6.3 ms (5.9-6.5) | **2080** · 12.9 ms (11.2-13.3) | **1212** · 22.1 ms (18.8-30.6) |
| `eth_transfers_1000tx` | pre-restart | 21.0M | 1000 | **786** · 26.7 ms (25.9-72.2) | **816** · 25.7 ms (25.6-29.1) | **1447** · 14.5 ms (14.3-15.4) | **1611** · 13.0 ms (12.4-15.3) | **1362** · 15.4 ms (11.4-15.4) | **782** · 26.8 ms (26.5-31.2) | **601** · 34.9 ms (34.9-40.7) |
| `precompile_ecrecover_4k` | pre-restart | 13.0M | 10 | **95** · 137 ms (134-138) | **96** · 136 ms (136-136) | **446** · 29.2 ms (28.6-30.4) | **499** · 26.1 ms (24.6-29.2) | **102** · 128 ms (127-128) | **134** · 96.7 ms (94.7-117) | **286** · 45.4 ms (42.4-52.2) |
| `precompile_modexp256_5k` | pre-restart | 8.0M | 10 | **137** · 58.4 ms (57.9-58.8) | **147** · 54.2 ms (54.1-54.9) | **309** · 25.9 ms (20.3-26.8) | **338** · 23.6 ms (20.2-24.6) | **109** · 73.3 ms (73.2-73.6) | **50** · 159 ms (148-171) | **247** · 32.3 ms (26.6-50.2) |
| `precompile_bn254mul_2k` | pre-restart | 12.6M | 10 | **147** · 85.7 ms (84.7-85.8) | **152** · 82.9 ms (82.5-83.1) | **484** · 26.1 ms (23.3-26.6) | **576** · 21.9 ms (21.7-22.3) | **110** · 115 ms (114-115) | **355** · 35.5 ms (35.0-36.5) | **500** · 25.2 ms (16.3-45.1) |
| `erc20_500tx_warm` | pre-restart | 16.7M | 500 | **732** · 22.9 ms (20.9-23.0) | **765** · 21.9 ms (21.3-22.3) | **1517** · 11.0 ms (9.6-13.2) | **1456** · 11.5 ms (9.3-12.5) | **1995** · 8.4 ms (8.0-9.7) | **616** · 27.2 ms (19.3-28.8) | **390** · 42.9 ms (35.1-54.8) |
| `prestate_accounts_1000tx` | pre-restart | 21.0M | 1000 | **614** · 34.2 ms (33.0-37.0) | **631** · 33.3 ms (32.5-34.8) | **1269** · 16.6 ms (16.0-25.7) | **1135** · 18.5 ms (17.8-23.6) | **1479** · 14.2 ms (13.9-15.3) | **404** · 52.0 ms (51.5-57.5) | **424** · 49.6 ms (39.1-69.2) |
| `prestate_erc20_500tx` | pre-restart | 16.6M | 500 | **618** · 26.9 ms (26.3-27.2) | **650** · 25.6 ms (25.3-25.8) | **1568** · 10.6 ms (10.5-16.0) | **1290** · 12.9 ms (12.4-13.1) | **1524** · 10.9 ms (10.8-12.3) | **581** · 28.6 ms (26.7-34.2) | **331** · 50.3 ms (43.9-52.3) |
| `cold_accounts_1000tx` | post-restart | 21.0M | 1000 | **223** · 94.1 ms (93.3-96.4) | **212** · 98.8 ms (95.8-100) | **958** · 21.9 ms (20.9-25.4) | **786** · 26.7 ms (26.7-31.7) | **985** · 21.3 ms (20.1-23.6) | **370** · 56.7 ms (51.3-58.7) | **279** · 75.3 ms (71.8-77.8) |
| `cold_erc20_500tx` | post-restart | 16.6M | 500 | **630** · 26.4 ms (26.2-27.0) | **616** · 27.0 ms (25.8-27.2) | **1281** · 13.0 ms (13.0-14.3) | **1181** · 14.1 ms (12.5-14.5) | **1244** · 13.4 ms (12.8-14.9) | **498** · 33.4 ms (32.2-34.5) | **331** · 50.3 ms (49.7-50.9) |

#### Cold restart after `prestate_erc20_500tx`

Ready = process start until JSON-RPC answers on the reopened data directory (median, min-max).
Blocks lost = blocks the client had answered VALID for and no longer had after a graceful stop.

| Client | Data location | Page cache dropped | Graceful stop | Ready after restart | Blocks lost | Data size at stop |
|---|---|---|---:|---:|---:|---:|
| zevm (ReleaseFast) | host | no | 47.7 ms | 170 ms (170-171) | 0, 0, 0 | 8.4 MiB |
| zevm (docker) | volume | yes | 301 ms | 406 ms (377-423) | 0, 0, 0 | 8.4 MiB |
| zevm (profiled) | host | no | 65.4 ms | 172 ms (171-173) | 0, 0, 0 | 8.4 MiB |
| reth (docker) | volume | yes | 2490 ms | 494 ms (408-513) | 0, 0, 0 | 8.9 MiB |
| reth-durable (docker) | volume | yes | 2489 ms | 424 ms (407-430) | 0, 0, 0 | 9.0 MiB |
| reth-serial (docker) | volume | yes | 2230 ms | 425 ms (404-473) | 0, 0, 0 | 8.9 MiB |
| geth (docker) | volume | yes | 1557 ms | 444 ms (444-470) | 0, 0, 0 | 290.1 MiB |
| nethermind (docker) | volume | yes | 506 ms | 4561 ms (4516-4587) | 0, 0, 0 | 11.4 MiB |

#### JSON-RPC concurrent load (8 keep-alive connections)

Cell: median requests per second (min-max across rounds), then median p50 latency.

| Method | zevm (ReleaseFast) [on-disk] | zevm (docker) [on-disk] | reth (docker) [on-disk] | reth-durable (docker) [on-disk] | reth-serial (docker) [on-disk] | geth (docker) [on-disk] | nethermind (docker) [on-disk] |
|---|---:|---:|---:|---:|---:|---:|---:|
| `eth_chainId` | **108,291** (107,696-108,376) · 69 µs | **35,989** (35,580-38,359) · 208 µs | **33,861** (29,354-34,119) · 226 µs | **31,888** (31,662-33,733) · 239 µs | **33,202** (28,841-35,244) · 230 µs | **25,547** (24,812-27,389) · 275 µs | **20,728** (20,263-21,242) · 361 µs |
| `eth_getBalance` | **108,279** (108,234-109,170) · 68 µs | **35,675** (35,569-36,775) · 212 µs | **25,244** (24,856-27,074) · 302 µs | **24,954** (24,256-26,450) · 306 µs | **26,714** (22,727-27,831) · 284 µs | **24,229** (18,063-25,090) · 291 µs | **20,768** (16,967-21,744) · 369 µs |
| `eth_call_erc20_balanceOf` | **52,431** (50,828-52,805) · 85 µs | **30,308** (30,045-31,551) · 245 µs | **24,396** (23,489-24,577) · 314 µs | **22,790** (21,813-24,258) · 339 µs | **25,204** (24,595-26,020) · 307 µs | **19,407** (16,916-19,970) · 330 µs | **14,069** (12,180-19,640) · 510 µs |
| `eth_getBlockByNumber` | **3,697** (3,678-3,722) · 807 µs | **2,785** (2,785-2,822) · 2811 µs | **17,583** (16,287-18,649) · 418 µs | **17,289** (16,920-17,430) · 419 µs | **18,291** (18,158-19,610) · 394 µs | **7,822** (6,581-8,400) · 702 µs | **21,289** (20,507-21,556) · 345 µs |
| `eth_getLogs_erc20` | **524** (522-578) · 9574 µs | **477** (434-537) · 16459 µs | **356** (314-366) · 21755 µs | **362** (345-366) · 21888 µs | **360** (358-406) · 21718 µs | **120** (114-124) · 65136 µs | **454** (377-462) · 14553 µs |

#### ZEVM stage breakdown (`zevm_telemetry`, first profiled round)

Milliseconds inside `engine_newPayloadV3` block import. Stages are not exclusive of worker threads.

| Workload | Total | stateReplay | sigRecovery | evmExec | hostState | txsRoot | receiptsRoot | storageRoots | stateRoot | persist |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| `compute_keccak_alu` | 46.1 | 0.0 | 2.6 | 41.0 | 0.0 | 0.0 | 0.0 | 0.5 | 1.6 | 0.0 |
| `erc20_500tx` | 10.0 | 0.0 | 3.6 | 0.9 | 0.3 | 0.7 | 0.5 | 0.7 | 1.6 | 0.4 |
| `storage_cold_1200slots` | 4.6 | 0.0 | 0.4 | 0.7 | 0.4 | 0.0 | 0.0 | 1.4 | 1.4 | 0.3 |
| `eth_transfers_1000tx` | 13.5 | 0.0 | 7.6 | 0.0 | 0.0 | 1.0 | 0.7 | 0.6 | 1.6 | 0.1 |
| `precompile_ecrecover_4k` | 127.6 | 0.0 | 0.3 | 124.8 | 0.0 | 0.0 | 0.0 | 0.5 | 1.4 | 0.0 |
| `precompile_modexp256_5k` | 50.6 | 0.0 | 0.3 | 47.9 | 0.0 | 0.0 | 0.0 | 0.5 | 1.4 | 0.0 |
| `precompile_bn254mul_2k` | 77.7 | 0.0 | 0.4 | 75.0 | 0.0 | 0.0 | 0.0 | 0.5 | 1.4 | 0.0 |
| `erc20_500tx_warm` | 9.6 | 0.0 | 3.7 | 0.8 | 0.3 | 0.7 | 0.5 | 0.7 | 1.6 | 0.1 |
| `prestate_accounts_1000tx` | 14.9 | 0.0 | 7.3 | 0.0 | 0.0 | 1.0 | 0.7 | 0.6 | 3.1 | 0.3 |
| `prestate_erc20_500tx` | 9.2 | 0.0 | 2.3 | 0.9 | 0.4 | 0.7 | 0.5 | 1.5 | 1.6 | 0.2 |
| `cold_accounts_1000tx` | 72.0 | 16.5 | 7.6 | 0.0 | 0.0 | 1.0 | 0.7 | 16.8 | 26.6 | 0.4 |
| `cold_erc20_500tx` | 9.2 | 0.0 | 2.2 | 1.0 | 0.5 | 0.7 | 0.5 | 1.6 | 1.6 | 0.2 |
