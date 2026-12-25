# ZEVM client in VibeLang

This is a partial port of the trusted execution node at `evmts/zevm`
`c65784dd31e945667f70eb0ef04affbb48b57782`. It executes blocks, maintains
canonical state and receipts, and serves JSON-RPC, WebSocket subscriptions and
the Engine API. The executable uses `src/interpreter.vibe`. The separate
Guillotine VibeLang backend is **not integrated**. See [GUILLOTINE.md](GUILLOTINE.md)
for the host, tracing and execution contracts.

## Build and run

Use the AOT compiler built from `smithersai/vibelang` maintenance/0.0.x
`1ac0a8445f6577b0d679a575c30fc0e1915e9347` (VibeLang 0.0.16). The checks
below used Go 1.27.0, Node 26.5.0, npm 11.17.0 and Bun 1.4.1 on macOS arm64.
The disk corruption test uses Node's built-in SQLite support.

```sh
# From the compiler checkout
go build -o /tmp/zevm-vibelang ./cmd/tsc
export VIBELANG=/tmp/zevm-vibelang

# From ports/vibelang/client in this checkout
npm ci --ignore-scripts
bash build.sh
build/zevm --version                  # zevm 0.3.0
build/zevm --list-chains
build/zevm --port 8545 --datadir ./dev-chain
```

Send a request from another terminal. An empty development chain returns `"0x0"`.

```sh
curl -s http://127.0.0.1:8545 -H 'Content-Type: application/json' \
  -d '{"jsonrpc":"2.0","id":1,"method":"eth_blockNumber","params":[]}'
```

`bash build.sh` builds `zevm`, `conformance`, `vectors` and `light`. Pass
program names to select a subset. AOT lowers VibeLang to JavaScript and bundles
it with Bun. `VIBE_TARGET=native bash build.sh zevm` requests the native preview
explicitly and fails with `AOT005` on unsupported host calls, BigInt, byte
arrays and other constructs. There is no fallback on this path. The AOT
command does not type-check the program. The separate checker and full
repository CI have not been qualified for this port.

`src/platform.ts` handles platform operations and native library bindings.
`src/storage_host.ts` provides SQLite transactions and typed serialization.
Genesis accounts are embedded from `src/network_presets/*.alloc.rlp` by
`tools/alloc-data.mjs` at build time. The npm lock pins the dependencies.
The client itself calls no Zig executable or library.

## Chain selection and storage

- `--chain NAME` and `mode.trusted.chain` choose a network from 35 entries.
  `--chain-id` and `--block-gas-limit` override defaults. The interpreter
  supports network-specific code limits, cold access prices, selected disabled
  precompiles and Monad's delegated creation rule. Some chain-specific
  precompile replacements are missing. The table reports the reference
  networks' parameters, including their precompile counts.
- `--network mainnet|sepolia|hoodi` selects a public genesis and schedule.
  Use `--in-memory` for an ephemeral node. Otherwise the default directory is
  `$XDG_DATA_HOME/zevm/NAME` or `$HOME/.zevm/NAME`. Mining defaults to manual.
  A network selection does not start peer discovery or full sync.
- `--datadir PATH` or `{"mode":{"trusted":{"datadir":"PATH"}}}` persists a
  local chain. It excludes `--in-memory` and upstream forks. Without a network
  or directory, development chains stay in memory. `--chain-rlp FILE` imports
  into an empty chain.
- The store owns `PATH/zevm-vibe-v1.sqlite`. Use a separate directory from
  Zig, whose data files have a different format. A single writer commits the
  changed canonical suffix, receipts, base fees, and account and slot changes
  atomically before replying. State changes between blocks are stored
  separately. Startup checks record checksums, genesis and chain identity,
  parent linkage, block hashes and state roots. If startup fails, stop other
  writers, check the configured genesis and chain id, or restore a backup.
  Stop the node before copying or removing its directory.
- Pending transactions, filters, snapshots and side branches are process-local.
  Reopening reconstructs the entire canonical history in memory. Storage
  retention, native LSM files and large-chain sync remain open.

```sh
build/zevm --chain monad --port 8546
build/zevm --network hoodi --in-memory
build/zevm --fork-url http://127.0.0.1:8545 --fork-block-number 10 --port 8546
build/zevm --mode light --consensus-rpc-url URL --execution-rpc-url URL --checkpoint ROOT
```

## Verification

Build the Zig reference with its pinned native dependencies and Zig 0.15.2
ReleaseFast. Set `ET` to an ethereum/tests checkout. Run these from the client
directory. The differential tests launch the two binaries on loopback, so
choose unused base ports.

```sh
export REF=../../../zig-out/bin/zevm
node parity/generate.mjs
node test/disk.mjs "$REF" build/zevm
node test/history.mjs "$REF" build/zevm
node test/legacy-signing.mjs "$REF"
node test/legacy-signing.mjs build/zevm
node test/chains.mjs "$REF" build/zevm
node test/recover.mjs
node test/compare.mjs "$REF" build/zevm 21260 cancun prague
node test/compare.mjs "$REF" build/zevm 21260
node test/state-fuzz.mjs "$REF" build/zevm 21316 902 3000 test/configs/prague.json
build/conformance "$ET/BlockchainTests"
build/vectors "$ET"/{RLPTests,TrieTests,DifficultyTests,TransactionTests,BasicTests,EOFTests,GenesisTests}
node bench/import.mjs "$REF" build/zevm 5
```

See [RESULTS.md](RESULTS.md) for the runs, failures and benchmark methodology.
The full matrix and state fuzzer exit nonzero on replay discrepancies.
Additional harnesses cover fixture shards, Engine mode, upstream forks,
transport, MCP, configuration and light-client sync. They require their own
fixtures or endpoints. The current results make no claims for unrun suites.

## Known differences

With the original Zig reference at `c65784dd`, changing a sender nonce
before block 3 broke historical reads at blocks 3–7. In the [focused
retest](RESULTS.md#focused-retest), Zig at `bf42c27e` and this port returned
the same balances and proofs before and after revert. Use a reference with
that fix for `test/history.mjs`. The test now requires every read to succeed.

Development accounts sign for the pending block. Before Spurious Dragon
they use legacy transactions with no chain ID. These signatures are only
for local test accounts. From Spurious Dragon onward they include the
configured chain ID. Strict wire import still rejects EIP-155 signatures
before activation. Older reference binaries that always included the chain
ID will fail the Frontier and Homestead checks in `test/legacy-signing.mjs`.

Known gaps include upstream fork root reconstruction and disk caching,
fork following, full peer-to-peer sync, era1, tracing telemetry, shadow mode,
C, WASM and N-API bindings and post-quantum precompiles. Light mode uses
blocking endpoint calls. HTTP parsing and invalid Engine parameters can yield
different error responses. Trusted RLP import checks execution commitments and
linkage but omits some header rules.

[parity/manifest.json](parity/manifest.json) records the inventory at the
pinned revision. Regenerating it checks all 452 source paths and contents.
The status is a module-level assessment, not a claim of equal test coverage.

| Status | Zig files | Zig lines |
|---|---:|---:|
| Ported | 62 | 43,812 |
| Partial | 44 | 26,838 |
| Replaced | 29 | 6,923 |
| Not started | 194 | 69,411 |
| Test files | 123 | 60,130 |
