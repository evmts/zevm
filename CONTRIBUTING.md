# Contributing

ZEVM uses docs-first changes and compiles three pinned native dependencies that we also maintain: Voltaire, Guillotine (default 64-bit native EVM backend), and Guillotine Mini (default for 32-bit/WASM and opcode-level inspector tracing).

## Prerequisites

- Zig `0.17.1`
- Rust/Cargo
- `jj` (Jujutsu) for `tools/checkout-native.sh` and for all version-control work in this repository; the tooling never runs `git` directly
- Node `22.12.0` or newer for npm package checks (`engines.node` in `npm/zevm/package.json`)
- Bun for Hive and release audit tooling; Docker and Go for the Hive smoke

## Setup

```bash
bash tools/build.sh
npm --prefix npm/zevm install --ignore-scripts
```

`tools/build.sh` runs `tools/checkout-native.sh` and then `zig build` with Zig `0.17.1`; arguments go to `zig build` (`bash tools/build.sh test`). The two steps also run separately:

```bash
bash tools/checkout-native.sh
zig build --fetch
zig build dependency-preflight -- --zig-version 0.17.1
zig build
```

### Native dependencies

`build.zig.zon` resolves `.deps/voltaire` and `.deps/guillotine-mini` by path, and `build.zig` resolves `.deps/guillotine` by default on 64-bit native targets. `.deps/` is untracked and owned by this checkout: a fresh clone needs no sibling repository, and a sibling checkout that moves does not change your build.

| Command | Effect |
| --- | --- |
| `bash tools/checkout-native.sh` | Clones all three pinned dependencies (`voltaire`, `guillotine-mini`, `guillotine`) with `jj git clone` into `.deps/` at the commits in `native-dependencies.json`. The Voltaire build inputs that are git submodules (`libwally-core`, its `secp256k1`, `execution-apis`) become separate owned clones at the exact commit the parent tree records. Moves an unedited clone to a new pin. Refuses a clone that has local edits. |
| `bash tools/checkout-native.sh --status` | Prints what `.deps/` holds and changes nothing. |
| `bash tools/checkout-native.sh --link voltaire=../voltaire` | Links a checkout you maintain into `.deps/` (`voltaire`, `guillotine`, or `guillotine-mini`). The script reports its commit and the pin when the checkout is a jj repository, and never fetches into it, moves it, or snapshots it. |
| `bash tools/checkout-native.sh --unlink voltaire` | Removes the link and clones the pin again. |
| `ZEVM_NATIVE_URL_BASE=<base>` | Clones from a mirror that serves `<base>/<owner>/<repo>.git` instead of `https://github.com`. The mirror must advertise a branch that contains each pin, because jj fetches branches and not bare commit ids. |
| `zig build -Dguillotine-mini-path=<dir>` | Compiles another Guillotine Mini checkout for one build. Voltaire has no build option, because Zig resolves `build.zig.zon` paths before `build.zig` runs; use `--link`. |

To change a native dependency, link your checkout, fix it there, push it upstream, and set `native-dependencies.json` to the pushed revision. `zig build dependency-preflight` reads each checkout's commit with `jj` and fails while a checkout is not at the pin or is not a jj repository.

Full Guillotine is provisioned by `tools/checkout-native.sh` and selected by default on 64-bit native builds (`-Devm-backend=guillotine`). Pass `-Devm-backend=guillotine-mini` to default to the mini interpreter, `-Denable-guillotine=false` to omit Guillotine from the build, `-Dguillotine-path=<dir>` for a one-build Guillotine override, or `bash tools/checkout-native.sh --guillotine-only` / `--link guillotine=<path>` to manage `.deps/guillotine` directly.

## Local Gates

```bash
zig build test
zig build verify-fast
zig build fuzz -Doptimize=ReleaseSafe
zig build c-smoke
zig build npm-smoke
node --check npm/zevm/src/index.js
```

For live coverage-guided fuzzing (`std.testing.fuzz --fuzz`, supported on Linux/Ubuntu):

```bash
./tools/fuzz_ubuntu.sh --list
./tools/fuzz_ubuntu.sh --optimize ReleaseSafe --seconds 30 --jobs 8
```

Before a release candidate, run:

```bash
zig build qualification-check -- --require-covered
zig build verify
bun tools/hive_rpc_compat_smoke.js
```

`zig build verify` includes `zig build trie-tests`, which replays `lib/ethereum-tests/TrieTests` against `primitives.TrieHash` roots and ZEVM `eth_getProof` proofs (`tools/trie_tests.zig`). `trietestnextprev.json` is excluded because ZEVM exposes no trie iterator; any new unclassified fixture file fails the run.

`zig build verify` includes `ethereum-tests/RLPTests`. To run only that suite, check out `lib/ethereum-tests` and run:

```bash
zig build verify-rlp
```

It runs every case in `lib/ethereum-tests/RLPTests` against the voltaire RLP codec and prints `rlp-tests: files=3 cases=55 passed=55 failed=0 skipped=0`. The suite has no skips. Fix codec failures upstream in Voltaire.

## Ethereum TransactionTests

With the pinned `lib/ethereum-tests` submodule populated, run `zig build transaction-tests`.
Use `zig build transaction-tests -- /path/to/TransactionTests` to select a different
fixture directory. CI runs the pinned corpus and records the total pass and fail
counts in the Ethereum TransactionTests step log. Each result is evaluated at
its specified fork on chain ID 1. The runner checks acceptance and rejection,
and compares the sender, transaction hash, and intrinsic gas on acceptance.
Fixture exception strings identify the expected rejection in diagnostics.
The pinned corpus contains no valid blob or EIP-7702 envelopes.

## Early-fork state tests

From the repository root, fetch the filled fixtures once. The external CI job runs the same commands on tag pushes, weekly schedules and manual dispatches.

```bash
bash tools/fetch-early-state.sh
zig build verify-early-state -Doptimize=ReleaseSafe
```

The fetch script verifies the SHA-256 of the execution-spec-tests v5.4.0 stable archive, generated by execution-specs. That release includes Petersburg as `ConstantinopleFix` and omits original Constantinople. The legacytests revision pinned by ethereum-tests supplies original Constantinople cases and cross-fork comparisons. Both sources go under `.cache/early-state-v5.4.0`. [EEST release](https://github.com/ethereum/execution-spec-tests/releases/tag/v5.4.0) · [Pinned GeneralStateTests](https://github.com/ethereum/legacytests/tree/1f581b8ccdc4c63acf5f2c5c1b155c690c32a8eb/Constantinople/GeneralStateTests)

The verifier runs each selected `post` entry in a fresh pre-state, using its fork and transaction indexes, and checks the final state root and receipt log hash. It prints discovered, passed and failed case counts for Frontier, Homestead, Byzantium, Constantinople and Istanbul. A failed case or a missing fork fails the full gate. To reproduce a case, append `-- --match CreateTransactionSuccess.json`. To run additional filled state tests, append `-- --legacy-state-dir /path/to/directory` with a directory containing JSON files.

The default gate covers calldata, stack operations, creation, logs, shifts, Byzantium precompiles and Istanbul CHAINID. [Fixture manifest](tools/early_state_files.txt)

Broader call and creation scenarios, stress tests, the remaining precompiles, and block and receipt-trie tests are outside this state-test gate. Original Constantinople EIP-1283 storage metering is unsupported in the pinned interpreter. Its `stShift/shiftCombinations.json` case produces the Petersburg state root. To reproduce it with the recursive submodules present, run the command below. [Coverage and exclusions](https://github.com/evmts/zevm/issues/10)

```bash
zig build verify-early-state -Doptimize=ReleaseSafe -- \
  --legacy-state-dir lib/ethereum-tests/LegacyTests/Constantinople/GeneralStateTests/stShift \
  --match shiftCombinations.json
```

## Release Artifacts

Build release-style artifacts for the selected target:

```bash
zig build release-binaries -Doptimize=ReleaseSafe
zig build c-ffi -Doptimize=ReleaseSafe
zig build npm-platform-artifacts -Doptimize=ReleaseSafe
```

The C ABI contract lives in `include/zevm.h`. Node.js calls the C ABI through the N-API addon in `npm/zevm/native`. The browser loader uses the same embedded node entry points through WebAssembly. Install `rustup target add wasm32-unknown-unknown`, run `zig build wasm npm-native`, and run `npm --prefix npm/zevm test` to exercise both backends.

## Docs-First Rule

Behavior changes that affect startup, runtime modes, JSON-RPC behavior, release metadata, C ABI, or npm distribution need docs/spec updates in the same change. Start with:

- `docs/specs/prd.md`
- `docs/specs/json-rpc-contract.md`
- `docs/reference/ci-and-release-gates.mdx`
- `docs/quickstart/installation.mdx`
