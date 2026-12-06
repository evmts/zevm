ZEVM ships a generalized, zero-dependency **Changeset Review Engine** (`tools/changeset_review.mjs`) wired as a first-class Smithers durable workflow (`.smithers/flows/changeset-review/flow.ts`), cached `PACKAGE.ts` CI targets, and GitHub Actions workflow (`.github/workflows/changeset-review.yml`).

Every pull request or revision range produces four synchronized outputs:

1. **Self-Contained Interactive HTML Artifact** (`.smithers/reports/changeset-review/index.html`, live showcase at [`https://zevm.sh/docs/review/`](https://zevm.sh/docs/review/)) styled in the same obsidian editorial language and Tufte-inspired SVG craft as [`benchmarks.smithers.sh`](https://benchmarks.smithers.sh).
2. **GitHub PR / Smithers Change Markdown Summary** (`review-comment.md`) appended to `$GITHUB_STEP_SUMMARY`.
3. **Smithers Cloud Factory Feed JSON** (`review-feed.json`) for Factory dashboards and MCP tools.
4. **Full Provenance Evidence Bundle** (`review-bundle.json`) combining deterministic telemetry with LLM narrative synthesis.

## What Every Review Artifact Analyzes

- **First-Time Reader Onboarding:** Plain-English briefing, Before / After / Honest Tradeoffs cards, an interactive layered System Architecture Map highlighting touched and 1-hop impacted layers, a contextual domain glossary decoding repo jargon inline, and an instant `First-Time` vs `Maintainer` perspective toggle.
- **Static Blast Radius & Risk Scorecard:** Multi-language static import graph (`@import`, `import`/`require`, `#include`) tracing upstream dependencies, 1-hop callers, transitive dependents, and reached public surfaces alongside a transparent 7-axis risk radar (`Scope`, `Blast Radius`, `Safety & Consensus`, `Performance`, `Code Health`, `Verification Gap`, `Governance & Trust`).
- **Incremental Performance & Footprint:** Exact transitive mapping against `bench/*/PACKAGE.ts` showing invalidated vs cache-replayed suites, p50 delta butterfly charts against `bench/baseline.json`, cross-client Nethermind/Reth/Geth reference budgets, WASM/binary artifact size budgets, and static hot-path allocation hazard scanning.
- **Code Health, TigerStyle & Uphill Lighthouse:** 7-category Uphill Lighthouse gauges, before-vs-after function-length slopes against the 70-line TigerStyle bound, cognitive complexity deltas, safety pattern checks (`@panic`, `unreachable`, empty `catch {}`, `std.debug.print`), and Zig allocator cleanup signals.
- **CodeScene Behavioral Hotspots & Co-Change Coupling:** Historical commit churn vs complexity scatter quadrant plus temporal co-change coupling to catch historically paired companion files that may have been forgotten.
- **4-Layer Formal Proofs & Governance:** SHA-256 SMT model pin overlap detection (`verify/smt/model_pins.json`), Lean 4 zero-sorry verification, LLVM 20 IR kernel tracking, 116 fuzz targets, release qualification assertion map hits, `.smithers/FACTORY.ts` protected paths, native upstream pin diffs (`voltaire`, `guillotine-mini`, `guillotine`), and Smithers CI cache hit-rate waterfall.
- **Comprehension-Ordered Guided Tour & Interactive Diff Explorer:** Step-by-step architectural walkthrough (`J`/`K` shortcuts, persistent reviewed checkboxes) plus syntax-highlighted Unified and Side-by-Side Split diffs with inline anchored specialist findings.

## Generalized Core + Custom AI-Generated Configurations

The engine under `tools/changeset_review/` has zero ZEVM hardcoding. All repository knowledge lives in `.smithers/review.config.json` (`smithers-changeset-review-config.v1`):

- **ZEVM active config:** `.smithers/review.config.json` (7 architectural layers, 13 subsystems, 9 specialist lenses, 18 domain glossary terms, 20 incremental benchmark suites, 4-layer formal verification).
- **Guillotine EVM preset:** `tools/changeset_review/presets/guillotine.review.config.json` (Tier-1 threaded interpreter, super-op fusions, Zero-LLVM single-pass JIT, EVMC/C/TS/WASM SDKs, and `benchmarks.smithers.sh` reference budgets).
- **Any repository bootstrap:** run `node tools/changeset_review.mjs init --write` and `node tools/changeset_review.mjs init --print-prompt` (or invoke the `.agents/skills/changeset-review/SKILL.md` skill / `.smithers/flows/changeset-review-init` flow) to synthesize a bespoke config for any Zig, Rust, TypeScript, Go, or Python codebase.

## CLI & Smithers CI Commands

```sh
# Validate repo config and bundled Guillotine/ZEVM presets
node tools/changeset_review.mjs check-config --all-presets
scripts/smthrs ci //:review-config-check //:changeset-review-test

# Generate a full review artifact for a specific commit or range
node tools/changeset_review.mjs run --rev 0acdb53e
node tools/changeset_review.mjs run --base main --head @

# Run with live LLM cognitive synthesis (claude or codex CLI) or an agent-authored narrative JSON
node tools/changeset_review.mjs run --rev @ --llm auto
node tools/changeset_review.mjs run --rev @ --narrative .smithers/reports/changeset-review/narrative.json

# Bootstrap config in another repository
node tools/changeset_review.mjs init --preset auto --write
```
