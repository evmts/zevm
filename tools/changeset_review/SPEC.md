# Smithers Changeset Review — Spec-Is-Source Architecture Contract

## Mission

Generate an editorial, `benchmarks.smithers.sh`-grade **interactive Changeset Review Artifact** for any software repository — engineered to orient a **first-time visitor** in under 90 seconds while arming **veteran maintainers** with exact static import graphs, symbol-level function deltas, incremental benchmark suite invalidation, Uphill Lighthouse backpressure, CodeScene behavioral hotspots, 4-layer formal verification pin status, and grounded multi-lens LLM code reviews.

---

## Architecture: Generalized Engine + Custom AI-Generated Configs

Zero repository-specific knowledge is hardcoded inside `tools/changeset_review/`. Every architectural layer, subsystem, domain glossary term, specialist review lens, forbidden safety rule, benchmark suite map, formal verification layout, protected path, and Smithers CI target lives in `.smithers/review.config.json` (`smithers-changeset-review-config.v1`).

```text
tools/changeset_review/
├── SPEC.md                        # This contract & invariants
├── cli.mjs                        # Subcommands: init, check-config, collect, prompt, synthesize, render, run, serve
├── presets/
│   ├── zevm.review.config.json        # Custom AI config for evmts/zevm (7 layers, 13 subsystems, 9 lenses, 18 glossary terms)
│   └── guillotine.review.config.json  # Custom AI config for evmts/guillotine (7 layers, 12 subsystems, 9 lenses, 15 glossary terms, 25 CI targets)
├── lib/
│   ├── glob.mjs                   # Deterministic glob matching & HTML/JSON script escaping
│   ├── config.mjs                 # Schema validator, repo auto-detector, generic config generator, AI init prompt builder
│   ├── vcs.mjs                    # Jujutsu (`jj`) first-class + Git fallback, diff/hunk parser, stacked commits, CodeScene history
│   ├── code_analysis.mjs          # Multi-language static import graph, blast radius, TigerStyle/complexity, function diff, hazards
│   ├── metrics.mjs                # Incremental bench suite invalidation, evm2/baseline metrics, artifacts, Uphill, 4-layer formal, CI targets
│   ├── risk.mjs                   # Transparent 7-axis composite risk model (0–100) + review time & verdict
│   ├── synthesize.mjs             # Multi-lens LLM synthesis, Anthropic-style diff-hunk grounding/pruning, static hard-gate merge
│   ├── render_html.mjs            # Obsidian editorial HTML shell, responsive CSS, OpenGraph metadata, tuple hunk compression
│   ├── render_client_js.mjs       # Zero-dep SVG charts, inspectors, diff explorer, tour, search, shortcuts, localStorage state
│   ├── render_outputs.mjs         # GitHub PR Markdown (`review-comment.md`) + Smithers Factory Feed (`review-feed.json`)
│   └── server.mjs                 # Local zero-dep HTTP preview + JSON API server (`serve`)
└── test/
    └── changeset_review.test.mjs  # Unit, grounding, preset, CLI, Git-fallback, and end-to-end tests
```

---

## Versioned Data Contracts

1. **`smithers-changeset-review-config.v1`** — Repository configuration (`.smithers/review.config.json`), validated strictly by `validateConfig()`.
2. **`changeset-telemetry.v1`** — Deterministic collector output (VCS range + stacked commits, diff stats, blast radius + per-file callers/imports, symbol-level function deltas, CodeScene churn/bus-factor/co-change, benchmark suite invalidation + measurements, artifact budgets, Uphill Lighthouse, 4-layer formal proofs, governance/CI cache map, 7-axis risk assessment).
3. **`changeset-narrative.v1`** — Grounded cognitive narrative (executive story, first-time briefing, maintainer brief, before/after/tradeoffs, execution flow, contextual glossary, comprehension-ordered guided tour, multi-lens findings + wins, verification checklist, author questions, plus `verification` grounding audit).
4. **`smithers-changeset-review-feed.v1`** — Compact Smithers Cloud Factory feed JSON (`review-feed.json`).
5. **`smithers-review-receipt.v1`** — Client-side downloadable human reviewer sign-off receipt JSON.

---

## Non-Negotiable Invariants

1. **Zero External Runtime Dependencies:** Runs on plain Node 22+ ESM (`node tools/changeset_review.mjs ...`) with zero `npm install` step, zero external JS bundles, and graceful offline typography fallbacks.
2. **Visual Parity with `benchmarks.smithers.sh`:** Obsidian surfaces (`#080b11` / `#0e131d` / `#121926`), `Instrument Serif` + `Inter` + `JetBrains Mono` (`tabular-nums`), Tufte-style SVGs with `data-tip` tooltips, slide-out Methodology & Evidence drawer, and `0px` horizontal overflow across desktop (`1280px`), tablet (`768px`), and mobile (`390px`).
3. **Zero-Placeholder Honesty:** Every measurement explicitly labels `fresh-measured` vs `committed-snapshot` vs `evm2-receipt` vs `baseline-reference`. Peer-only reference receipts never emit false regression flags. Deterministic fallbacks are clearly labeled as static synthesis, never disguised as LLM reviews.
4. **Hard-Gate Preservation & Hallucination Pruning:** `mergeNarrativeWithBaseline()` verifies every LLM-authored finding against actual diff hunks (`exact-hunk-line` / `nearest-hunk-adjusted`), automatically prunes citations to files outside the changeset, and deterministically merges all SMT model pin, forbidden safety pattern, native pin, and protected path hard gates.
5. **Untrusted Execution Safety:** Live LLM invocations execute in an isolated temporary directory with built-in tools disabled (`claude --tools ""` / `codex --skip-git-repo-check -s read-only`), treating all diff text strictly as untrusted data. Untrusted PR CI runs hold `contents: read` only, zero write tokens, and never bypass person-only merge gates.
6. **Sub-1 MiB Self-Contained HTML Payload:** Diff hunks use compact tuple encoding (`[code, oldLine, newLine, text]`) and bounded line caps so even large 75+ file changesets stay fast to load and comfortably under `jj`'s 1 MiB snapshot guard.

---

## Verification Gates

```sh
node tools/changeset_review.mjs check-config --all-presets
node --test tools/changeset_review/test/*.test.mjs
scripts/smthrs ci //:review-config-check //:changeset-review-test //.smithers:factory-check
sh .smithers/checks/fast-check.sh
```
