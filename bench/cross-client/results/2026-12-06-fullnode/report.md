### bench/cross-client/results/2026-12-06-fullnode/disk-r3.json

Recorded 2026-12-06T03:17:28.276Z · x64/linux · 48 CPUs · storage mode `disk` · 3 rounds per client · prestate 0 extra accounts, 0 extra token holders · load average at start 37.7 / 38.0 / 38.5, at end 39.1 / 38.4 / 38.5.

#### Clients, versions, and machine load per round

Load is the host 1 / 5 / 15 minute load average when each round started.

| Client | Storage | Version | Rounds | Load at round start |
|---|---|---|---:|---|
| nethermind (docker) | on-disk (volume) | Nethermind/v2.3.0+8b187c8c-f/linux-x64/dotnet11.0.0 | 3 | 37.7, 36.3, 36.4 |
| reth (docker) | on-disk (volume) | reth/v2.11.0-b9abbcc/x86_64-unknown-linux-gnu | 3 | 36.3, 36.9, 38.3 |
| geth (docker) | on-disk (volume) | Geth/v1.17.12-unstable-91bc0a94-20261205/linux-amd64/go1.27.4 | 3 | 38.1, 38.8, 38.7 |
| zevm (ReleaseFast) | on-disk (host) | zevm/0.1.0 | 3 | 38.8, 39.1, 39.5 |
| zevm-flat (FlatDB+LSM) | on-disk (host) | zevm/0.1.0 | 3 | 40.0, 39.8, 39.6 |
| zevm-flat (profiled) | on-disk (host) | zevm/0.1.0 | 3 | 39.5, 39.5, 39.5 |

#### `engine_newPayloadV3` only

Cell: MGas/s at the median, then median ms and (min-max ms) across rounds. Higher MGas/s is better.

| Workload | Phase | Gas | Txs | nethermind (docker) [on-disk] | reth (docker) [on-disk] | geth (docker) [on-disk] | zevm (ReleaseFast) [on-disk] | zevm-flat (FlatDB+LSM) [on-disk] |
|---|---|---:|---:|---:|---:|---:|---:|---:|
| `compute_keccak_alu` | pre-restart | 25.6M | 10 | **333** · 76.9 ms (46.6-97.7) | **144** · 178 ms (91.9-383) | **127** · 202 ms (182-274) | **242** · 106 ms (72.2-112) | **198** · 130 ms (127-148) |
| `erc20_500tx` | pre-restart | 16.7M | 500 | **177** · 94.6 ms (49.4-114) | **411** · 40.7 ms (37.8-54.6) | **240** · 69.8 ms (58.9-73.8) | **155** · 108 ms (45.7-111) | **330** · 50.7 ms (40.7-59.0) |
| `storage_cold_1200slots` | pre-restart | 26.9M | 12 | **1217** · 22.1 ms (21.9-30.9) | **1081** · 24.8 ms (16.0-715) | **621** · 43.2 ms (40.8-178) | **5125** · 5.2 ms (3.4-6.7) | **1037** · 25.9 ms (20.8-26.7) |
| `eth_transfers_1000tx` | pre-restart | 21.0M | 1000 | **301** · 69.8 ms (26.2-87.5) | **205** · 102 ms (79.1-215) | **109** · 192 ms (76.9-261) | **143** · 147 ms (58.5-212) | **329** · 63.7 ms (40.6-74.5) |
| `precompile_ecrecover_4k` | pre-restart | 13.0M | 10 | **99** · 131 ms (39.5-234) | **68** · 190 ms (117-547) | **53** · 245 ms (244-815) | **29** · 447 ms (369-496) | **38** · 344 ms (154-481) |
| `precompile_modexp256_5k` | pre-restart | 8.0M | 10 | **193** · 41.3 ms (20.0-120) | **89** · 89.6 ms (65.7-107) | **27** · 302 ms (245-319) | **57** · 141 ms (101-171) | **92** · 86.9 ms (60.9-135) |
| `precompile_bn254mul_2k` | pre-restart | 12.6M | 10 | **67** · 188 ms (25.7-244) | **86** · 146 ms (120-256) | **55** · 230 ms (82.0-294) | **58** · 216 ms (155-351) | **98** · 129 ms (91.0-209) |
| `erc20_500tx_warm` | pre-restart | 16.7M | 500 | **264** · 63.4 ms (46.8-66.0) | **344** · 48.7 ms (44.7-79.7) | **440** · 38.1 ms (31.2-87.2) | **350** · 47.8 ms (31.1-162) | **304** · 55.0 ms (34.7-71.3) |

#### `engine_newPayloadV3` + `engine_forkchoiceUpdatedV3`

Cell: MGas/s at the median, then median ms and (min-max ms) across rounds. Higher MGas/s is better.

| Workload | Phase | Gas | Txs | nethermind (docker) [on-disk] | reth (docker) [on-disk] | geth (docker) [on-disk] | zevm (ReleaseFast) [on-disk] | zevm-flat (FlatDB+LSM) [on-disk] |
|---|---|---:|---:|---:|---:|---:|---:|---:|
| `compute_keccak_alu` | pre-restart | 25.6M | 10 | **258** · 99.2 ms (47.2-361) | **143** · 179 ms (96.6-536) | **125** · 204 ms (191-437) | **238** · 107 ms (75.5-113) | **195** · 131 ms (129-150) |
| `erc20_500tx` | pre-restart | 16.7M | 500 | **170** · 98.4 ms (50.3-126) | **384** · 43.6 ms (42.1-64.2) | **173** · 96.5 ms (89.4-103) | **131** · 127 ms (55.7-159) | **275** · 60.9 ms (45.3-63.6) |
| `storage_cold_1200slots` | pre-restart | 26.9M | 12 | **795** · 33.8 ms (22.7-38.7) | **1028** · 26.1 ms (17.2-716) | **503** · 53.4 ms (46.5-200) | **1266** · 21.2 ms (15.9-35.7) | **741** · 36.3 ms (28.8-37.3) |
| `eth_transfers_1000tx` | pre-restart | 21.0M | 1000 | **278** · 75.5 ms (28.6-229) | **193** · 109 ms (80.6-220) | **72** · 293 ms (107-317) | **117** · 180 ms (72.0-231) | **292** · 71.8 ms (45.1-81.2) |
| `precompile_ecrecover_4k` | pre-restart | 13.0M | 10 | **86** · 151 ms (40.3-237) | **67** · 194 ms (118-604) | **40** · 328 ms (247-818) | **29** · 453 ms (371-500) | **38** · 346 ms (156-486) |
| `precompile_modexp256_5k` | pre-restart | 8.0M | 10 | **181** · 44.3 ms (20.8-122) | **75** · 106 ms (66.7-127) | **26** · 311 ms (249-320) | **55** · 144 ms (104-175) | **89** · 89.3 ms (62.6-137) |
| `precompile_bn254mul_2k` | pre-restart | 12.6M | 10 | **66** · 190 ms (26.3-247) | **86** · 147 ms (121-287) | **54** · 235 ms (84.4-296) | **55** · 229 ms (156-352) | **97** · 131 ms (92.7-212) |
| `erc20_500tx_warm` | pre-restart | 16.7M | 500 | **251** · 66.6 ms (47.7-71.7) | **334** · 50.2 ms (46.5-110) | **262** · 63.9 ms (45.8-104) | **274** · 61.1 ms (38.6-205) | **276** · 60.6 ms (45.5-76.8) |

#### JSON-RPC concurrent load (8 keep-alive connections)

Cell: median requests per second (min-max across rounds), then median p50 latency.

| Method | nethermind (docker) [on-disk] | reth (docker) [on-disk] | geth (docker) [on-disk] | zevm (ReleaseFast) [on-disk] | zevm-flat (FlatDB+LSM) [on-disk] |
|---|---:|---:|---:|---:|---:|
| `eth_chainId` | **3,703** (2,567-19,385) · 1774 µs | **4,749** (4,127-6,128) · 1243 µs | **4,257** (3,570-4,710) · 1444 µs | **21,385** (15,173-23,600) · 200 µs | **24,110** (13,212-26,221) · 236 µs |
| `eth_getBalance` | **3,520** (2,637-40,181) · 2053 µs | **5,125** (4,693-5,279) · 1393 µs | **4,675** (4,319-4,749) · 1583 µs | **18,925** (16,555-23,281) · 149 µs | **24,662** (17,519-26,164) · 159 µs |
| `eth_call_erc20_balanceOf` | **2,298** (2,127-26,332) · 3288 µs | **4,377** (3,864-5,425) · 1476 µs | **3,762** (3,683-3,894) · 1899 µs | **9,463** (8,655-11,352) · 501 µs | **13,130** (12,341-13,142) · 460 µs |
| `eth_getBlockByNumber` | **2,774** (1,926-17,476) · 2725 µs | **3,864** (3,665-4,940) · 1631 µs | **1,862** (1,748-1,920) · 3112 µs | **6,562** (5,480-6,983) · 826 µs | **7,828** (6,920-8,115) · 785 µs |
| `eth_getLogs_erc20` | **277** (188-283) · 26540 µs | **248** (224-356) · 23874 µs | **110** (85-128) · 59089 µs | **247** (244-269) · 24985 µs | **283** (262-307) · 21743 µs |

#### zevm-flat (profiled) stage breakdown (`zevm_telemetry`, first profiled round)

Milliseconds inside `engine_newPayloadV3` block import. Stages are not exclusive of worker threads.

| Workload | Total | stateReplay | sigRecovery | evmExec | hostState | txsRoot | receiptsRoot | storageRoots | stateRoot | persist |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| `compute_keccak_alu` | 126.7 | 0.0 | 0.4 | 0.0 | 0.0 | 0.0 | 0.0 | 0.0 | 0.1 | 0.1 |
| `erc20_500tx` | 106.5 | 1.3 | 46.8 | 0.0 | 6.5 | 4.1 | 0.8 | 0.0 | 0.8 | 16.3 |
| `storage_cold_1200slots` | 74.3 | 0.0 | 0.5 | 0.0 | 2.1 | 0.0 | 0.0 | 0.0 | 62.4 | 0.7 |
| `eth_transfers_1000tx` | 67.7 | 2.7 | 35.2 | 0.0 | 0.0 | 4.7 | 5.2 | 0.0 | 0.4 | 12.7 |
| `precompile_ecrecover_4k` | 327.9 | 2.1 | 0.4 | 0.0 | 0.0 | 0.0 | 0.0 | 0.0 | 0.1 | 0.1 |
| `precompile_modexp256_5k` | 171.6 | 0.0 | 0.4 | 0.0 | 0.0 | 0.0 | 0.0 | 0.0 | 0.1 | 0.1 |
| `precompile_bn254mul_2k` | 240.5 | 0.0 | 0.4 | 0.0 | 0.0 | 0.0 | 0.0 | 0.0 | 0.1 | 0.1 |
| `erc20_500tx_warm` | 46.2 | 0.1 | 17.3 | 0.0 | 0.4 | 4.1 | 2.8 | 0.0 | 1.9 | 10.2 |

### bench/cross-client/results/2026-12-06-fullnode/disk-cold-r2.json

Recorded 2026-12-06T03:54:27.207Z · x64/linux · 48 CPUs · storage mode `disk` · 2 rounds per client · prestate 20000 extra accounts, 20000 extra token holders · load average at start 32.0 / 31.0 / 32.8, at end 34.8 / 32.8 / 33.2.

#### Clients, versions, and machine load per round

Load is the host 1 / 5 / 15 minute load average when each round started.

| Client | Storage | Version | Rounds | Load at round start |
|---|---|---|---:|---|
| nethermind (docker) | on-disk (volume) | Nethermind/v2.3.0+8b187c8c-f/linux-x64/dotnet11.0.0 | 2 | 32.0, 32.5 |
| reth (docker) | on-disk (volume) | reth/v2.11.0-b9abbcc/x86_64-unknown-linux-gnu | 2 | 33.5, 34.4 |
| geth (docker) | on-disk (volume) | Geth/v1.17.12-unstable-91bc0a94-20261205/linux-amd64/go1.27.4 | 2 | 34.6, 35.0 |
| zevm (ReleaseFast) | on-disk (host) | zevm/0.1.0 | 2 | 35.5, 35.3 |
| zevm-flat (FlatDB+LSM) | on-disk (host) | zevm/0.1.0 | 2 | 33.1, 34.0 |
| zevm-flat (profiled) | on-disk (host) | zevm/0.1.0 | 2 | 34.8, 34.8 |

#### `engine_newPayloadV3` only

Cell: MGas/s at the median, then median ms and (min-max ms) across rounds. Higher MGas/s is better.

| Workload | Phase | Gas | Txs | nethermind (docker) [on-disk] | reth (docker) [on-disk] | geth (docker) [on-disk] | zevm (ReleaseFast) [on-disk] | zevm-flat (FlatDB+LSM) [on-disk] |
|---|---|---:|---:|---:|---:|---:|---:|---:|
| `compute_keccak_alu` | pre-restart | 25.6M | 10 | **429** · 59.7 ms (59.6-59.7) | **191** · 134 ms (42.9-225) | **91** · 280 ms (192-369) | **352** · 72.7 ms (70.7-74.8) | **275** · 93.1 ms (68.3-118) |
| `erc20_500tx` | pre-restart | 16.7M | 500 | **227** · 73.7 ms (72.4-74.9) | **441** · 37.9 ms (33.8-42.1) | **185** · 90.6 ms (66.5-115) | **565** · 29.6 ms (23.2-36.0) | **588** · 28.5 ms (28.3-28.6) |
| `storage_cold_1200slots` | pre-restart | 26.9M | 12 | **547** · 49.1 ms (25.6-72.5) | **2260** · 11.9 ms (11.0-12.8) | **625** · 43.0 ms (28.6-57.4) | **4146** · 6.5 ms (6.4-6.5) | **1891** · 14.2 ms (14.1-14.3) |
| `eth_transfers_1000tx` | pre-restart | 21.0M | 1000 | **369** · 56.9 ms (37.3-76.4) | **222** · 94.4 ms (72.1-117) | **106** · 198 ms (83.6-312) | **365** · 57.6 ms (50.8-64.4) | **447** · 47.0 ms (40.2-53.8) |
| `precompile_ecrecover_4k` | pre-restart | 13.0M | 10 | **102** · 128 ms (94.0-162) | **108** · 121 ms (102-140) | **88** · 148 ms (130-167) | **44** · 297 ms (293-301) | **64** · 203 ms (191-216) |
| `precompile_modexp256_5k` | pre-restart | 8.0M | 10 | **146** · 54.9 ms (49.6-60.1) | **162** · 49.3 ms (48.9-49.8) | **25** · 322 ms (207-437) | **95** · 84.0 ms (69.6-98.4) | **133** · 60.1 ms (53.9-66.3) |
| `precompile_bn254mul_2k` | pre-restart | 12.6M | 10 | **217** · 58.0 ms (55.0-61.0) | **121** · 104 ms (81.0-128) | **171** · 73.6 ms (67.9-79.3) | **111** · 113 ms (105-121) | **124** · 101 ms (76.7-126) |
| `erc20_500tx_warm` | pre-restart | 16.7M | 500 | **397** · 42.2 ms (40.6-43.8) | **491** · 34.1 ms (31.1-37.1) | **162** · 103 ms (32.8-174) | **396** · 42.3 ms (27.1-57.5) | **522** · 32.1 ms (30.1-34.0) |
| `prestate_accounts_1000tx` | pre-restart | 21.0M | 1000 | **351** · 59.9 ms (59.0-60.8) | **138** · 153 ms (85.3-220) | **87** · 243 ms (102-383) | **187** · 112 ms (62.8-162) | **136** · 155 ms (62.8-246) |
| `prestate_erc20_500tx` | pre-restart | 16.6M | 500 | **250** · 66.5 ms (59.0-74.0) | **144** · 116 ms (42.0-190) | **150** · 111 ms (86.8-135) | **520** · 32.0 ms (27.8-36.2) | **256** · 65.0 ms (59.7-70.3) |
| `cold_accounts_1000tx` | post-restart | 21.0M | 1000 | **98** · 213 ms (203-223) | **167** · 126 ms (110-142) | **94** · 223 ms (178-269) | **145** · 145 ms (129-160) | **215** · 97.5 ms (95.1-99.9) |
| `cold_erc20_500tx` | post-restart | 16.6M | 500 | **123** · 135 ms (125-146) | **69** · 242 ms (105-380) | **149** · 111 ms (99.5-123) | **586** · 28.4 ms (26.3-30.4) | **164** · 101 ms (61.1-141) |

#### `engine_newPayloadV3` + `engine_forkchoiceUpdatedV3`

Cell: MGas/s at the median, then median ms and (min-max ms) across rounds. Higher MGas/s is better.

| Workload | Phase | Gas | Txs | nethermind (docker) [on-disk] | reth (docker) [on-disk] | geth (docker) [on-disk] | zevm (ReleaseFast) [on-disk] | zevm-flat (FlatDB+LSM) [on-disk] |
|---|---|---:|---:|---:|---:|---:|---:|---:|
| `compute_keccak_alu` | pre-restart | 25.6M | 10 | **418** · 61.2 ms (61.0-61.3) | **136** · 188 ms (43.8-333) | **91** · 283 ms (194-371) | **345** · 74.1 ms (71.7-76.5) | **266** · 96.2 ms (69.7-123) |
| `erc20_500tx` | pre-restart | 16.7M | 500 | **198** · 84.5 ms (75.3-93.8) | **425** · 39.4 ms (35.3-43.5) | **138** · 121 ms (88.3-154) | **455** · 36.8 ms (30.2-43.3) | **508** · 33.0 ms (32.7-33.3) |
| `storage_cold_1200slots` | pre-restart | 26.9M | 12 | **487** · 55.1 ms (27.4-82.8) | **2110** · 12.7 ms (11.8-13.6) | **449** · 59.7 ms (30.3-89.2) | **1856** · 14.5 ms (14.4-14.5) | **1252** · 21.4 ms (19.9-22.9) |
| `eth_transfers_1000tx` | pre-restart | 21.0M | 1000 | **273** · 77.0 ms (41.8-112) | **219** · 95.8 ms (73.4-118) | **96** · 218 ms (97.6-338) | **295** · 71.2 ms (66.1-76.2) | **154** · 136 ms (119-154) |
| `precompile_ecrecover_4k` | pre-restart | 13.0M | 10 | **96** · 135 ms (96.3-174) | **107** · 121 ms (102-140) | **82** · 159 ms (149-168) | **44** · 298 ms (294-301) | **63** · 207 ms (194-219) |
| `precompile_modexp256_5k` | pre-restart | 8.0M | 10 | **141** · 56.6 ms (51.7-61.5) | **159** · 50.3 ms (50.0-50.5) | **25** · 324 ms (208-439) | **94** · 85.0 ms (70.7-99.3) | **128** · 62.6 ms (55.8-69.4) |
| `precompile_bn254mul_2k` | pre-restart | 12.6M | 10 | **212** · 59.5 ms (56.5-62.4) | **103** · 122 ms (81.8-163) | **166** · 75.9 ms (71.8-80.0) | **110** · 114 ms (106-122) | **121** · 104 ms (78.7-130) |
| `erc20_500tx_warm` | pre-restart | 16.7M | 500 | **379** · 44.2 ms (42.1-46.2) | **462** · 36.3 ms (34.1-38.5) | **146** · 115 ms (43.4-186) | **340** · 49.2 ms (34.3-64.1) | **470** · 35.6 ms (33.6-37.6) |
| `prestate_accounts_1000tx` | pre-restart | 21.0M | 1000 | **328** · 64.0 ms (63.1-64.8) | **135** · 155 ms (87.3-223) | **82** · 255 ms (118-392) | **145** · 145 ms (98.3-191) | **124** · 170 ms (73.9-266) |
| `prestate_erc20_500tx` | pre-restart | 16.6M | 500 | **241** · 69.0 ms (61.7-76.4) | **122** · 137 ms (43.5-230) | **135** · 123 ms (94.8-152) | **388** · 42.8 ms (38.3-47.3) | **226** · 73.6 ms (68.1-79.1) |
| `cold_accounts_1000tx` | post-restart | 21.0M | 1000 | **97** · 217 ms (207-228) | **139** · 151 ms (112-191) | **87** · 241 ms (194-289) | **131** · 160 ms (145-176) | **190** · 110 ms (110-111) |
| `cold_erc20_500tx` | post-restart | 16.6M | 500 | **100** · 167 ms (126-207) | **67** · 247 ms (106-387) | **130** · 128 ms (108-147) | **427** · 39.0 ms (37.5-40.5) | **147** · 114 ms (70.5-157) |

#### Cold restart after `prestate_erc20_500tx`

Ready = process start until JSON-RPC answers on the reopened data directory (median, min-max).
Blocks lost = blocks the client had answered VALID for and no longer had after a graceful stop.

| Client | Data location | Page cache dropped | Graceful stop | Ready after restart | Blocks lost | Data size at stop |
|---|---|---|---:|---:|---:|---:|
| nethermind (docker) | volume | no | 855 ms | 10967 ms (9198-12736) | 0, 0 | 11.5 MiB |
| reth (docker) | volume | no | 2180 ms | 940 ms (783-1096) | 0, 0 | 9.0 MiB |
| geth (docker) | volume | no | 624 ms | 1168 ms (1158-1179) | 0, 0 | 290.2 MiB |
| zevm (ReleaseFast) | host | no | 88.7 ms | 437 ms (412-463) | 0, 0 | 8.4 MiB |
| zevm-flat (FlatDB+LSM) | host | no | 57.8 ms | 163 ms (147-180) | 0, 0 | 14.1 MiB |
| zevm-flat (profiled) | host | no | 57.7 ms | 143 ms (137-150) | 0, 0 | 14.1 MiB |

#### JSON-RPC concurrent load (8 keep-alive connections)

Cell: median requests per second (min-max across rounds), then median p50 latency.

| Method | nethermind (docker) [on-disk] | reth (docker) [on-disk] | geth (docker) [on-disk] | zevm (ReleaseFast) [on-disk] | zevm-flat (FlatDB+LSM) [on-disk] |
|---|---:|---:|---:|---:|---:|
| `eth_chainId` | **2,274** (2,235-2,313) · 2792 µs | **7,374** (7,282-7,465) · 934 µs | **3,746** (3,633-3,858) · 1417 µs | **29,720** (28,261-31,179) · 187 µs | **28,301** (27,006-29,595) · 199 µs |
| `eth_getBalance` | **3,501** (3,408-3,593) · 2156 µs | **6,334** (6,176-6,491) · 1178 µs | **4,788** (4,612-4,963) · 1593 µs | **32,720** (31,229-34,211) · 150 µs | **28,660** (27,813-29,506) · 170 µs |
| `eth_call_erc20_balanceOf` | **2,822** (2,246-3,398) · 2479 µs | **5,593** (5,583-5,603) · 1340 µs | **4,251** (4,004-4,498) · 1866 µs | **7,814** (7,659-7,968) · 915 µs | **9,655** (6,728-12,581) · 741 µs |
| `eth_getBlockByNumber` | **3,408** (3,356-3,460) · 1904 µs | **5,013** (4,827-5,198) · 1500 µs | **2,353** (2,184-2,521) · 2867 µs | **6,664** (6,224-7,103) · 863 µs | **8,260** (7,047-9,473) · 746 µs |
| `eth_getLogs_erc20` | **144** (143-144) · 48052 µs | **164** (149-178) · 42525 µs | **65** (56-74) · 111704 µs | **158** (142-173) · 41741 µs | **141** (117-165) · 49066 µs |

#### zevm-flat (profiled) stage breakdown (`zevm_telemetry`, first profiled round)

Milliseconds inside `engine_newPayloadV3` block import. Stages are not exclusive of worker threads.

| Workload | Total | stateReplay | sigRecovery | evmExec | hostState | txsRoot | receiptsRoot | storageRoots | stateRoot | persist |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| `compute_keccak_alu` | 69.9 | 0.0 | 0.4 | 0.0 | 0.0 | 0.0 | 0.0 | 0.0 | 0.2 | 0.1 |
| `erc20_500tx` | 24.0 | 0.1 | 12.1 | 0.0 | 0.6 | 1.2 | 0.8 | 0.0 | 2.1 | 3.2 |
| `storage_cold_1200slots` | 13.4 | 0.0 | 0.5 | 0.0 | 2.3 | 0.0 | 0.0 | 0.0 | 9.0 | 0.6 |
| `eth_transfers_1000tx` | 59.0 | 0.3 | 38.0 | 0.0 | 0.0 | 4.3 | 3.9 | 0.0 | 0.9 | 8.8 |
| `precompile_ecrecover_4k` | 153.7 | 0.1 | 0.4 | 0.0 | 0.0 | 0.0 | 0.0 | 0.0 | 0.2 | 0.1 |
| `precompile_modexp256_5k` | 46.8 | 0.0 | 0.5 | 0.0 | 0.0 | 0.0 | 0.0 | 0.0 | 0.2 | 0.1 |
| `precompile_bn254mul_2k` | 79.2 | 0.1 | 0.4 | 0.0 | 0.0 | 0.0 | 0.0 | 0.0 | 0.2 | 0.3 |
| `erc20_500tx_warm` | 27.0 | 0.5 | 13.0 | 0.0 | 1.4 | 1.2 | 0.8 | 0.0 | 3.7 | 3.2 |
| `prestate_accounts_1000tx` | 78.4 | 1.6 | 31.3 | 0.0 | 0.0 | 1.7 | 2.4 | 0.0 | 28.8 | 4.4 |
| `prestate_erc20_500tx` | 105.6 | 0.1 | 76.5 | 0.0 | 5.4 | 1.2 | 0.9 | 0.0 | 14.0 | 3.9 |
| `cold_accounts_1000tx` | 89.5 | 0.9 | 32.8 | 0.0 | 0.0 | 1.6 | 2.2 | 0.0 | 32.8 | 4.5 |
| `cold_erc20_500tx` | 45.8 | 0.5 | 14.1 | 0.0 | 6.3 | 1.2 | 0.8 | 0.0 | 15.9 | 3.4 |


### Zig `ReleaseFast` Full-Node Subsystem Microbenchmarks (`x86_64/linux`, `subsystems/*.json`)

25 samples per benchmark (`bench/flat-db`, `bench/pathtrie`, `bench/lsm`, `bench/fullnode`), zero-allocation steady-state hot paths measured with `bench/harness.zig`.

| Suite | Benchmark | p50 | Mean | Throughput |
|---|---|---:|---:|---:|
| `flat-db` | `codec_account_roundtrip` | **37.7 ns** | 37.8 ns | 26.6M ops/s |
| `flat-db` | `read_cache_account_hit` | **33.3 ns** | 33.5 ns | 30.0M ops/s |
| `flat-db` | `layer_read_depth_8` | **458.6 ns** | 459.2 ns | 2.18M ops/s |
| `flat-db` | `layer_read_depth_32` | **1.81 µs** | 1.81 µs | 554k ops/s |
| `flat-db` | `history_account_at_64blk` | **884.6 ns** | 886.0 ns | 1.13M ops/s |
| `flat-db` | `flush_16_layers_atomic` | **5.42 ms** | 5.71 ms | 184.6 flushes/s |
| `pathtrie` | `path_key_hp_roundtrip` | **285.8 ns** | 286.2 ns | 3.50M ops/s |
| `pathtrie` | `eip1186_prove_and_verify_1k` | **5.50 µs** | 5.49 µs | 181.9k proofs/s |
| `pathtrie` | `apply_10_mutations_over_1k` | **69.64 µs** | 72.66 µs | 14.4k blocks/s |
| `pathtrie` | `apply_100_mutations_over_1k` | **671.75 µs** | 680.24 µs | 1.49k blocks/s |
| `pathtrie` | `apply_500_mutations_over_1k` | **3.36 ms** | 3.36 ms | 298.0 blocks/s |
| `pathtrie` | `parallel_16_storage_tries_x16` | **275.12 µs** | 276.90 µs | 3.63k batches/s |
| `lsm` | `bloom_probe_hit_and_miss` | **22.8 ns** | 22.8 ns | 43.9M probes/s |
| `lsm` | `bloom_build_1024_keys` | **7.90 µs** | 8.12 µs | 126.7k filters/s |
| `lsm` | `kv_get_sstable_hit` | **336.2 ns** | 344.6 ns | 2.97M gets/s |
| `lsm` | `kv_get_sstable_bloom_miss` | **450.0 ns** | 450.0 ns | 2.22M gets/s |
| `lsm` | `kv_write_batch_64_ops` | **43.70 µs** | 45.01 µs | 22.9k batches/s (111.7 MiB/s) |
| `lsm` | `kv_delete_range_128_slots` | **249.03 µs** | 244.73 µs | 4.02k wipes/s |
| `fullnode` | `cold_reopen_o1` | **694.9 ns** | 702.4 ns | 1.44M opens/s |
| `fullnode` | `snap_sink_write_256_accounts` | **33.61 µs** | 38.40 µs | 29.8k chunks/s |
| `fullnode` | `prewarmer_64_accts_64_slots` | **251.20 µs** | 256.34 µs | 3.98k jobs/s |
| `fullnode` | `commit_block_64_dirty_accts` | **1.31 ms** | 1.60 ms | 763.0 blocks/s |
