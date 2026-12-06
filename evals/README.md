# ZEVM Agent Productivity & DevX Evals

Deterministic, zero-LLM-judge evaluation suite testing whether AI coding agents can effectively diagnose CPU cache pressure, branch misprediction penalties, I-cache/spill regressions, observability lint issues, and Smithers incremental CI targets in `evmts/zevm`.

## Run

```bash
node evals/validate-suite.mjs
node evals/runner.mjs --self-check
scripts/smthrs test //evals:check-suite //evals:self-check
```

Run against a live coding agent CLI:

```bash
node evals/runner.mjs --agent-cmd 'codex exec -m gpt-6.2-astra' --output evals/results/latest.json
```
