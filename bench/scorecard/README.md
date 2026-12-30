# ZEVM performance scorecard

A faster full client must make progress on a user-visible workload while keeping other users within budget. Pick a single primary metric per experiment. Check the affected roles separately. A good EVM score cannot compensate for missed payloads, dropped RPC requests, stalled sync, incorrect state or lost data.

## Run it

Use an isolated Cloudflare Sandbox with the repository's pinned Zig environment and Node. Keep credentials out of the guest. Run from the repository root.

```sh
node bench/scorecard/suite.mjs plan
node bench/scorecard/suite.mjs plan nightly crash
node bench/scorecard/suite.mjs quick tx-encoding pathtrie rpc
node bench/scorecard/suite.mjs full fullnode lsm
node bench/scorecard/suite.mjs windows bench/cross-client/results/2026-12-07-77116d32/chain-1000-results.json
node --test bench/scorecard/suite.test.mjs
```

The [catalog](workloads.tsv) is the workload contract. The plan includes native targets with their filters and historical case counts. It also identifies larger workloads by goal, unit, direction, correctness check and available driver. A recipe is a starting point for collecting evidence. A null recipe means a benchmark still needs instrumentation or a workload generator. Keep such cells **unmeasured**. The existing engines may cover only part of a row. Record the precise subcase used. Never infer a result for the rest of a row.

### Work and cost

| When | Run | Decision |
|---|---|---|
| Inner loop | One or two affected targets with `quick`. Five short samples at a 10 ms calibration target where the harness supports it. | Find a hot function. Compile time and fixture generation are separate. No release claim. |
| Change review | Affected `full` targets, nearby subsystems, correctness tests, and a short end-to-end screen. Budget minutes after compilation. | Reject failures and simple regressions. Select one change before opening the held-out windows. |
| Nightly | One scenario per isolated guest at a time. Rotate which suites run, plus one fixed overlapping reference. Budget tens of minutes per cell. | Check sustained performance, tails and interaction costs against a fresh build of main. |
| Weekly or release | Independent replicas on multiple hardware classes. Large state, recovery, sync and serving. Reserve 1 hour for peer memory and 24 hours for drift. | Require repeatability, bounded resources and recovery before changing a default. |

These are planning budgets. Record actual CPU time, wall time, bytes read and written, and peak memory. Stop at a declared cap and report incomplete. Do not silently shrink a workload to fit.

### Cheap diagnostics

`quick` runs one filter per target, and `full` removes the filter. The parity runner always times all paired implementations. Its quick mode shortens the workload and requires the self-check and a clean parity verdict across EVM, state-root and key-value groups. Use explicit targets in the inner loop. `all` covers the complete native inventory in build.zig, including the separate interpreter comparison. Output goes into a fresh directory under `bench/.results`. Preserve run.json and the native JSON including sample arrays. The wallIncludingBuildMs field includes compilation. Use native samples for operation timings. A failed invocation leaves the run incomplete. Discard the guest after a timeout to exclude surviving child processes. The second EVM comparison shares a suite label with evm-exec, so keep its target name in the artifact path.

| Change | Start with | Then measure |
|---|---|---|
| Decode, signatures, gas, EVM or precompiles | tx-encoding, tx-processor, evm-exec, evm-guillotine-vs-mini, host-adapter, blob-kzg, parity | Import, contracts, blob blocks, fork changes, build and calls |
| State, trie or persistence | database, flat-db, pathtrie, mpt-proof, lsm, fullnode | Finality, reorg, crash, history RPC, large state and maintenance |
| Pool, payload or proposer | txpool, block-builder, mining-node | Admission, propagation, payload value by deadline, reorg and mixed serving |
| RPC or indexing | rpc, indexes, c-ffi | Head, archive reads, traces, streams and mixed load |
| Sync, resource use, tooling | consensus-light, chain-genesis, microarch, config-cli-log | Bootstrap, catch-up, restart, resource floor, developer and light-client tasks |

Keep Smithers affected targets and the existing bench report for discovery. A cached report documents a past run. Build a fresh control on the same guest for decisions. The checked-in aggregate is platform-specific and incomplete. Check the inventory against it with `plan`. Run unrelated suite sentinels for shared allocator, executor, hashing, cache and database changes.

### Collect comparable client runs

1. Freeze a manifest before timing. Include both commit and executable digests, compiler, build flags, runtime versions, CPU features, cgroup CPU/memory limits, storage, network transport, client options, cache sizes, pruning, retained history, finality schedule, fixtures, seed, fork and expected answers. Separate resource classes, cold and warm states, and default and tuned client profiles. Use the same hardware envelope, durability and functionality. Pin client images by digest, never a floating tag.
2. Use the same sealed inputs for every arm. Separate synthetic controlled mixtures from resealed historical transactions and original canonical chain imports. Credit only actual work. Keep one training set, a frozen confirmation set outside tuning, and a rotating late-fork set. Stratify by gas, state accesses, conflict rate, deployed code, storage growth, logs and blobs. Include both quiet and busy periods. Record excluded heights with reasons.
3. Before measuring, run identical builds on both sides to estimate noise. Predeclare tolerances and absolute service budgets. Use a balanced randomized order on each guest, a fresh data directory per launch and one active client. Match equivalent work by schedule digest. Record process start to usable state, initial service, fixed warm prefix, measured interval, drain and shutdown separately. Report page-cache state. A process restart alone does not establish cold storage.
4. Drive unpaced capacity and fixed arrival latency separately. For real-time duty, replay intended arrival timestamps even when the client falls behind. Record admitted, completed, shed and failed work, start lag, queue depth, end-to-end latency and missed deadlines. Offer a fixed mix at 25%, 50%, 75%, 90%, 100% and 110% of an independently calibrated reference rate. Use identical absolute rates in both arms. Goodput counts only correct completions within the budget. Explicitly classify deliberate overload and negative cases. Unexpected shedding invalidates a speed claim.
5. Validate the expected response and status for each operation, including errors. For imports check genesis, every payload and forkchoice status, head, gas, transaction count, state and receipt roots. Verify persisted state after reopen, reorg and interruption. Maintain deterministic fixtures and independent client or spec oracles. Keep [Hive](https://github.com/ethereum/hive) interoperability tests and [execution fixtures](https://github.com/ethereum/execution-specs) separate from timed work. Consider an independent [Benchmarkoor](https://github.com/ethpandaops/benchmarkoor) run as an external check.
6. Measure service capacity as total credited gas divided by elapsed service seconds. Never average individual block rates. Publish per-window rates, p50/p95/p99/max, plus p99.9 only when supported by enough observations. Include CPU seconds per useful unit, peak and steady anonymous RSS, peak cgroup memory, physical reads/writes, disk growth per block, amplification, bandwidth, stall time, outstanding compaction and shutdown time. Where exposed, report energy per unit and collector overhead. A run moving work past the timer must include the eventual drain.

### Scheduled RPC replay

Use `node bench/scorecard/rpc.mjs bench/scorecard/rpc-example.json >run.json` with an idle trusted development node at genesis on loopback in an isolated guest. The example exercises two small HTTP requests in alternation. It tests the driver and has no bearing on mainnet RPC capacity.

For rpc-head, rpc-calls, rpc-history and rpc-trace supply PLAN as a JSON file matching the example and choose a new OUTPUT. Use a stationary head and independently verified expected responses. Pin blocks and contract addresses, include known errors, limit trace sizes in the fixture and replay the same representative sequence in both arms. Validate large integers encoded as hex strings. One corpus entry is one HTTP request, either a single method or an array of batch members. Keep batch sizes fixed per comparison. Provide exactly one expected result or error per call. Batch ordering can vary. Missing, duplicate and wrong answers fail. Use separate fixtures per method and a fixed mixed distribution.

Declare warmup as the number of sequential verified requests before starting the clock. Use zero only for a deliberate cold run. Report request_p99_ms from dispatch to body receipt alongside scheduled p99_ms. Below 100 observations p99 is just the maximum. Choose count as a multiple of corpus length. The driver schedules at fixed rps, caps outstanding requests at maxPending and counts every unissued request as a drop. Predeclare lagBudgetMs as the acceptable dispatch lag. At the in-flight cap an on-time request drops. When the generator is behind this budget but still inside the request deadline, it waits for one pending completion and increments catchupWaits. Catch-up continues until the next scheduled time is in the future. Investigate such samples before attributing delay to the server. The deadline runs from scheduled arrival to full body receipt. Network timeoutMs starts at dispatch. The report retains scheduled, dispatched and completed times in milliseconds, dispatch lag, errors, drops and drain. Goodput uses the longer of the nominal interval and actual completion time. Any drop, late or invalid result exits nonzero. Inspect generator CPU, dispatch lag and saturation using a trivial responder before attributing delay to the client. Loopback shares CPU with the client. This driver collects individual load points. Sweep orchestration, resource counters and independent answer generation are separate.

### Existing larger drivers

Set BINARY to the absolute executable path and OUTPUT to a distinct JSON path in the sandbox. Set INTERVAL_MS to a positive number of milliseconds for paced arrivals. The plan prints command templates. Use fixture preparation and pinned client overrides from the [cross-client guide](../cross-client/README.md). Use presealed fixtures where a container runtime is unavailable. Do not launch clients outside the sandbox.

* The Engine driver bundles compute, token, state and transfer screens with RPC. Reuse its output for the matching rows, without counting one run as multiple independent replicas. Its short RPC flood is a screen. An open-loop load sweep needs a separate driver.
* The 1,000-block driver supports paced arrivals and separate crash recovery. The `windows` reader checks reported genesis, final head, five checkpoints, window coverage, counts and times. It shows the first window and the final half of whole windows alongside the aggregate. This catches a changing lead across the replay. Checkpoint evidence alone cannot establish every-block equivalence. Arrival p99 includes queueing, unlike service p99.
* For the peer soak set PEER to one fixed binary and LABEL to the arm name. Keep the peer and builder binaries fixed when swapping the subject. Inspect the existing plateau verdict, peer count, head, included transactions, rejects, missed samples and block errors. For peer-soak use the same fixed offered transaction schedule and count as work in both arms. Check actual inclusion and head progress separately against predeclared limits. A short soak cannot certify long-run stability. Measure disk and maintenance debt after the last submitted block.

## How to decide

Use `node bench/scorecard/suite.mjs score run.json` on one normalized comparison. See the [small synthetic example](example.mjs) for the schema. This is a review tool. It reads assertions from the collector and cannot authenticate artifacts. Preserve the timestamps, raw samples, logs and independent verification output for review. Do not use synthetic scores as evidence.

* Predeclare one primary outcome and measured window. Each guest supplies the same even number of fresh AB and BA pairs in total, equally split by order. The identity fields bind the baseline, candidate, hardware class, fixture, configuration, schedule and oracle. Keep a distinct artifact reference per process. Missing data, malformed samples, mismatched controls and reused artifact IDs are errors.
* A is main and B is the change. For higher-is-better metrics use 100 × (B/A − 1). Reverse the sign for costs. Compute the median per guest, then the median across guests. Show every delta and both order strata. For signed memory growth and overhead, use absolute reductions A − B in the native unit. Set plan.absolute with noise, minGain and limit. The floor is the larger of noise and minGain. The limit is an absolute upper bound. Estimate noisePct from a matched A/A study, for example the 95th percentile of absolute guest-level changes. The proposed practical minimum is the larger of this noise and 2%. Calibrate per workload.
* A candidate requires six or more independent guests, positive median gain on every guest, positive medians in both order strata and a gain above the floor. Six positive signs under an independent fair-sign null have one-sided probability 1/64 for **one preselected** change. Repeated searches, correlated guests and selection invalidate that interpretation. Lock confirmation runs in advance. Repeat on untouched data and publish uncertainty by resampling guests. Do not resample blocks as independent runs.
* Unexpected errors, drops, failed oracles, incomplete drains, durability failures and missed deadlines prevent promotion. An existing miss on the control is reported as an unfit baseline. Measure remediation against the absolute deadline separately. Set plan.limits as maximum percentage increases of each cost per guest median, with misses fixed at zero. Each run records work in completed useful units, such as credited gas or correct requests. CPU seconds and MiB written are divided by work before comparison. Fixed-work arms must complete equal work. Capacity and admission tests can complete different amounts. For rpc-capacity compare p99 at one fixed rate covered by both clients. Set referenceRps in the plan and each run to this common rate. Measure maximum goodput separately under the same absolute deadline. Optional plan.slack permits calibrated uncertainty for drain_ms (milliseconds) and written_mib (MiB per completed unit) only. The default is zero. Freeze these tolerances from identical-build trials. Increases within slack count as zero in costPct and spike checks. costDeltas retains raw percentages, with null for a rise from zero. Set plan.spikePct to cap any single cost increase, including when the median is flat. The example uses 25% for that cap, 3% for p99 and 5% for resources. These are proposed starting tolerances. Apply absolute service limits during collection. Set complete false if an absolute limit was violated or required evidence is missing. Never hide a serious individual outlier behind the median.
* A candidate exit code is zero. Blocked, unfit baseline, regression, inconclusive and invalid input return nonzero. An unchanged guardrail workload need only demonstrate non-inferiority within its predeclared budgets. A missing or noisy confirmation leaves the claim open. Require the relevant checks for each affected role, independent code review and repository CI. Keep separate rows for supported modes and explicitly flag unsupported features. No single weighted score awards a client-wide win.

**The 2× target** means a paired median of at least 2.0× the fastest validated Nethermind configuration on each held-out sustained import workload at equivalent functionality and resources. Report default settings and other clients separately. For a preselected comparison with at least five independent, identically distributed guest effects, medianLower95 reports a conservative one-sided lower bound on the population median gain in the same units as the estimate. It uses the weakest guest. The probability of all n guests strictly exceeding the population median is at most 2⁻ⁿ. Require at least +100% on this bound when scoring ZEVM against Nethermind for the 2× claim. A missing bound is insufficient. Keep live latency, builder value, RPC, sync, reliability and resource budgets as independent release constraints.

### Review several roles together

Run `node bench/scorecard/suite.mjs review review.json`. Supply an object with these fields.

| Field | Content |
|---|---|
| primary | One workload ID, such as warm-import |
| required | IDs selected before the experiment, including the primary and every affected guard |
| cells | Array of normalized score files as objects, one per measured ID |

For example, a state cache change can use warm-import as primary and require arrivals, finality, reorg, rpc-history, mixed, crash and large-state. Every measured cell must use the same two builds. A guard needs six independent guests and no cost or correctness violations. For relative metrics the noise must be at most 2% and each guest and order median must be within a 2% loss. Absolute guards use their measured noise as tolerance, independently of the minimum gain. Missing required workloads produce a hold. Other workloads are explicitly unmeasured. Run a separate review for each hardware, fixture, load or configuration stratum and require all selected reviews to clear. A reviewable result covers only those cells. To assess every catalog entry, require all IDs and treat unsupported or absent coverage as outstanding work.

Run the repository check with `scripts/smthrs test //bench:scorecard-test`. For an example of the file format only, run `node bench/scorecard/example.mjs`. The example has synthetic measurements and deliberately contains no real evidence.
