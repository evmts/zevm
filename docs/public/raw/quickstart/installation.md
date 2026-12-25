| I want | Install path | Status |
| --- | --- | --- |
| ZEVM inside Node.js or a browser | `npm install @evmts/zevm` | Published; prebuilt addons for 11 platforms plus WebAssembly |
| ZEVM from Python / ApeWorX | `pip install ape-zevm` ([`evmts/ape-zevm`](https://github.com/evmts/ape-zevm)) | Python provider plugin; requires a `zevm` binary on `PATH` or `ZEVM_BIN` |
| The `zevm` CLI node | Build from source (below) | One command; no prebuilt binaries, container images, or installers yet |
| A C or Zig library | Build from source, then `zig build c-ffi` | Source only |

## npm

```bash
npm install @evmts/zevm
```

```js
import { NativeNode } from '@evmts/zevm'

const node = new NativeNode({ chain_id: 31337 })
console.log(node.rpc('{"jsonrpc":"2.0","id":1,"method":"eth_chainId"}'))
node.close()
```

The package needs Node `22.12.0` or newer and does not install the `zevm` CLI. Browsers import `createWasmBackend` and `createWasmLightClient` from `@evmts/zevm/browser`.

## Build From Source

### Prerequisites

- Zig `0.15.2` (`minimum_zig_version` in `build.zig.zon`, `mise.toml`, and the version CI pins)
- Rust/Cargo for Voltaire's Rust crypto archive
- [jj](https://jj-vcs.dev) (Jujutsu); the build tooling uses it for every repository operation and never runs `git` directly
- Node `22.12.0` or newer for N-API package checks

### One Command

```bash
jj git clone https://github.com/evmts/zevm.git
cd zevm
bash tools/build.sh
```

`tools/build.sh` clones the three pinned native dependencies (`voltaire`, `guillotine`, and `guillotine-mini`) into `.deps/` and runs `zig build` with Zig `0.15.2` (through `mise` when the `zig` on `PATH` is another version). Arguments go to `zig build`, for example `bash tools/build.sh -Doptimize=ReleaseFast`.

The executable is installed to:

```text
./zig-out/bin/zevm
```

### Step By Step

```bash
bash tools/checkout-native.sh
zig build --fetch
zig build
```

`build.zig.zon` resolves Voltaire and Guillotine Mini by path from `.deps/voltaire` and `.deps/guillotine-mini`, and `build.zig` resolves full Guillotine from `.deps/guillotine` by default on 64-bit native targets. `.deps/` is untracked and belongs to this checkout, so the build needs no sibling repository. `tools/checkout-native.sh` clones all three with `jj git clone` at the commits in `native-dependencies.json` from `github.com/evmts`. jj does not materialize git submodules, so the Voltaire build inputs that are submodules (`libwally-core`, its `secp256k1`, and `execution-apis`) become separate owned clones at the exact commit id the parent tree records. Set `ZEVM_NATIVE_URL_BASE` to clone from a mirror that serves `<base>/<owner>/<repo>.git`; the mirror must advertise a branch that contains each pin, because jj fetches branches and not bare commit ids. `zig build --fetch` downloads the remaining Zig packages; after it succeeds, `zig build` needs no network except for Cargo crates on the first Rust build.

| Command | Effect |
| --- | --- |
| `bash tools/checkout-native.sh` | Clone all three dependencies (`voltaire`, `guillotine-mini`, `guillotine`) at their pins. Move an unedited clone to a new pin. Refuse a clone that has local edits. |
| `bash tools/checkout-native.sh --status` | Print what `.deps/` holds. Change nothing. |
| `bash tools/checkout-native.sh --link voltaire=<path>` | Build against a checkout you maintain (`voltaire`, `guillotine`, or `guillotine-mini`). The script never fetches into, moves, or snapshots a linked checkout. |
| `bash tools/checkout-native.sh --unlink voltaire` | Remove the link and clone the pin again. |
| `zig build -Dguillotine-mini-path=<dir>` | Compile another Guillotine Mini checkout for one build. |

On 64-bit native targets, full **Guillotine** is the default EVM backend (`-Devm-backend=guillotine`). Pass `zig build -Devm-backend=guillotine-mini` to select the mini interpreter as default, `-Denable-guillotine=false` to omit Guillotine from the build, `-Dguillotine-path=<dir>` for a one-build override, or `bash tools/checkout-native.sh --guillotine-only` / `--link guillotine=<path>` to manage `.deps/guillotine` directly.

For canonical release-metadata reproducibility, use [Release Metadata Runbook](../reference/release-metadata-runbook).
That runbook is the authoritative phase-1 flow for selecting `releaseIdentifier`, validating `release-tuple.json` and `light-default-checkpoints.json`, handling metadata-invalid identifiers, and recording operator provenance.
Its default artifact output path (`.ops/release-metadata/$RELEASE_IDENTIFIER/`) is reused by [Run Light Mode](./run-light-mode) when selecting startup checkpoints from release metadata defaults.

### Optional: Pin Build Inputs From Release Tuple

If you want a pinned source build without running the full runbook automation:

1. Open the selected release on [ZEVM release metadata](https://github.com/evmts/zevm/releases) and fetch both `release-tuple.json` and `light-default-checkpoints.json` for the same `releaseIdentifier`.
2. Check out `zevm` to the pinned `zevmGitRevision`, then run `bash tools/checkout-native.sh`. At that revision, `native-dependencies.json` pins `voltaireGitRevision`, `guillotineGitRevision`, and `guillotineMiniGitRevision`, and the script moves `.deps/` to those commits.
3. Confirm local Zig matches tuple `zigVersion` with `zig version`.
4. Run `zig build dependency-preflight -- --voltaire-revision "$VOLTAIRE_REVISION" --guillotine-revision "$GUILLOTINE_REVISION" --guillotine-mini-revision "$GUILLOTINE_MINI_REVISION" --zig-version "$PINNED_ZIG_VERSION"`.
5. Keep `light-default-checkpoints.json` available for [Run Light Mode](./run-light-mode#2-choose-startup-checkpoint-input) checkpoint selection.

For canonical public reproducibility claims, do not stop at tuple pinning alone; complete the full [Release Metadata Runbook](../reference/release-metadata-runbook).

## Run ZEVM

Run the installed binary directly:

```bash
./zig-out/bin/zevm
```

Or run through Zig's `run` step and pass runtime flags after `--`:

```bash
zig build run -- --mode trusted --host 127.0.0.1 --port 8545
```

## Run Tests

```bash
npm --prefix npm/zevm install --ignore-scripts
zig build test
zig build c-smoke
zig build npm-smoke
node --check npm/zevm/src/index.js
```

## Build Release Artifacts

Build release-style artifacts for the selected target:

```bash
zig build release-binaries -Doptimize=ReleaseSafe
zig build c-ffi -Doptimize=ReleaseSafe
zig build npm-platform-artifacts -Doptimize=ReleaseSafe
```

Outputs:

```text
zig-out/dist/<target>/bin/zevm
zig-out/lib/libzevm.a
zig-out/lib/libzevm.*
zig-out/include/zevm.h
zig-out/npm/prebuilds/<platform>/zevm.node
```

Multi-platform releases should run those commands in an OS/architecture matrix. Voltaire's Rust crypto archive is target-specific, so do not assume one host can produce every supported target without the matching Rust target and C toolchain.

## Setup Notes

- In this docs site, **phase 1** refers to the current public CLI/RPC contract: two CLI `--mode` selectors (`trusted` for Ethereum Full Nodes and Local Dev/Fork Nodes, and `light` for the Trustless Light Client), JSON-RPC over HTTP and WebSocket on one port (no built-in TLS/auth), an optional HS256 JWT-authenticated Engine API listener (`--engine-port`), and an optional loopback observability server (`--metrics-port`).
- `build.zig.zon` resolves `voltaire` and `guillotine-mini` from `.deps/`; `native-dependencies.json` holds the pinned commits that CI and `release-tuple.json` use.
- Align `zevm`, `voltaire`, `guillotine`, and `guillotine-mini` revisions through release tuple metadata before making reproducibility claims.
- For canonical release-metadata reproducibility, follow [Release Metadata Runbook](../reference/release-metadata-runbook) end-to-end.
- If the selected `releaseIdentifier` does not publish valid `release-tuple.json` and `light-default-checkpoints.json`, treat it as an unpublished source-build boundary in this workflow.
- Phase-1 limitation: ZEVM does not expose `releaseIdentifier` via runtime JSON-RPC or CLI; keep operator provenance records for release/build identity.
- ZEVM serves JSON-RPC over plain HTTP and WebSocket on the same port and does not provide built-in TLS or authentication on that port. Only the optional Engine API listener checks a JWT.
- Default RPC listener is `127.0.0.1:8545`; binding `--host` beyond localhost exposes RPC to reachable networks.
- Keep `--host 127.0.0.1` unless remote access is required; if remote access is required, restrict ingress and place TLS/auth in front of ZEVM (reverse proxy or gateway).

## Next Steps

- [Run A Full Node](./run-full-node)
- [Observability, Tracing & Shadow Diff](./observability-and-shadow-diff)
- [Native MCP Server & Agent Skill](./mcp-and-agent-skill)
- [Run Light Mode](./run-light-mode)
- [Run Trusted Mode](./run-trusted-mode)
- [Forked Dev Node](./forked-dev-node)
