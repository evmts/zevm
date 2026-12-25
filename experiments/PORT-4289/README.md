# PORT-4289: portable universe images for Apple silicon developers

`@evmts/zevm-darwin-arm64` is one prebuilt Node-API addon. It gives a Mac a fast EVM node, but the prepared chain exists only inside that process on that machine. A developer cannot hand a failing chain, with its blocks, receipts, logs, pending transactions and snapshots, to a Linux CI job or a teammate, and every test process replays setup. `anvil_dumpState` in 0.2.0 keeps accounts only.

This experiment captures a whole running node as one file and reopens it on any host with the same `zevm.wasm`, which `@evmts/zevm` already ships. It needs no platform package.

## Try it

In a new directory with Node 22.12 or later:

```sh
npm install @evmts/zevm@0.2.0
X=/path/to/zevm/experiments/PORT-4289
node $X/demo.mjs save chain.zevm    # prepare 200 blocks and write the image
node $X/demo.mjs quick chain.zevm   # reopen it and run one case
node $X/demo.mjs replay chain.zevm  # the same case with the native addon
node --test $X/universe.test.mjs
node $X/bench.mjs 200 64 4 7        # transfers, cases, threads, rounds
node $X/bench.mjs 2000 64 4 5
```

`quick` and `replay` must print the same digest. `node $X/install-scenarios.mjs` needs a directory with no `@evmts` packages in it or above it. `bench.mjs` and `install-scenarios.mjs` create directories under the current one and leave them there.

## Approaches compared

1. Today: replay setup in each process, or `evm_snapshot` / `evm_revert` on one node.
2. Best improvement on the current addon: one node per thread with snapshot/revert (measured by `bench.mjs`), plus a state dump that includes history (not built).
3. This experiment: restore linear memory from an image. The build has one mutable global, the stack pointer, so memory holds all state between calls. `loadEngine` refuses a module with other globals or a start function.

## Measured on Linux x64

Published 0.2.0 packages, Node 22.24.0, 4 shared vCPUs (Xeon 2.10 GHz). Medians in ms. All strategies returned identical digests. **No Mac was available: nothing here is an Apple silicon measurement.**

| Task | 200 blocks, native | 200, image | 2,000 blocks, native | 2,000, image |
| --- | ---: | ---: | ---: | ---: |
| Reach the prepared chain, in process | 95 | 2.1 | 802 | 8.6 |
| New process, one case, exit | 185 | 119 | 968 | 170 |
| Same, without `shortLived` | | 478 | | 501 |
| 64 isolated cases on 4 threads | 350 | 399 | 1,817 | 762 |
| Open 64 live branches (one run) | 5,612 | 319 | 60,782 | 440 |
| Interpreter loop, 200,000 iterations | 1.6 | 2.8 | 2.4 | 3.1 |

- Image columns exclude the one-time preparation in WebAssembly, about 2.5 s for 2,000 blocks against 0.9 s native (one run). Native thread timings include one replay per thread.
- Image files are 250 KB and 3.0 MB.
- Native dump and load takes 2.6 and 25 ms, but restores block number 0, no receipts and no logs.
- Images written by Node (V8) and Bun (JavaScriptCore) opened in the other with the same digest.
- Linux x64 ran an Apple silicon `node_modules` tree, a darwin-x64 tree and a tree without optional dependencies. `import "@evmts/zevm"` failed in all three; the image opened in all three.

## Limits

- The addon executes faster. Keep it for long-running and compute-heavy nodes.
- An image opens only with the exact `zevm.wasm` that made it. An upgrade invalidates it.
- Requests that need upstream fork data fail and make that universe unusable. The WebAssembly build has no Engine API, interval mining or on-disk database.
- The digest detects damage, not tampering. An image contains everything in the node, so share it as you would the chain data.
- `shortLived` changes a V8 setting for all WebAssembly in the process.
- The unreleased 0.3.0 addon adds an on-disk database. Copying its data directory may cover part of this need and is not measured.

## Decision: EXPERIMENT

Offer images beside the addon; do not replace it. Run both `bench.mjs` commands on an Apple silicon Mac, and open an image saved there on Linux. Return to STAY if any of these fails:

- digests match across the Mac addon, the Mac image and the Linux image;
- at 2,000 blocks, `processOpenImageQuick` is at most one third of `processNativeReplay`;
- `loopWasm` is at most twice `loopNative`;
- 0.3.0 cannot reopen a copied data directory on another platform with receipts and logs intact.
