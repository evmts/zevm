ZEVM ships a generalized, zero-dependency **Changeset Review Engine** (`tools/changeset_review.mjs`) wired as a first-class Smithers durable workflow (`.smithers/flows/changeset-review/flow.ts`), cached `PACKAGE.ts` CI targets, and GitHub Actions workflow (`.github/workflows/changeset-review.yml`).

Every pull request or revision range produces four synchronized outputs:

1. **Self-Contained Interactive HTML Artifact** (`.smithers/reports/changeset-review/index.html`) styled in the same obsidian editorial language and Tufte-inspired SVG craft as [`benchmarks.smithers.sh`](https://benchmarks.smithers.sh):
   - **Live ZEVM Showcase:** [`https://zevm.sh/docs/review/`](https://zevm.sh/docs/review/) (FlatDB / PathTrie / LSM full-node & Nethermind cross-client benchmark commit)
   - **Live Guillotine EVM Showcase:** [`https://zevm.sh/docs/review/guillotine/`](https://zevm.sh/docs/review/guillotine/) (multi-commit Tier-2 JIT, Barrett MULMOD, Block-STM, 286 SMT pins, 850 Lean 4 theorems, and `benchmarks.smithers.sh` 3-regime fairness disclosures)
2. **GitHub PR / Smithers Change Markdown Summary** (`review-comment.md`) appended to `$GITHUB_STEP_SUMMARY` with a visual 7-axis risk bar and key production function deltas.
3. **Smithers Cloud Factory Feed JSON** (`review-feed.json`) for Factory dashboards and MCP tools.
4. **Full Provenance Evidence Bundle** (`review-bundle.json`) combining deterministic telemetry with grounded LLM narrative synthesis.

## What Every Review Artifact Analyzes

- **First-Time Reader Onboarding:** Plain-English briefing with automatic inline glossary tooltips (hover dotted repo terms anywhere in the prose for instant definitions), a 60-second **Recommended Reading Path** synced live with tour progress, Before / After / Honest Tradeoffs cards, an interactive layered System Architecture Map highlighting touched and 1-hop impacted layers, a contextual domain glossary, and an instant `First-Time` vs `Maintainer` perspective toggle (`M` shortcut).
- **Stacked Commit Churn, Multi-Hop Blast-Radius & Risk Waterfall:** Multi-commit ranges render clickable stacked commit filter chips with proportional `+add/-del` churn sparkbars across the File Impact Matrix and Diff Explorer. A multi-language static import graph (`@import`, `import`/`require`, `#include`) traces full multi-hop Upstream -> Modified -> Direct Callers -> Public Surfaces chains with an interactive **Node Detail Bar** (`Open Diff`, `Inspect Blast & Symbols`), a 7-axis risk radar + weighted risk contribution waterfall, and a slide-out **Blast-Radius & Symbol Inspector**.
- **Incremental Performance, Regimes & Suite Drill-Down:** Maps modified files against exact `bench/*/PACKAGE.ts` closures or config-declared suite globs (click any suite tile to drill down into its chart and table), compares p50/p95 latencies against baselines or published bare-metal receipts (`docs/public/benchmarks/evm2-linux.json`), surfaces `benchmarks.smithers.sh`-style Methodology & Fairness Disclosures (including honest peer-win context), checks WASM/binary artifact budgets, and scans hot paths for allocation hazards.
- **Code Health, TigerStyle & Uphill Lighthouse:** 7-category Uphill Lighthouse gauges, log-scale before-vs-after function-length slopes against the 70-line TigerStyle bound, symbol-level added/modified/removed function deltas (also searchable directly via the `/` quick-search modal), cognitive complexity deltas, safety pattern checks (`@panic`, `unreachable`, `std.debug.assert`, empty `catch {}`, `std.debug.print`), and Zig allocator cleanup signals.
- **CodeScene Behavioral Hotspots & Bus Factor:** Historical commit churn vs complexity scatter quadrant with single-author vs shared-ownership bus-factor summary, plus temporal co-change coupling to catch historically paired companion files that may have been forgotten.
- **Multi-Lens LLM Synthesis + Evidence Grounding:** Supports single-pass or `--llm-strategy multi-lens` specialist fan-out + critique/pruning passes across `claude`, `claude-rr`, `codex`, and `codex-rr`. Every LLM finding is verified against real diff hunks (hallucinated non-diff paths are automatically pruned, lines are hunk-anchored, and deterministic SMT/safety/policy hard gates are guaranteed never to be dropped).
- **4-Layer Formal Proofs & Governance:** SHA-256 SMT model pin overlap detection (`verify/smt/model_pins.json` + `.smt2` proof counts), Lean 4 zero-sorry verification, LLVM 20 IR kernel tracking, Zean Zig-AIR verification units, native fuzz targets, release qualification assertion map hits, `.smithers/FACTORY.ts` protected paths, native upstream pin diffs, and config-driven Smithers CI cache hit-rate waterfall.
- **Comprehension-Ordered Guided Tour & Shareable Diff Explorer:** Step-by-step architectural walkthrough with a live completion progress bar (`J`/`K` shortcuts, persistent reviewed checkboxes, shareable `#step=<n>` links) plus syntax-highlighted Unified and Side-by-Side Split diffs (`U`/`S` shortcuts), subsystem-grouped vs flat file tree, `Next Unreviewed` navigation (`N`), inline anchored specialist findings, exact-line flash jumping (`#file=<path>&line=<n>` clickable line-number permalinks), and a keyboard shortcut cheat-sheet (`?`).

## Generalized Core + Custom AI-Generated Configurations

The engine under `tools/changeset_review/` has zero repo hardcoding. All repository knowledge lives in `.smithers/review.config.json` (`smithers-changeset-review-config.v1`):

- **ZEVM active config:** `.smithers/review.config.json` (7 architectural layers, 14 subsystems including FlatDB/PathTrie/LSM, Guillotine EVM seam, Beacon Light Client, and Observability/MCP/Geth Shadow-Diff; 9 specialist lenses; 21 domain glossary terms; 20 incremental benchmark suites; 18 root/factory Smithers CI targets; 4-layer formal verification).
- **Guillotine EVM preset:** `tools/changeset_review/presets/guillotine.review.config.json` (7 architectural layers, 12 subsystems covering Tier-1/Tier-2 zero-LLVM JIT, super-op fusions, Block-STM, L2 OP/Arbitrum, EVMC v12/C/TS/WASM SDKs; 9 specialist lenses; 15 glossary terms; 25 `.smithers/PACKAGE.ts` CI targets; 8 benchmark suites + `evm2-linux.json` ingestion; 286 SMT pins / 4 Lean packages / Zean / 117+ fuzz targets; and `benchmarks.smithers.sh` 3-regime fairness disclosures).
- **Any repository bootstrap:** run `node tools/changeset_review.mjs init --write` and `node tools/changeset_review.mjs init --print-prompt` (or invoke the `.agents/skills/changeset-review/SKILL.md` skill / `.smithers/flows/changeset-review-init` flow) to synthesize a bespoke config for any Zig, Rust, TypeScript, Go, or Python codebase.

## CLI & Smithers CI Commands

```sh
# Validate repo config and bundled Guillotine/ZEVM presets
node tools/changeset_review.mjs check-config --all-presets
scripts/smthrs ci //:review-config-check //:changeset-review-test

# Generate a full review artifact for a specific commit or multi-commit stack
scripts/review --rev 0acdb53e
scripts/review --base main --head @

# Launch a zero-dependency local HTTP preview server + JSON APIs (/, /api/telemetry.json, /health)
scripts/review serve --rev @ --port 4173

# Run with live multi-lens LLM synthesis + evidence grounding (claude, claude-rr, codex, codex-rr, or auto)
scripts/review --rev @ --llm auto --llm-strategy multi-lens
scripts/review --rev @ --narrative .smithers/reports/changeset-review/narrative.json

# Run directly against Guillotine using the bundled Guillotine preset
scripts/review --repo ../Guillotine --config tools/changeset_review/presets/guillotine.review.config.json

# Bootstrap config in another repository (see tools/changeset_review/SPEC.md for full schema contracts)
scripts/review init --preset auto --write
```
