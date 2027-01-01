This page defines trusted-mode core reads and marks the subset that is also available in light mode.

> Normative sources: [`docs/specs/prd.md`](https://github.com/evmts/zevm/blob/main/docs/specs/prd.md) and [`docs/specs/json-rpc-contract.md`](https://github.com/evmts/zevm/blob/main/docs/specs/json-rpc-contract.md).
>
> This page is an operational summary. For API-contract disputes, follow those normative sources.

## Shared Types

| Type | Contract |
| --- | --- |
| `BlockTag` | `latest`, `earliest`, `pending`, `safe`, `finalized`, or numeric quantity |
| `TrustedBlockSelector` | any `BlockTag` |
| `StorageRequest` | object keyed by `Address`; each value is an array of `Bytes32` storage slots |
| `FeeHistoryResult` | object with `oldestBlock`, `baseFeePerGas`, `gasUsedRatio`, and optional `reward` |

## Trusted-Mode Block Selectors

| Selector | Meaning |
| --- | --- |
| `latest` | current canonical local head |
| `pending` | alias of `latest`, except that `eth_getTransactionCount` also counts the sender's consecutive pending pool transactions |
| `safe` | alias of `latest` |
| `finalized` | alias of `latest` |
| `earliest` | block `0` |
| numeric quantity | exact local block number |

Malformed selectors return `-32602`.

For trusted-mode state-backed reads (`eth_getBalance`, `eth_getCode`, `eth_getStorageAt`, `eth_getStorageValues`, `eth_getProof`, and `eth_getTransactionCount`), a selector names the state at the end of any block at or below the current local head. `earliest`, numeric selectors, and canonical block hashes are accepted. A selector above the head returns `-32602`. In fork mode a past-block read fails because the local node holds no upstream history.

## Shared Read Methods (Trusted + Light)

These methods exist in both modes.

For this table, the `Errors` column is trusted-mode scoped. In light mode, these same methods follow the separate light-mode contract, including readiness and proof-verification errors (`-32011`, `-32014`, `-32015` where applicable), in [Verified Light-Mode Reads](./verified-light-mode-reads).

| Method | Exact params | Exact result | Errors |
| --- | --- | --- | --- |
| `eth_chainId` | `[]` or omitted | `QuantityHex` | trusted mode: `-32602` for non-empty params; light mode: see [Verified Light-Mode Reads](./verified-light-mode-reads) |
| `eth_blockNumber` | `[]` or omitted | `QuantityHex` | trusted mode: `-32602` for non-empty params; light mode: see [Verified Light-Mode Reads](./verified-light-mode-reads) |
| `eth_getBalance` | `[address, block]` | `QuantityHex` | trusted mode: `-32602` malformed address or selector; light mode: see [Verified Light-Mode Reads](./verified-light-mode-reads) |
| `eth_getCode` | `[address, block]` | `HexData` | trusted mode: `-32602` malformed address or selector; light mode: see [Verified Light-Mode Reads](./verified-light-mode-reads) |
| `eth_getStorageAt` | `[address, slot, block]` | `Bytes32` | trusted mode: `-32602` malformed address, slot, or selector; light mode: see [Verified Light-Mode Reads](./verified-light-mode-reads) |
| `eth_getTransactionCount` | `[address, block]` | `QuantityHex` | trusted mode: `-32602` malformed address or selector; light mode: see [Verified Light-Mode Reads](./verified-light-mode-reads) |

Trusted-mode state-backed read selectors follow the rule above.

## Trusted-Only Read Extensions

Except for `eth_feeHistory` and the other methods listed as available in light mode under [Mode Gating](#mode-gating), these methods are trusted-mode only and return `-32010` in light mode.

| Method | Exact params | Exact result | Errors |
| --- | --- | --- | --- |
| `eth_accounts` | `[]` or omitted | array of 10 managed dev-account addresses in ascending index order | `-32602` for non-empty params |
| `eth_coinbase` | `[]` or omitted | `Address` | `-32602` for non-empty params |
| `eth_gasPrice` | `[]` or omitted | `QuantityHex` | `-32602` for non-empty params |
| `eth_maxPriorityFeePerGas` | `[]` or omitted | `QuantityHex` | `-32602` for non-empty params |
| `eth_blobBaseFee` | `[]` or omitted | `QuantityHex` | `-32602` for non-empty params |
| `eth_feeHistory` | `[blockCount, newestBlock]` or `[blockCount, newestBlock, rewardPercentiles]` | `FeeHistoryResult` | `-32602` malformed block count, selector, or percentiles |
| `eth_getStorageValues` | `[storageRequest, block]` | object keyed by `Address`, each value an array of `Bytes32` in requested slot order | `-32602` malformed or empty request, malformed address, slot, or selector |
| `eth_getProof` | `[address, storageKeys, block]` | account proof object with live account fields and requested storage values | `-32602` malformed address, storage key, or selector |
| `eth_config` | `[]` or omitted | EIP-7910 object `{ current, next, last }`; each fork config has `activationTime`, `blobSchedule` (`baseFeeUpdateFraction`, `max`, `target`), `chainId`, `forkId`, `precompiles`, `systemContracts`; `next` and `last` are `null` when no fork is scheduled | `-32602` for non-empty params |

`eth_getStorageValues` is a trusted-mode batch storage extension. `storageRequest` must be a non-empty object whose keys are addresses and whose values are arrays of storage slots:

```json
{
  "0xf39Fd6e51aad88F6F4ce6aB8827279cffFb92266": [
    "0x0000000000000000000000000000000000000000000000000000000000000000"
  ]
}
```

The `block` selector follows the same rule as other trusted-mode state-backed reads.

## Managed Accounts (Summary)

- `eth_accounts` returns the 10 deterministic managed dev-account addresses in ascending index order.
- `eth_coinbase` returns the current trusted-mode coinbase (default managed account index `0`).
- For mnemonic, derivation root, full address/private-key table, and signing behavior, see [Managed Dev Wallet (Trusted Mode)](./managed-dev-wallet).

## `FeeHistoryResult`

Shape:

```json
{
  "oldestBlock": "0x0",
  "baseFeePerGas": ["0x3b9aca00", "0x3b9aca00"],
  "gasUsedRatio": [0.0],
  "reward": [["0x0"]]
}
```

Rules:

- `oldestBlock`: `QuantityHex`
- `baseFeePerGas`: length `N + 1`
- `gasUsedRatio`: length `N`
- `reward`: optional; when present, length `N`, each inner array length equals requested percentile count
- when `reward` is present, each reward entry for an empty block is `0x0`
- `N` is the number of returned blocks after truncation

## `eth_feeHistory` Exact Behavior

Supported params:

- `[blockCount, newestBlock]`
- `[blockCount, newestBlock, rewardPercentiles]`

Validation:

- tuple length must be 2 or 3
- `blockCount` must decode as `QuantityHex` and be `>= 1`
- `newestBlock` must resolve as a trusted selector
- if `rewardPercentiles` is present, it must be an array with length `<= 100`
- each percentile value must be finite and within `0 <= p <= 100`
- percentile values must be non-decreasing

Bounds and truncation:

- max effective `blockCount` is `1024`
- range is truncated at genesis when needed
- truncation does not produce an error

Result rules:

- `oldestBlock` is `QuantityHex`
- `baseFeePerGas` length is `N + 1`
- `gasUsedRatio` length is `N`
- `reward` is omitted when percentiles are omitted
- when `reward` is present, outer length is `N`; each inner array length equals requested percentile count
- when `reward` is present, each reward entry for an empty block is `0x0`

`N` is the number of returned blocks after truncation.

## Mode Gating

- `eth_accounts`, `eth_coinbase`, `eth_getStorageValues`, `eth_getProof`, and `eth_config` are trusted-mode only and return `-32010` in light mode.
- `eth_feeHistory` is also served in light mode from verified headers, with a maximum effective `blockCount` of `64`. See [Verified Light-Mode Reads](./verified-light-mode-reads).
- The account and head reads above and `eth_gasPrice`, `eth_maxPriorityFeePerGas`, and `eth_blobBaseFee` are available in light mode with a separate contract and distinct error surface: [Verified Light-Mode Reads](./verified-light-mode-reads).

## Example: `eth_getBalance`

Request:

```json
{
  "jsonrpc": "2.0",
  "id": 1,
  "method": "eth_getBalance",
  "params": ["0xf39Fd6e51aad88F6F4ce6aB8827279cffFb92266", "latest"]
}
```

Response:

```json
{
  "jsonrpc": "2.0",
  "id": 1,
  "result": "0x21e19e0c9bab2400000"
}
```

## Example: `eth_feeHistory`

Request:

```json
{
  "jsonrpc": "2.0",
  "id": 2,
  "method": "eth_feeHistory",
  "params": ["0x2", "latest", [25, 75]]
}
```

Response shape:

```json
{
  "jsonrpc": "2.0",
  "id": 2,
  "result": {
    "oldestBlock": "0x0",
    "baseFeePerGas": ["0x3b9aca00", "0x3b9aca00", "0x3b9aca00"],
    "gasUsedRatio": [0.0, 0.0],
    "reward": [["0x0", "0x0"], ["0x0", "0x0"]]
  }
}
```

## Related Pages

- [Managed Dev Wallet (Trusted Mode)](./managed-dev-wallet)
- [Verified Light-Mode Reads](./verified-light-mode-reads)
- [Simulation](./simulation)
- [Transactions And Mining](./transactions-and-mining)
