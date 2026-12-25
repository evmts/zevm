# PORT-4293: ZEVM on every arm64 glibc Linux that runs Node

Experiment for `npm/platforms/linux-arm64-gnu`. Base `c65784dd31e945667f70eb0ef04affbb48b57782`.
Nothing in the product imports this directory.

## Problem

The official Node 22.24.0 arm64 binary needs glibc 2.28. The published
`@evmts/zevm-linux-arm64-gnu@0.2.0` needs 2.30, because Zig 0.15.2 defaults to
glibc 2.31 and binds Rust's weak `gettid` to `GLIBC_2.30`. On glibc 2.28 and
2.29 hosts, such as the RHEL 8 family, npm installs the package and
`import "@evmts/zevm"` throws. A warmed development chain also cannot move
between processes: `anvil_dumpState` keeps accounts, but not blocks, receipts or
logs.

## Options

1. **Today**: the addon loads on glibc 2.30 or newer, or the import throws.
2. **Best change to the current stack**: in `.github/workflows/release.yml`, build
   this row with `zig: aarch64-linux-gnu.2.28`. A full build with that target was
   made and run (below). The workflow is a release path, so it is not edited here.
3. **Different architecture** (`src/`): use the addon when it can load, otherwise
   run the WebAssembly reactor already inside `@evmts/zevm`. That reactor's whole
   state is its memory, so a running node can be frozen to a file and resumed
   elsewhere with its chain, receipts, filters and snapshots.

## Run

```sh
export ZEVM_DIR=/path/node_modules/@evmts/zevm
export ZEVM_ADDON=/path/node_modules/@evmts/zevm-linux-arm64-gnu/zevm.node
node --test test/*.test.mjs
node src/open.mjs $ZEVM_DIR                            # demo: chosen backend and why
node bench/run.mjs $ZEVM_DIR $ZEVM_ADDON /tmp/zevm-out # run on arm64 for the missing numbers
```

Set `ZEVM_ARM64_ADDON` to test an arm64 file from another architecture.

Without arm64 hardware, `arm64/emulate.py` (needs the `unicorn` Python package)
runs the real arm64 addon under a real arm64 glibc:

```sh
zig cc -target aarch64-linux-gnu.2.17 -O1 -rdynamic -o probe arm64/probe.c -ldl
node arm64/compare.mjs $ZEVM_DIR zevm.node ./probe /path/to/arm64-glibc-root 65536
```

## Measurements

Linux x64, 4 shared vCPUs, Node 22.24.0, published 0.2.0 packages.
**No arm64 timing exists.** Run `bench/run.mjs` on arm64 to get it.

Time from process start to the first correct read, p50:

| Chain | Replay setup, native | `anvil_loadState`, native | Image |
| --- | --- | --- | --- |
| 2,000 accounts, 200 blocks (15 runs) | 296 ms | 68 ms | 93 ms |
| 20,000 accounts, 1,000 blocks (5 runs) | 6,692 ms | 251 ms | 216 ms |
| Head block and logs preserved | yes | no (block 0, no logs) | yes |

Image files were 0.69 MB and 7.3 MB.

WebAssembly is slower at execution: 1.3 to 1.5 times on 10,000-iteration calls, and
959 against 1,222 what-if branches per second with four workers on the small
chain. It is a fallback and a way to move state, not a replacement for the addon.

Loading under emulation, real arm64 glibc and addon:

| Addon | glibc 2.27 | 2.28 | 2.31 |
| --- | --- | --- | --- |
| Published 0.2.0 | fails, needs 2.28 | fails, needs 2.30 | 138 of 138 responses match |
| Base commit, `.2.28` target | fails, needs 2.28 | 138 of 138 match | 138 of 138 match |

Matches are byte for byte against the WebAssembly node. The 2.31 result for 0.2.0
holds at 4, 16 and 64 KiB pages; the `.2.28` build was run at 4 and 64 KiB.

## Decision: EXPERIMENT

Keep the native addon. Lower its glibc target first. Adopt the image and fallback
only if, on arm64 hardware with glibc 2.28:

- `bench/run.mjs` reports `sameHead: true` and an image p50 at most one third of
  replay for the default chain, and
- portable `computeMsPerCall` is at most twice native, and
- an image frozen on x64 thaws with the same head hash.

Reject it if any of these fails. Drop the fallback if no supported Node release
runs on a host the lowered addon cannot load on, other than by a failed install.

## Limits

- Forked nodes, `datadir` and the light client are not supported by the portable
  node. `openNode` refuses `fork_url` and `datadir` instead of ignoring them.
- An image holds everything in the node's memory, including any keys. Its SHA-256
  detects damage, not tampering. Load only images you trust.
- An image resumes only on the exact WebAssembly build that made it.
- The emulator is single-threaded and proves compatibility and results, not speed.
