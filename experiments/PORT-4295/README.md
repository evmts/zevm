# PORT-4295: branchable chains for `@evmts/zevm-linux-x64-gnu`

An experiment beside the shipped package. It changes no production file.

A ZEVM user prepares one chain (deploy, seed, warm up) and then wants many
isolated runs from that exact point. A `NativeNode` holds one live state, so
today those runs either take turns with `evm_snapshot` / `evm_revert`, or each
worker thread rebuilds the chain. Neither can stop a call that never returns.

Linux can copy a running process almost for free. Here the unmodified
`zevm.node` runs in a small single-threaded host, and a branch is a `fork(2)`:
a complete live chain that shares unmodified memory with its parent.

```js
const chain = await CowChain.create({ hostPath, addonPath })
await chain.call('anvil_setCode', [address, code])        // prepare once

const a = await chain.branch()                            // both live, both writable
const b = await a.branch()                                // branches branch
await b.rpc(json, { timeoutMs: 250 })                     // hard stop, even mid-loop

await chain.each(tests, (branch, test) => run(branch, test), { lanes: 4 })
```

## Contents

| Path | Purpose |
| --- | --- |
| `host/cow_host.c` | Loads `zevm.node` through its C ABI, serves RPC, forks |
| `src/cow-chain.mjs` | The client above |
| `tools/glibc-floor.mjs` | Reports and lowers the glibc version the addon needs |
| `demo.mjs`, `bench/`, `test/` | Demo, benchmark, 18 tests |

## Run it

From this directory, with `@evmts/zevm@0.2.0` installed in `$APP`:

```sh
cc -std=gnu11 -O2 -Wall -Wextra -rdynamic -o "$OUT/zevm-cow-host" host/cow_host.c -ldl
export ZEVM_COW_HOST=$OUT/zevm-cow-host ZEVM_JS=$APP/node_modules/@evmts/zevm/src/index.js
node --test test/*.test.mjs
node demo.mjs $ZEVM_COW_HOST $APP/node_modules/@evmts/zevm-linux-x64-gnu/zevm.node
node bench/bench.mjs --host $ZEVM_COW_HOST --zevm $ZEVM_JS
node bench/bench.mjs --host $ZEVM_COW_HOST --zevm $ZEVM_JS --slots 50000 --spin-gas 30000000
node bench/roundtrip.mjs $ZEVM_COW_HOST $ZEVM_JS
```

For a distributable host, build with
`zig cc -target x86_64-linux-gnu.2.28 -std=gnu11 -O2 -rdynamic -s`. That
14.8 KB binary needs glibc 2.17.

## Results

Published 0.2.0 addon, Node 22.24.0, 4-vCPU Xeon 2.10 GHz, shared machine,
median of 3 rounds. The task is 64 isolated tests; each mines a block that
writes 10 slots and reads them back. Block hashes were equal across all
contenders and rounds, so every contender computed the same chains.

| Slots | Contender | Setup ms | Run ms | Total ms | Memory (PSS) MB |
| --: | --- | --: | --: | --: | --: |
| 1,000 | snapshot/revert, 1 node | 22 | 41 | 63 | 103 |
| 1,000 | 4 worker replicas | 105 | 28 | 133 | 342 |
| 1,000 | **branches, 4 lanes** | 39 | 158 | 198 | 109 |
| 50,000 | snapshot/revert, 1 node | 302 | 715 | 1,016 | 127 |
| 50,000 | 4 worker replicas | 587 | 312 | 899 | 439 |
| 50,000 | **branches, 4 lanes** | 408 | 163 | 573 | 124 |
| 200,000 | snapshot/revert, 1 node | 1,824 | 6,607 | 8,475 | 195 |
| 200,000 | 4 worker replicas | 3,172 | 3,203 | 6,621 | 725 |
| 200,000 | **branches, 4 lanes** | 1,942 | 199 | 2,139 | 181 |

With a 30M-gas call added to each test at 50,000 slots, totals were 2,234,
1,418 and 982 ms. That run was not under the shared build lock.

| Cost | p50 | p99 |
| --- | --: | --: |
| Trivial RPC in process | 0.002 ms | 0.008 ms |
| Trivial RPC to a chain | 0.053 ms | 0.167 ms |
| Branch, 1,000 slots | 1.5 ms | 2.8 ms |
| Branch, 200,000 slots | 2.8 ms | 3.7 ms |

An endless `eth_call` with `timeoutMs: 200` is stopped, and its parent and
siblings continue. In the control, `worker.terminate()` had not stopped the
same call after 2 seconds.

**Branches lose on small chains.** At 1,000 slots, snapshot/revert is about 3
times faster overall. Chatty read-only clients also lose, because each RPC
crosses a socket.

**Part of the win at 200,000 slots is a cost ZEVM could remove.** The first
block after `evm_revert` gets slower as state grows (0.6 to 103 ms per test).
If that cost disappeared and replicas kept their 1,000-slot speed (0.44 ms per
test), they would overtake branches after about 460 tests. Single setup, a
quarter of the memory, simultaneous futures and the hard stop would remain.

## glibc: the addon does not load where Node 22 does

Node 22 supports glibc 2.28 (RHEL 8, Debian 10). The published addon needs
2.30, only because of one weak symbol, `gettid`, that its code can do without.
The release workflow builds for `x86_64-linux-gnu`; Zig 0.15.2 gives that
target a 2.30 `gettid`, and `x86_64-linux-gnu.2.28` does not. We confirmed this
with a small library, not with a ZEVM build.

`glibc-floor.mjs weaken` marks such needs optional in an existing binary. It
changes 2 bytes and lowers the requirement to 2.27. No glibc 2.28 system was
available, so the tests make the host loader treat the versions as missing: the
published file is refused with ``version `GLIBC_9.30' not found``, and the
fixed file loads and executes a contract.

## Limits

- Tested with 0.2.0 only. 0.3.0 is unpublished and was not built here.
- `datadir` is rejected, because branches would write the same files.
- Branching is refused while the node has other threads, for example during
  interval mining. `fork(2)` would copy their locks but not the threads.
- Upstream forking (`fork: { url }`) was not tested.
- Without `timeoutMs`, a request may run forever, as it does today.
- The abstract socket is shared within a network namespace. Each connection
  must present a random 128-bit token.

## Decision: EXPERIMENT

Keep `NativeNode` as the default. Rerun `bench.mjs` on a 0.3.0 addon at 200,000
slots, 64 tests, 4 lanes. Continue only if every block hash matches, the
branch total is at most 0.5x the replica total (0.32x here), and memory is at
most 0.35x (0.25x here). Stop if any of these fails, or if ordinary
in-memory use on 0.3.0 leaves threads running so that branching is refused.
