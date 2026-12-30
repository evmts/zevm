import { review } from './review.mjs';
import { windows } from './windows.mjs';
import assert from 'node:assert/strict';
import { readFileSync, realpathSync } from 'node:fs';
import { pathToFileURL } from 'node:url';
import { inventory, native } from './native.mjs';

function loadWorkloads() {
  const [header, ...lines] = readFileSync(new URL('workloads.tsv', import.meta.url), 'utf8').trim().split(/\r?\n/);
  const keys = header.split('\t');
  const cases = new Map();
  for (const line of lines) {
    const parts = line.split('\t');
    assert.equal(parts.length, keys.length);
    assert(parts.every(p => p.trim()));
    const row = Object.fromEntries(keys.map((k, i) => [k, parts[i]]));
    assert(!cases.has(row.id) && ['up','down'].includes(row.direction));
    assert(['screen','nightly','soak'].includes(row.tier));
    assert(['engine','chain','crash','peers','rpc','spec'].includes(row.driver));
    cases.set(row.id, row);
  }
  return cases;
}
export const workloads = loadWorkloads();

// Recipes are printed, never auto-executed. Freeze fixtures and pin dependencies first.
export function recipe(id) {
  const row = workloads.get(id);
  assert(row, 'unknown workload ' + id);
  const dir = 'node bench/cross-client/';
  const base = '--zevm-bin=$BINARY --out=$OUTPUT';
  switch (row.driver) {
    case 'engine': return dir + 'engine_gas_bench.mjs --storage=disk --clients=zevm --accounts=20000 ' +
      '--holders=2000 --rounds=1 --rpc-secs=30 ' +
      (id === 'restart' ? '--restart-after=prestate_erc20_500tx ' : '') + base;
    case 'chain': return dir + 'chain_1000_bench.mjs --clients=zevm-flat --blocks=1000 ' +
      (id === 'arrivals' ? '--arrival-ms=$INTERVAL_MS ' : '') + base;
    case 'crash': return dir + 'chain_1000_bench.mjs --crash-recovery=true --crash-at=300 ' + base;
    case 'peers': return dir + 'peer_soak.mjs --subject-bin=$BINARY --peer-bin=$PEER ' +
      '--peers=40 --duration-min=60 --tx-rate=150 --label=$LABEL --out=$OUTPUT';
    case 'rpc': return 'node bench/scorecard/rpc.mjs "$PLAN" >"$OUTPUT"';
    case 'spec': return null;
  }
}

function median(values) {
  const sorted = [...values].sort((a,b) => a-b);
  const i = Math.floor(sorted.length/2);
  return sorted.length % 2 ? sorted[i] : (sorted[i-1] + sorted[i])/2;
}

function finite(value) {
  assert(Number.isFinite(value) && value >= 0, 'expected a finite nonnegative measurement');
  return value;
}

function label(value) {
  assert(typeof value === 'string' && value.trim().length > 0, 'missing identity');
  return value;
}

// A single predeclared workload and resource class. Positive gain is favorable.
// Each guest contributes one median regardless of its number of process launches.
export function score(data) {
  const spec = workloads.get(data.id);
  assert(spec && data.metric === spec.primary && data.schema === 1, 'unknown metric or workload');
  const {plan, guests} = data;
  for (const k of ['baseline','candidate','fixture','hardware','config','oracle','window']) label(plan[k]);
  assert.notEqual(plan.baseline.trim(), plan.candidate.trim());
  assert(Number.isSafeInteger(plan.pairs) && plan.pairs >= 2 && plan.pairs % 2 === 0);
  assert(Array.isArray(plan.guestIds) && plan.guestIds.length > 0);
  assert.equal(new Set(plan.guestIds.map(label)).size, plan.guestIds.length);
  assert.deepEqual(guests.map(g => label(g.id)).sort(), [...plan.guestIds].sort());
  const absolute = ['rss_growth_mib_h','overhead_pct'].includes(data.metric);
  const floor = absolute ? Math.max(finite(plan.absolute.noise),finite(plan.absolute.minGain))
    : Math.max(2, finite(plan.noisePct));
  if (absolute) finite(plan.absolute.limit);
  const spike = finite(plan.spikePct);
  const epsilon = 1e-9;
  const baselineIssues = new Set();
  const caps = Object.entries(plan.limits);
  for (const k of ['p99_ms','rss_mib','written_mib','cpu_s','drain_ms','misses']) {
    assert(Object.hasOwn(plan.limits,k), 'missing guardrail ' + k);
  }
  for (const [,cap] of caps) finite(cap);
  assert.equal(plan.limits.misses,0);
  // Deadlines, correctness and absolute service limits have no tolerance.
  for (const [k,v] of Object.entries(plan.slack ?? {})) {
    assert(['drain_ms','written_mib'].includes(k) && Object.hasOwn(plan.limits,k));
    finite(v);
  }
  const violations = new Set();
  const artifacts = new Set();
  const runs = guests.map(g => {
    assert.equal(g.pairs.length, plan.pairs);
    const orders = {AB:[],BA:[]};
    const costs = new Map(caps.map(([k]) => [k, []]));
    const eligibleCosts = new Map(caps.map(([k]) => [k, []]));
    const deltas = g.pairs.map(({order,A,B}) => {
      assert(['AB','BA'].includes(order));
      for (const [arm, run] of [['baseline',A],['candidate',B]]) {
        assert.equal(run.build,plan[arm]);
        for (const k of ['fixture','hardware','config','window']) assert.equal(run[k],plan[k],k);
        assert(!artifacts.has(label(run.artifact)), 'reused sample');
        artifacts.add(run.artifact);
        if (run.oracle !== plan.oracle || run.correct !== true || run.durable !== true ||
            run.complete !== true || run.errors !== 0 || run.dropped !== 0) violations.add(g.id + ' ' + order + ' ' + arm + ' invalid work');
        assert(finite(run.work) > 0);
        if (data.id === 'rpc-capacity') {
          assert(finite(plan.referenceRps) > 0 && run.referenceRps === plan.referenceRps, 'different p99 reference load');
          assert(run.value >= plan.referenceRps, 'reference above capacity');
        }
        if (absolute) {
          assert(Number.isFinite(run.value));
          if (run.value > plan.absolute.limit) {
            (arm === 'baseline' ? baselineIssues : violations).add('absolute limit');
          }
        } else finite(run.value);
        if (!run.value && !['overhead_pct','rss_growth_mib_h'].includes(data.metric)) violations.add('zero measurement');
        for (const [k] of caps) finite(run.cost[k]);
        if (run.cost.misses > 0) (arm === 'baseline' ? baselineIssues : violations).add('missed deadline');
      }
      if (!['good_rps','accepted_tps'].includes(spec.primary)) assert.equal(A.work,B.work,'different work');
      if (!absolute) assert(A.value > 0, 'zero reference requires an absolute budget');
      if (spec.primary === 'p99_ms') {
        assert.equal(A.value,A.cost.p99_ms);
        assert.equal(B.value,B.cost.p99_ms);
      }
      assert.equal(label(A.schedule), B.schedule, 'unequal offered work');
      for (const [k] of caps) {
        const perWork = ['cpu_s','written_mib'].includes(k);
        const a = A.cost[k] / (perWork ? A.work : 1);
        const b = B.cost[k] / (perWork ? B.work : 1);
        const withinSlack = b-a <= (plan.slack?.[k] ?? 0);
        const raw = a ? 100*(b/a-1) : b ? null : 0;
        if (raw === null && !withinSlack) violations.add(k + ' increased from zero');
        const change = withinSlack ? Math.min(0,raw ?? 0) : raw ?? 0;
        assert(raw === null || Number.isFinite(raw));
        if (change > spike + epsilon) violations.add(g.id + ' spike ' + k);
        costs.get(k).push(raw);
        eligibleCosts.get(k).push(change);
      }

      const d = absolute ? A.value-B.value : 100*(B.value/A.value-1)*(spec.direction === 'up' ? 1 : -1);
      assert(Number.isFinite(d));
      orders[order].push(d);
      return d;
    });
    assert.equal(orders.AB.length,orders.BA.length,'unbalanced order');
    const costPct = Object.fromEntries(caps.map(([k,cap]) => {
      const pct = median(eligibleCosts.get(k));
      if (pct > cap + epsilon) violations.add(g.id + ' ' + k);
      return [k,pct];
    }));
    return {id:g.id, gain:median(deltas), AB:median(orders.AB), BA:median(orders.BA), deltas, costPct, costDeltas:Object.fromEntries(costs)};
  });
  const gains = runs.map(r => r.gain);
  const gain = median(gains);
  // For n independent identically distributed guests, the chance that all
  // gains strictly exceed their population median is at most 2^-n.
  const medianLower95 = runs.length >= 5 ? Math.min(...gains) : null;
  // Conservative one-sided sign screen for one hypothesis. Six independent
  // positive guest medians give 1/64 under a symmetric no-effect null.
  const repeatable = runs.length >= 6 && runs.every(r => r.gain > 0) &&
    ['AB','BA'].every(k => median(runs.map(r => r[k])) > 0);
  const status = violations.size ? 'blocked' : baselineIssues.size ? 'unfit-baseline' :
    gain < -floor-epsilon ? 'regression' :
    repeatable && gain > floor+epsilon ? 'candidate' : 'inconclusive';
  return {id:spec.id, metric:spec.primary, plan, status, medianLower95, synthetic:data.synthetic === true,
    ...(absolute ? {gainAbsolute:gain, floorAbsolute:floor} : {gainPct:gain, floorPct:floor}),
    baselineIssues:[...baselineIssues],
    violations:[...violations], guests:runs};
}

function main([cmd,...args]) {
  if (cmd === 'quick' || cmd === 'full') return native(cmd,args);
  if (cmd === 'plan') {
    const rows = [...workloads.values()].filter(r => !args.length || args.includes(r.tier) || args.includes(r.id));
    for (const arg of args) assert(rows.some(r => r.id===arg || r.tier===arg), 'unknown selector ' + arg);
    console.log(JSON.stringify({native:inventory(), workloads:rows.map(r => ({...r, recipe:recipe(r.id)}))},null,2));
    return;
  }
  if (cmd === 'windows' && args.length === 1) {
    console.log(JSON.stringify(windows(JSON.parse(readFileSync(args[0],'utf8'))),null,2));
    return;
  }
  if (cmd === 'review' && args.length === 1) {
    const report = review(JSON.parse(readFileSync(args[0],'utf8')),workloads,score);
    console.log(JSON.stringify(report,null,2));
    if (report.status !== 'reviewable') process.exitCode = 1;
    return;
  }
  if (cmd === 'score' && args.length === 1) {
    const result = score(JSON.parse(readFileSync(args[0],'utf8')));
    console.log(JSON.stringify(result,null,2));
    if (result.status !== 'candidate') process.exitCode = 1;
    return;
  }
  throw Error('Expected plan [tier|workload ...], quick|full <targets ...|all>, or windows|score|review <file.json>');
}
if (process.argv[1] && import.meta.url === pathToFileURL(realpathSync(process.argv[1])).href) main(process.argv.slice(2));
