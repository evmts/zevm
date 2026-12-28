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

Replace `my-agent-command` with a coding agent command available on your PATH.

```bash
node evals/runner.mjs --agent-cmd 'my-agent-command' --output evals/results/latest.json
```

The command runs in a temporary directory with the case fixtures. It receives
the entire prompt as one literal argument. Resolve repository tools relative
to `$ZEVM_REPO_ROOT` and write answers in the temporary directory. The
workload checker regenerates the requested suite with seed 2026 and compares
the full `generated.json` byte for byte before checking the diagnosis. Cache
and branch self-checks require the profiler to identify the expected probe
and derived pair. A profiler failure with exit code 1 fails the case.

With `--output`, the report records the starting Git commit in
`source.revision`, local changes in `source.dirty`, and the SHA-256 of the
suite file in `source.suite_sha256`. A `null` Git field means the information
was unavailable. Use a clean checkout when reporting a score for a commit.
