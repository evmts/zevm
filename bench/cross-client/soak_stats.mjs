/**
 * Parsing and plateau criteria for memory soak runs (`peer_soak.mjs`) and for
 * the memory evidence a Mainnet proof may carry (`verify_mainnet_proof.mjs`).
 *
 * "Plateau" is decided on anonymous resident memory (`RssAnon`): heap, stacks
 * and allocator-retained pages. File-backed resident pages (`RssFile`) are page
 * cache the kernel reclaims under pressure, so they are reported, not judged.
 */

export const PLATEAU_CRITERIA = Object.freeze({
  measure: 'rssAnonMiB',
  /** The judged window is the final fraction of the run. */
  windowFraction: 0.5,
  minWindowSeconds: 900,
  minWindowSamples: 30,
  /** Every sample in the window must report the expected peer count ... */
  steadyPeers: true,
  /** ... or sit at most this share below it (0 = exactly equal). Never above it. */
  peerTolerancePct: 0,
  /** Least-squares slope over the window, as a share of the window mean per hour. */
  maxSlopePctPerHour: 2,
  /** Slopes below this are treated as flat whatever the mean is. */
  slopeFloorMiBPerHour: 8,
  /** mean(last quarter of the run) - mean(third quarter), as a share of the window mean. */
  maxLateDriftPct: 1,
});

const KIB_FIELDS = {
  VmRSS: 'vmRssMiB',
  VmHWM: 'vmHwmMiB',
  RssAnon: 'rssAnonMiB',
  RssFile: 'rssFileMiB',
  RssShmem: 'rssShmemMiB',
  VmData: 'vmDataMiB',
};

/** Parses `/proc/<pid>/status` text into MiB figures and the thread count. */
export function parseProcStatus(text) {
  const out = {};
  for (const line of text.split('\n')) {
    const m = /^(\w+):\s+(\d+)(?:\s+kB)?\s*$/.exec(line);
    if (!m) continue;
    if (KIB_FIELDS[m[1]]) out[KIB_FIELDS[m[1]]] = Math.round((Number(m[2]) / 1024) * 100) / 100;
    else if (m[1] === 'Threads') out.threads = Number(m[2]);
  }
  for (const key of ['vmRssMiB', 'rssAnonMiB', 'threads']) {
    if (!Number.isFinite(out[key])) throw new Error(`/proc status has no ${key}`);
  }
  return out;
}

/** Parses unlabelled Prometheus samples whose name matches `nameRe` into `{name: number}`. */
export function parsePrometheus(text, nameRe) {
  const out = {};
  for (const line of text.split('\n')) {
    const m = /^([a-zA-Z_:][a-zA-Z0-9_:]*)\s+(-?[0-9.eE+-]+)\s*$/.exec(line);
    if (m && nameRe.test(m[1]) && Number.isFinite(Number(m[2]))) out[m[1]] = Number(m[2]);
  }
  return out;
}

const mean = (xs) => xs.reduce((a, b) => a + b, 0) / xs.length;

/** Least-squares slope of `ys` over `xs`. */
export function slope(xs, ys) {
  const mx = mean(xs);
  const my = mean(ys);
  let num = 0;
  let den = 0;
  for (let i = 0; i < xs.length; i++) {
    num += (xs[i] - mx) * (ys[i] - my);
    den += (xs[i] - mx) ** 2;
  }
  return den === 0 ? 0 : num / den;
}

/**
 * Applies `criteria` to `samples` (`{t: seconds, peers, rssAnonMiB}`, any order).
 * Never throws on short or unsteady runs: those return `plateau: false` with the
 * failed rules listed, so a run cannot pass by omitting data.
 */
export function evaluatePlateau(samples, expectedPeers, criteria = PLATEAU_CRITERIA) {
  const rows = samples
    .filter((s) => Number.isFinite(s?.t) && Number.isFinite(s?.[criteria.measure]))
    .sort((a, b) => a.t - b.t);
  const failures = [];
  if (rows.length < 4) {
    return { plateau: false, failures: ['fewer than 4 usable samples'], summary: 'no data' };
  }
  const tEnd = rows[rows.length - 1].t;
  const tStart = rows[0].t;
  const windowStart = tEnd - (tEnd - tStart) * criteria.windowFraction;
  const win = rows.filter((s) => s.t >= windowStart);
  const windowSeconds = tEnd - win[0].t;
  if (windowSeconds < criteria.minWindowSeconds) failures.push(`window ${windowSeconds}s < ${criteria.minWindowSeconds}s`);
  if (win.length < criteria.minWindowSamples) failures.push(`window has ${win.length} samples < ${criteria.minWindowSamples}`);

  const peerCounts = win.map((s) => s.peers);
  const peersMin = Math.min(...peerCounts);
  const peersMax = Math.max(...peerCounts);
  const peersFloor = Math.ceil(expectedPeers * (1 - (criteria.peerTolerancePct ?? 0) / 100));
  const peersSteady = peerCounts.every((p) => Number.isFinite(p) && p >= peersFloor && p <= expectedPeers);
  if (criteria.steadyPeers && !peersSteady) {
    const want = peersFloor === expectedPeers ? `${expectedPeers}` : `${peersFloor}..${expectedPeers}`;
    failures.push(`peer count not steady at ${want} (min ${peersMin}, max ${peersMax})`);
  }

  const ys = win.map((s) => s[criteria.measure]);
  const windowMean = mean(ys);
  const slopePerHour = slope(win.map((s) => s.t), ys) * 3600;
  const slopeLimit = Math.max(criteria.slopeFloorMiBPerHour, (windowMean * criteria.maxSlopePctPerHour) / 100);
  if (slopePerHour > slopeLimit) {
    failures.push(`slope ${slopePerHour.toFixed(1)} MiB/h > limit ${slopeLimit.toFixed(1)} MiB/h`);
  }

  const span = tEnd - tStart;
  const q3 = rows.filter((s) => s.t >= tStart + span * 0.5 && s.t < tStart + span * 0.75).map((s) => s[criteria.measure]);
  const q4 = rows.filter((s) => s.t >= tStart + span * 0.75).map((s) => s[criteria.measure]);
  const lateDriftPct = q3.length && q4.length ? ((mean(q4) - mean(q3)) / windowMean) * 100 : NaN;
  if (!(lateDriftPct <= criteria.maxLateDriftPct)) {
    failures.push(`late drift ${Number.isFinite(lateDriftPct) ? lateDriftPct.toFixed(2) : 'n/a'}% > ${criteria.maxLateDriftPct}%`);
  }

  const round = (x) => Math.round(x * 100) / 100;
  const stats = {
    windowSeconds,
    windowSamples: win.length,
    peersMin,
    peersMax,
    peersSteady,
    windowMeanMiB: round(windowMean),
    slopeMiBPerHour: round(slopePerHour),
    slopeLimitMiBPerHour: round(slopeLimit),
    lateDriftPct: round(lateDriftPct),
    firstMiB: rows[0][criteria.measure],
    lastMiB: rows[rows.length - 1][criteria.measure],
  };
  return {
    plateau: failures.length === 0,
    failures,
    ...stats,
    summary:
      `${criteria.measure} ${stats.firstMiB} -> ${stats.lastMiB} MiB, window mean ${stats.windowMeanMiB} MiB, ` +
      `slope ${stats.slopeMiBPerHour} MiB/h (limit ${stats.slopeLimitMiBPerHour}), late drift ${stats.lateDriftPct}%, ` +
      `peers ${peersMin}..${peersMax}`,
  };
}
