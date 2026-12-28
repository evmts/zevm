# AGENTS.md

Follow the [Uphill rules](.agents/uphill/rules.md) (`uphill rules --write`): @.agents/uphill/rules.md

## Tevm Ecosystem Context

`evmts/zevm` is the embeddable Zig Ethereum execution and light-client node in the **Tevm** stack:
- **Upstream native dependencies we own:** `../voltaire` (`evmts/voltaire`), `../guillotine` (`evmts/guillotine`, default 64-bit native EVM backend), and `../guillotine-mini` (`evmts/guillotine-mini`, 32-bit/WASM default and opcode-level inspector tracing), pinned in `native-dependencies.json`.
- **Downstream Tevm consumers:** `evmts/ape-zevm` (ApeWorX Python provider), `evmts/tevm`, `evmts/tevm-effect`, `evmts/stax`, and `evmts/evm-client-benchmarks`.

## Contributor CI & Smithers Cloud Factory

`evmts/zevm` uses [Smithers](https://smithers.sh/evmts/zevm) strictly as its contributor coding-factory and CI tooling (never as a runtime dependency of ZEVM nodes):

- **Factory UI:** https://smithers.sh/evmts/zevm (personalized for Maintainers, Contributors, and Viewers)
- **Public MCP Server:** https://smithers.sh/evmts/zevm/mcp (Streamable HTTP; OAuth 2.1 or one-time BYOA attach)
- **Shared Object Store:** https://build.smithers.sh (split read/write tokens; trunk writes isolated to `main` CI)
- **Docs & `llms.txt`:** https://zevm.sh/docs and https://zevm.sh/docs/llms.txt
- **Lighthouse Backpressure Audit:** https://zevm.sh/docs/audit/
- **Changeset Review Showcase:** https://zevm.sh/docs/review/ and https://zevm.sh/docs/review/guillotine.html
- **Obsidian Wiki & Mythical History:** `.smithers/wiki/` and `.smithers/history/epics.json`

## Agent Rules & Trust Boundaries

1. **Interact through Smithers Cloud MCP.** Use the Smithers MCP server (`https://smithers.sh/evmts/zevm/mcp`) and `smthrs` CLI to inspect issues, TODO stacks, pull requests, docs, flows, and artifacts.
2. **One-time-use sandbox auth only.** Never embed long-lived tokens or personal API keys in prompts, logs, or container images. Run `scripts/sandbox-auth --mode attach` to print the single-use BYOA attach command (`smthrs attach --intent <XXXX-XXXX> --origin https://smithers.sh`) or `scripts/sandbox-auth --mode gateway --ttl 30m` for short-lived scoped gateway tokens.
3. **Untrusted execution is encouraged, never authoritative.** Non-maintainers are encouraged to run tests, fuzzers, `scripts/smthrs ci '//...'`, and `node tools/audit_report.mjs --run --trust untrusted` locally and on forks. Untrusted runs never write to trunk cache (`SMITHERS_CACHE_NAMESPACE=pr-<N>`, no write token) and never skip controlled-sandbox merge gates.
4. **Independent review.** An AI reviewer such as Fable can review repository changes. Authorized agents may land changes after resolving findings and passing required checks. Land through GitHub pull requests. No additional human approval is required. Respect protected paths, TODO permissions and Smithers Cloud identity checks. Release authorization is separate under [Agent-Owned Releases](docs/reference/ci-and-release-gates.mdx#agent-owned-releases).
5. **Version control uses `jj`.** Use `jj --no-pager` for status, diff, log, workspaces, bookmarks, fetch, and push.
6. **Upstream ownership.** We maintain `../voltaire`, `../guillotine`, and `../guillotine-mini`. Fix upstream defects there, push upstream, and bump `native-dependencies.json`.
7. **Zig style & allocator ownership.** See `CLAUDE.md` (no private imported-symbol aliases, explicit `std.mem.Allocator` ownership, zero leaks under `std.testing.allocator`).
8. **Backpressure before finishing.** Run:
   - `sh .smithers/checks/fast-check.sh`
   - `scripts/smthrs ci '//...'`
   - `node tools/audit_report.mjs --run`
   - If editing `.smithers/FACTORY.ts` or `.smithers/flows/**`: `scripts/smthrs target //.smithers:factory-write --write`
   - If editing `.smithers/HOME.mjs`: `node tools/home_projection.mjs --write`
   - If editing `.smithers/wiki/` or `.smithers/history/epics.json`: `node tools/wiki_sync.mjs --check`
   - If editing `docs/`: `node tools/docs_mirror.mjs --write && node tools/generate_llms_txt.mjs --write`

## Agent DevX, Microarchitecture & PMU Playbook

Built specifically for AI coding agents working on `evmts/zevm`:

1. **Zero-friction toolchain bootstrap & doctor** (auto-resolves pinned Zig `0.17.1`, `smthrs`, `llvm-mca`, `objdump`, PMU capability):
   ```bash
   source scripts/agent-env
   bash scripts/agent-env --doctor
   ```
2. **Concurrent agent isolation**: Create a dedicated `jj workspace` off `main` (`jj --no-pager workspace add /Users/williamcory/devx-lanes/<topic> -r main`) and symlink `.deps` so parallel agents never collide on default `@`.
3. **Diff-aware fast verification gate** (`tools/opt_gate.mjs`):
   ```bash
   node tools/opt_gate.mjs --tier fast      # observability lint + fast-check + affected microarch tests
   node tools/opt_gate.mjs --tier standard  # + zig fmt, arch-purity, test-graph, affected smthrs bench
   ```
4. **CPU Cache Pressure, Branch Prediction & PMU Regression Suite** (`bench/microarch/main.zig`, `bench/pmu.zig`):
   - Enforces `comptime` hot-struct cache-line budgets (`flat.AccountRecord <= 128B`, `pathtrie.Nibbles <= 96B`, `telemetry.TraceEvent <= 64B`, `telemetry.BlockStageProfile <= 256B`), L1d->L2->L3 working-set lookup ladders, predictable-vs-chaotic 50/50 branch-mispredict probes, and Linux `perf_event_open(2)` / macOS `rusage`+`CNTVCT_EL0` counters:
   ```bash
   zig build test-microarch
   zig build bench-microarch -Doptimize=ReleaseFast -- --json-out /tmp/zevm_microarch.json
   scripts/smthrs test //bench/microarch:test
   ```
5. **Multi-Architecture Static Pipeline (`llvm-mca`) / Apple Silicon `xctrace` PMU & Statistical A/B Comparator** (`tools/arch_profile.mjs`):
   ```bash
   node tools/arch_profile.mjs static --binary zig-out/bin/zevm --cpu apple-m3
   node tools/arch_profile.mjs xctrace -- zig build bench-microarch -Doptimize=ReleaseFast -- --quick
   node tools/arch_profile.mjs compare bench/baselines/microarch-aarch64-macos.json /tmp/zevm_microarch.json
   ```
6. **Procedural / Random Workload Generator & Cross-Arch Fan-Out (`local` + `nyc-01`/`nyc-02`)**:
   ```bash
   node tools/bench_gen.mjs --seed 2026 --count 12 --steps 64 --out /tmp/zevm_procedural.json
   node scripts/fanout-bench --suite microarch --hosts local,best-remote --out /tmp/zevm_cross_arch.json
   ```
7. **Observability Linter, Deterministic Agent Evals & Reusable Smithers Factory Flows**:
   - `node tools/observability_lint.mjs --stats` (`scripts/smthrs test //:observability-lint`)
   - `node evals/validate-suite.mjs && node evals/runner.mjs --self-check` (`scripts/smthrs test //evals:self-check`)
   - Reusable Smithers factory flows: `microarch-audit` (daily + manual) and `opt-loop` (manual, `.smithers/prompts/opt-loop.md`).
