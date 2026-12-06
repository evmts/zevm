# ZEVM Optimization Hill-Climb Loop Prompt

Run this disciplined, evidence-driven loop for every performance optimization wave on `evmts/zevm`. Never guess; reject complex changes without statistically confirmed wins.

## Protocol

1. **Isolate your lane & bootstrap exact Zig 0.15.2**
   ```bash
   jj --no-pager workspace add /Users/williamcory/devx-lanes/<topic> -r main
   source scripts/agent-env
   bash scripts/agent-env --doctor
   ```
2. **Capture baseline microarch & telemetry**
   ```bash
   zig build bench-microarch -Doptimize=ReleaseFast -- --json-out /tmp/zevm_base.json
   node scripts/fanout-bench --suite microarch --hosts local,best-remote --out /tmp/zevm_cross_arch.json
   ```
   - For block execution hotspots, set `ZEVM_PROFILE=1` and inspect `/debug/telemetry` + `/debug/trace` (Perfetto) or `zevm mcp` (`zevm_telemetry`, `zevm_storage_stats`).
   - On Apple Silicon: `node tools/arch_profile.mjs xctrace -- zig build bench-microarch -Doptimize=ReleaseFast -- --quick`.
3. **Generate unseen procedural stress workloads (prevent overfitting)**
   ```bash
   node tools/bench_gen.mjs --seed <N> --count 12 --steps 64 --out /tmp/zevm_procedural.json
   ```
4. **Implement one focused optimization** (FlatDB cache layout, PathTrie branch reduction, LSM Bloom/block cache, zero-copy RPC, sender recovery).
5. **Run diff-aware opt-gate & observability checks**
   ```bash
   node tools/opt_gate.mjs --tier standard
   node tools/observability_lint.mjs --stats
   node evals/runner.mjs --self-check
   ```
6. **Statistically gate candidate vs baseline (Mann-Whitney U + 95% bootstrap CI)**
   ```bash
   zig build bench-microarch -Doptimize=ReleaseFast -- --json-out /tmp/zevm_cand.json
   node tools/arch_profile.mjs compare /tmp/zevm_base.json /tmp/zevm_cand.json --max-regression-pct 5
   ```
7. **Keep only statistically confirmed wins**, rebase onto `main`, and push via `jj`.
