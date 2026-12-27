# ZEVM Agent Productivity & DevX Evals

Deterministic, zero-LLM-judge evaluation suite testing whether AI coding agents can effectively diagnose CPU cache pressure, branch misprediction penalties, I-cache/spill regressions, observability lint issues, and Smithers incremental CI targets in `evmts/zevm`.

## Run

```bash
node evals/validate-suite.mjs
node evals/runner.mjs --self-check
scripts/smthrs test //evals:check-suite //evals:self-check
```

To run one case, use an exact ID from [the suite](suite.jsonl).

```bash
node evals/runner.mjs --self-check --case zevm-cache-knee
```

Expect `1/1 passed` and exit code 0. A failed evaluation exits 1. A missing,
blank, repeated or unknown `--case`, or an empty suite, exits 2 before any
agent starts or report is written. Omit `--case` to run the full suite.

Run against a live coding agent CLI:

```bash
node evals/runner.mjs --agent-cmd 'codex exec -m gpt-6.2-astra' --output evals/results/latest.json
```
