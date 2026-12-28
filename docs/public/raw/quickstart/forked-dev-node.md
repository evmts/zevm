A forked dev node is still trusted mode. ZEVM keeps local state and mining, and uses the upstream RPC as a backing read source.

> Prerequisite: complete [Installation](./installation) first, including Zig package fetch and a successful source build that produces `./zig-out/bin/zevm`.

## 1. Start Trusted Mode With A Fork

Before running fork startup commands, re-check [Installation](./installation) prerequisites: Zig, Rust/Cargo, pinned native dependency checkouts, and the pinned build tuple in release `release-tuple.json` from [ZEVM release metadata](https://github.com/evmts/zevm/releases). For contract source ownership and docs-first change flow, see [Canonical Specs And Docs-First Process](../reference/specs-and-process).

Pinned fork:

```bash
./zig-out/bin/zevm \
  --mode trusted \
  --fork-url https://rpc.example \
  --fork-block-number 22000000 \
  --mining manual
```

Read upstream state at the `latest` tag instead of pinning:

```bash
./zig-out/bin/zevm --mode trusted --fork-url https://rpc.example
```

Move the fork base to each new upstream head and replay local transactions on top:

```bash
./zig-out/bin/zevm --mode trusted --fork-url https://rpc.example --fork-follow
```

## 2. Confirm Forked Runtime State

Check local chain identity (trusted default chain ID remains `31337` unless changed):

```bash
curl -s -X POST http://127.0.0.1:8545 \
  -H 'content-type: application/json' \
  --data '{"jsonrpc":"2.0","id":1,"method":"eth_chainId","params":[]}'
```

Check node metadata for fork status:

```bash
curl -s -X POST http://127.0.0.1:8545 \
  -H 'content-type: application/json' \
  --data '{"jsonrpc":"2.0","id":2,"method":"zevm_metadata","params":[]}'
```

`zevm_metadata` reports whether forking is enabled and includes `forkUrl` and `forkBlockNumber`.

## 3. Use The Dev Accounts

The ten dev accounts keep their upstream nonce, code and storage. Only the balance is local, unless you start with a genesis file. Their keys are public, so live networks have state for them. On mainnet, account 0 delegates to other code with EIP-7702, and a plain transfer to it runs that code.

The first read of each account asks the upstream. Startup makes no account requests.

## 4. Validate Local Overlay Behavior

Take a snapshot:

```bash
curl -s -X POST http://127.0.0.1:8545 \
  -H 'content-type: application/json' \
  --data '{"jsonrpc":"2.0","id":3,"method":"zevm_snapshot","params":[]}'
```

Set local balance for an account:

```bash
curl -s -X POST http://127.0.0.1:8545 \
  -H 'content-type: application/json' \
  --data '{
    "jsonrpc":"2.0",
    "id":4,
    "method":"zevm_setBalance",
    "params":[
      "0xf39Fd6e51aad88F6F4ce6aB8827279cffFb92266",
      "0x8ac7230489e80000"
    ]
  }'
```

Read the same account:

```bash
curl -s -X POST http://127.0.0.1:8545 \
  -H 'content-type: application/json' \
  --data '{
    "jsonrpc":"2.0",
    "id":5,
    "method":"eth_getBalance",
    "params":["0xf39Fd6e51aad88F6F4ce6aB8827279cffFb92266","latest"]
  }'
```

Set `SNAPSHOT_ID` to the `result` returned by `zevm_snapshot`, then revert:

```bash
SNAPSHOT_ID=0x1 # use the snapshot id returned by zevm_snapshot

curl -s -X POST http://127.0.0.1:8545 \
  -H 'content-type: application/json' \
  --data '{"jsonrpc":"2.0","id":6,"method":"zevm_revert","params":["'"$SNAPSHOT_ID"'"]}'
```

## Fork Rules

- Any CLI fork flag (`--fork-url`, `--fork-block-number`, `--fork-follow`) replaces `mode.trusted.fork` from `--config` entirely, so `--fork-block-number` or `--fork-follow` without `--fork-url` fails startup.
- `--fork-url` without `--fork-block-number` reads upstream state at the `latest` tag. `--fork-follow` adds a poller that rebases local transactions onto each new upstream head.
- `--datadir` cannot be combined with forking.
- Forking does not create a third mode and does not implicitly change `chainId`.
- Writes, mining, snapshots, and impersonation remain local to ZEVM.

## Next Steps

- [Run Trusted Mode](./run-trusted-mode)
- [Run Light Mode](./run-light-mode)
- [State Fork And Snapshots](../concepts/state-fork-and-snapshots)
- [Trusted-Mode Configuration](../reference/configuration/trusted-mode)
- [Transactions And Mining](../reference/json-rpc/transactions-and-mining)
