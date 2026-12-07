Trusted mode (`--mode trusted`, the default) runs either a **Local Dev / Fork Node** (covered on this page) or a disk-backed **Ethereum Full Node** with `flat_lsm`, Engine API v4, and devp2p `snap/1` (see [Run A Full Node](./run-full-node)).

> Normative sources: [`docs/specs/prd.md`](https://github.com/evmts/zevm/blob/main/docs/specs/prd.md) and [`docs/specs/json-rpc-contract.md`](https://github.com/evmts/zevm/blob/main/docs/specs/json-rpc-contract.md).
>
> Prerequisite: complete [Installation](./installation) first, including Zig package fetch and a successful source build that produces `./zig-out/bin/zevm`.

## 1. Start The Node

Before running startup commands, re-check [Installation](./installation) prerequisites: Zig, Rust/Cargo, pinned native dependency checkouts, and the pinned build tuple in release `release-tuple.json` from [ZEVM release metadata](https://github.com/evmts/zevm/releases). For contract source ownership and docs-first change flow, see [Canonical Specs And Docs-First Process](../reference/specs-and-process).

Default startup (trusted mode):

```bash
./zig-out/bin/zevm
```

Equivalent explicit startup:

```bash
./zig-out/bin/zevm --mode trusted --host 127.0.0.1 --port 8545
```

Config-file startup equivalent (`mode.trusted`):

```bash
./zig-out/bin/zevm --config ./zevm.config.json
```

```json
{
  "mode": {
    "trusted": {
      "mining": { "type": "auto" }
    }
  }
}
```

See [Configuration Overview](../reference/configuration/overview) for full config shape and CLI/config precedence.

## 2. Verify Baseline RPC

```bash
curl -s -X POST http://127.0.0.1:8545 \
  -H 'content-type: application/json' \
  --data '{"jsonrpc":"2.0","id":1,"method":"eth_chainId","params":[]}'
```

```bash
curl -s -X POST http://127.0.0.1:8545 \
  -H 'content-type: application/json' \
  --data '{"jsonrpc":"2.0","id":2,"method":"eth_blockNumber","params":[]}'
```

```bash
curl -s -X POST http://127.0.0.1:8545 \
  -H 'content-type: application/json' \
  --data '{"jsonrpc":"2.0","id":3,"method":"eth_accounts","params":[]}'
```

Default trusted-mode values:

- `eth_chainId` returns `0x7a69` (`31337`)
- `eth_accounts` returns 10 managed dev accounts in index order
- `eth_coinbase` is the managed account at `coinbaseIndex` (default `0`)
- exact wallet contract (mnemonic, derivation path, addresses, private keys, and signing constraints): [Managed Dev Wallet (Trusted Mode)](../reference/json-rpc/managed-dev-wallet)

> Warning: managed dev-account keys are deterministic/public test keys. Use them only for local development; never use them in production or with real funds.

## 3. Send A Local Transaction

This sends `1 ETH` from managed account `0` to managed account `1`:

```bash
curl -s -X POST http://127.0.0.1:8545 \
  -H 'content-type: application/json' \
  --data '{
    "jsonrpc":"2.0",
    "id":4,
    "method":"eth_sendTransaction",
    "params":[{
      "from":"0xf39Fd6e51aad88F6F4ce6aB8827279cffFb92266",
      "to":"0x70997970C51812dc3A010C7d01b50e0d17dc79C8",
      "value":"0xde0b6b3a7640000"
    }]
  }'
```

Set `TX_HASH` to the `result` returned by `eth_sendTransaction`, then fetch the receipt:

```bash
TX_HASH=0x... # use the tx hash returned by the previous call

curl -s -X POST http://127.0.0.1:8545 \
  -H 'content-type: application/json' \
  --data '{"jsonrpc":"2.0","id":5,"method":"eth_getTransactionReceipt","params":["'"$TX_HASH"'"]}'
```

## 4. Manual Mining Flow (Optional)

Start with manual mining:

```bash
./zig-out/bin/zevm --mode trusted --mining manual
```

Mine one block on demand:

```bash
curl -s -X POST http://127.0.0.1:8545 \
  -H 'content-type: application/json' \
  --data '{"jsonrpc":"2.0","id":6,"method":"zevm_mine","params":[]}'
```

Mine multiple blocks:

```bash
curl -s -X POST http://127.0.0.1:8545 \
  -H 'content-type: application/json' \
  --data '{"jsonrpc":"2.0","id":7,"method":"zevm_mine","params":["0x3"]}'
```

## 5. Keep The Chain Across Restarts (Optional)

```bash
./zig-out/bin/zevm --datadir ./zevm-data
```

`--datadir` writes state and the canonical chain to a write-ahead log after each state-changing request and reloads them on restart. It cannot be combined with `--fork-url`. Details: [Persistence](../reference/configuration/trusted-mode#persistence).

## 6. Subscribe Over WebSocket (Optional)

The JSON-RPC port also accepts WebSocket connections at `ws://127.0.0.1:8545`. Trusted mode supports `eth_subscribe` for `newHeads`, `logs`, and `newPendingTransactions`:

```json
{"jsonrpc":"2.0","id":1,"method":"eth_subscribe","params":["newHeads"]}
```

`eth_subscribe` over HTTP returns `-32601`.

## 7. Use A Public Network Preset (Optional)

```bash
./zig-out/bin/zevm --network sepolia --datadir ./sepolia \
  --engine-port 8551 --authrpc.jwtsecret ./jwt.hex \
  --p2p-port 30303
```

`--network mainnet|sepolia|hoodi` sets the chain id, the hash-verified genesis block, the hardfork and blob schedule, and the default bootnodes, and switches the mining default to `manual`. P2P and the Engine API stay off unless their flags are set. Confirm the genesis:

```bash
curl -s -X POST -H 'content-type: application/json' \
  --data '{"jsonrpc":"2.0","id":1,"method":"eth_getBlockByNumber","params":["0x0",false]}' \
  http://127.0.0.1:8545
```

For Sepolia the `hash` is `0x25a5cc106eea7138acab33231d7160d69cb777ee0c2c553fcddf5138993e6dd9`. For complete Mainnet/Sepolia/Hoodi full-node setup, Consensus Layer pairing (Lighthouse / Prysm / Lodestar), `snap/1` sync phases, and Prometheus observability, see [Run A Full Node](./run-full-node) and [Full-Node Configuration](../reference/configuration/full-node).

## Validation Rules You Will Hit Most Often

- `--block-time` is valid only with `--mining interval`.
- `--mining interval` requires `--block-time <seconds>`.
- `coinbaseIndex` must be in `0..9`.
- Dev methods (`anvil_*`, `hardhat_*`, `evm_*`, `zevm_*`) return `-32601` when `--host` is not loopback or the Engine API listener is enabled.

## Next Steps

- [Forked Dev Node](./forked-dev-node)
- [Managed Dev Wallet (Trusted Mode)](../reference/json-rpc/managed-dev-wallet)
- [ZEVM Controls](../reference/json-rpc/dev-controls)
- [Transactions And Mining](../reference/json-rpc/transactions-and-mining)
