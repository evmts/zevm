#!/usr/bin/env node
// Renders peer_soak.mjs result files as one Markdown comparison.
//
// Usage: node bench/cross-client/peer_soak_report.mjs <run.json>... > report.md
import fs from 'node:fs';
import { evaluatePlateau, PLATEAU_CRITERIA } from './soak_stats.mjs';

const files = process.argv.slice(2);
if (files.length === 0) {
  console.error('usage: peer_soak_report.mjs <run.json>...');
  process.exit(2);
}
const runs = files.map((f) => JSON.parse(fs.readFileSync(f, 'utf8')));
const mib = (bytes) => (Number.isFinite(bytes) ? (bytes / 2 ** 20).toFixed(1) : 'n/a');
/** The sample nearest `seconds`, or null when the run has none within 30 s of it. */
const at = (run, seconds) => {
  const best = run.samples.reduce((a, s) => (Math.abs(s.t - seconds) < Math.abs(a.t - seconds) ? s : a));
  return Math.abs(best.t - seconds) <= 30 ? best : null;
};

const out = [];
out.push('# Steady-peer memory soak', '');
const c = runs[0].config;
out.push(
  `Host \`${runs[0].host}\`, isolated loopback devnet, not a public network. ` +
  `${c.expectedPeers} peers per subject (${c.peers} gossiping peers and one block builder), ` +
  `target ${c.txRatePerSecond} tx/s, ${c.blockTimeSeconds} s block time, \`--cache-mb ${c.cacheMb}\`, ` +
  `${Math.round(c.durationSeconds / 60)} min per run. Peers and builder run binary ` +
  `\`${runs[0].peerBinary.binarySha256.slice(0, 12)}\` in every run.`,
  '',
  `Plateau rule, declared before the runs: over the final ${PLATEAU_CRITERIA.windowFraction * 100}% of the run ` +
  `(at least ${PLATEAU_CRITERIA.minWindowSeconds} s and ${PLATEAU_CRITERIA.minWindowSamples} samples), every sample has exactly ` +
  `the expected peer count, the least-squares slope of \`RssAnon\` is at most ` +
  `max(${PLATEAU_CRITERIA.slopeFloorMiBPerHour} MiB/h, ${PLATEAU_CRITERIA.maxSlopePctPerHour}% of the window mean per hour), ` +
  `and the last quarter's mean exceeds the third quarter's by at most ${PLATEAU_CRITERIA.maxLateDriftPct}%.`,
  '',
);

out.push('| Run | Subject binary (`/proc/<pid>/exe`) | Source | Env | Peers min..max | Blocks | Tx included | Tx/s |');
out.push('|---|---|---|---|---:|---:|---:|---:|');
for (const r of runs) {
  const last = r.samples[r.samples.length - 1];
  const env = Object.entries(r.config.subjectEnv || {}).map(([k, v]) => `${k}=${v}`).join(' ') || 'none';
  const peers = r.samples.map((s) => s.peers);
  out.push(
    `| ${r.label} | \`${r.subject.procExeSha256.slice(0, 12)}\` | ${r.subject.commit || 'n/a'} | ${env} | ` +
    `${Math.min(...peers)}..${Math.max(...peers)} | ${last.blocks} | ${last.txIncluded} | ${(last.txIncluded / last.t).toFixed(1)} |`,
  );
}
out.push('');

const marks = [0, 600, 1200, 1800, 2400, 3000, 3600].filter((m) => m <= runs[0].config.durationSeconds);
out.push(`| \`RssAnon\` MiB at | ${marks.map((m) => `${m / 60} min`).join(' | ')} |`);
out.push(`|---|${marks.map(() => '---:').join('|')}|`);
for (const r of runs) out.push(`| ${r.label} | ${marks.map((m) => at(r, m)?.rssAnonMiB.toFixed(0) ?? 'n/a').join(' | ')} |`);
out.push('');

out.push('| Run | Window mean MiB | Slope MiB/h | Limit MiB/h | Late drift % | Peers steady | Plateau |');
out.push('|---|---:|---:|---:|---:|---|---|');
for (const r of runs) {
  const p = evaluatePlateau(r.samples, r.config.expectedPeers);
  out.push(
    `| ${r.label} | ${p.windowMeanMiB} | ${p.slopeMiBPerHour} | ${p.slopeLimitMiBPerHour} | ${p.lateDriftPct} | ` +
    `${p.peersSteady ? 'yes' : 'no'} | ${p.plateau ? '**yes**' : `**no**: ${p.failures.join('; ')}`} |`,
  );
}
out.push('');

const accounted = runs.filter((r) => r.samples.some((s) => s.metrics?.zevm_heap_live_bytes !== undefined));
if (accounted.length > 0) {
  out.push('Heap accounting at the last sample (`ZEVM_HEAP_ACCOUNTING=1`). "Retained" is `RssAnon` minus live heap bytes:');
  out.push('memory the process holds that no live allocation accounts for (allocator free lists, thread stacks).', '');
  out.push('| Run | `RssAnon` MiB | Heap live MiB | Small live MiB | Small, rounded to class MiB | Retained MiB | LSM cache MiB | Threads |');
  out.push('|---|---:|---:|---:|---:|---:|---:|---:|');
  for (const r of accounted) {
    const s = [...r.samples].reverse().find((x) => x.metrics?.zevm_heap_live_bytes !== undefined);
    const m = s.metrics;
    const lsm = Object.entries(m).find(([k]) => /lsm.*used_bytes/.test(k))?.[1];
    out.push(
      `| ${r.label} | ${s.rssAnonMiB.toFixed(1)} | ${mib(m.zevm_heap_live_bytes)} | ${mib(m.zevm_heap_small_live_bytes)} | ` +
      `${mib(m.zevm_heap_small_class_live_bytes)} | ${(s.rssAnonMiB - m.zevm_heap_live_bytes / 2 ** 20).toFixed(1)} | ${mib(lsm)} | ${s.threads} |`,
    );
  }
  out.push('');
  out.push('| Heap live MiB at | ' + marks.map((m) => `${m / 60} min`).join(' | ') + ' |');
  out.push(`|---|${marks.map(() => '---:').join('|')}|`);
  for (const r of accounted) {
    out.push(`| ${r.label} | ${marks.map((m) => mib(at(r, m)?.metrics?.zevm_heap_live_bytes)).join(' | ')} |`);
  }
  out.push('');
}
console.log(out.join('\n'));
