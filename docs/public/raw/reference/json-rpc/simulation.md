Trusted mode supports all simulation methods on this page. Light mode runs `eth_call`, `eth_estimateGas`, and `eth_createAccessList` against the selected verified execution state. See [Verified Light-Mode Reads](./verified-light-mode-reads) for selectors, readiness, and proof errors.

These methods execute on a checkpoint-and-revert path and do not mutate canonical state.

## Trusted-Mode Methods

| Method | Exact params | Exact result | Errors |
| --- | --- | --- | --- |
| `eth_call` | `[tx]`, `[tx, block]`, or `[tx, block, stateOverrides]` | `HexData` | `-32602` malformed tx, selector, or overrides; `3` revert with revert data; `-32000` out of gas |
| `eth_estimateGas` | `[tx]`, `[tx, block]`, or `[tx, block, stateOverrides]` | `QuantityHex` | `-32602` malformed tx, selector, or overrides; `3` revert with revert data; `-32000` out of gas |
| `eth_createAccessList` | `[tx]` or `[tx, block]` | object with `accessList` and `gasUsed` | `-32602` malformed tx or selector; `-32603` unrecoverable execution failure |
| `eth_simulateV1` | `[payload]` or `[payload, block]` | array of simulated block result objects | `-32602` malformed payload or selector; per-call execution failures are returned inside call results; `-32010` in light mode |
| `testing_buildBlockV1` | `[parentHash, payloadAttributes, transactions|null, extraData]` | engine API builder payload envelope | `-32602` malformed params; `-32000` when supplied transactions cannot be applied; `-32010` in light mode |

Any tuple length not listed above returns `-32602`.

Execution outcome semantics:

- success path:
  - `eth_call` returns `HexData`
  - `eth_estimateGas` returns `QuantityHex`
  - `eth_createAccessList` returns a generated access-list envelope; the current implementation returns an empty access list when no tracer-derived entries are available
  - `eth_simulateV1` returns block-scoped call result objects and reverts all canonical state changes before responding
  - `testing_buildBlockV1` builds a payload envelope without changing the canonical chain or head
- runtime execution failure path: a revert returns error code `3` with message `execution reverted` and the revert output as `data`; out of gas returns `-32000` (`out of gas`); validation failures keep their execution-apis codes, for example `-38013` (`intrinsic gas too low`) and `-38014` (`insufficient funds`)
- omitted transaction field defaults:
  - `from`: trusted runtime coinbase
  - `gas`: selected simulation block gas limit
  - `gasPrice`: trusted runtime gas price
  - `value`: `0x0`
  - `nonce`: no nonce check
  - `data`/`input`: empty bytes
- create semantics:
  - omitted `to` or `to: null` executes the request as contract creation
  - create simulations use the sender's current nonce for CREATE address and collision semantics
  - created code and the temporary sender nonce increment are reverted before the response
- gas estimation:
  - computes intrinsic gas for the runtime-owned active hardfork and whether the request is create or call
  - uses the explicit `gas` value as the upper bound when present; otherwise uses the selected simulation block gas limit; on Osaka, both are limited by the EIP-7825 transaction gas cap
  - rejects upper bounds below intrinsic gas or above the selected block gas limit with `-32603`
  - requires the upper bound to execute successfully, then binary-searches for the lowest successful gas limit in `[intrinsic, upperBound]`
- block environment:
  - current-head simulations use the trusted runtime chain ID, coinbase, head block number, head timestamp, gas limit, base fee, blob base fee, and active one-shot block-environment overrides
  - a past-block simulation runs on the state at the end of the selected block, with that block's header fields and the block hashes before it; pending block-environment overrides do not apply
  - `eth_call`, `eth_estimateGas`, and `eth_createAccessList` accept any block at or below the head. With `--datadir` the state comes from the recorded pre-images inside the `--history-retention` window; otherwise the node re-executes blocks. A selector above the head returns `-32602`. In fork mode a past block returns `-32603` because the local node holds no upstream history
  - `debug_traceCall` is current-head only; a selector that resolves to a non-head block returns `-32602`
  - omitted `gas` defaults to the selected simulation block gas limit

## `TransactionRequest`

Allowed fields only:

| Field | Type | Rule |
| --- | --- | --- |
| `from` | `Address` | optional |
| `to` | `Address` or `null` | omitted or `null` for create |
| `gas` | `QuantityHex` | optional |
| `gasPrice` | `QuantityHex` | optional |
| `maxFeePerGas` | `QuantityHex` | optional dynamic-fee field |
| `maxPriorityFeePerGas` | `QuantityHex` | optional dynamic-fee field |
| `maxFeePerBlobGas` | `QuantityHex` | optional blob-fee field |
| `value` | `QuantityHex` | optional |
| `nonce` | `QuantityHex` | optional |
| `chainId` | `QuantityHex` | optional |
| `type` | `QuantityHex` | optional transaction type |
| `accessList` | access-list array | optional |
| `blobVersionedHashes` | array of `Hash32` | optional |
| `blobs`, `commitments`, `proofs` | arrays | accepted and shape-validated for blob-style requests |
| `authorizationList` | array | accepted and shape-validated for EIP-7702-style requests |
| `data` | `HexData` | optional |
| `input` | `HexData` | optional alias of `data` |

Rules:

- `data` and `input` may both be omitted
- if both are present, they must be byte-identical
- any field not listed above returns `-32602`
- transaction types `0x0` through `0x4` are accepted by the simulation parser; unsupported type values return an RPC error

## `StateOverrideSet`

`stateOverrides` is an object keyed by address. Each value may include:

| Field | Type |
| --- | --- |
| `balance` | `QuantityHex` |
| `nonce` | `QuantityHex` |
| `code` | `HexData` |
| `storage` | object mapping `Bytes32` slot -> `Bytes32` value |
| `state` | object mapping `Bytes32` slot -> `Bytes32` value, replacing existing storage |
| `stateDiff` | object mapping `Bytes32` slot -> `Bytes32` value |
| `movePrecompileToAddress` | `Address`, for `eth_simulateV1` precompile move tests |

Example:

```json
{
  "0x0000000000000000000000000000000000000001": {
    "balance": "0xde0b6b3a7640000",
    "nonce": "0x1",
    "code": "0x60006000",
    "storage": {
      "0x0000000000000000000000000000000000000000000000000000000000000000": "0x0000000000000000000000000000000000000000000000000000000000000001"
    }
  }
}
```

## Trusted Selector Rules

Simulation selectors use trusted-mode selector semantics:

- `latest`: current local head
- `pending`, `safe`, `finalized`: aliases of `latest`
- `earliest`: block `0`
- numeric quantity: any block at or below the current local head

Malformed selectors and selectors above the head return `-32602`. `debug_traceCall` accepts only the current head.

## Example: `eth_call`

Request:

```json
{
  "jsonrpc": "2.0",
  "id": 1,
  "method": "eth_call",
  "params": [
    {
      "to": "0x0000000000000000000000000000000000000001",
      "data": "0x70a08231000000000000000000000000f39fd6e51aad88f6f4ce6ab8827279cfffb92266"
    },
    "latest"
  ]
}
```

Response:

```json
{
  "jsonrpc": "2.0",
  "id": 1,
  "result": "0x0000000000000000000000000000000000000000000000000000000000000000"
}
```

## Example: `eth_estimateGas`

Request:

```json
{
  "jsonrpc": "2.0",
  "id": 2,
  "method": "eth_estimateGas",
  "params": [
    {
      "from": "0xf39Fd6e51aad88F6F4ce6aB8827279cffFb92266",
      "to": "0x0000000000000000000000000000000000000001",
      "data": "0x"
    }
  ]
}
```

Response:

```json
{
  "jsonrpc": "2.0",
  "id": 2,
  "result": "0x5208"
}
```

## `debug_traceCall`

Trusted mode traces one call with Guillotine Mini's tracer on the same checkpoint-and-revert path. Light mode returns `-32010`. See [Geth’s tracer reference](https://geth.ethereum.org/docs/developers/evm-tracing/built-in-tracers).

| Method | Exact params | Exact result | Errors |
| --- | --- | --- | --- |
| `debug_traceCall` | `[transaction, blockSelector, options?]` | `{gas, failed, returnValue, structLogs, truncated}` by default; a call frame for `callTracer`; an account map, or `{post, pre}` with `diffMode`, for `prestateTracer` | `-32602` malformed or unsupported options |

- options are boolean `disableStack`, `enableMemory`, `enableReturnData`, and `disableStorage`, plus `tracer` (`callTracer` or `prestateTracer`) and its `tracerConfig`; custom tracer programs return `-32602`
- each `structLogs` entry records the opcode name, gas, depth, and the stack before the opcode, plus memory and return data when enabled
- capture stops at 100,000 entries and sets `truncated`; execution still completes
- only the current local state is traceable, and a trace never commits state

## Related Pages

- [Core Reads](./core-reads)
- [Transactions And Mining](./transactions-and-mining)
- [ZEVM Controls](./dev-controls)
- [Unsupported And Deferred](./unsupported-and-deferred)


## Historical tracing

| Method | Params | Result |
| --- | --- | --- |
| `debug_traceTransaction` | `[transactionHash, options?]` | Trace for a mined transaction |
| `debug_traceBlockByNumber` | `[blockTagOrNumber, options?]` | Array of `{txHash, result}` in block order |
| `debug_traceBlockByHash` | `[blockHash, options?]` | Array of `{txHash, result}` in block order |

The default struct logger accepts `disableStack`, `disableStorage`, `disableMemory`, `enableMemory`, and `enableReturnData`. Pass `{"tracer":"callTracer","tracerConfig":{"withLog":true}}` for a nested call tree with logs. Set `onlyTopCall` in `tracerConfig` to omit nested frames.

Historical requests replay earlier transactions in the selected block on an isolated state. Unavailable blocks, transactions, or historical state return `-32000`. Malformed options return `-32602`. Light mode returns `-32010`. See [Geth’s tracer reference](https://geth.ethereum.org/docs/developers/evm-tracing/built-in-tracers).
