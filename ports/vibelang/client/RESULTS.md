# Client verification on 2026-12-25

The Zig baseline was built from `c65784dd31e945667f70eb0ef04affbb48b57782`
on an Apple M3 Max using Zig 0.15.2 ReleaseFast with its pinned dependency
checkouts and their existing Voltaire static archive. All 17 build steps passed.
The VibeLang compiler at `1ac0a844` built the four Bun executables.
The native preview failed with AOT005. Both CLI binaries reported 0.3.0.

## Fork-aware signing

The Zig Debug build of [a8773412](https://github.com/evmts/zevm/commit/a87734120376384dd6c0f6787a204ae782bbcdeb)
and this revised Bun port both signed for the pending block. Before the change
the development accounts used a chain ID even on Frontier. The signed
transaction failed strict historical replay. Wire admission remains unchanged.

- `node test/legacy-signing.mjs CLIENT_BINARY` passed for each client on
  Frontier, Homestead, Spurious Dragon and Prague. The test checks the
  envelope, matching signed and submitted bytes, historical balance and nonce.
- `node test/compare.mjs "$REF" build/zevm 21260 frontier homestead spurious`
  found **zero differences across 12,983 requests**. The transaction scenario
  matched all 187 requests per fork. The two earlier groups of 31 differences
  did not recur. The harness normalized 42 storage maps across the three forks.
- `node test/history.mjs "$REF" build/zevm` matched 72 reads per client.

A separate run with the signing correction applied to Zig `c735f4fa` replayed
the five state-fuzz sequences listed below. All 15,000 steps completed with
zero differences, reference replay errors or clock differences. This does
not establish which intervening change resolved the original discrepancies.

The focused runs used Zig 0.15.2 and the rebuilt Bun client
(SHA-256 `416ce2bf02b5319ea0e18a85fb336ac530848d92b6b605ba6be4b8fe77c42dc3`).
The other eleven schedules, upstream forks and Engine scenarios were outside
this retest.

## Focused retest

The Zig Debug build from [bf42c27e](https://github.com/evmts/zevm/commit/bf42c27e9eefdb13abbd6e2be43a14e9413aac03)
and the existing Bun client produced the following results on 2026-12-25.

- `node test/history.mjs "$REF" build/zevm` passed 72 reads per client. The
  test requires equal balances and proofs for blocks 0–8 before and after a
  revert, with and without a nonce edit. The stricter test fails at block 3
  on the original Zig reference with the edit.
- `node test/compare.mjs "$REF" build/zevm 21260 frontier homestead` failed
  with 31 differences in 4,287 requests per fork. Both were in the transaction
  suite. For example, Zig returned an internal error for a historical storage
  read at block 1. The port returned the zero slot. Upstream forking was skipped.

The remaining tables record the original run against `c65784dd`.

## Public fixtures and focused checks

| Check | Observed outcome |
|---|---|
| ethereum/tests BlockchainTests | 1,142 passed, 0 failed, 0 unsupported across 347 files and 2,548 blocks |
| Vector runner | 24,287 passed, 0 failed across 257 input files, including 5 files with unknown format |
| Chain selection | 35 names, 9 aliases, override and invalid input cases passed. The registry text, genesis, mined blocks, call gas and transaction receipts matched Zig |
| Persistence | Both clients recovered equal blocks, receipts, balances, logs, proofs, nonce and transaction data after SIGKILL. The port also passed edit, revert, second restart, lock, corruption and chain identity checks |
| Historical reads | All 72 port reads succeeded. The control matched Zig. One nonce edit caused Zig to fail at blocks 3 through 7 before and after revert. Account proofs were checked with @ethereumjs/mpt |
| Native secp256k1 binding | 3,210 cross-library recovery checks, zero differences |

Unsupported files in BasicTests were `blockgenesistest.json`, `crypto.json`,
`difficultyCustomHomestead.json`, `difficultyCustomMainNetwork.json`
and `difficultyRopsten.json`. The legacy blockchain directories, EEST,
Engine-only scenarios, upstream fork and light sync corpora were not rerun
for these results.

## Differential RPC tests

Across 62,165 requests, 62 differed. The Zig reference returned
`-32603 Internal error` for every difference, all historical reads or calls
in the two schedules that precede EIP-155. The matrix exits nonzero.
The harness normalizes unordered storage maps and zero slots for three
account/dump methods. The normalized column counts each use.

| Schedule | Requests | Different | Normalized |
|---|---:|---:|---:|
| frontier | 4,287 | 31 | 14 |
| homestead | 4,287 | 31 | 14 |
| spurious | 4,409 | 0 | 14 |
| byzantium | 4,409 | 0 | 14 |
| petersburg | 4,409 | 0 | 14 |
| istanbul | 4,436 | 0 | 14 |
| berlin | 4,444 | 0 | 14 |
| london | 4,476 | 0 | 14 |
| merge | 4,476 | 0 | 14 |
| shanghai | 4,476 | 0 | 14 |
| cancun | 4,524 | 0 | 15 |
| prague | 4,508 | 0 | 15 |
| osaka | 4,500 | 0 | 15 |
| ladder | 4,524 | 0 | 15 |

Five deterministic state fuzz runs of 3,000 steps each had zero clock
differences. Across Prague seeds 902 and 404, Berlin 903, Shanghai 914
and Cancun 921, there were 26 replay discrepancies with independently
verified port proofs. Prague seed 902 also had one invalid slot at step 2237.
Zig reported an internal error and the port reported invalid parameters.
The fuzzer exits nonzero on either category.

## Block import

Five fresh processes per client and workload, 25 blocks each. Warm samples
cover blocks 6 through 25. Times are milliseconds, reported as medians and
interquartile ranges. The two clients received identical payloads over
loopback. The harness compared Engine replies, final blocks, receipts and
account proofs before timing, and validated the Engine replies again during
timing. CPU from macOS `ps` has coarse resolution. Other work was active on
the machine. These numbers describe this run, not a release performance gate.

| workload | tx/block | Mgas/block | client | cold block | warm block | warm Mgas/s | CPU/block | ready | RSS MiB |
|---|---|---|---|---|---|---|---|---|---|
| empty | 0 | 0.00 | zig | 1.84 [1.79–1.88] | 1.02 [0.84–1.62] | 0 | 0.0 | 11.22 [9.68–11.53] | 7 |
| empty | 0 | 0.00 | vibelang | 6.43 [6.06–8.23] | 2.09 [1.77–2.63] | 0 | 2.4 | 182.46 [175.16–184.52] | 73 |
| transfers | 200 | 4.20 | zig | 7.56 [5.92–8.46] | 6.37 [5.46–7.47] | 659 | 14.0 | 9.89 [9.63–12.31] | 17 |
| transfers | 200 | 4.20 | vibelang | 63.68 [60.69–69.39] | 46.56 [44.23–50.50] | 90 | 60.8 | 164.13 [163.48–166.77] | 142 |
| token | 200 | 8.94 | zig | 9.20 [8.74–12.61] | 7.62 [6.77–9.15] | 1172 | 15.2 | 10.24 [9.38–10.26] | 39 |
| token | 200 | 8.94 | vibelang | 75.55 [71.52–80.07] | 52.31 [49.60–56.14] | 171 | 69.2 | 170.20 [166.56–185.86] | 157 |
| compute | 5 | 15.00 | zig | 5.16 [4.94–5.52] | 2.11 [1.89–2.35] | 7115 | 1.2 | 8.42 [8.22–10.40] | 22 |
| compute | 5 | 15.00 | vibelang | 40.88 [40.05–42.81] | 17.93 [15.59–21.66] | 836 | 26.0 | 170.81 [169.70–172.16] | 115 |
| mixed | 182 | 12.14 | zig | 8.60 [7.19–13.31] | 6.41 [5.76–8.35] | 1894 | 13.6 | 8.72 [8.37–13.96] | 37 |
| mixed | 182 | 12.14 | vibelang | 81.25 [75.10–91.43] | 52.42 [49.43–54.88] | 232 | 72.0 | 167.57 [165.38–168.63] | 154 |

The built-in VibeLang interpreter took 2.0 to 8.5 times the Zig warm-block
time. This benchmark predates the final chain selector and development
signer changes. It exercises the default Cancun Engine configuration.
The separate Guillotine port was outside this measurement.
