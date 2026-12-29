---
title: "ZEVM Product Requirements"
description: "Read the ZEVM product requirements for runtime modes, startup, network configuration and release behavior."
---

# ZEVM Product Requirements

## 1. Purpose

ZEVM is one Zig binary (`zevm`) with two runtime modes:

1. trusted mode: writable local Ethereum dev node
2. light mode: consensus-anchored execution client

Forking is configuration inside trusted mode, not a third mode.

## 2. Normative Documents

The ZEVM product contract is defined by:

1. this PRD for product scope and behavior
2. `docs/specs/json-rpc-contract.md` for exact JSON-RPC API tuples, payloads, and errors

If wording differs, `docs/specs/json-rpc-contract.md` is authoritative for API-level details.

## 3. Product Scope

In this PRD, phase-1 scope is declared in sections 3.1, 3.3, 3.4, and 3.5, with detailed normative runtime/transport/method/ownership semantics for those in-scope surfaces defined in sections 4 through 12; section 3.2 remains out of scope for phase 1. Section 13 defines the in-process Execution Extensions surface; it is not a phase-1 shipped surface under section 3.5.

### 3.1 In scope

- startup and configuration for trusted and light mode
- HTTP and RFC 6455 WebSocket JSON-RPC 2.0 transports
- WebSocket subscriptions: trusted mode serves canonical heads, logs, and pending transactions; light mode serves `newHeads` and `logs` from consensus-verified heads
- phase-1 trusted-mode JSON-RPC inventory includes standard reads (`eth_chainId`, `eth_blockNumber`, account/code/storage/proof reads, pricing/fee reads including `eth_feeHistory`), execution simulation and testing (`eth_call`, `eth_estimateGas`, `eth_createAccessList`, `eth_simulateV1`, `testing_buildBlockV1`, `debug_traceCall`, `debug_traceTransaction`, `debug_traceBlockByNumber`, `debug_traceBlockByHash`), submission (`eth_sendTransaction`, `eth_sendRawTransaction`), canonical block/receipt/log/access-list queries and filter lifecycle methods (`eth_newBlockFilter`, `eth_newPendingTransactionFilter`, `eth_newFilter`, `eth_getFilterChanges`, `eth_getFilterLogs`, `eth_uninstallFilter`), debug/raw inspection, Engine API listener methods, txpool methods, compatibility utilities, and trusted controls under canonical `zevm_*` methods (mining, snapshot/revert, state mutation, impersonation, and time controls); canonical tuples/errors are under `Trusted-Mode Standard Methods` and `Trusted-Mode zevm_* Methods` in `docs/specs/json-rpc-contract.md`
- light mode provides account and storage proofs, local EVM simulation, authenticated execution data queries, fee suggestions, and raw signed transaction relay. The exact method inventory is defined under `Light-Mode Methods` in `docs/specs/json-rpc-contract.md`.
- light-mode RPCs that depend on a verified head require readiness (`-32011`).
- the browser WASM reactor provides the same light-mode RPC surface using a host HTTP transport and clock.
- the browser WASM reactor forks a trusted dev node from an upstream JSON-RPC URL (`createWasmBackend({ fork })` or `anvil_reset` with `forking`); uncached upstream reads yield to the host through the `zevm_node_begin` / `zevm_node_step` / `zevm_node_respond` step ABI and `fetch`, and the node caches every answer. Requests that may change node state run first as rolled-back probes, so a paused attempt leaves no side effects. `zevm_node_rpc` stays synchronous and fails uncached fork reads in the browser.
- embedded nodes (`zevm_node_create`, `NativeNode`, `createWasmBackend`) accept `hardfork` (any fork name through `amsterdam`, plus `bogota` / `hegota`), which activates every fork through it at genesis, and the post-quantum flags `enable_eip8141` and `enable_pq_precompiles`; an unknown fork name fails creation.
- phase-1 installation contract limited to source-build installation

### 3.2 Out of scope

- local signing, local mining, and `newPendingTransactions` subscriptions in light mode (light mode has no transaction pool, so a pending-transaction feed has no verified source)
- packaged binary distribution and installer/distribution-channel guarantees

### 3.3 Phase-1 source and package installation contract

Phase 1 installation scope is source-first with pinned native dependency checkouts and release artifact jobs.

- canonical build commands: `bash tools/checkout-native.sh`, then `zig build --fetch` and `zig build`; `bash tools/build.sh` runs the checkout and `zig build` as one command
- minimum Zig version: `0.15.2`
- required upstream dependencies are checkouts of `voltaire` and `guillotine-mini` in the ZEVM-owned, untracked `.deps/` directory (`.deps/voltaire`, `.deps/guillotine-mini`), which `build.zig.zon` resolves by path; `native-dependencies.json` pins each to a full git commit ID, and `tools/checkout-native.sh` clones both at those commits
- every repository operation in the source-build tooling uses `jj`; the tooling never invokes `git` directly, and nested dependencies recorded as git submodules are separate owned `jj` clones at the commit id the parent tree records
- the source build never reads a checkout outside the ZEVM repository unless the operator opts in: `bash tools/checkout-native.sh --link <name>=<path>` links a maintainer checkout into `.deps/`, and `-Dguillotine-mini-path=<dir>` overrides Guillotine Mini for one build
- `tools/checkout-native.sh` writes only inside `.deps/`: it moves an unedited owned clone to a new pin, refuses an owned clone with local edits, and never fetches into, moves, or snapshots a linked checkout
- optional EVM backend: `tools/checkout-native.sh --with-guillotine` provisions the pinned full Guillotine sources at `.deps/guillotine`. `zig build -Devm-backend=guillotine` selects that backend. `-Denable-guillotine=true` builds both backends and keeps Guillotine Mini as the default. The browser reactor and requests that carry an execution inspector use Guillotine Mini.
- phase-1 architecture/dependency boundary: ZEVM is built as one `zevm` binary from this repository plus those pinned `.deps/` checkouts
- source-build reproducibility for this contract requires one explicit pin tuple: `(zevmGitRevision, voltaireGitRevision, guillotineGitRevision, guillotineMiniGitRevision, zigVersion)`
- required pin format is full immutable git commit IDs for the four repositories plus one exact Zig toolchain version string
- release metadata artifacts and operator provenance requirements for this pin tuple are defined in section 3.4
- operators obtain/install the pinned Zig version from official Zig distributions and build from the ZEVM repository root after `bash tools/checkout-native.sh` and `zig build --fetch`
- phase 1 defines reproducibility as reproducing ZEVM behavior from the same pin tuple; byte-identical binary hashes across hosts are out of scope
- successful canonical build installs one artifact at `zig-out/bin/zevm`
- `zig build wasm` produces the trusted and light execution reactor (`zevm.wasm`) that `createWasmBackend` loads
- `zig build wasm-light` produces the light-only reactor (`zevm-light.wasm`) that `createWasmLightClient` loads by default; the `light_only_wasm` build option comptime-removes trusted mode (Engine API, mining, block builder, txpool, debug tracers, `eth_simulateV1`, fork client, and blob KZG), and every light RPC answers byte-for-byte like `zevm.wasm` in light mode; the browser smoke test fails when its gzip -9 size exceeds 475,000 bytes
- both steps run Binaryen `wasm-opt -Oz --one-caller-inline-max-function-size=0 --skip-pass=remove-unused-brs` when a `wasm-opt` that accepts `--skip-pass` is on `PATH` (`-Dwasm-opt=true` requires it, `-Dwasm-opt=false` skips it); the two exclusions keep the EVM interpreter loop as fast in V8 as the unoptimized module; CI and release pin Binaryen version_123; `zig build wasm-opt` additionally writes `zig-out/npm/browser/zevm.opt.wasm` and fails when `wasm-opt` is absent
- the browser reactors link libsecp256k1 with its 10x26 field (`USE_FORCE_WIDEMUL_INT64`), because wasm32 emulates 128-bit multiplication, and with abort-only default callbacks so no libc `printf` is linked; `std.log` records are discarded because the browser loader drops stderr
- the browser reactor links libsecp256k1 with `ECMULT_WINDOW_SIZE=10` (a 32 KiB generator table; native builds keep 15, a 1 MiB table); `-Dwasm-ecmult-window=<2..15>` overrides it, and a value outside that range fails every build step
- x86-64 builds recover block senders eight at a time on CPUs with AVX-512 IFMA (Intel Ice Lake, AMD Zen 4 and later); ZEVM detects the feature at run time, and libsecp256k1 recovers every signature that the batch kernel cannot prove, so results are identical on every CPU
- the browser reactor verifies blob and cell KZG proofs with verify-only settings built from 9,312 bytes of the 399,456 byte ceremony file (64 monomial G1 points and 65 G2 points); it contains no commitment or proof generation, so the Lagrange points and FK20 tables are not loaded; the subset's SHA-256 is checked at compile time
- `zig build release-binaries`, `zig build c-ffi`, and `zig build npm-platform-artifacts` produce release-style CLI, C ABI, and N-API artifacts for the selected target
- multi-platform distribution is produced by running release artifact commands in an OS/architecture matrix; one-host cross-compilation guarantees remain out of scope
- ZEVM guarantees this repository source-build path that produces one `zevm` binary from source and the pinned `.deps/` checkouts
- repository build instructions and declared build-toolchain requirements are part of this phase-1 contract
- when source-build succeeds, the resulting `zevm` binary must satisfy this PRD and `docs/specs/json-rpc-contract.md`
- out of scope for this contract: installer UX, signing/notarization, byte-identical reproducible-build hash guarantees, one-host cross-compilation guarantees, and host/toolchain provisioning automation

### 3.4 Release metadata and provenance contract

Release-metadata artifacts are part of phase-1 source-build reproducibility.

- this contract's metadata-backed reproducibility boundary applies only to published `releaseIdentifier` values (GitHub release tags) that publish required release metadata artifacts in GitHub releases
- unreleased commit builds (source checkouts with no matching published release metadata entry) remain valid source builds but are outside that metadata-backed reproducibility boundary
- phase-1 source-build provenance has exactly two states: metadata-backed published-release provenance and operator-recorded unreleased-commit provenance; operators must classify each build into one of these states
- operators must not claim metadata-backed reproducibility for an unreleased commit build or for a published `releaseIdentifier` that is metadata-invalid under this section

Release identifier and publication location contract:

- `releaseIdentifier` is the canonical ZEVM release-metadata identifier and must exactly equal the GitHub release tag name that carries required metadata assets
- tag-based `releaseIdentifier` values must match `^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$` and must not match the commit-based format below
- commit-based `releaseIdentifier` values must match `^commit-[0-9a-f]{40}$`; the 40-hex suffix is lowercase and must equal `zevmGitRevision` in that release's `release-tuple.json`
- required metadata files are published as GitHub release assets under canonical download URL pattern `https://github.com/evmts/zevm/releases/download/<releaseIdentifier>/<assetFileName>`

Release tuple artifact (`release-tuple.json`):

- each ZEVM `releaseIdentifier` must publish exactly one machine-readable release tuple asset named `release-tuple.json` at `https://github.com/evmts/zevm/releases/download/<releaseIdentifier>/release-tuple.json`
- `release-tuple.json` must be valid UTF-8 JSON and must contain exactly these required fields (no additional fields): `schemaVersion`, `releaseIdentifier`, `zevmGitRevision`, `voltaireGitRevision`, `guillotineGitRevision`, `guillotineMiniGitRevision`, `zigVersion`
- `schemaVersion` must be the literal string `zevm-release-tuple.v1`
- `releaseIdentifier` must exactly equal the publishing `releaseIdentifier`
- `zevmGitRevision`, `voltaireGitRevision`, `guillotineGitRevision`, and `guillotineMiniGitRevision` must each be full immutable git commit IDs; `zigVersion` must be one exact Zig version string
- release tuple values for a published release identifier are immutable; correction is append-only and must publish a new release identifier with its own `release-tuple.json`
- operators source dependency commit pins only from the selected release `release-tuple.json`, then materialize `voltaire`, `guillotine`, and `guillotine-mini` via `tools/checkout-native.sh` and `native-dependencies.json`
- operators verify the tuple locally before build by confirming the ZEVM HEAD commit equals `zevmGitRevision`, `zig version` equals `zigVersion`, and `zig build dependency-preflight` reports the pinned `voltaireGitRevision`, `guillotineGitRevision`, and `guillotineMiniGitRevision`
- operators must preserve the exact release tuple (all five values plus the ZEVM release identifier used) in any downstream deployment manifest or runbook so the same boundary can be reconstructed later
- for unreleased commit builds, operators must self-record `(zevmGitRevision, voltaireGitRevision, guillotineGitRevision, guillotineMiniGitRevision, zigVersion)` from local checkout/toolchain state in downstream provenance records; release-metadata discovery is unavailable and no metadata-backed `releaseIdentifier` value exists for that record
- phase 1 deliberately does not define a runtime JSON-RPC or CLI surface to directly report `releaseIdentifier`; this is an explicit product boundary, not an unresolved gap
- release/build identity for phase 1 is established from preserved operator provenance records, and phase 1 does not require ZEVM runtime/CLI to expose or synthesize missing release metadata for unreleased commit builds

Baked default checkpoint artifact (`light-default-checkpoints.json`):

- each ZEVM `releaseIdentifier` must publish exactly one machine-readable asset named `light-default-checkpoints.json` at `https://github.com/evmts/zevm/releases/download/<releaseIdentifier>/light-default-checkpoints.json`
- `light-default-checkpoints.json` must be valid UTF-8 JSON with exactly these top-level fields (no additional top-level fields): `schemaVersion`, `releaseIdentifier`, `defaults`
- `schemaVersion` must be the literal string `zevm-light-default-checkpoints.v1`
- `releaseIdentifier` must exactly equal the publishing `releaseIdentifier`
- `defaults` must be an object with exactly these keys (no additional keys): `mainnet`, `sepolia`, `holesky`, `hoodi`
- `defaults.mainnet`, `defaults.sepolia`, `defaults.holesky`, and `defaults.hoodi` must each be a `0x`-prefixed 32-byte hash (`Hash32`) and must exactly equal the baked default checkpoint bundled for that network in that release/build artifact
- `light-default-checkpoints.json` values for a published release identifier are immutable; correction is append-only and must publish a new release identifier with its own `light-default-checkpoints.json`
- operators deterministically discover per-network baked defaults for a release/build from that release's `light-default-checkpoints.json`; runtime probing via `zevm_lightSyncStatus` is optional verification, not required discovery
- deterministic baked-default discovery from release metadata is defined only for published release identifiers
- for unreleased commit builds without published `light-default-checkpoints.json`, baked defaults remain implementation-defined and are not contract-discoverable from metadata
- operators that require deterministic checkpoint selection for unreleased commit builds must provide an explicit checkpoint via CLI/config instead of relying on baked defaults
- in light mode, `checkpointSource` records whether startup checkpoint selection was `explicit`, `persisted`, or `default` (section 10), providing runtime provenance for startup checkpoint selection behavior

Release metadata conformance and artifact-failure handling:

- for a published `releaseIdentifier`, metadata-backed reproducibility is valid only when both required artifacts are present exactly once (`release-tuple.json`, `light-default-checkpoints.json`) and both artifacts satisfy every field/schema/invariant requirement in this section
- publication-time validation gate is mandatory for canonical publication claims: before a release is treated or announced as canonical under this contract, CI/release automation must validate both required artifacts (`release-tuple.json`, `light-default-checkpoints.json`) from the published release assets against every requirement in this section
- publication-time gate failure on either required artifact (including missing, duplicate, unreadable, malformed, schema-mismatched, or value-mismatched payloads) blocks canonical publication claims for that `releaseIdentifier`
- for a published `releaseIdentifier`, any missing asset, duplicate asset, unreadable asset, malformed UTF-8/JSON payload, schema-version mismatch, `releaseIdentifier` mismatch, or value-level mismatch against this section's constraints makes that `releaseIdentifier` metadata-invalid for reproducibility purposes
- for a metadata-invalid published `releaseIdentifier`, operators must not treat that identifier as inside the metadata-backed reproducibility boundary and must not use it as authoritative deterministic metadata evidence
- metadata-invalid published identifiers remain auditable historical records only; restoration of metadata-backed reproducibility requires publishing a correction release with a new `releaseIdentifier` and corrected artifacts
- metadata-invalid release artifacts must not be repaired in place under the same `releaseIdentifier`; correction remains append-only through a new `releaseIdentifier`
- phase 1 does not require runtime/CLI discovery, repair, or reporting of metadata-invalid release artifacts; this remains an operator provenance workflow outside runtime API surfaces

Operator release/provenance flow contract:

- metadata-backed published-release flow is strict and ordered: select one published `releaseIdentifier` -> fetch both required assets from that identifier -> validate section 3.4 invariants -> materialize pinned repository commits/toolchain -> run source build
- the `releaseIdentifier` used for asset fetch, tuple validation, and provenance recording must be the same identifier; mixing assets or tuples across identifiers is invalid
- operators must persist one downstream provenance record per build containing: provenance state (`metadata-backed` or `unreleased-commit`), ZEVM `releaseIdentifier` when metadata-backed, and the full pin tuple `(zevmGitRevision, voltaireGitRevision, guillotineGitRevision, guillotineMiniGitRevision, zigVersion)`
- unreleased-commit flow has no release-asset discovery step: operators derive tuple values from local checkouts/toolchain state, record provenance as `unreleased-commit`, and must not populate that record with a synthesized or guessed metadata-backed `releaseIdentifier`

Correction-release supersession note contract:

- a correction release is any new `releaseIdentifier` published to supersede metadata errors in one previously published `releaseIdentifier`
- every correction release must include exactly one operator-visible supersession note in that release's GitHub release notes body under heading `## ZEVM Supersession Note`
- immediately below that heading, the note must contain exactly this four-line key set, in this order, with single-line values:

```text
schemaVersion: zevm-supersession-note.v1
supersedesReleaseIdentifier: v0.6.1
correctedArtifacts: release-tuple.json
reason: Fixed release-tuple.json zevmGitRevision value mismatch.
```

- `schemaVersion` must be the literal string `zevm-supersession-note.v1`
- `supersedesReleaseIdentifier` must be one valid previously published `releaseIdentifier` being superseded by the correction release
- `correctedArtifacts` must be exactly one of: `release-tuple.json`, `light-default-checkpoints.json`, or `both`
- `reason` must be non-empty UTF-8 text on one line and must describe the corrected metadata defect
- superseded release assets remain unchanged for auditability

### 3.5 Release qualification and verification acceptance criteria

Phase-1 release qualification requires all criteria below to pass for the candidate source state and pinned package/toolchain tuple.

- clean-checkout source-build verification: from a clean checkout of the pinned ZEVM commit, `bash tools/checkout-native.sh`, `zig build --fetch`, `zig build`, and `zig build test` must succeed with no checkout of `voltaire` or `guillotine-mini` outside the ZEVM repository and without manual dependency repair, ad-hoc path rewriting, or post-checkout dependency edits
- shipped phase-1 surface definition: a shipped surface is any normative phase-1 behavior requirement in this PRD sections 3.1, 3.3, 3.4, and 4 through 12, excluding section 3.2 out-of-scope items
- assertion mapping record definition: each record must identify exactly one shipped surface and include, at minimum, `surfaceId`, `surfaceSection`, `surfaceCategory` (`startup`, `configuration`, `runtime`, `transport`, `method`, or `release-asset`), `assertionType` (`default-graph-test` or `release-asset-validation`), `assertionIdentifier`, and expected contract outcome
- default test-graph shipping coverage: the default `zig build test` graph means the tests executed by invoking `zig build test` from repository root with no additional target selection; that default graph must cover shipped executable startup/configuration/runtime/transport/method behaviors from sections 3.1 and 4 through 12
- release-qualification coverage evidence: qualification records must include assertion mapping records for every shipped phase-1 surface in sections 3.1, 3.3, 3.4, and 4 through 12; unmapped surfaces fail qualification unless they are explicitly reclassified non-shipping in this PRD
- actionable coverage category expectation: qualification records must show explicit mapping rows for startup/configuration semantics (section 5), runtime and lifecycle semantics (sections 4, 8, 9, 10, 11, 12), transport semantics (section 6), method tuple/error semantics for in-scope methods (section 7 plus `docs/specs/json-rpc-contract.md`), and release-asset semantics (sections 3.3 and 3.4)
- method-semantics mapping expectation: for each shipped method family in section 3.1 and section 7 scope, mapping records must identify at least one assertion that verifies success/unsupported/readiness/error semantics that are normative for that family
- release-metadata artifact qualification acceptance: for any candidate claiming a published `releaseIdentifier` under the section 3.4 metadata-backed reproducibility boundary, qualification must validate both required release assets (`release-tuple.json`, `light-default-checkpoints.json`) and all section 3.4 location/exactly-once/schema/value invariants from published release assets; any artifact conformance failure disqualifies that candidate from qualification under that boundary
- release-asset mapping expectation: qualification records for metadata-backed candidates must include explicit `release-asset` mapping rows for both required assets, including URL/identifier binding, schema-field conformance, and cross-field equality checks required by section 3.4
- listener/socket smoke verification: release verification must include automated smoke coverage that binds the real HTTP listener socket and validates startup/request flow for trusted mode and for light-mode startup plus restart/resume from persisted checkpoint input path
- transport/parsing shipping-path verification: release verification must assert notification-only request and notification-only batch behavior returns HTTP `204` with empty body, and the shipping path must use one canonical ZEVM-owned HTTP transport/parser stack for request parsing and envelope dispatch (section 12 ownership boundary), not divergent production parser stacks

## 4. Runtime Modes

Implementation support context (non-normative): `docs/specs/internal/runtime-modes-and-boundaries.md`, `docs/specs/internal/trusted-mode-semantics.md`, `docs/specs/internal/light-mode-semantics.md`.

### 4.1 Trusted mode

Trusted mode is the default runtime. It provides local execution and local mutation with optional fork backing.

Trusted-mode defaults:

- `chainId`: `31337` (`0x7a69`)
- 10 deterministic managed dev accounts
- `coinbaseIndex`: `0`
- `initialBalance`: `10000000000000000000000` wei per managed account (10000 ETH)
- `gasPrice`: `2000000000`
- `baseFee`: `1000000000`
- `blobBaseFee`: `1`
- `maxPriorityFeePerGas`: `1000000000`
- `blockGasLimit`: `30000000`
- mining mode: `auto`
- hardfork policy: explicit dev schedule with Cancun active from genesis and Prague/Osaka inactive until configured (see section 9.1 for the Osaka configuration path)

Managed dev-wallet contract (exact):

- mnemonic: `test test test test test test test test test test test junk`
- derivation path root: `m/44'/60'/0'/0/`
- initial index: `0`
- account count: `10`
- `eth_accounts` returns these addresses in index order
- `eth_sendTransaction` may sign only for these managed accounts unless impersonation is active

| Index | Address | Private key |
| --- | --- | --- |
| `0` | `0xf39Fd6e51aad88F6F4ce6aB8827279cffFb92266` | `0xac0974bec39a17e36ba4a6b4d238ff944bacb478cbed5efcae784d7bf4f2ff80` |
| `1` | `0x70997970C51812dc3A010C7d01b50e0d17dc79C8` | `0x59c6995e998f97a5a0044966f0945389dc9e86dae88c7a8412f4603b6b78690d` |
| `2` | `0x3C44CdDdB6a900fa2b585dd299e03d12FA4293BC` | `0x5de4111afa1a4b94908f83103eb1f1706367c2e68ca870fc3fb9a804cdab365a` |
| `3` | `0x90F79bf6EB2c4f870365E785982E1f101E93b906` | `0x7c852118294e51e653712a81e05800f419141751be58f605c371e15141b007a6` |
| `4` | `0x15d34AAf54267DB7D7c367839AAf71A00a2C6A65` | `0x47e179ec197488593b187f80a00eb0da91f1b9d0b13f8733639f19c30a34926a` |
| `5` | `0x9965507D1a55bcC2695C58ba16FB37d819B0A4dc` | `0x8b3a350cf5c34c9194ca85829a2df0ec3153be0318b5e2d3348e872092edffba` |
| `6` | `0x976EA74026E726554dB657fA54763abd0C3a0aa9` | `0x92db14e403b83dfe3df233f83dfa3a0d7096f21ca9b0d6d6b8d88b2b4ec1564e` |
| `7` | `0x14dC79964da2C08b23698B3D3cc7Ca32193d9955` | `0x4bbbf85ce3377467afe5d46f804f221813b2bb87f24d81f60f1fcdbf7cbf4356` |
| `8` | `0x23618e81E3f5cdF7f54C3d65f7FBc0aBf5B21E8f` | `0xdbda1821b80551c9d65939329250298aa3472ba22feea921c0cf5d620ea67b97` |
| `9` | `0xa0Ee7A142d267C1f36714E4a8F75612F20a79720` | `0x2a871d0798f97d79848a013d4936a73bf4cc922c825d33c1cf7073dff6d409c6` |

Trusted block tags:

- `latest`: current local head
- `pending`, `safe`, `finalized`: aliases of `latest`
- `earliest`: block `0`
- numeric: exact local block number

Trusted runtime fork-source controls are part of product scope:

- `zevm_reset`: resets trusted local runtime state and can keep, disable, or replace fork backing depending on params
- `zevm_setRpcUrl`: updates the active fork URL in place when forking is enabled, without resetting local chain state

Rebase fork (`follow`):

- a rebase fork is a forked trusted node with `follow = true` (`--fork-follow`, `mode.trusted.fork.follow`, or `zevm_reset` with `forkConfig.follow = true`); `follow` requires fork backing with a `url`
- the rebase mechanism is additive: between rebases the node behaves as a normal forked trusted node, and mining, submission, snapshots, and every trusted control operate unchanged
- an asynchronous rebase task polls the upstream URL for its head block; it never blocks the JSON-RPC event loop or the mining loop
- when upstream advances, ZEVM fetches the new upstream head, establishes it as the new fork base, and replays the local transactions mined since the previous base on top of it
- replay preserves local transaction order
- replay uses each transaction's recorded read/write set (storage slots read and written, account balances and nonces read) from its prior execution: when that set does not overlap the state changed between the old and new upstream bases, ZEVM carries the prior execution result forward without re-executing it; otherwise ZEVM re-executes the transaction on the new base
- a transaction that fails replay (for example conflicting upstream state, insufficient balance, or a nonce collision) returns to the pending pool; ZEVM never silently discards it
- a rebase is atomic: either every replayable transaction commits on the new base, or the node keeps its previous base and retries on the next upstream advance
- a completed rebase invalidates every snapshot taken before it; `zevm_revert` returns `false` for those snapshot ids
- `zevm_metadata.forkFollow` and `zevm_nodeInfo.fork.follow` are `true` while the rebase task is active; the reported fork block number stays the configured initial fork block (`null` when started at upstream head)
- `zevm_setRpcUrl` keeps `follow = true` and the rebase task polls the new URL from then on; `zevm_reset` with `[null]` or a `forkConfig` without `follow: true` stops the rebase task; `zevm_reset` with `[]` keeps it
- graceful shutdown stops the rebase task before the node exits
- rebase lifecycle is observable through Execution Extensions events (section 13.3)

Trusted snapshot/revert boundary:

- `zevm_snapshot`/`zevm_revert` capture and restore trusted local runtime state (local chain/state/journal, receipt/log indexes, tx pool, mining/block-environment overrides, impersonation, and time controls)
- `zevm_snapshot`/`zevm_revert` do not capture or restore light-mode consensus/checkpoint-sync state and do not mutate remote fork-source state

### 4.2 Light mode

Light mode verifies execution data against Beacon sync-committee commitments through Fulu. Local simulation uses temporary state, and raw transaction relay submits a locally validated signed envelope to the configured execution endpoint.

Supported networks and fixed chain IDs:

- `mainnet` -> `0x1`
- `sepolia` -> `0xaa36a7` (11155111)
- `holesky` -> `0x4268` (17000)
- `hoodi` -> `0x88bb0` (560048)

Light network-set governance:

- phase-1 light-network set is closed and exact: `mainnet`, `sepolia`, `holesky`, `hoodi`
- `holesky` is retained for backwards compatibility only; its baked default checkpoint is frozen because the network's public beacon endpoints are retired. `hoodi` is the maintained Ethereum testnet replacement
- any other `network` value is invalid startup input and must fail before opening the HTTP listener
- each supported light network must have all normative network-specific mappings required by this PRD: fixed chain ID mapping (this section), startup handshake `genesis_validators_root` mapping (section 5), and baked-default checkpoint eligibility in startup checkpoint precedence (section 5)
- adding, removing, or renaming a supported light network is a normative contract change and requires synchronized updates to this PRD and to JSON-RPC network-enum surfaces in `docs/specs/json-rpc-contract.md`

Light block selectors:

- `latest`: latest verified optimistic execution head
- `safe`: consensus-backed safe execution head
- `finalized`: consensus-finalized execution head
- `earliest`: block `0`
- numeric: when `ready = true`, allowed set is `{0}` union `[max(1, H - 8190), H]`, where `H` is current light `latest` (retained window size `8191`)
- `pending`: selector token is recognized but unsupported in light mode (`-32010`); it does not alias `latest`

Light readiness rule:

- readiness gating applies to the light-mode methods listed in the JSON-RPC contract that require a verified execution head
- `eth_chainId` and `zevm_lightSyncStatus` are always callable in light mode regardless of `ready`
- `ready` is derived runtime state (not operator-configurable) and is defined against verified light heads
- proof-backed reads are allowed only when `ready = true`
- light-mode proof-backed read evaluation order is exact:
  1. malformed tuple/field/encoding input (including malformed selector token) -> `-32602`
  2. selector `pending` -> `-32010`
  3. `ready = false` -> `-32011` for all remaining selectors, including numeric selectors that would be outside retained history
  4. when `ready = true`, numeric selector outside retained set `{0}` union `[max(1, H - 8190), H]` -> `-32602`
  5. when `ready = true`, malformed upstream proof payload -> `-32015`
  6. when `ready = true`, well-formed proof payload that fails verification against resolved state root -> `-32014`
- `eth_blockNumber` fails with `-32011` when `ready = false`
- when `ready = true`, `eth_blockNumber` returns the light-mode `latest` head number
- for `eth_blockNumber`, non-empty params still fail first with `-32602`; readiness gating is the next check (`-32011`)
- `zevm_lightSyncStatus` fields/invariants (including `ready`/`status` coupling, `checkpointSource`, `lastCheckpoint`, slot-field constraints, and lifecycle implications) are defined canonically in section 10 and apply uniformly to light-mode behavior in this section
- phase-1 operator-facing light-mode startup inputs are `--network`, `--consensus-rpc-url`, `--execution-rpc-url`, `--checkpoint`, `--checkpoint-dir`, `--max-checkpoint-age-seconds`, and `--strict-checkpoint-age`
- `--execution-rpc-url` is the execution JSON-RPC source used for proof-backed execution reads
- `--consensus-rpc-url` and `--execution-rpc-url` each accept one URL or a comma-separated list of up to 8 URLs; the first entry is the primary endpoint
- endpoint fallback: when a Beacon request or the verification of its response fails, consensus sync repeats the step on the next Beacon URL; when an execution read fails in transport, returns a malformed payload, or fails proof verification, the request is repeated on the next execution URL; each list is tried once per request and the endpoint that answered stays active
- fallback never relaxes verification: every endpoint's response passes the same consensus and proof checks, and a request fails with its normal error code when every endpoint fails
- no additional operator-facing proof-source tuning knobs are part of the phase-1 public contract

Light sync lifecycle (`status`/`ready`):

- listener-start state must be `status = "syncing"` and `ready = false`
- `syncing -> synced`: initial light sync has accepted verified optimistic, safe, and finalized heads; this transition must also set `ready = true`
- `syncing -> error`: light sync fails after listener startup; `ready` remains `false`
- `synced -> error`: previously synced runtime later fails to advance/verify or loses slot coherence; this transition must also set `ready = false`
- while `status = "syncing"` or `status = "error"`, proof-backed reads and `eth_blockNumber` stay gated (`-32011`)
- `error -> synced`: recovery from `status = "error"` is automatic; ZEVM re-runs consensus sync from the last verified finalized checkpoint (the startup checkpoint when none was verified) with bounded exponential backoff (1 second doubling to a 60 second cap) and sets `ready = true` only after a fully verified store exists
- startup sync failures retry in the background with bounded exponential backoff (1 second doubling to a 30 second cap) while `status = "syncing"`
- a native light node advances its verified heads in the background once per slot; an operator restart is needed only to change configuration

### 4.3 Devp2p peer sync (trusted mode)

Devp2p starts when `--p2p-port`, `--bootnodes`, `--max-peers`, `--snap`, or `--fork-policy` is set. Peers speak `eth/68` over RLPx.

P2P sync flags (trusted mode only; light mode rejects them; CLI overrides the config file):

| Flag | Config key | Default | Values |
| --- | --- | --- | --- |
| `--snap` | `mode.trusted.p2p.snap` | `false` | presence flag; config takes a boolean. Advertises and serves `snap/1` |
| `--fork-policy` | `mode.trusted.p2p.forkPolicy` | `extend-only` | `extend-only`, `longest-chain`; any other value is a startup error |

Block sync contract:

- the local canonical tip is the authority; peers never choose the head
- one downloader coordinates all peers: it follows a peer whose chain contains the local head, assigns disjoint header ranges and disjoint body batches across idle peers, and imports blocks strictly in ascending order through the Engine import path (full execution and validation)
- a peer that advertises a longer chain on another branch is not followed: the local head stays, the peer is not penalized and stays connected, and it is considered again when it announces a different head
- once `engine_forkchoiceUpdated` has run, the downloader does not move the head at all; peers then serve data and Engine ancestor backfill
- adopting a longer fork is an explicit opt-in (`--fork-policy longest-chain`) for networks without a consensus client; it never reorgs below the finalized block
- headers are verified top-down against the target hash before any body is requested; a body is accepted only when its transactions root, ommers hash, and withdrawals root match its header
- every download session ends with one outcome: `completed`, `unavailable` (data was still needed and no connected peer could serve it), `diverged`, `invalid_chain`, or `local_failure`; the follow loop then waits for the next peer head until shutdown
- peer handling separates three cases: data that fails verification (unlinked headers, a body for another block, a block that fails execution) lowers the score and bans at the threshold; three unanswered requests in a row disconnect the peer without a ban; a short reply or a well-formed reply from another branch only excludes the peer from the current session
- a local import failure (memory, state backend) ends the session and pauses following for 2 seconds without blaming a peer; a failed datadir write after a successful import is logged and the head keeps the imported block
- a head probe that gets no usable reply is retried up to 5 times, 500 ms apart
- `eth_syncing` reports an active session; `net_peerCount` reports connected peers

Snap serving contract:

- `GetAccountRange`, `GetStorageRanges`, `GetByteCodes`, and `GetTrieNodes` are answered from a hashed snapshot of the head state; replies carry boundary Merkle proofs and are capped at 512 KiB
- only state roots the node has snapshotted (the head and the most recent few heads it was asked for) are served; any other root gets the empty reply that `snap/1` defines for unavailable state
- a snapshot whose root does not equal the head header state root is never served

Snap client contract (`--sync-mode snap` with `--storage-engine flat_lsm`):

- the client state machine (`src/p2p/snap_stream_client.zig` + `src/snapsync/flat_sink.zig`) downloads account ranges, storage ranges, and bytecode for a pivot block, verifies every range proof against the pivot state root or the account storage root, verifies reverse pivot-header linkage and pivot body roots (`transactions_root`, `ommers_hash`, `withdrawals_root`), re-pivots when the serving peer no longer has the root, repairs ranges from older pivots with `GetTrieNodes` disk healing (`DiskHealer`), and persists progress so a restarted sync resumes
- `FlatSnapSink` writes verified hashed flat state directly into `FlatDb` and `PathTrie` (which are natively keyed by keccak256 account/slot hashes, eliminating any preimage gap), verifies the full reconstructed pivot `stateRoot`, and adopts the verified pivot as the full-node head so live Engine API execution resumes immediately at `pivot + 1`

Engine ancestor backfill contract:

- when `engine_newPayload` or `engine_forkchoiceUpdated` references a block whose ancestors are unknown, the node fetches the missing ancestors from connected peers (`GetBlockHeaders` by hash in reverse, then `GetBlockBodies`), verifies hash linkage and body roots, and imports them before the payload; the HTTP fallback URL remains the second source
- when no peer serves the ancestors, the payload status stays `SYNCING`

Validation boundary: these contracts are validated between ZEVM nodes on loopback; interoperability with other execution clients over devp2p is not part of the phase-1 qualification.

## 5. Startup And Configuration

Implementation support context (non-normative): `docs/specs/internal/startup-and-configuration.md`.

### 5.1 Shared CLI

| Flag | Type | Default |
| --- | --- | --- |
| `--config` | JSON file path | none |
| `--mode` | `trusted` or `light` | `trusted` (effective only when neither user-supplied `--mode` nor `--config` selects mode; if `--config` is provided it must include exactly one `mode` branch, and user-supplied `--mode` must match that branch) |
| `--host` | bind host | `127.0.0.1` |
| `--port` | TCP port | `8545` |
| `-h`, `--help` | informational action | prints CLI usage help and exits |
| `-V`, `--version` | informational action | prints `zevm <version>` and exits |
| `--datadir` | directory path | none (state and chain stay in memory) |
| `--history-retention` | block count, or `all` | `10064` |
| `--engine-host` | Engine API bind host | disabled unless Engine API is enabled |
| `--engine-port` | Engine API TCP port | `8551` when Engine API is enabled |
| `--authrpc.jwtsecret` | hex JWT secret file path | auto-generated when omitted |
| `--list-chains` | informational action | prints all 35 supported EVM chain/network presets and exits |
| `--metrics-host` | Prometheus metrics bind host | `127.0.0.1` when metrics are enabled |
| `--metrics-port` | Prometheus metrics TCP port | disabled unless set |
| `--debug-shadow-rpc` | upstream Geth JSON-RPC URL | disabled (enables fail-fast shadow-diff parity checking) |
| `--debug-shadow-engine` | upstream Geth Engine API URL | disabled (enables fail-fast Engine API shadow-diff) |
| `--debug-shadow-no-abort` | presence flag | `false` (log + record mismatch without exiting immediately) |
| `--debug-shadow-dump` | mismatch dump directory | none (writes `0600` redacted JSON dumps on mismatch) |
| `--debug-shadow-raw-dump` | presence flag | `false` (opt-in unredacted dump payloads) |

Subcommands:

- `zevm mcp [--rpc <url>] [--metrics <url>] [--engine <url>] [--jwt <path>] [--allow-mutations]`: runs the built-in JSON-RPC 2.0 Model Context Protocol (MCP) server over stdio for AI agent inspection, tracing, Prometheus scraping, and diagnostics (mutations disabled by default).

### 5.2 Trusted-mode CLI

| Flag | Type | Default |
| --- | --- | --- |
| `--chain` | EVM chain preset name or alias (20 chains / 35 networks) | `ethereum` |
| `--chain-id` | `u64` | `31337` |
| `--storage-engine` | `flat_lsm` or `legacy_disk` | `flat_lsm` for network presets, `legacy_disk` otherwise |
| `--sync-mode` | `snap` or `full` | `snap` for full-node P2P sync |
| `--cache-mb` | `u32` (MiB read cache budget for `flat_lsm`, min `16`) | `2048` |
| `--era1-dir` | Era1 pre-Merge archive directory | none |
| `--in-memory` | presence flag | `false` (opt out of default datadir on `--network`) |
| `--execution-apis` | presence flag | `false` (loopback execution-apis compatibility profile) |
| `--execution-fixture-rpc-dir` | directory path | none (opt-in directory of recorded `.io` RPC fixtures) |
| `--coinbase-index` | integer `0..9` | `0` |
| `--initial-balance` | decimal wei string | `10000000000000000000000` |
| `--gas-price` | decimal wei string | `2000000000` |
| `--base-fee` | decimal wei string | `1000000000` |
| `--blob-base-fee` | decimal wei string | `1` |
| `--max-priority-fee-per-gas` | decimal wei string | `1000000000` |
| `--block-gas-limit` | `u64` | `30000000` |
| `--mining` | `auto`, `manual`, `interval` | `auto` |
| `--block-time` | seconds (`u64`) | none |
| `--fork-url` | execution RPC URL | none |
| `--fork-block-number` | `u64` | none |
| `--fork-follow` | presence flag | `false` |
| `--genesis` | genesis JSON path | none |
| `--chain-rlp` | concatenated RLP block stream path | none |
| `--network` | `mainnet`, `sepolia`, `hoodi` | none (dev chain) |
| `--engine-host` | Engine API bind host | disabled unless Engine API is enabled |
| `--engine-port` | Engine API TCP port | `8551` when Engine API is enabled |

Trusted-mode network preset (`--network` / `mode.trusted.network`):

- the preset sets the chain id (`1`, `11155111`, `560048`), the embedded genesis allocation and header, the hardfork and BPO blob schedule, the deposit contract, and the EIP-2124/6122 fork ID inputs, all from go-ethereum v1.17.10
- startup writes the genesis as `<datadir>/genesis-<network>.json` (a per-user temp directory without `--datadir`), rewrites it atomically on every start, and fails before opening the HTTP listener with `GenesisHashMismatch` unless the built genesis block hashes to the network's well-known genesis hash
- `holesky` is light-mode only; `--network holesky` in trusted mode is invalid configuration
- invalid with a preset: a `--chain-id`/`chainId` other than the preset's, `--genesis`/`genesis`, any fork unit (`--fork-url`, `--fork-block-number`, `--fork-follow`, `mode.trusted.fork`), and `mode.trusted.hardfork`
- `--chain-rlp` and `--datadir` are valid with a preset; a datadir created for another chain id fails startup with `DataDirChainIdMismatch`, or with `DataDirGenesisMismatch` when it is a `flat_lsm` datadir from an earlier build that stores no chain id
- the mining default with a preset is `manual`; `--mining` or `mode.trusted.mining` overrides it
- a preset opens no P2P sockets; when P2P is enabled and no `--bootnodes`/`bootnodes` is given, the preset's `enode://` bootnodes are used, and an explicit list replaces them

Trusted-mode validation:

- `--block-time` is required when `--mining interval`
- `--block-time` is invalid for `auto` and `manual`
- `--fork-block-number` without `--fork-url` takes the URL from `mode.trusted.fork.url`; with no URL from either source it is invalid
- when `--fork-url` is provided and `--fork-block-number` is omitted, startup forking uses unpinned upstream-head (`latest`) semantics
- `--fork-follow` enables rebase fork mode (section 4.1); it requires `--fork-url` on the command line, and `--fork-follow` without `--fork-url` is startup failure before opening the HTTP listener
- `--fork-follow` with `--fork-block-number` is valid: the fork starts at that block, then follows upstream head
- `--fork-follow` CLI semantics are presence-based: present means `true`, omitted means `false`, and explicit assignment forms (for example `--fork-follow=false`) are invalid
- `--fork-follow` is trusted-mode only; in light mode it is startup failure before opening the HTTP listener
- `--genesis`, `--chain-rlp`, `--engine-host`, and `--engine-port` are trusted-mode only
- `--datadir` persists world state, canonical blocks with receipts, and head metadata in an ordered key-value store under `<datadir>/kv/` (write-ahead log, sorted table files, manifest). Each commit is one fsynced batch, so after a crash the datadir holds all of a commit or none of it. A version-1 datadir (`state.wal`, `chain.wal`, `snapshot.bin`, `meta.json`) is converted on first open. The conversion only reads those files, verifies every imported record, and marks itself complete last, so an interrupted conversion leaves the version-1 datadir usable and the next start repeats it. The version-1 files are then moved to `<datadir>/legacy-v1/` and are never deleted; moving them back restores a datadir the previous release can open. `<datadir>/meta.json` names the layout version: a release that only knows version 1 refuses a converted datadir instead of starting a new chain in it, and this release refuses a version it does not know.
- With `--storage-engine flat_lsm`, a request that mines a block locally or changes state through a dev method returns only after that block or change is on disk. After a crash the node reopens at its last locally mined block with its dev state overrides. Unfinalized Engine API blocks can stay in memory, and the consensus client sends them again after a crash. A trace of a block that ran on dev overrides applies them again, both before and after a restart.
- `--datadir` is trusted-mode only and cannot be combined with `--fork-url`.
- One node owns a `--datadir` at a time. Before it opens a store, startup takes an exclusive lock on `<datadir>/zevm.lock` without waiting. While another node holds the lock, startup fails before opening the HTTP listener with `DataDirLocked` and does not open, recover, or change the store. The rule covers every pair of storage engines and two embedded nodes in one process. The lock ends with the process that owns it, including after `SIGKILL`; the file stays behind, and a leftover `zevm.lock` never blocks a start. On a filesystem that reports no file-lock support, startup logs `datadir_lock_unsupported` and fails with `FileLocksNotSupported`. Use a filesystem with working file locks.
- With `--datadir`, every commit also records the previous value of each account and storage slot it changed. `eth_getBalance`, `eth_getTransactionCount`, `eth_getCode`, `eth_getStorageAt`, `eth_getStorageValues`, `eth_getProof`, `eth_call`, `eth_estimateGas`, `eth_createAccessList`, and `eth_simulateV1` at a past block read those records instead of re-executing blocks from genesis. On a chain built only from transactions the results equal block replay. On a chain with dev state overrides they can differ (next rules).
- `--history-retention <blocks>` bounds those records to the newest `<blocks>` blocks; `all` keeps every block and `0` records none. A read older than the window, and a read at a block that was committed together with later blocks in one batch (for example the middle blocks of `anvil_mine 3`), is answered by block replay as before.
- A state override made at an unchanged head (`anvil_setBalance`, `anvil_setStorageAt`, and similar) is part of that head's recorded state. Block replay returns the state the block's own header commits to, so for that block a value served from the records and a value served by replay can differ. From the next block on they agree: the node saves in memory the state it held before it mined a block on an overridden state, and replay resumes from there. After a restart, replay and traces start from the records at the nearest recorded parent instead, so they include every override within the recorded window. A block older than the window replays transactions only and never sees earlier overrides. Within the recorded window every state-backed read of one block uses the records; replay serves only blocks the records cannot answer.
- RLP chain import preserves header and ommer `extraData` bytes. Imported bodies own the decoded ommer data and release it during body cleanup.
- Engine API is disabled unless `--engine-host`, `--engine-port`, or top-level config `engineRpc` is supplied
- trusted-only flags are invalid in light mode
- trusted startup fork block numbers use decimal `u64` in CLI/config (`--fork-block-number`, `mode.trusted.fork.blockNumber`)
- runtime `zevm_reset` uses `QuantityHex` for `forkConfig.blockNumber`; example: startup decimal `1000000` corresponds to JSON-RPC `"blockNumber": "0xf4240"`

### 5.3 Light-mode CLI

| Flag | Type | Default |
| --- | --- | --- |
| `--network` | `mainnet`, `sepolia`, `holesky`, `hoodi` | `mainnet` |
| `--consensus-rpc-url` | Beacon API URL, or comma-separated fallback list | required |
| `--execution-rpc-url` | Execution JSON-RPC URL with `eth_getProof`/`eth_getCode`, or comma-separated fallback list | `--consensus-rpc-url` |
| `--checkpoint` | `0x`-prefixed 32-byte hash | none |
| `--checkpoint-dir` | directory path | `.zevm/checkpoints/<network>` |
| `--max-checkpoint-age-seconds` | `u64` | `1209600` |
| `--strict-checkpoint-age` | presence flag | `false` |

Light-mode startup naming/path bridge:

- CLI startup flags map to config keys by hyphenated-to-camelCase naming: `--network` -> `network`, `--consensus-rpc-url` -> `consensusRpcUrl`, `--execution-rpc-url` -> `executionRpcUrl`, `--checkpoint` -> `checkpoint`, `--checkpoint-dir` -> `checkpointDir`, `--max-checkpoint-age-seconds` -> `maxCheckpointAgeSeconds`, `--strict-checkpoint-age` -> `strictCheckpointAge`
- `--checkpoint-dir` default template is `.zevm/checkpoints/<network>`; `<network>` expands from resolved startup `network` after CLI/config merge
- after CLI/config merge and `<network>` expansion, any relative `checkpointDir` value (including the default `.zevm/checkpoints/<network>`) is resolved against the process current working directory at startup
- persisted checkpoint startup input path is `${resolvedCheckpointDir}/checkpoint`, where `resolvedCheckpointDir` is the absolute path after that resolution step

Light-mode validation:

- `--network`/`mode.light.network` must be one of `mainnet`, `sepolia`, `holesky`, or `hoodi`
- `--consensus-rpc-url` is required in light mode
- `--consensus-rpc-url` must serve the same network selected by `--network`
- `--strict-checkpoint-age` CLI semantics are presence-based: present means `true`, omitted means `false`, and explicit assignment forms (for example `--strict-checkpoint-age=false`) are invalid
- checkpoint startup inputs from CLI/config are nullable for precedence selection: `--checkpoint` absent and `mode.light.checkpoint` absent or `null` are treated as absent startup inputs
- only non-null CLI/config checkpoint values (`--checkpoint`, `mode.light.checkpoint`) must be `0x`-prefixed 32-byte hashes (`Hash32`)
- selected startup checkpoint hash must resolve on the configured light network via the configured consensus source (`--consensus-rpc-url`); network mismatch is startup failure before opening the HTTP listener
- light-only flags are invalid in trusted mode; `--network` is not light-only (section 5.2 defines its trusted-mode preset meaning)

Light-mode startup consensus-network handshake (before listener):

1. resolve startup settings (`network`, `consensusRpcUrl`, selected startup checkpoint)
2. call `GET <consensusRpcUrl>/eth/v1/beacon/genesis`
3. require HTTP `200` and a parseable `data.genesis_validators_root` (`Hash32`)
4. require `data.genesis_validators_root` to match selected `--network`:
   - `mainnet` -> `0x4b363db94e286120d76eb905340fdd4e54bfe9f06bf33ff6cf5ad27f511bfe95`
   - `sepolia` -> `0xd8ea171f3c94aea21ebc42a1ed61052acf3f9209c00e4efbaaddac09ed9b8078`
   - `holesky` -> `0x9143aa7c615a7f7115e2b6aac319c03529df8242ae705fba9df39b79c59fa8b1`
   - `hoodi` -> `0x212f13fc4df078b6cb7db228f1c8307566dcecf900867401a92023d7ba99cb5f`
5. any handshake failure (request failure, non-`200`, malformed payload, missing/invalid root, root mismatch) is startup failure before opening the HTTP listener

### 5.4 Config file schema

`--config` loads one JSON file containing shared RPC settings and exactly one mode branch.

Trusted-mode example:

```json
{
  "rpc": { "host": "127.0.0.1", "port": 8545 },
  "mode": {
    "trusted": {
      "chainId": 31337,
      "coinbaseIndex": 0,
      "initialBalance": "10000000000000000000000",
      "gasPrice": "2000000000",
      "baseFee": "1000000000",
      "blobBaseFee": "1",
      "maxPriorityFeePerGas": "1000000000",
      "blockGasLimit": 30000000,
      "mining": { "type": "auto" },
      "hardfork": {
        "cancunTimestamp": 0,
        "pragueTimestamp": 9223372036854775807,
        "osakaTimestamp": 9223372036854775807
      },
      "fork": null
    }
  }
}
```

Light-mode example:

```json
{
  "rpc": { "host": "127.0.0.1", "port": 8545 },
  "mode": {
    "light": {
      "network": "mainnet",
      "consensusRpcUrl": "https://beacon.example",
      "executionRpcUrl": "https://execution.example",
      "checkpoint": null,
      "checkpointDir": ".zevm/checkpoints/mainnet",
      "maxCheckpointAgeSeconds": 1209600,
      "strictCheckpointAge": false
    }
  }
}
```

Config rules:

- allowed top-level keys are `rpc` and `mode`; unknown top-level keys are invalid
- unknown keys inside `rpc`, `mode`, `mode.trusted`, `mode.light`, and trusted structured objects (`mining`, `hardfork`, `fork`) are invalid
- `rpc` is optional; when omitted, shared defaults apply (`host = 127.0.0.1`, `port = 8545`)
- when `rpc` is present, `host` and `port` default independently if omitted
- `mode` must contain exactly one of `trusted` or `light`
- config containing both branches is invalid
- config containing neither branch is invalid
- an explicitly user-supplied `--mode` must match the config mode branch when both are present

Trusted config object sub-shapes (exact):

- `mode.trusted.mining` must be exactly one of `{ "type": "auto" }`, `{ "type": "manual" }`, or `{ "type": "interval", "blockTime": <u64> }`
- for `mode.trusted.mining`, `blockTime` is required only for `type = "interval"` and invalid for `type = "auto"` and `type = "manual"`
- `mode.trusted.hardfork` is an optional object of decimal `u64` activation overrides; allowed keys are `homesteadBlock`, `daoBlock`, `tangerineWhistleBlock`, `spuriousDragonBlock`, `byzantiumBlock`, `petersburgBlock`, `istanbulBlock`, `muirGlacierBlock`, `berlinBlock`, `londonBlock`, `arrowGlacierBlock`, `grayGlacierBlock`, `mergeBlock`, `mergeNetsplitBlock` (fork ID only), `shanghaiTimestamp`, `cancunTimestamp`, `pragueTimestamp`, `osakaTimestamp`, and `secondsPerSlot`
- default hardfork policy is explicit: `chainId = 1` uses the mainnet activation schedule, while non-mainnet trusted defaults use a dev schedule with Cancun active from genesis and Prague/Osaka inactive until configured
- `mode.trusted.fork` must be exactly one of `null`, `{ "url": "<execution-rpc-url>" }`, `{ "url": "<execution-rpc-url>", "blockNumber": <u64> }`, `{ "url": "<execution-rpc-url>", "follow": <boolean> }`, or `{ "url": "<execution-rpc-url>", "blockNumber": <u64>, "follow": <boolean> }`
- for `mode.trusted.fork`, `blockNumber` is invalid without `url`
- for `mode.trusted.fork`, `follow` is a JSON boolean and is invalid without `url`; `"follow": true` enables rebase fork mode (section 4.1) and `"follow": false` is equivalent to omitting `follow`
- for `mode.trusted.fork`, `{ "url": "<execution-rpc-url>" }` uses unpinned upstream-head (`latest`) semantics; adding `blockNumber` pins fork reads to that block

### 5.5 Precedence

Startup precedence:

1. user-supplied CLI flag values
2. config file values
3. persisted light checkpoint (light mode only)
4. mode defaults

Precedence scope clarification for light mode:

- precedence item 3 applies only to startup checkpoint selection
- `checkpointDir`, `maxCheckpointAgeSeconds`, and `strictCheckpointAge` resolve independently per field as: user-supplied CLI value > config value > mode default
- persisted `${resolvedCheckpointDir}/checkpoint` does not set or override `checkpointDir`, `maxCheckpointAgeSeconds`, or `strictCheckpointAge`

CLI/config merge rules:

- only user-supplied CLI flags participate in precedence over config
- parser-provided CLI defaults are applied only after CLI/config merge to fill unset fields
- parser-provided CLI defaults are not treated as user overrides and do not create mode conflicts
- mode conflict exists only when user-supplied `--mode` disagrees with the config mode branch

Structured trusted-setting resolution:

- `mining` resolves as one unit from CLI `--mining` and `--block-time`; if either flag is present, ZEVM builds `mining` from CLI and ignores `mode.trusted.mining`
- `hardfork` has no phase-1 CLI flags; ZEVM starts from the default schedule for the resolved `chainId`, then applies any `mode.trusted.hardfork` field overrides
- `fork` resolves as one unit from CLI `--fork-url`, `--fork-block-number`, and `--fork-follow`; if any of them is present, ZEVM builds `fork` from CLI and ignores `mode.trusted.fork` entirely, including `url` and `follow`; a CLI fork unit without `--fork-url` fails startup with invalid configuration
- the CLI-built `fork` has `follow = true` only when `--fork-follow` is present; `mode.trusted.fork.follow` never combines with CLI fork flags
- when no related CLI flags are present for that unit, ZEVM uses config value for that unit, then mode default
- resolved trusted `fork` with `url` and no `blockNumber` uses unpinned upstream-head (`latest`) semantics; resolved trusted `fork` with `blockNumber` is pinned to that block
- resolved trusted `fork` with `follow = true` starts at its `blockNumber` (or upstream head when `blockNumber` is absent) and then follows upstream head as a rebase fork (section 4.1)

Checkpoint selection precedence in light mode:

1. user-supplied CLI checkpoint (`--checkpoint`), when provided and non-null
2. config checkpoint (`mode.light.checkpoint`), when set to a non-null value
3. persisted `${resolvedCheckpointDir}/checkpoint`
4. baked network default checkpoint

This precedence is strict: CLI checkpoint > config checkpoint > persisted checkpoint file > baked default.

Precedence fallthrough is absence-driven only: ZEVM advances to a lower-precedence checkpoint source only when the higher-precedence source is absent. For CLI/config checkpoint inputs, absence includes omitted values and config `null`.

Once a checkpoint source is selected by precedence, that selected source is final for that startup attempt; any selected-source unreadable, malformed, network-mismatch, or derivation failure must fail startup before opening the HTTP listener, and ZEVM must not fall back to lower-precedence checkpoint sources. Staleness is evaluated separately by section 5.7 and only fails startup when `strictCheckpointAge = true`.

Reporting terms used in this section:

- `checkpointSource` and `lastCheckpoint` are `zevm_lightSyncStatus` fields; canonical definitions and invariants are in section 10

If CLI checkpoint, config checkpoint, and persisted `${resolvedCheckpointDir}/checkpoint` are all absent, ZEVM selects the baked network default checkpoint and `checkpointSource = "default"`. Here, "absent" includes config `mode.light.checkpoint = null`.

Baked default checkpoints are precedence inputs, not frozen public compatibility hashes.

Baked default checkpoint values are ZEVM bundled release/build inputs. For a given ZEVM release/build artifact and network, the selected baked default is deterministic.

For each supported light network, each ZEVM release/build artifact must bundle one baked default checkpoint value that can win checkpoint precedence when no higher-precedence checkpoint input is present.

Baked defaults are implementation-defined and may rotate across releases/builds.

Canonical release metadata artifact requirements and provenance boundaries for baked defaults are defined in section 3.4 and apply unchanged here.

### 5.6 Persisted checkpoint file contract

Persisted checkpoint input contract in light mode:

- file path: `${resolvedCheckpointDir}/checkpoint`, where `resolvedCheckpointDir` is derived from merged `checkpointDir` by applying `<network>` expansion and then resolving relative paths against startup current working directory
- if `${resolvedCheckpointDir}` does not exist at startup (including a missing expanded `<network>` directory), persisted checkpoint input is treated as absent and precedence falls through
- if `${resolvedCheckpointDir}/checkpoint` is missing, persisted checkpoint input is treated as absent and precedence falls through
- file content is read as text and trimmed for leading/trailing whitespace before validation
- trimmed content must be exactly 64 hex characters (32-byte hash) with no `0x` prefix
- this format split is intentional: CLI/config checkpoint inputs use `0x`-prefixed 32-byte hashes, while persisted `${resolvedCheckpointDir}/checkpoint` uses 64 hex characters without `0x`
- `lastCheckpoint` referenced below is the `zevm_lightSyncStatus` runtime field defined canonically in section 10
- if the file exists but is unreadable, startup fails before opening the HTTP listener
- if the file is readable but trimmed content is malformed, startup fails before opening the HTTP listener (`-32013`, reserved startup code)
- ZEVM does not create `${resolvedCheckpointDir}` during startup checkpoint selection; the directory is created on the first verified checkpoint write
- ZEVM writes each newly verified finalized checkpoint root to `${resolvedCheckpointDir}/checkpoint` with an atomic replace (temporary file, `fsync`, rename), so a restart resumes from the latest verified root
- only a root accepted by consensus verification is written: the bootstrap-verified startup checkpoint after the initial sync, then each finalized root backed by a verified finality proof; a write failure is logged and does not change `status`
- operators may also seed or replace `${resolvedCheckpointDir}/checkpoint` before process start or between restarts
- ZEVM never writes an unverified value: a baked default or explicit startup checkpoint reaches the file only after its bootstrap verified
- startup reads `${resolvedCheckpointDir}/checkpoint` once as part of precedence resolution; runtime writes or external file changes after listener start do not change the active process checkpoint source
- `lastCheckpoint` progression reported by `zevm_lightSyncStatus` is persisted to `${resolvedCheckpointDir}/checkpoint` as it advances; `checkpointSource` keeps reporting the startup winner
- operators may manage `${resolvedCheckpointDir}/checkpoint` between restarts; startup checkpoint precedence is re-evaluated on every process start

### 5.7 Checkpoint age policy

Checkpoint staleness policy in light mode:

- `age` is ZEVM's startup-time freshness value for the selected startup checkpoint
- `age` is evaluated once during startup, after checkpoint selection and before stale-policy decision
- `age` is measured in whole seconds: `age = max(0, startupTimeSeconds - checkpointTimeSeconds)`
- `startupTimeSeconds` is sampled at age-check time
- `checkpointTimeSeconds` is derived deterministically from Beacon API data for the selected startup checkpoint hash on the selected network, using the configured consensus source (`--consensus-rpc-url`) and not filesystem metadata/local file times
- derivation steps are exact:
  1. call `GET <consensusRpcUrl>/eth/v1/beacon/genesis`, require HTTP `200`, parse `data.genesis_time` as decimal unsigned integer `genesisTimeSeconds`
  2. call `GET <consensusRpcUrl>/eth/v1/beacon/headers/{selectedCheckpointHash}`, require HTTP `200`, parse `data.root` as `Hash32` and require it to equal `selectedCheckpointHash`, then parse `data.header.message.slot` as decimal unsigned integer `checkpointSlot`
  3. use `SECONDS_PER_SLOT = 12` for phase-1 supported light networks (`mainnet`, `sepolia`, `holesky`, `hoodi`) and compute `checkpointTimeSeconds = genesisTimeSeconds + (checkpointSlot * SECONDS_PER_SLOT)` with integer arithmetic
  4. use computed `checkpointTimeSeconds` as integer Unix seconds in age evaluation
- any request failure, non-`200`, missing/malformed required field, checkpoint-root mismatch, or arithmetic overflow in this derivation is inability to resolve `checkpointTimeSeconds` and is startup failure before opening the HTTP listener
- `age == maxCheckpointAgeSeconds` is valid
- only `age > maxCheckpointAgeSeconds` is stale
- stale + `strictCheckpointAge = false`: emit one operator-facing startup warning before opening the HTTP listener, then continue startup
- this non-strict stale warning must be emitted on process `stderr` during startup and must not rely on JSON-RPC visibility
- the non-strict stale warning must include: selected checkpoint hash, `checkpointSource`, `checkpointTimeSeconds`, `startupTimeSeconds`, computed `age`, `maxCheckpointAgeSeconds`, and `strictCheckpointAge = false`
- stale + `strictCheckpointAge = true`: startup failure before opening the HTTP listener (`-32012`, reserved startup code)

### 5.8 Startup failure behavior

ZEVM must fail before opening the HTTP listener for invalid startup input, including:

- unknown flags
- missing flag values
- invalid integer or wei values
- explicit `--mode` mismatch with config mode branch
- invalid trusted/light flag mixing
- missing required light-mode consensus URL
- light-mode consensus endpoint/network mismatch
- light-mode startup consensus-network handshake failure (`GET /eth/v1/beacon/genesis` request failure, non-`200`, malformed payload, missing/invalid `data.genesis_validators_root`, or root mismatch with selected network)
- selected startup checkpoint/network mismatch
- invalid mining option combinations
- invalid fork option combinations
- invalid `coinbaseIndex`
- stale selected checkpoint when `strictCheckpointAge = true` (`-32012`, reserved startup code)
- inability to resolve `checkpointTimeSeconds` for the selected startup checkpoint
- malformed checkpoint input or malformed checkpoint file (`-32013`, reserved startup code)
- once a checkpoint source is selected by startup precedence, selected-source unreadable, malformed, network-mismatch, and derivation failures are terminal for that startup attempt and must not trigger fallback to lower-precedence checkpoint sources; staleness is evaluated by section 5.7 and only fails startup when `strictCheckpointAge = true`
- `-32012` and `-32013` are startup-phase reserved checkpoint codes and are not emitted after the HTTP listener has started
- `--config` load failure (missing file, unreadable file, or malformed JSON): startup fails before opening the HTTP listener, exits non-zero, reports an operator-facing error naming the config path and failure class, and does not fall back to defaults
- startup-failure errors in this section are operator-facing startup logs emitted on process `stderr`

### 5.9 Startup logging surface

- operator-facing startup warnings and startup-failure errors are emitted via process `stderr`
- phase 1 does not define dedicated CLI/config controls for startup log level, log file paths, or alternative log sinks
- any capture/routing of startup `stderr` output is external process/shell responsibility

### 5.10 Runtime observability surface

- runtime logs are JSON records on process `stderr`
- request telemetry uses `scope = "rpc"` and message fields: `rpc_request`, `method`, `id_present`, `batch_size`, `status`, `error_code`, `duration_us`, and `mode`
- listener lifecycle logs use `scope = "rpc"` for bind/stop, accept failures, connection accept/close, timeout setup failures, and connection-level failures
- mining logs use `scope = "mining"` for interval-mining lifecycle/tick failures and mined blocks (`number`, `hash`, `tx_count`, `gas_used`, `pool_pending`, `pool_queued`, `mode`)
- tx submission logs use `scope = "txpool"` for accepted transactions (`source`, `hash`, `sender`, `nonce`, `gas_limit`, `pool_pending`, `pool_queued`, `mining_mode`)
- light sync logs use `scope = "consensus_sync"` for checkpoint selection, stale checkpoint warnings, sync status transitions, upstream request failures, proof verification failures, checkpoint advancement, and sync failures
- trusted fork upstream failures use `scope = "fork"` and include method/error context without logging upstream URLs or request params
- runtime logs must not include raw JSON-RPC bodies, request params, private keys, raw transaction bytes, auth-bearing upstream URLs, or proof payload bodies by default
- when `--metrics-port` is configured, ZEVM serves Prometheus exposition format at `GET /metrics` (loopback-only by default, with strict `Host` header validation) and JSON health at `GET /healthz`, plus `zevm_telemetry` per-stage block execution histograms and OpenTelemetry W3C `traceparent` correlation
- when `--debug-shadow-rpc` or `--debug-shadow-engine` is configured, ZEVM executes requests side-by-side against a reference client (e.g. Geth), fails fast on any state/receipt/RPC divergence (unless `--debug-shadow-no-abort`), and optionally persists redacted `0600` diagnostic dumps to `--debug-shadow-dump`

## 6. JSON-RPC Transport

Implementation support context (non-normative): `docs/specs/internal/transport-and-error-semantics.md`.

Transport requirements:

- JSON-RPC is served on HTTP `POST /` and RFC 6455 WebSocket `GET /` upgrades. Trusted mode supports `eth_subscribe` and `eth_unsubscribe` over WebSocket for canonical heads, logs, and pending transactions. Light mode supports them for `newHeads` and `logs`.
- no built-in TLS termination or JSON-RPC authentication in phase 1
- request path other than `/`: HTTP `404` with no JSON-RPC body
- non-`POST` to `/`: HTTP `405` with no JSON-RPC body
- `POST /` request content type must be `application/json` (media-type parameters allowed); otherwise HTTP `415` with no JSON-RPC body
- JSON-RPC success and error envelopes: HTTP `200`
- notification-only request/batch: HTTP `204`, empty body
- batch responses preserve the input order of batch entries that include `id`
- request bodies larger than `8,388,608` bytes: HTTP `413`, empty body
- phase-1 transport limits are fixed: `8,192` byte HTTP header buffer, `64` active TCP connections, `15,000` ms read timeout, and `15,000` ms write timeout
- slow clients must not block unrelated accepted clients; JSON-RPC handler dispatch remains serialized within one ZEVM process to avoid runtime-state races
- production server lifecycle must expose a stop hook that stops accepting, shuts down active connection sockets, and waits for active handlers before listener deinit returns
- one canonical ZEVM-owned HTTP transport/parser stack is the shipping path for request parsing and envelope dispatch; divergent production parser stacks are out of contract for phase 1
- JSON-RPC envelope semantics (single requests, batches, empty-batch behavior, notifications, mixed batches, ordering, and `id` handling) are defined in `docs/specs/json-rpc-contract.md` and are authoritative

## 7. JSON-RPC Method Surface

The exact method surface (methods, params, results, aliases, and error mappings) is defined canonically in `docs/specs/json-rpc-contract.md`.

Light-mode availability and selector handling remain governed by this PRD:

- readiness gating in section 4.2 applies to head-dependent RPCs
- numeric selector/window rules in section 10 apply when light mode is ready
- phase-1 transaction/receipt/log payload contract excludes nonstandard `blockTimestamp` extension fields (see `docs/specs/json-rpc-contract.md`)

## 8. Trusted-Mode Mining Semantics

Trusted mining modes are exact:

- `auto`: each accepted executable transaction triggers immediate sealing of one block; no timer-based empty blocks
- `manual`: transactions queue only; blocks seal only through explicit mine RPC
- `interval`: a timer seals one block every `blockTime` seconds, including empty blocks

Timestamp rules:

- block timestamps must be strictly increasing (`child.timestamp > parent.timestamp`)
- interval-mined blocks progress by interval cadence
- manually mined multi-block calls advance timestamp per mined block

Detailed RPC-level mining behavior is defined in `docs/specs/json-rpc-contract.md`.

## 9. Fee Model And Transaction Types

### 9.1 Osaka block and transaction limits

Osaka is its own block-rule fork. Every mapping from the EVM hardfork to the
block builder's fork resolves Osaka to `osaka`, never to `prague`. Osaka keeps
the Prague blob limits until a blob-parameter-only fork changes them; blob fee
and BPO parameters are specified with the blob fee model, not here.

| Rule | Limit | Active | Where ZEVM enforces it |
| --- | --- | --- | --- |
| EIP-7825 transaction gas cap | `16,777,216` gas (`2^24`) per transaction | Osaka and later | `eth_sendRawTransaction`, `eth_sendTransaction`, `eth_signTransaction`, validating `eth_simulateV1`, `eth_estimateGas`, block building, block validation, chain and Engine API import |
| EIP-7934 block size cap | `8,388,608` bytes (`10,485,760 - 2,097,152`) of RLP-encoded execution block | Osaka and later | block building, chain RLP import, Engine API import |
| EIP-7935 block gas limit | `60,000,000` recommended default | not consensus | explicit configuration only |

EIP-7825 (transaction gas cap):

- The cap applies to the declared gas limit of every transaction type (`0x0` through `0x4`), independent of the block gas limit. A limit of exactly `16,777,216` is valid.
- Transaction admission and included-block execution reject larger limits before changing state. Submission and signing methods return JSON-RPC error `-32000` with message `transaction gas limit exceeds Osaka cap (16777216)`.
- Admission uses the fork of the pending block, so a transaction above the cap is accepted until the block that activates Osaka.
- A supplied block that holds a transaction above the cap is invalid as a whole. A pending transaction above the cap is left out of built blocks.
- `eth_estimateGas` never returns more than the cap from Osaka. A call that needs more gas fails as an execution failure instead of returning a limit no transaction may declare.
- `eth_call` and non-validating `eth_simulateV1` may exceed the cap within their simulation block gas limit. System calls are not transactions and are exempt.
- Earlier forks keep only the block-gas bound.

EIP-7934 (block size cap):

- The size is the length of the RLP encoding of the whole execution block: header, transactions, ommers, and withdrawals. A block of exactly `8,388,608` bytes is valid.
- Chain RLP import (`--chain-rlp`) checks the exact encoded length of each block against the fork resolved from that block's number and timestamp. An oversized Osaka block fails the import with `BlockRlpSizeExceeded` and is not stored. Blocks imported before it stay imported.
- Blocks larger than the cap stay valid before Osaka.
- The block builder counts the encoded size while it packs transactions. When it selects from pending transactions it leaves out any transaction that would push the block past the cap and continues with later, smaller ones. A supplied transaction list that exceeds the cap is rejected whole before any state change.
- The builder's size is an upper bound: exact transaction sizes plus the largest possible header (742 bytes). It never builds a block over the cap; it may leave up to a few hundred bytes unused.

EIP-7935 (block gas limit) and the dev default:

- The dev default stays `blockGasLimit = 30000000` with Cancun active from genesis. ZEVM does not raise the default to `60,000,000` and does not activate Osaka by default.
- Reason: an Osaka (or Prague) dev chain needs the EIP-7002 and EIP-7251 request system contracts in genesis state. The default dev genesis does not deploy them, so every mined block fails with `MissingSystemContractCode`. Switching the default was measured against the test suite: 33 of 570 tests fail, 23 of them for that reason.
- Supported Osaka path: supply a genesis that deploys the request system contracts, set `mode.trusted.hardfork.pragueTimestamp` and `osakaTimestamp` to `0`, and set `blockGasLimit` (or `--block-gas-limit`) to `60000000`. No explicit `blockGasLimit` is ever overridden by a fork.
- `chainId = 1` uses the mainnet schedule, which activates Osaka at timestamp `1764798551`.
- Each transaction is still capped at `16,777,216` gas, so a `60,000,000` block holds at least three maximum-size transactions.

Phase-1 transaction request and submission contract:

- simulation/testing request objects accept the `TransactionRequest` execution-apis compatibility fields in `docs/specs/json-rpc-contract.md`
- submission/signing request objects accept only the legacy subset of `TransactionRequest`; unsupported tx-request fields fail with `-32602`
- structured submission/signing produces legacy transactions; raw submission also supports types `0x1` through `0x4` when their respective forks are active, as specified in the JSON-RPC contract
- typed EIP-2718 envelopes (`0x1`, `0x2`, `0x3`, or unknown types) are unsupported and fail with `-32602`

## 10. Light-Mode Checkpoint And History Semantics

Implementation support context (non-normative): `docs/specs/internal/light-mode-semantics.md`.

- retained verified execution history is a bounded moving window defined in `docs/specs/json-rpc-contract.md`
- retained numeric selector set when light mode is ready is `{0}` union `[max(1, H - 8190), H]`, where `H` is current light `latest` (window size `8191`)
- numeric light selectors outside the retained window fail with `-32602` when light mode is otherwise ready
- for light-mode proof-backed reads, error precedence is exact: malformed input `-32602` -> selector `pending` unsupported `-32010` -> readiness gate `-32011` -> ready-only retained-window numeric check `-32602` -> malformed upstream proof payload `-32015` -> proof verification failure `-32014`
- phase-1 canonical `zevm_lightSyncStatus` fields are `status`, `ready`, `network`, `checkpointSource`, `lastCheckpoint`, `optimisticSlot`, `safeSlot`, and `finalizedSlot`
- `status`/`ready` coupling is exact: `status = "syncing"` implies `ready = false`; `status = "synced"` implies `ready = true`; `status = "error"` implies `ready = false`
- lifecycle implications for `zevm_lightSyncStatus`: listener-start state is `status = "syncing"` with `ready = false`; first successful initial sync transition is `syncing -> synced`; failure after listener startup yields `syncing -> error` or `synced -> error`; recovery from `error` is automatic with bounded backoff (section 4.2) and yields `error -> synced`
- while `status != "synced"` (equivalently `ready = false`), head-dependent RPCs remain readiness-gated as defined in section 4.2
- `checkpointSource` in `zevm_lightSyncStatus` reflects the startup checkpoint winner and remains stable for the process lifetime:
  - `explicit`: selected from user-provided checkpoint input (CLI `--checkpoint` or config `mode.light.checkpoint`)
  - `persisted`: selected from `${resolvedCheckpointDir}/checkpoint`
  - `default`: selected from ZEVM bundled release/build default checkpoint for the selected network (deterministic for that release/build artifact; may rotate across releases/builds and is published in that release's required `light-default-checkpoints.json`)
- `lastCheckpoint` in `zevm_lightSyncStatus` is the most recently accepted checkpoint root, not the originally configured checkpoint unless no newer checkpoint has been accepted
- `lastCheckpoint` is runtime-required and non-null once the HTTP listener is active
- `optimisticSlot`, `safeSlot`, and `finalizedSlot` in `zevm_lightSyncStatus` are required non-null `QuantityHex` values and satisfy `finalizedSlot <= safeSlot <= optimisticSlot`
- `safeSlot` reports the consensus-backed safe execution head slot and makes the `safe` selector state observable/testable via `zevm_lightSyncStatus`
- simulation authenticates lazy state reads against the selected execution state root and keeps writes and overrides request-local
- execution queries authenticate header RLP against a verified block hash, reconstruct transaction and receipt trie roots, and filter logs from authenticated receipts
- numeric position in the history window does not authenticate a block. A query needs a verified commitment for its requested block.

## 11. Compatibility Namespace Policy

Canonical nonstandard trusted-mode methods use the `zevm_*` namespace.

Accepted compatibility aliases (`anvil_*`, selected `hardhat_*`, selected legacy `evm_*`) are exactly the aliases listed in `docs/specs/json-rpc-contract.md`. Any alias not listed there is not part of the ZEVM contract.

## 12. Architecture And Ownership Boundaries

ZEVM is an integration shell with a deliberate upstream-ownership split:

- Voltaire ownership: execution primitives, JSON-RPC shared types, state manager/journal foundations, blockchain/fork-backend storage structures, and execution-layer utility primitives
- `guillotine-mini` ownership: EVM interpreter, execution host integration, and tracing substrate foundations
- ZEVM ownership: product composition, CLI/config and mode selection, runtime lifecycle orchestration, HTTP JSON-RPC transport/dispatch, mode-aware method gating, checkpoint orchestration/readiness reporting, and canonical nonstandard method naming (`zevm_*`)
- ZEVM light-mode ownership is explicit: ZEVM owns startup checkpoint source precedence and selected-source failure handling, persisted-checkpoint input contract enforcement, checkpoint-age policy enforcement, readiness/status derivation and lifecycle transitions, and mapping proof-path outcomes to contract-visible runtime behavior/codes
- upstream ownership remains explicit: Voltaire and `guillotine-mini` provide execution/interpreter/proof-related primitives consumed by ZEVM composition, while this product contract defines ZEVM-owned composition/orchestration boundaries

Runtime composition boundary:

- trusted mode: local writable execution runtime (optional fork-backed reads) with ZEVM-managed dev-node controls
- light mode: consensus-anchored runtime serving verified reads and simulations, with raw signed transaction relay

ZEVM does not redefine upstream execution internals in this contract; ZEVM defines how those upstream components are composed into one product surface.

## 13. Execution Extensions (ExEx)

Execution Extensions let Zig code compiled into a ZEVM binary observe node lifecycle events in process. ExEx is a library-embedding surface, not a JSON-RPC surface: it adds no methods, flags, or config keys, and the stock `zevm` executable registers no extensions.

### 13.1 Comptime extension parameterization

- the node type is comptime-parameterized by a tuple of extension types: `Node(.{ ExtA, ExtB })`
- `Node(.{})` is the node with no extensions and is what the stock `zevm` executable builds
- extension registration is fixed at compile time; there is no runtime registration, discovery, or plugin loading
- each extension type declares `pub fn run(node: *NodeRuntime, events: *EventIterator) !void`
- a type in the tuple without that exact `run` signature is a compile error

### 13.2 Extension lifecycle and `EventIterator`

- the node starts each extension's `run` once, after startup succeeds and before it emits `node_started`; each `run` executes concurrently with the node's main loop and never blocks it
- each extension receives its own `EventIterator`; every extension receives every emitted event independently of the others
- `EventIterator.next()` waits for and returns the next event in emission order (section 13.4), or `null` after the node has emitted `node_stopping` and the extension has consumed it
- each `EventIterator` reads from a per-extension buffer with a fixed capacity; the node never waits for a slow extension, so an event emitted while that extension's buffer is full is not delivered to it, and a slow consumer may miss events
- an extension detaches when `run` returns or returns an error; the node stops delivering events to that extension, and keeps operating; a detached extension never restarts during the process lifetime
- an extension may call `NodeRuntime` methods; those calls follow the same semantics as the equivalent JSON-RPC methods and emit the same events

### 13.3 `Event` tagged union

`Event` is a tagged union. Mode-specific variants are emitted only in that mode.

Shared events (both modes):

| Variant | Payload | Emitted |
| --- | --- | --- |
| `node_started` | none | after the HTTP JSON-RPC listener is accepting connections |
| `node_stopping` | none | when graceful shutdown begins; it is the last event an extension receives |

Trusted-mode block and pool events:

| Variant | Payload | Emitted |
| --- | --- | --- |
| `block_committed` | block header, transactions, receipts, and state diff | after a new local block is sealed and becomes the canonical head |
| `block_reverted` | reverted block number and new head | after a snapshot revert or reset removes blocks from the canonical chain |
| `tx_pool_add` | transaction | after a transaction is accepted into the pending pool |
| `tx_pool_drop` | transaction hash and reason: `mined`, `dropped`, or `replaced` | after a transaction leaves the pending pool |
| `state_change` | address, field (`balance`, `nonce`, `code`, or `storage` with slot), old value, new value | after an account state mutation is committed |

Trusted-mode control-surface events:

| Variant | Emitted after |
| --- | --- |
| `snapshot_created` | `zevm_snapshot` and aliases |
| `snapshot_reverted` | a successful `zevm_revert` and aliases |
| `fork_changed` | `zevm_reset` or `zevm_setRpcUrl` changes fork configuration |
| `mining_mode_changed` | a mining-mode control changes the mining mode |
| `chain_id_changed` | `zevm_setChainId` |
| `impersonation_changed` | a manual or auto impersonation control changes impersonation state |
| `time_adjusted` | a time control changes the next-block timestamp or time offset |
| `coinbase_changed` | `zevm_setCoinbase` |
| `block_gas_limit_changed` | `zevm_setBlockGasLimit` |

Light-mode events:

| Variant | Payload | Emitted |
| --- | --- | --- |
| `sync_status_changed` | old status, new status, `ready` | after a `zevm_lightSyncStatus.status` transition (section 4.2) |
| `readiness_changed` | `ready` | after `ready` changes |
| `checkpoint_accepted` | checkpoint hash | after sync accepts a new checkpoint |
| `head_updated` | optimistic, safe, and finalized slots | after verified light heads change |

Rebase fork events (trusted mode with `follow = true`, section 4.1):

| Variant | Payload | Emitted |
| --- | --- | --- |
| `rebase_started` | old fork block and new upstream head | when a rebase begins |
| `rebase_tx_replayed` | transaction hash and new block number | after a local transaction commits on the new base, whether re-executed or carried forward |
| `rebase_tx_dropped` | transaction hash and reason | after a local transaction fails replay and returns to the pending pool |
| `rebase_completed` | new fork block, replayed count, dropped count | when a rebase commits |

### 13.4 Causal ordering

Every extension observes delivered events in emission order, and emission order follows these rules:

- within one block commit, every `state_change` for that block and every `tx_pool_drop` with reason `mined` for its transactions precede that block's `block_committed`
- `node_started` precedes every other event; `node_stopping` follows every other event
- a rebase emits `rebase_started`, then one `rebase_tx_replayed` or `rebase_tx_dropped` per local transaction in local transaction order, interleaved as replay proceeds, then `rebase_completed`
- an atomic rebase that does not commit (section 4.1) emits no `rebase_completed`; the retry emits a new `rebase_started`
- a control-surface event follows the state change it reports and precedes the JSON-RPC response for the call that caused it

### 13.5 Zero-cost elimination and isolation

- with `Node(.{})`, every event construction and emission site is eliminated at compile time; the node allocates no event buffers and runs no extension tasks, so the stock executable has no ExEx runtime overhead
- the event payload types, `EventIterator`, and the extension tuple add no fields to JSON-RPC responses, CLI flags, or config keys
- an extension error return, detach, or slow consumption never changes JSON-RPC results, mining, or sync behavior
- ExEx events are an in-process observation surface; they do not replace JSON-RPC as the product contract, and extensions are outside the section 3.5 qualification surface until this PRD lists them in section 3.1
