# evidence-sync

Keeps the published verification evidence equal to the evidence in the tree:

- `MEMORY.md`, through `scripts/memory-audit-rows.py`
- theorem, query, pin, fuzz-target, and audited-scope counts in the README, docs, wiki, `HOME.mjs`, and review configs
- the docs mirror, `llms.txt`, and `home.json`, through their own generators

CI already fails on a stale ledger or mirror. Nothing checks the counts, or notices when a
reviewer's safety argument in `memory-audit-reviewed.json` outlives the memory operations it describes.

## Use

```sh
node tools/evidence_sync/cli.mjs            # dry run, no install. Exit 0 current, 1 drift, 2 blocked

cd tools/evidence_sync && npm install       # Smithers packages, only for the approval flow
node host.ts propose --root ../..           # plan, then wait for a maintainer
node host.ts answer --root ../.. --run RUN --as LOGIN --choice approve
```

Planning runs in a temporary copy, including the repository's own checks. `propose` records the run and
the full diff under `.flows/evidence-sync/`. An approval covers one plan digest: if the tree changes
after the question was asked, nothing is written. The digest covers every file copied for planning,
even one that does not affect the diff. Skipped directories such as `.git`, `node_modules` and `zig-out`
are not covered.

Planning refuses a symlink at an evidence path unless it resolves inside the copy. Use relative links.

## What it leaves to people

- `REREAD` scopes: the operations changed and the reviewed argument did not. Update the argument, or
  approve with the option that says you re-read it.
- Fuzz-target counts that directly follow a narrower subject, such as "The RLP module has 3 fuzz targets".
  Other wording is read as the repository total.
- Counts on a line that cites a `verify/*report*.json` file. The report describes one commit, so the
  fix is a new report.
- FFI symbols without a reviewed argument block the plan.
- Lean and SMT totals, including source pins, are reported for manual verification. Counts alone cannot establish a passing result.
- SMT source pins. A changed pin means the model needs review, so this tool never re-pins.
- LLVM kernel counts and per-topic theorem breakdowns, which cannot be read from committed files.

Counts come from committed files. `verify.yml` is what proves them. `--as` is not authentication: anyone
who can run `host.ts` can already edit the tree.

## Test

```sh
node --test tools/evidence_sync/test/evidence_sync.test.mjs   # no install
cd tools/evidence_sync && npm test                            # also the durable flow
```

A checkout with only manual evidence changes exits with status 2. A new plan always reruns
the repository checks. Apply prepares all files first and rolls back completed replacements
on a write error. Concurrent edits are preserved and the error identifies any backups that
require recovery. A system crash during replacement can still interrupt a multi-file update.
