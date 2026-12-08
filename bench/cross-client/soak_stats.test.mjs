import assert from 'node:assert/strict';
import test from 'node:test';
import { evaluatePlateau, parseProcStatus, parsePrometheus, slope } from './soak_stats.mjs';

/** One sample every 10 s for `seconds`, `rssAnonMiB = f(t)`. */
function series(seconds, f, peers = 40) {
  const rows = [];
  for (let t = 0; t <= seconds; t += 10) rows.push({ t, peers: typeof peers === 'function' ? peers(t) : peers, rssAnonMiB: f(t) });
  return rows;
}

test('parseProcStatus reads the memory split and thread count', () => {
  const text = [
    'Name:\tzevm', 'VmHWM:\t 2097152 kB', 'VmRSS:\t 1048576 kB', 'RssAnon:\t  524288 kB',
    'RssFile:\t  262144 kB', 'RssShmem:\t       0 kB', 'Threads:\t57', '',
  ].join('\n');
  assert.deepEqual(parseProcStatus(text), {
    vmHwmMiB: 2048, vmRssMiB: 1024, rssAnonMiB: 512, rssFileMiB: 256, rssShmemMiB: 0, threads: 57,
  });
  assert.throws(() => parseProcStatus('VmRSS:\t 10 kB\n'), /no rssAnonMiB/);
});

test('parsePrometheus keeps matching unlabelled samples only', () => {
  const text = '# HELP x\nzevm_heap_live_bytes 1234\nzevm_other 5\nzevm_heap_x{a="b"} 7\nzevm_heap_bad NaN\n';
  assert.deepEqual(parsePrometheus(text, /^zevm_heap_/), { zevm_heap_live_bytes: 1234 });
});

test('slope is the least-squares gradient', () => {
  assert.equal(slope([0, 1, 2, 3], [5, 7, 9, 11]), 2);
  assert.equal(slope([1, 1], [3, 9]), 0);
});

test('a flat series after warm-up is a plateau', () => {
  const r = evaluatePlateau(series(3600, (t) => 400 + 200 * (1 - Math.exp(-t / 120)) + (t % 20 === 0 ? 0.3 : -0.3)), 40);
  assert.equal(r.plateau, true, r.failures.join('; '));
  assert.equal(r.peersSteady, true);
});

test('steady linear growth is not a plateau', () => {
  const r = evaluatePlateau(series(3600, (t) => 500 + (600 * t) / 3600), 40);
  assert.equal(r.plateau, false);
  assert.match(r.failures.join('; '), /slope 600\.0 MiB\/h/);
  assert.match(r.failures.join('; '), /late drift/);
});

test('an unsteady peer count fails even when memory is flat', () => {
  const r = evaluatePlateau(series(3600, () => 500, (t) => (t === 3000 ? 39 : 40)), 40);
  assert.equal(r.plateau, false);
  assert.deepEqual(r.failures, ['peer count not steady at 40 (min 39, max 40)']);
});

test('a short run cannot pass', () => {
  const r = evaluatePlateau(series(600, () => 500), 40);
  assert.equal(r.plateau, false);
  assert.match(r.failures.join('; '), /window 300s < 900s/);
  assert.equal(evaluatePlateau([], 40).plateau, false);
});

test('samples without the judged measure are ignored, not treated as zero', () => {
  const rows = series(3600, () => 500);
  rows.push({ t: 3601, peers: 40 });
  assert.equal(evaluatePlateau(rows, 40).plateau, true);
});
