# PORT-4292: a prepared chain as a file, on FreeBSD x64

**Decision: EXPERIMENT.** Keep `@evmts/zevm-freebsd-x64` as the default. This prototype adds something it cannot do: save a complete running chain as a small file, resume it on another machine, and start many independent copies of it.

Nothing here has run on FreeBSD yet. All timings are from Linux x64, using `@evmts/zevm-linux-x64-gnu` 0.2.0 as the native side. Run `sh freebsd.sh` on FreeBSD to get the real numbers.

## The problem

A FreeBSD developer wants each test to start from the same deployed contracts and history. Today there are two ways, and both use the native addon:

- Replay the setup for every test. It is complete but slow.
- `anvil_dumpState` and `anvil_loadState`. It is fast but keeps accounts only. Block height, receipts and logs are lost.

The addon is also the only way to start at all. If npm did not install the platform package, `import "@evmts/zevm"` throws, although `zevm.wasm` is already in the main package.

## The approach

`chain-image.mjs` runs that same `zevm.wasm` in Node.js. All of a node's state is in WebAssembly linear memory, so copying the changed 4 KiB pages copies the node: accounts, blocks, receipts, logs, pending transactions and snapshots. The code refuses a core for which this does not hold.

```js
import { Core, loadImage, saveImage } from "./chain-image.mjs";
const core = Core.load();
const chain = core.boot();
chain.call("anvil_setBalance", ["0x0000000000000000000000000000000000000123", "0x2a"]);
saveImage("chain.zimg", chain.image());
const image = loadImage("chain.zimg");
const tests = Array.from({ length: 16 }, () => core.resume(image)); // 16 separate chains
```

`node serve.mjs --port 8545 --image chain.zimg` serves a chain on 127.0.0.1 and keeps it across restarts.

## Measurements

Time to make 16 usable chains, each with one transaction of its own. Median of 5 runs in milliseconds, on a shared 4-CPU machine:

| Prepared chain | Native, replay setup | Native, load state | Image |
| --- | --- | --- | --- |
| 1 contract, 1 call | 22.7 | **12.5** | 41.3 |
| 5 contracts, 50 calls, 50 accounts | 413.8 | **35.0** | 54.2 |
| 20 contracts, 400 calls, 2,000 accounts | 8,415.9 | 401.8 | **112.5** |
| Blocks and receipts kept | all | none | all |

The image files were 36 KB, 137 KB and 1.6 MB.

Images cost execution speed. Median of 200 calls in milliseconds:

| Task | Native | WebAssembly |
| --- | --- | --- |
| `eth_call`, 420,000 EVM steps | 0.51 | 0.86 |
| `eth_sendTransaction` | 0.64 | 1.33 |
| `eth_getBalance` | 0.004 | 0.010 |

For the middle chain, an image saves about 22 ms per test over replay and costs about 0.7 ms per transaction. Replay is therefore faster for a test that sends more than about 33 transactions.

## When to switch, and when to drop this

Offer images on FreeBSD x64 if `freebsd.sh` on FreeBSD 14 and 15 shows all of these:

1. Every test passes, including the comparison with the native addon.
2. For the `large` chain, `image` is at least 10 times faster than `nativeReplay`, and faster than `nativeLoadState`.
3. `sendTransaction` on WebAssembly takes at most 3 times as long as native.

Drop it if any of these fails, or if the native `flat_lsm` data directory (on `main`, not in 0.2.0) can be copied and reopened 16 times with full history in less time than `image`. That option was not measured.

## Limits

- No upstream forking: upstream requests are answered as failed connections. No Engine API and no interval mining.
- An image works only with the exact `zevm.wasm` that made it.
- The checksum finds damage. It does not show who made the file.
- Each running copy reserves at least 19 MB of memory.
- `serve.mjs` saves on SIGINT, SIGTERM or `experiment_saveImage`. A crash loses changes since the last save.

## Run it

```sh
sh freebsd.sh          # installs the published packages in a new directory, then tests and benchmarks
ZEVM_WASM_PATH=/path/to/zevm.wasm ZEVM_NATIVE_PATH=/path/to/zevm.node node --test chain-image.test.mjs
node elf-needs.mjs node_modules/@evmts/zevm-freebsd-x64/zevm.node
```

`elf-needs.mjs` reports that the published 0.2.0 addon needs `FBSD_1.6` symbols from `libc.so.7`, which first appeared in FreeBSD 13. It also uses ten `_Unwind_*` functions without naming a library for them, so the program that loads it must already provide them. Release CI is set up to run the addon on FreeBSD 14.5 only.
