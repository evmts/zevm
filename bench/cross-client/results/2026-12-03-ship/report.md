### bench/cross-client/results/2026-12-03-ship/ram-r3.json

Recorded 2026-12-04T08:22:51.634Z · arm64/darwin · 16 CPUs · storage mode `ram` · 3 rounds per client · prestate 0 extra accounts, 0 extra token holders · load average at start 7.0 / 6.7 / 6.8, at end 9.7 / 8.7 / 7.7.

#### Clients, versions, and machine load per round

Load is the host 1 / 5 / 15 minute load average when each round started.

| Client | Storage | Version | Rounds | Load at round start |
|---|---|---|---:|---|
| reth (docker) | on-disk (bind) | reth/v2.11.0-b9abbcc/aarch64-unknown-linux-gnu | 3 | 7.0, 7.8, 8.5 |
| reth-serial (docker) | on-disk (bind) | reth/v2.11.0-b9abbcc/aarch64-unknown-linux-gnu | 3 | 8.7, 9.5, 11.2 |
| nethermind (docker) | on-disk (bind) | Nethermind/v2.3.0+8b187c8c-fit/linux-arm64/dotnet11.0.0 | 3 | 10.3, 11.0, 11.2 |
| geth (docker) | on-disk (bind) | Geth/v1.17.12-unstable-074dcec3-20261204/linux-arm64/go1.27.4 | 3 | 10.4, 9.6, 9.2 |
| zevm (docker) | in-ram (none) | zevm/0.1.0 | 3 | 11.5, 11.1, 10.6 |
| zevm (ReleaseFast) | in-ram (none) | zevm/0.1.0 | 3 | 10.6, 10.3, 9.7 |

#### `engine_newPayloadV3` only

Cell: MGas/s at the median, then median ms and (min-max ms) across rounds. Higher MGas/s is better.

| Workload | Phase | Gas | Txs | reth (docker) [on-disk] | reth-serial (docker) [on-disk] | nethermind (docker) [on-disk] | geth (docker) [on-disk] | zevm (docker) [in-ram] | zevm (ReleaseFast) [in-ram] |
|---|---|---:|---:|---:|---:|---:|---:|---:|---:|
| `compute_keccak_alu` | pre-restart | 25.6M | 10 | **766** · 33.4 ms (33.3-34.3) | **795** · 32.2 ms (30.6-33.2) | **611** · 41.9 ms (33.5-104) | **384** · 66.6 ms (64.7-68.0) | **647** · 39.6 ms (38.8-39.9) | **833** · 30.7 ms (30.6-36.2) |
| `erc20_500tx` | pre-restart | 16.7M | 500 | **1835** · 9.1 ms (7.7-9.6) | **2820** · 5.9 ms (5.9-6.4) | **692** · 24.2 ms (20.5-43.9) | **932** · 18.0 ms (15.4-72.8) | **2468** · 6.8 ms (6.4-7.3) | **2537** · 6.6 ms (5.5-6.8) |
| `storage_cold_1200slots` | pre-restart | 26.9M | 12 | **5223** · 5.1 ms (4.0-5.2) | **7876** · 3.4 ms (3.1-3.4) | **2218** · 12.1 ms (9.9-13.5) | **2444** · 11.0 ms (10.1-14.0) | **12603** · 2.1 ms (2.1-2.7) | **14486** · 1.9 ms (1.9-2.2) |
| `eth_transfers_1000tx` | pre-restart | 21.0M | 1000 | **1699** · 12.4 ms (12.2-13.3) | **1983** · 10.6 ms (10.3-11.4) | **1162** · 18.1 ms (14.2-28.2) | **1144** · 18.4 ms (17.4-20.4) | **2606** · 8.1 ms (8.0-8.2) | **2871** · 7.3 ms (7.3-8.1) |
| `precompile_ecrecover_4k` | pre-restart | 13.0M | 10 | **591** · 22.0 ms (21.0-22.8) | **141** · 92.0 ms (91.6-93.3) | **411** · 31.6 ms (29.3-32.9) | **163** · 79.5 ms (60.6-83.9) | **139** · 93.4 ms (93.3-94.6) | **141** · 92.0 ms (90.7-104) |
| `precompile_modexp256_5k` | pre-restart | 8.0M | 10 | **351** · 22.8 ms (22.6-31.4) | **152** · 52.7 ms (52.5-53.3) | **368** · 21.7 ms (21.0-22.8) | **65** · 123 ms (122-132) | **231** · 34.6 ms (34.1-36.4) | **216** · 37.0 ms (35.8-38.9) |
| `precompile_bn254mul_2k` | pre-restart | 12.6M | 10 | **735** · 17.1 ms (16.2-27.2) | **149** · 84.8 ms (82.7-87.0) | **882** · 14.3 ms (11.4-15.1) | **424** · 29.7 ms (29.4-33.5) | **229** · 55.0 ms (54.4-55.5) | **228** · 55.3 ms (55.1-57.7) |
| `erc20_500tx_warm` | pre-restart | 16.7M | 500 | **2363** · 7.1 ms (6.4-7.9) | **2859** · 5.9 ms (5.4-7.7) | **722** · 23.2 ms (15.5-33.5) | **1005** · 16.7 ms (15.3-130) | **2744** · 6.1 ms (6.0-6.1) | **3172** · 5.3 ms (5.1-5.5) |

#### `engine_newPayloadV3` + `engine_forkchoiceUpdatedV3`

Cell: MGas/s at the median, then median ms and (min-max ms) across rounds. Higher MGas/s is better.

| Workload | Phase | Gas | Txs | reth (docker) [on-disk] | reth-serial (docker) [on-disk] | nethermind (docker) [on-disk] | geth (docker) [on-disk] | zevm (docker) [in-ram] | zevm (ReleaseFast) [in-ram] |
|---|---|---:|---:|---:|---:|---:|---:|---:|---:|
| `compute_keccak_alu` | pre-restart | 25.6M | 10 | **752** · 34.0 ms (34.0-35.0) | **782** · 32.7 ms (31.0-33.7) | **599** · 42.7 ms (34.4-104) | **361** · 70.9 ms (67.9-161) | **641** · 39.9 ms (39.1-40.3) | **828** · 30.9 ms (30.7-36.4) |
| `erc20_500tx` | pre-restart | 16.7M | 500 | **1658** · 10.1 ms (8.6-10.3) | **2289** · 7.3 ms (6.8-7.6) | **644** · 26.0 ms (22.3-45.0) | **221** · 75.7 ms (20.5-187) | **2261** · 7.4 ms (7.1-8.1) | **2357** · 7.1 ms (5.9-7.1) |
| `storage_cold_1200slots` | pre-restart | 26.9M | 12 | **4717** · 5.7 ms (4.5-5.7) | **6983** · 3.8 ms (3.5-4.7) | **2047** · 13.1 ms (10.7-14.4) | **2300** · 11.7 ms (11.1-16.3) | **10554** · 2.5 ms (2.5-3.1) | **12590** · 2.1 ms (2.1-2.5) |
| `eth_transfers_1000tx` | pre-restart | 21.0M | 1000 | **1577** · 13.3 ms (12.7-14.2) | **1827** · 11.5 ms (11.2-11.9) | **973** · 21.6 ms (16.8-30.0) | **841** · 25.0 ms (23.0-98.6) | **2374** · 8.8 ms (8.8-8.9) | **2684** · 7.8 ms (7.7-8.6) |
| `precompile_ecrecover_4k` | pre-restart | 13.0M | 10 | **576** · 22.6 ms (21.5-23.3) | **140** · 92.5 ms (92.2-93.9) | **400** · 32.5 ms (30.1-34.0) | **162** · 80.3 ms (61.6-84.4) | **139** · 93.7 ms (93.7-95.0) | **141** · 92.2 ms (90.8-104) |
| `precompile_modexp256_5k` | pre-restart | 8.0M | 10 | **344** · 23.3 ms (23.2-32.2) | **150** · 53.2 ms (53.0-53.7) | **356** · 22.4 ms (21.8-24.1) | **64** · 125 ms (122-133) | **228** · 35.0 ms (34.5-36.7) | **215** · 37.2 ms (36.0-39.2) |
| `precompile_bn254mul_2k` | pre-restart | 12.6M | 10 | **715** · 17.6 ms (16.7-27.9) | **148** · 85.4 ms (83.3-87.6) | **836** · 15.1 ms (12.3-15.9) | **409** · 30.8 ms (30.4-34.1) | **228** · 55.3 ms (54.7-55.8) | **227** · 55.5 ms (55.3-57.9) |
| `erc20_500tx_warm` | pre-restart | 16.7M | 500 | **2190** · 7.6 ms (6.9-8.8) | **2607** · 6.4 ms (6.4-8.7) | **688** · 24.3 ms (16.5-34.5) | **847** · 19.8 ms (17.9-134) | **2452** · 6.8 ms (6.7-6.9) | **2925** · 5.7 ms (5.5-5.9) |

#### JSON-RPC concurrent load (8 keep-alive connections)

Cell: median requests per second (min-max across rounds), then median p50 latency.

| Method | reth (docker) [on-disk] | reth-serial (docker) [on-disk] | nethermind (docker) [on-disk] | geth (docker) [on-disk] | zevm (docker) [in-ram] | zevm (ReleaseFast) [in-ram] |
|---|---:|---:|---:|---:|---:|---:|
| `eth_chainId` | **43,942** (43,031-44,564) · 174 µs | **44,296** (43,116-44,770) · 173 µs | **27,443** (27,041-28,261) · 274 µs | **33,458** (32,812-33,988) · 209 µs | **45,661** (44,926-45,956) · 166 µs | **121,497** (114,381-127,640) · 62 µs |
| `eth_getBalance` | **34,985** (34,687-35,329) · 221 µs | **34,655** (34,295-35,065) · 222 µs | **28,008** (25,341-28,445) · 267 µs | **30,716** (28,470-31,362) · 229 µs | **42,959** (42,735-44,072) · 177 µs | **119,316** (115,417-121,241) · 61 µs |
| `eth_call_erc20_balanceOf` | **30,469** (28,772-31,622) · 251 µs | **31,538** (31,065-32,070) · 244 µs | **26,072** (26,042-26,214) · 279 µs | **24,324** (21,910-24,547) · 260 µs | **36,673** (35,290-38,139) · 207 µs | **60,640** (58,404-63,305) · 71 µs |
| `eth_getBlockByNumber` | **23,761** (23,760-24,506) · 304 µs | **24,401** (24,358-24,777) · 300 µs | **27,480** (26,765-27,855) · 266 µs | **10,990** (10,654-11,093) · 467 µs | **31,106** (30,550-32,311) · 245 µs | **57,564** (55,366-58,341) · 123 µs |
| `eth_getLogs_erc20` | **2,472** (2,014-2,656) · 3101 µs | **2,210** (2,013-2,256) · 3517 µs | **2,107** (2,083-2,285) · 3448 µs | **299** (283-301) · 25742 µs | **2,208** (1,969-2,360) · 3554 µs | **1,861** (1,739-2,175) · 3922 µs |

### bench/cross-client/results/2026-12-03-ship/disk-cold-r3.json

Recorded 2026-12-04T08:28:26.551Z · arm64/darwin · 16 CPUs · storage mode `disk` · 3 rounds per client · prestate 20000 extra accounts, 20000 extra token holders · load average at start 9.7 / 8.7 / 7.7, at end 10.4 / 9.6 / 8.4.

#### Clients, versions, and machine load per round

Load is the host 1 / 5 / 15 minute load average when each round started.

| Client | Storage | Version | Rounds | Load at round start |
|---|---|---|---:|---|
| reth (docker) | on-disk (volume) | reth/v2.11.0-b9abbcc/aarch64-unknown-linux-gnu | 3 | 9.7, 9.9, 10.8 |
| reth-durable (docker) | on-disk (volume) | reth/v2.11.0-b9abbcc/aarch64-unknown-linux-gnu | 3 | 10.6, 11.0, 10.6 |
| reth-serial (docker) | on-disk (volume) | reth/v2.11.0-b9abbcc/aarch64-unknown-linux-gnu | 3 | 10.6, 12.0, 11.5 |
| nethermind (docker) | on-disk (volume) | Nethermind/v2.3.0+8b187c8c-fit/linux-arm64/dotnet11.0.0 | 3 | 11.0, 9.9, 9.2 |
| geth (docker) | on-disk (volume) | Geth/v1.17.12-unstable-074dcec3-20261204/linux-arm64/go1.27.4 | 3 | 7.8, 8.0, 8.6 |
| zevm (docker) | on-disk (volume) | zevm/0.1.0 | 3 | 9.2, 8.5, 9.2 |
| zevm (ReleaseFast) | on-disk (host) | zevm/0.1.0 | 3 | 11.2, 11.0, 10.6 |

#### `engine_newPayloadV3` only

Cell: MGas/s at the median, then median ms and (min-max ms) across rounds. Higher MGas/s is better.

| Workload | Phase | Gas | Txs | reth (docker) [on-disk] | reth-durable (docker) [on-disk] | reth-serial (docker) [on-disk] | nethermind (docker) [on-disk] | geth (docker) [on-disk] | zevm (docker) [on-disk] | zevm (ReleaseFast) [on-disk] |
|---|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| `compute_keccak_alu` | pre-restart | 25.6M | 10 | **488** · 52.4 ms (44.8-55.2) | **434** · 58.9 ms (51.5-61.7) | **462** · 55.4 ms (47.7-61.0) | **208** · 123 ms (74.8-132) | **280** · 91.6 ms (70.1-96.7) | **565** · 45.3 ms (44.9-75.1) | **797** · 32.1 ms (31.8-34.8) |
| `erc20_500tx` | pre-restart | 16.7M | 500 | **1582** · 10.6 ms (10.0-17.4) | **1239** · 13.5 ms (12.1-14.9) | **1550** · 10.8 ms (10.4-12.1) | **309** · 54.2 ms (52.5-54.6) | **815** · 20.5 ms (18.7-23.6) | **1574** · 10.6 ms (8.8-12.9) | **2211** · 7.6 ms (7.6-8.4) |
| `storage_cold_1200slots` | pre-restart | 26.9M | 12 | **4209** · 6.4 ms (5.6-6.7) | **3735** · 7.2 ms (5.8-7.6) | **4658** · 5.8 ms (4.8-7.2) | **1384** · 19.4 ms (19.1-20.9) | **1781** · 15.1 ms (11.6-16.3) | **6896** · 3.9 ms (3.8-5.9) | **8195** · 3.3 ms (3.2-3.5) |
| `eth_transfers_1000tx` | pre-restart | 21.0M | 1000 | **1307** · 16.1 ms (13.4-18.6) | **1116** · 18.8 ms (18.5-20.5) | **1217** · 17.3 ms (14.9-17.9) | **535** · 39.2 ms (35.2-39.6) | **996** · 21.1 ms (14.7-28.8) | **1946** · 10.8 ms (10.1-14.1) | **2246** · 9.3 ms (8.8-10.9) |
| `precompile_ecrecover_4k` | pre-restart | 13.0M | 10 | **382** · 34.0 ms (27.0-39.9) | **268** · 48.4 ms (33.2-50.9) | **67** · 195 ms (168-209) | **281** · 46.2 ms (40.6-55.4) | **143** · 91.1 ms (89.7-114) | **119** · 109 ms (103-131) | **137** · 95.1 ms (92.4-99.0) |
| `precompile_modexp256_5k` | pre-restart | 8.0M | 10 | **236** · 33.9 ms (33.5-36.8) | **156** · 51.2 ms (38.3-54.6) | **70** · 113 ms (96.5-136) | **203** · 39.5 ms (31.3-40.6) | **45** · 176 ms (175-187) | **204** · 39.2 ms (36.0-41.8) | **219** · 36.5 ms (36.1-37.2) |
| `precompile_bn254mul_2k` | pre-restart | 12.6M | 10 | **436** · 28.9 ms (28.5-34.1) | **338** · 37.3 ms (34.1-39.0) | **66** · 191 ms (143-194) | **511** · 24.7 ms (18.2-28.8) | **346** · 36.4 ms (34.4-42.1) | **204** · 61.8 ms (56.2-62.9) | **226** · 55.8 ms (55.0-56.7) |
| `erc20_500tx_warm` | pre-restart | 16.7M | 500 | **1118** · 15.0 ms (14.9-15.0) | **860** · 19.5 ms (15.9-21.7) | **1266** · 13.2 ms (9.8-15.1) | **340** · 49.3 ms (42.1-51.7) | **921** · 18.2 ms (16.4-18.5) | **1944** · 8.6 ms (7.8-8.6) | **2418** · 6.9 ms (6.9-7.0) |
| `prestate_accounts_1000tx` | pre-restart | 21.0M | 1000 | **763** · 27.5 ms (19.3-32.7) | **622** · 33.8 ms (30.3-38.2) | **1102** · 19.1 ms (15.7-24.0) | **333** · 63.1 ms (49.6-64.0) | **516** · 40.7 ms (40.0-41.6) | **1796** · 11.7 ms (11.5-13.1) | **2096** · 10.0 ms (10.0-10.2) |
| `prestate_erc20_500tx` | pre-restart | 16.6M | 500 | **1173** · 14.2 ms (12.0-17.7) | **630** · 26.4 ms (16.8-30.1) | **1208** · 13.8 ms (11.9-17.9) | **347** · 48.0 ms (46.3-52.4) | **524** · 31.7 ms (29.5-32.1) | **1715** · 9.7 ms (8.8-10.8) | **2196** · 7.6 ms (7.5-7.9) |
| `cold_accounts_1000tx` | post-restart | 21.0M | 1000 | **753** · 27.9 ms (27.5-30.7) | **594** · 35.3 ms (32.3-42.7) | **743** · 28.3 ms (26.3-37.7) | **303** · 69.3 ms (67.8-90.4) | **413** · 50.9 ms (45.8-57.7) | **292** · 71.9 ms (59.7-72.4) | **383** · 54.8 ms (53.0-56.5) |
| `cold_erc20_500tx` | post-restart | 16.6M | 500 | **1143** · 14.6 ms (12.7-16.0) | **690** · 24.1 ms (21.1-24.5) | **922** · 18.1 ms (16.5-19.1) | **302** · 55.1 ms (51.8-65.1) | **587** · 28.3 ms (27.6-33.9) | **1602** · 10.4 ms (9.8-10.6) | **2049** · 8.1 ms (7.6-8.4) |

#### `engine_newPayloadV3` + `engine_forkchoiceUpdatedV3`

Cell: MGas/s at the median, then median ms and (min-max ms) across rounds. Higher MGas/s is better.

| Workload | Phase | Gas | Txs | reth (docker) [on-disk] | reth-durable (docker) [on-disk] | reth-serial (docker) [on-disk] | nethermind (docker) [on-disk] | geth (docker) [on-disk] | zevm (docker) [on-disk] | zevm (ReleaseFast) [on-disk] |
|---|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| `compute_keccak_alu` | pre-restart | 25.6M | 10 | **480** · 53.3 ms (45.6-56.1) | **427** · 59.9 ms (52.2-62.6) | **455** · 56.3 ms (48.3-61.9) | **207** · 124 ms (76.1-133) | **277** · 92.4 ms (72.9-98.6) | **539** · 47.5 ms (46.9-83.6) | **642** · 39.9 ms (39.9-40.8) |
| `erc20_500tx` | pre-restart | 16.7M | 500 | **1361** · 12.3 ms (11.3-18.4) | **1094** · 15.3 ms (13.9-17.0) | **1365** · 12.3 ms (12.1-13.6) | **299** · 56.0 ms (53.9-56.1) | **612** · 27.4 ms (24.0-29.6) | **969** · 17.3 ms (15.6-24.9) | **1009** · 16.6 ms (16.3-17.8) |
| `storage_cold_1200slots` | pre-restart | 26.9M | 12 | **3754** · 7.2 ms (6.4-7.5) | **3327** · 8.1 ms (6.6-8.4) | **4209** · 6.4 ms (5.5-8.0) | **1310** · 20.5 ms (20.2-21.9) | **1681** · 16.0 ms (12.1-17.1) | **2432** · 11.0 ms (10.7-15.5) | **2064** · 13.0 ms (12.5-13.1) |
| `eth_transfers_1000tx` | pre-restart | 21.0M | 1000 | **1183** · 17.7 ms (14.9-20.3) | **950** · 22.1 ms (20.0-24.1) | **1104** · 19.0 ms (16.2-19.7) | **499** · 42.1 ms (38.0-42.1) | **779** · 26.9 ms (19.6-32.8) | **1089** · 19.3 ms (19.0-24.8) | **1081** · 19.4 ms (19.1-21.1) |
| `precompile_ecrecover_4k` | pre-restart | 13.0M | 10 | **372** · 34.9 ms (27.7-40.8) | **264** · 49.3 ms (34.2-52.0) | **66** · 196 ms (169-210) | **275** · 47.2 ms (42.0-57.0) | **142** · 91.6 ms (91.1-117) | **97** · 134 ms (110-154) | **130** · 100.0 ms (97.5-103) |
| `precompile_modexp256_5k` | pre-restart | 8.0M | 10 | **230** · 34.8 ms (34.3-37.6) | **153** · 52.2 ms (39.1-55.7) | **70** · 114 ms (97.2-138) | **195** · 41.0 ms (32.6-41.9) | **45** · 179 ms (176-191) | **191** · 41.9 ms (39.0-44.6) | **191** · 41.9 ms (40.9-41.9) |
| `precompile_bn254mul_2k` | pre-restart | 12.6M | 10 | **424** · 29.7 ms (29.6-35.1) | **327** · 38.5 ms (34.9-40.1) | **66** · 192 ms (144-195) | **485** · 26.0 ms (19.2-30.3) | **334** · 37.8 ms (35.1-46.1) | **196** · 64.4 ms (58.8-64.9) | **208** · 60.6 ms (59.8-61.8) |
| `erc20_500tx_warm` | pre-restart | 16.7M | 500 | **1005** · 16.7 ms (15.9-17.4) | **768** · 21.8 ms (18.1-23.9) | **1167** · 14.3 ms (10.5-16.4) | **333** · 50.3 ms (44.6-52.8) | **681** · 24.6 ms (19.4-26.9) | **1122** · 14.9 ms (14.4-16.0) | **1091** · 15.3 ms (15.2-15.4) |
| `prestate_accounts_1000tx` | pre-restart | 21.0M | 1000 | **705** · 29.8 ms (20.6-35.3) | **598** · 35.1 ms (33.0-42.8) | **1010** · 20.8 ms (17.4-25.5) | **327** · 64.2 ms (50.7-65.0) | **474** · 44.3 ms (43.9-50.8) | **859** · 24.4 ms (24.3-26.3) | **874** · 24.0 ms (23.3-24.5) |
| `prestate_erc20_500tx` | pre-restart | 16.6M | 500 | **1041** · 16.0 ms (12.8-19.8) | **551** · 30.2 ms (18.0-31.4) | **1060** · 15.7 ms (13.4-19.9) | **339** · 49.0 ms (47.6-53.7) | **471** · 35.4 ms (33.4-36.5) | **857** · 19.4 ms (18.6-20.6) | **876** · 19.0 ms (18.5-19.6) |
| `cold_accounts_1000tx` | post-restart | 21.0M | 1000 | **719** · 29.2 ms (28.7-32.5) | **571** · 36.8 ms (34.7-45.3) | **697** · 30.1 ms (28.1-40.1) | **294** · 71.4 ms (69.2-93.0) | **368** · 57.0 ms (51.2-61.6) | **244** · 86.1 ms (71.0-88.9) | **302** · 69.5 ms (67.4-72.1) |
| `cold_erc20_500tx` | post-restart | 16.6M | 500 | **1022** · 16.3 ms (14.0-17.6) | **628** · 26.5 ms (23.9-26.7) | **851** · 19.6 ms (18.2-21.1) | **289** · 57.5 ms (53.6-66.4) | **518** · 32.1 ms (31.8-40.1) | **784** · 21.2 ms (19.2-21.6) | **847** · 19.7 ms (18.8-19.9) |

#### Cold restart after `prestate_erc20_500tx`

Ready = process start until JSON-RPC answers on the reopened data directory (median, min-max).
Blocks lost = blocks the client had answered VALID for and no longer had after a graceful stop.

| Client | Data location | Page cache dropped | Graceful stop | Ready after restart | Blocks lost | Data size at stop |
|---|---|---|---:|---:|---:|---:|
| reth (docker) | volume | yes | 2442 ms | 455 ms (430-1349) | 0, 0, 0 | 8.9 MiB |
| reth-durable (docker) | volume | yes | 3585 ms | 646 ms (628-794) | 0, 0, 0 | 9.0 MiB |
| reth-serial (docker) | volume | yes | 3043 ms | 479 ms (479-651) | 0, 0, 0 | 8.9 MiB |
| nethermind (docker) | volume | yes | 473 ms | 4857 ms (4806-5082) | 0, 0, 0 | 11.4 MiB |
| geth (docker) | volume | yes | 1533 ms | 468 ms (425-501) | 0, 0, 0 | 290.1 MiB |
| zevm (docker) | volume | yes | 258 ms | 334 ms (331-355) | 0, 0, 0 | 8.4 MiB |
| zevm (ReleaseFast) | host | no | 97.9 ms | 128 ms (128-149) | 0, 0, 0 | 8.4 MiB |

#### JSON-RPC concurrent load (8 keep-alive connections)

Cell: median requests per second (min-max across rounds), then median p50 latency.

| Method | reth (docker) [on-disk] | reth-durable (docker) [on-disk] | reth-serial (docker) [on-disk] | nethermind (docker) [on-disk] | geth (docker) [on-disk] | zevm (docker) [on-disk] | zevm (ReleaseFast) [on-disk] |
|---|---:|---:|---:|---:|---:|---:|---:|
| `eth_chainId` | **22,380** (22,284-27,904) · 329 µs | **16,548** (16,044-19,089) · 466 µs | **22,633** (15,740-25,310) · 339 µs | **18,755** (17,929-18,893) · 399 µs | **22,921** (17,571-22,955) · 311 µs | **36,652** (36,241-41,038) · 204 µs | **113,207** (112,553-115,529) · 65 µs |
| `eth_getBalance` | **17,818** (17,267-23,270) · 423 µs | **14,589** (13,493-14,600) · 525 µs | **17,235** (12,573-20,320) · 446 µs | **19,454** (17,831-19,910) · 393 µs | **22,018** (19,235-22,912) · 317 µs | **36,335** (34,903-37,179) · 208 µs | **110,653** (101,027-117,627) · 67 µs |
| `eth_call_erc20_balanceOf` | **17,416** (16,804-21,925) · 441 µs | **12,690** (12,615-14,245) · 607 µs | **17,638** (13,825-19,981) · 439 µs | **12,371** (11,517-15,880) · 593 µs | **18,528** (17,596-18,647) · 353 µs | **31,606** (31,586-33,054) · 238 µs | **55,239** (53,866-57,907) · 82 µs |
| `eth_getBlockByNumber` | **12,613** (10,613-14,731) · 585 µs | **9,755** (9,315-10,307) · 758 µs | **12,842** (10,148-14,054) · 560 µs | **17,924** (15,929-20,485) · 414 µs | **8,520** (8,095-8,930) · 620 µs | **28,172** (27,975-28,280) · 270 µs | **55,589** (50,466-56,298) · 111 µs |
| `eth_getLogs_erc20` | **273** (249-319) · 28591 µs | **241** (233-265) · 30951 µs | **291** (257-309) · 27493 µs | **424** (404-442) · 15940 µs | **122** (117-130) · 62910 µs | **598** (548-607) · 11703 µs | **595** (582-603) · 11835 µs |
