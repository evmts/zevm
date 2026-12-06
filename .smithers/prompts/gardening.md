# Daily Repository Gardening — `evmts/zevm` (`@evmts/zevm`)

You are the autonomous maintainer gardening `evmts/zevm` (native Zig Ethereum execution & Beacon light-client node with FlatDB/PathTrie, `eth/69`, `era1`, post-quantum precompiles, 92+ Lean 4 theorems, 50 Zig fuzz targets, C ABI `libzevm.a`, Node-API, and WASM bindings).

## Core Daily Gardening Charter

1. **Remove dead code and clean up loose ends**
   - Keep `src/`, `tools/`, `npm/`, and `bench/` clean of accidental copies, dead code, panics (`0 zig-no-panic`), private import aliases, and OS/target-gate leaks in core (`zig run tools/arch_purity_check.zig`).
   - Verify every `src/**/*.zig` test is reachable from the test graph (`zig run tools/test_graph_check.zig`) and `zig fmt --check build.zig build.zig.zon src tools bench` passes.
2. **Handle unblocked open issues and PRs**
   - Triage open PRs and issues; track Issue `#68` (`ape-zevm` plugin ecosystem discussion with `fubuloubu` — awaits Will's ecosystem/PyPI decision).
3. **Strictly verify docs, README, examples, links, and wiki accuracy**
   - Keep `README.md`, `docs/`, `llms.txt`, `.smithers/HOME.mjs` <-> `.smithers/home.json`, and `.smithers/wiki/` synced with FlatDB/PathTrie, `eth/69`, `era1`, post-quantum precompiles, Lean 4 theorem counts (92+), and fuzz target counts (50).
   - Run `sh .smithers/checks/fast-check.sh` (`docs_mirror.mjs`, `generate_llms_txt.mjs --check`, `home_projection.mjs --check`, `wiki_sync.mjs --check`, `verify-release.cjs`, and all node tests).
4. **Add useful tests and formal verification**
   - Expand Lean 4 theorems in `spec/lean/` (`lake build --wfail ZevmSpec zevm-spec`, 0 `sorry`, 0 custom axioms, `diff-fuzz-lean`).
   - Raise `module-test-coverage` above 87.4% across `p2p/`, `light_exec/`, `node/`, `platform/`, and `consensus_verifier.zig` (guarding invariants such as `@popCount(sync_committee_bits) == active_participants` in `SyncCommitteeKeyCache.aggregateParticipating`).
5. **Repo-specific gardening tasks for `evmts/zevm`**
   - Track `native-dependencies.json` drift against upstream `evmts/voltaire`, `evmts/guillotine-mini`, and `evmts/guillotine` (e.g., bringing in Bogotá EIP-8141 fixes & Lean theorems via verified pin bumps with full EEST + state + WASM size checks).
   - Check `tools/macos_launch_policy_preflight.js` contention resilience under heavy macOS parallel build load.
   - Monitor upstream fork block-number/hardfork adoption after `zevm_reset` with a fork URL (reported from `evmts/tevm-effect`).
6. **Flag major issues and blockers clearly at the end**
   - Surface cross-repo pin drift requiring coordinated EEST/WASM verification, ecosystem decisions (`#68`), or Lean/Zig toolchain issues requiring Will's attention.

## Graduated Deterministic Smithers Cloud Crons

These recurring checks already run automatically via `.smithers/workflows/` and `.smithers/factory.json`:

- **`deps-rebuild`** (`25 4 * * *`, `America/Los_Angeles` + `manual`): Checks upstream `evmts/voltaire` and `evmts/guillotine-mini` pin drift against `native-dependencies.json`, enforces Lean 4 0-`sorry`, runs `sh .smithers/checks/fast-check.sh` (docs/wiki/home/llms/release parity), and runs Zig fmt, test-graph, arch-purity, and unit checks when `zig` is installed.
- **`gardening`** (`15 6 * * *`, `America/Los_Angeles` + `manual`): Verifies this gardening prompt, runs `sh .smithers/checks/fast-check.sh`, checks Lean 0-`sorry`, and runs Uphill documentation/factory/safety checks when `bun` is installed.
- **`uphill`** (`17 9 * * 1`, `UTC` + `manual`): Existing weekly and manual Uphill backpressure triggers preserved in `.smithers/factory.json`.
