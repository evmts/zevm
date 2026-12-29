---
title: "Latest-Fork State Tests"
description: "Run Cancun and Prague state tests against ZEVM and investigate mismatches by fork and test category."
---

# Latest-Fork State Tests

`zig build verify-latest-state` runs every Cancun and Prague `GeneralStateTests` post case against ZEVM and reports pass, fail, and unsupported counts per fork and per category.

```bash
zig build verify-latest-state -Doptimize=ReleaseFast
zig build verify-latest-state -Doptimize=ReleaseFast -- --match=stEIP7702 --dump-state-on-mismatch
zig build verify-latest-state -Doptimize=ReleaseFast -- --latest-fork-state-failures=failures.tsv
```

`--latest-fork-state-failures=<path>` writes one tab-separated line per failed post case: fork, category, error, fixture label. The path is relative to the repository root unless absolute. A run with no failures writes an empty file.

## Fixture source

| Fork | Source | Path |
| --- | --- | --- |
| Cancun | `ethereum/tests` (pinned submodule) | `lib/ethereum-tests/fixtures_general_state_tests.tgz` |
| Prague | `ethereum/tests` (pinned submodule) | `lib/ethereum-tests/fixtures_general_state_tests.tgz` |
| Osaka, Amsterdam | `ethereum/execution-specs` fixture releases | not active yet |

The runner reads the archive in place with `std.tar` and `std.compress.flate`. Nothing is extracted to disk. The curated `zig build verify` slice in `tools/external_verify.zig` still reads the extracted `LegacyTests/Cancun/GeneralStateTests` directories.

`ethereum/tests` stopped adding forks after Prague. `ethereum/execution-spec-tests` was archived on July 2, 2026, and fixture releases moved to [`ethereum/execution-specs`](https://github.com/ethereum/execution-specs/releases). To add Osaka or Amsterdam:

1. Pin the `execution-specs` fixture release archive (`fixtures_stable.tar.gz` or `fixtures_develop.tar.gz`) with a SHA-256 hash.
2. Point `--latest-fork-state-archive=<path>` at it. The archive holds the same state-test JSON shape under `state_tests/`. Map that root in `latestForkStateCategory`.
3. Add the fork to `latest_fork_state_forks` and its floors to the baseline.

## Classification

Each post case in a `Cancun` or `Prague` section gets one result:

| Result | Meaning |
| --- | --- |
| `passed` | The post-state root and logs hash match. For `expectException` cases, ZEVM also rejected the transaction. |
| `failed` | Any other outcome. The run logs `latest-fork-state: FAIL` with the fixture label and error, then continues. |
| `unsupported` | The category is listed in `latest_fork_state_unsupported_categories` with a reason. The report prints every listed category and its reason. |

Post cases for other forks are counted as `other_fork_cases`.

The category is the directory below `GeneralStateTests/`, for example `stCreate2` or `Cancun/stEIP4844-blobtransactions`.

For `expectException` cases, ZEVM must reject the transaction with the `TxError` the exception name maps to. EEST joins alternatives with `|`; the rejection must match one of them. Every exception name in the pinned Cancun and Prague cases is mapped:

| Fixture exception (`TransactionException.*`) | `TxError` |
| --- | --- |
| `INTRINSIC_GAS_TOO_LOW` | `IntrinsicGasExceedsLimit` |
| `INITCODE_SIZE_EXCEEDED` | `InitcodeTooLarge` |
| `INSUFFICIENT_ACCOUNT_FUNDS`, `GASLIMIT_PRICE_PRODUCT_OVERFLOW` | `InsufficientBalance` |
| `INSUFFICIENT_MAX_FEE_PER_GAS` | `GasPriceBelowBaseFee` |
| `PRIORITY_GREATER_THAN_MAX_FEE_PER_GAS` | `TipExceedsFeeCap` |
| `GAS_ALLOWANCE_EXCEEDED` | `BlockGasLimitExceeded` |
| `NONCE_IS_MAX` | `NonceMismatch` |
| `SENDER_NOT_EOA` | `SenderNotEOA` |
| `TYPE_3_TX_BLOB_COUNT_EXCEEDED` | `TooManyBlobs` |
| `TYPE_3_TX_CONTRACT_CREATION` | `ContractCreationNotAllowed` |
| `TYPE_3_TX_INVALID_BLOB_VERSIONED_HASH` | `InvalidBlobVersionedHash` |
| `TYPE_3_TX_ZERO_BLOBS` | `EmptyBlobHashes` |

A name without a mapping accepts any rejection. The state-root check applies in every case.

A state test models a block that holds one transaction. The runner passes the fork's whole blob gas budget (6 blobs on Cancun, 9 on Prague) as `ProcessTransactionOptions.remaining_block_blob_gas`, so `tx_processor` rejects a blob transaction that cannot fit the block.

## Baseline

`tools/latest_fork_state_baseline.json` holds the minimum `passed` count for each fork and category. A full run fails with `LatestForkStateRegression` when a category falls below its floor or disappears. Runs filtered with `--match` or `--shard` skip the check.

When a fix raises a pass count, raise the floor in the same change. Floors only move up.

## Current results

Pinned `ethereum/tests` `c67e485f`, ZEVM ReleaseFast, about 7 minutes on a shared 16-core host:

```
fork     passed   failed   unsupported   total
Cancun   19732    0        0             19732
Prague   17992    0        0             17992
```

Every floor in `tools/latest_fork_state_baseline.json` equals its category total, so any failing case fails the gate.

Run one fixture with `-- --match=<fixture path fragment> --dump-state-on-mismatch`.

## CI

The `Official External Verification` job runs `zig build verify-latest-state -Doptimize=ReleaseFast` after `zig build verify`. It runs on tag pushes, manual dispatches, and the weekly schedule.
