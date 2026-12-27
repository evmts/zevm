import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import test from 'node:test';
import { fileURLToPath } from 'node:url';
import { parseArrivalMs, percentile, replayInOrder, summarizeArrivals } from './arrival_schedule.mjs';

/**
 * Replays `serviceMs.length` blocks on a fake clock that only moves when a block
 * executes, the harness works after a block, or the sleeper runs.
 */
async function replay(arrivalMs, serviceMs, { workMs = [], wake = (ms) => ms } = {}) {
  let t = 1000;
  let inFlight = 0;
  const sleeps = [];
  const events = [];
  const records = await replayInOrder(serviceMs.map((_, i) => `b${i}`), {
    arrivalMs,
    now: () => t,
    sleep: async (ms) => {
      sleeps.push(ms);
      t += wake(ms);
    },
    execute: async (block, i) => {
      assert.equal(inFlight++, 0, 'blocks must not overlap');
      events.push(`run ${block}`);
      await Promise.resolve();
      t += serviceMs[i];
      inFlight--;
      return `result ${i}`;
    },
    afterBlock: async (block, i, result) => {
      assert.equal(result, `result ${i}`);
      events.push(`after ${block}`);
      t += workMs[i] ?? 0;
    },
  });
  const summary = summarizeArrivals(arrivalMs, records, { totalGas: serviceMs.length * 2e6, fcuMs: serviceMs });
  return { records, summary, sleeps, events };
}

const starts = (r) => r.records.map((x) => x.start);
const latencies = (r) => r.records.map((x) => x.end - x.scheduled);

test('a client that keeps up starts every block on schedule', async () => {
  const r = await replay(20, [5, 5, 5, 5]);
  assert.deepEqual(starts(r), [0, 20, 40, 60]);
  assert.deepEqual(r.sleeps, [15, 15, 15]);
  assert.deepEqual(r.summary, {
    mode: 'fixed-arrival-serialized',
    arrivalMs: 20,
    offeredBlocksPerSec: 50,
    deliveredBlocksPerSec: 50,
    deliveredMgasPerSec: 100,
    rateWindowSec: 0.08,
    serviceUtilization: 0.25,
    arrivalToCompletionMs: { p50: 5, p95: 5, p99: 5, max: 5 },
    startLagMs: { p50: 0, p95: 0, p99: 0, max: 0, final: 0 },
    missedDeadlines: { deadlineMs: 20, count: 0, pct: 0 },
    fcuMs: { p50: 5, p95: 5, p99: 5, max: 5 },
    harnessStartDelayMs: { p50: 0, p95: 0, p99: 0, max: 0 },
    harnessWorkMs: 0,
    otherRatesBasis: 'service time only: every rate outside this object excludes idle and queueing time',
  });
});

test('one stall is charged to the blocks queued behind it, then the backlog drains', async () => {
  const r = await replay(20, [5, 70, 5, 5, 5, 5, 5]);
  assert.deepEqual(starts(r), [0, 20, 90, 95, 100, 105, 120]);
  assert.deepEqual(latencies(r), [5, 70, 55, 40, 25, 10, 5]);
  assert.deepEqual(r.sleeps, [15, 10], 'no sleep while behind, and back on the original grid afterwards');
  assert.deepEqual(r.events, [0, 1, 2, 3, 4, 5, 6].flatMap((i) => [`run b${i}`, `after b${i}`]));
  assert.deepEqual(r.summary.arrivalToCompletionMs, { p50: 25, p95: 70, p99: 70, max: 70 });
  assert.deepEqual(r.summary.startLagMs, { p50: 5, p95: 50, p99: 50, max: 50, final: 0 });
  assert.deepEqual(r.summary.missedDeadlines, { deadlineMs: 20, count: 4, pct: 57.143 });
  assert.equal(r.summary.deliveredBlocksPerSec, 50);
  assert.equal(r.summary.harnessStartDelayMs.max, 0, 'the lag is the client\'s, not the harness\'s');
});

test('sustained overload keeps every block, grows the lag and delivers less than offered', async () => {
  const r = await replay(20, new Array(10).fill(30));
  assert.equal(r.records.length, 10);
  assert.deepEqual(r.sleeps, []);
  assert.equal(r.summary.startLagMs.final, 90);
  assert.equal(r.summary.missedDeadlines.count, 10);
  assert.equal(r.summary.serviceUtilization, 1.5);
  assert.equal(r.summary.offeredBlocksPerSec, 50);
  assert.equal(r.summary.deliveredBlocksPerSec, 33.333);
});

test('finishing exactly at the deadline is not a miss', async () => {
  const r = await replay(20, [20, 20, 20]);
  assert.deepEqual(starts(r), [0, 20, 40]);
  assert.equal(r.summary.missedDeadlines.count, 0);
});

test('an early timer never starts a block early and a late one does not shift the schedule', async () => {
  const early = await replay(20, [5, 5], { wake: (ms) => (ms > 1 ? ms - 1 : ms) });
  assert.deepEqual(early.sleeps, [15, 1]);
  assert.deepEqual(starts(early), [0, 20]);

  const late = await replay(20, [5, 5, 5], { wake: (ms) => ms + 2 });
  assert.deepEqual(starts(late), [0, 22, 42]);
  assert.equal(late.summary.harnessStartDelayMs.max, 2);
});

test('checkpoint work does not pause the schedule and is reported as harness time', async () => {
  const r = await replay(20, [5, 5, 5], { workMs: [50] });
  assert.deepEqual(starts(r), [0, 55, 60]);
  assert.equal(r.summary.startLagMs.max, 35);
  assert.equal(r.summary.harnessStartDelayMs.max, 35);
  assert.equal(r.summary.harnessWorkMs, 50);
});

test('without an interval, replay never touches the clock or the sleeper', async () => {
  const forbidden = () => assert.fail('unpaced replay used the clock or sleeper');
  const events = [];
  const records = await replayInOrder(['a', 'b'], {
    arrivalMs: parseArrivalMs(undefined),
    now: forbidden,
    sleep: forbidden,
    execute: async (block) => {
      events.push(`run ${block}`);
      return block.toUpperCase();
    },
    afterBlock: async (_, i, result) => events.push(`after ${i} ${result}`),
  });
  assert.equal(records, null);
  assert.deepEqual(events, ['run a', 'after 0 A', 'run b', 'after 1 B']);
});

test('a failed consensus gate stops the replay in both modes', async () => {
  for (const arrivalMs of [null, 20]) {
    for (const failing of ['execute', 'afterBlock']) {
      let t = 0;
      const ran = [];
      const failAtB = (name) => async (block) => {
        if (name === 'execute') ran.push(block);
        if (name === failing && block === 'b') throw new Error('INVALID');
      };
      await assert.rejects(replayInOrder(['a', 'b', 'c'], {
        arrivalMs,
        now: () => t,
        sleep: async (ms) => { t += ms; },
        execute: failAtB('execute'),
        afterBlock: failAtB('afterBlock'),
      }), /INVALID/);
      assert.deepEqual(ran, ['a', 'b']);
    }
  }
});

test('parseArrivalMs accepts positive decimals only', () => {
  assert.equal(parseArrivalMs(undefined), null);
  assert.equal(parseArrivalMs('20'), 20);
  assert.equal(parseArrivalMs('2.5'), 2.5);
  for (const bad of ['true', '', '0', '0.0', '-5', 'NaN', 'Infinity', '20ms', ' 20', '0x10', '9'.repeat(400)]) {
    assert.throws(() => parseArrivalMs(bad), /--arrival-ms must be/, `accepted "${bad}"`);
  }
});

test('percentile keeps the floor(n * p) index the published results use', () => {
  const sorted = Array.from({ length: 100 }, (_, i) => i);
  assert.deepEqual([0.5, 0.95, 0.99, 1].map((p) => percentile(sorted, p)), [50, 95, 99, 99]);
  assert.equal(percentile([], 0.5), 0);
});

test('the benchmark rejects bad arrival flags before it starts anything', () => {
  const bench = fileURLToPath(new URL('./chain_1000_bench.mjs', import.meta.url));
  for (const [flags, message] of [
    [['--arrival-ms=0'], /--arrival-ms must be/],
    [['--arrival-ms'], /--arrival-ms must be/],
    [['--arrival-ms=20', '--crash-recovery=true'], /--arrival-ms only applies to/],
    [['--arrival-ms=20', '--seal-only=true'], /--arrival-ms only applies to/],
  ]) {
    // An empty PATH keeps a regression here from finding a container runtime.
    const run = spawnSync(process.execPath, [bench, ...flags], { encoding: 'utf8', env: { PATH: '' }, timeout: 20_000 });
    assert.equal(run.status, 1, run.stderr);
    assert.match(run.stderr, message);
    assert.equal(run.stdout, '');
  }
});
