/**
 * Ordered block replay with an optional fixed arrival interval, and the
 * latency summary for it (`chain_1000_bench.mjs --arrival-ms=N`).
 *
 * Unpaced replay sends a block only after the previous one finished, so a stall
 * delays every later send and shows up as one slow block (coordinated
 * omission). With an interval, block `i` is due at `epoch + i * arrivalMs`
 * whatever the client does. Blocks depend on their parent, so they still run
 * one at a time and in order: a late block waits, and that wait is measured.
 */

/** Node clamps longer timers to 1 ms. */
const MAX_TIMER_MS = 2 ** 31 - 1;

/** Parses `--arrival-ms`. An absent flag is `null`, which means unpaced. */
export function parseArrivalMs(raw) {
  if (raw === undefined) return null;
  const ms = /^\d+(\.\d+)?$/.test(raw) ? Number(raw) : NaN;
  if (!Number.isFinite(ms) || ms <= 0) {
    throw new Error(`--arrival-ms must be a positive, finite decimal number of milliseconds, got "${raw}"`);
  }
  return ms;
}

/**
 * Runs `execute(block, i)` then `afterBlock(block, i, result)` for every block,
 * strictly in order and never concurrently. A rejection from either stops the
 * replay.
 *
 * With `arrivalMs === null` it never reads the clock or sleeps, and returns
 * `null`. Otherwise it returns one record per block, in ms since the epoch.
 * `now` must be monotonic.
 */
export async function replayInOrder(blocks, {
  arrivalMs = null,
  execute,
  afterBlock,
  now = () => performance.now(),
  sleep = (ms) => new Promise((r) => setTimeout(r, Math.min(ms, MAX_TIMER_MS))),
}) {
  const paced = arrivalMs !== null;
  const records = [];
  const epoch = paced ? now() : 0;
  for (let i = 0; i < blocks.length; i++) {
    if (!paced) {
      await afterBlock(blocks[i], i, await execute(blocks[i], i));
      continue;
    }
    const scheduled = i * arrivalMs;
    // Timers can fire early, so check the clock again after every sleep.
    for (let wait = scheduled - (now() - epoch); wait > 0; wait = scheduled - (now() - epoch)) {
      await sleep(wait);
    }
    const start = now() - epoch;
    const result = await execute(blocks[i], i);
    const end = now() - epoch;
    await afterBlock(blocks[i], i, result);
    records.push({ scheduled, start, end, harnessMs: now() - epoch - end });
  }
  return paced ? records : null;
}

export function percentile(sorted, p) {
  if (!sorted.length) return 0;
  const idx = Math.min(sorted.length - 1, Math.floor(sorted.length * p));
  return sorted[idx];
}

const round = (x) => Number(x.toFixed(3));
const sum = (xs) => xs.reduce((a, b) => a + b, 0);

function distribution(values) {
  const sorted = [...values].sort((a, b) => a - b);
  return {
    p50: round(percentile(sorted, 0.5)),
    p95: round(percentile(sorted, 0.95)),
    p99: round(percentile(sorted, 0.99)),
    max: round(percentile(sorted, 1)),
  };
}

/** Summarizes the records of a non-empty paced replay. README.md defines each field. */
export function summarizeArrivals(arrivalMs, records, { totalGas, fcuMs }) {
  const latency = records.map((r) => r.end - r.scheduled);
  const startLag = records.map((r) => r.start - r.scheduled);
  const harnessStartDelay = records.map((r, i) => r.start - Math.max(r.scheduled, i > 0 ? records[i - 1].end : 0));
  const missed = latency.filter((ms) => ms > arrivalMs).length;
  // Ending at the last completion alone would drop the last slot's idle time
  // and report a client that keeps up as faster than the offered rate.
  const scheduleMs = records.length * arrivalMs;
  const windowMs = Math.max(scheduleMs, records[records.length - 1].end);
  return {
    mode: 'fixed-arrival-serialized',
    arrivalMs,
    offeredBlocksPerSec: round(1000 / arrivalMs),
    deliveredBlocksPerSec: round((records.length * 1000) / windowMs),
    deliveredMgasPerSec: round(totalGas / (windowMs * 1000)),
    rateWindowSec: round(windowMs / 1000),
    serviceUtilization: round(sum(records.map((r) => r.end - r.start)) / scheduleMs),
    arrivalToCompletionMs: distribution(latency),
    startLagMs: { ...distribution(startLag), final: round(startLag[startLag.length - 1]) },
    missedDeadlines: { deadlineMs: arrivalMs, count: missed, pct: round((missed / records.length) * 100) },
    fcuMs: distribution(fcuMs),
    harnessStartDelayMs: distribution(harnessStartDelay),
    harnessWorkMs: round(sum(records.map((r) => r.harnessMs))),
    otherRatesBasis: 'service time only: every rate outside this object excludes idle and queueing time',
  };
}
