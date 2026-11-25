#!/usr/bin/env node
// Pure EVM Engine Head-to-Head Benchmark:
// Compares revme (revm), ZEVM (guillotine-mini), and Guillotine (full tailcall+fusion)
// on the industry-standard canonical EVM workloads (snailtracer, transfer, analysis, burntpix).

import { execFileSync } from 'node:child_process';
import fs from 'node:fs';
import path from 'node:path';

const ROOT = path.resolve(path.dirname(new URL(import.meta.url).pathname), '../..');
const GUILLOTINE = path.resolve(ROOT, '../guillotine');

function runCmd(cmd, args, cwd = ROOT) {
  return execFileSync(cmd, args, { cwd, encoding: 'utf8', stdio: ['ignore', 'pipe', 'pipe'] });
}

console.log('=== 1. revme (Rust revm) Canonical Benchmarks ===');
for (const name of ['snailtracer', 'transfer', 'analysis']) {
  try {
    const out = runCmd('revme', ['bench', name, '-w', '1', '-m', '2', '-s', '15']);
    const timeLine = out.split('\n').find((l) => l.includes('time:')) || out.trim().split('\n').slice(-2).join(' ');
    console.log(`  revme/${name.padEnd(14)}: ${timeLine.trim()}`);
  } catch (e) {
    console.log(`  revme/${name.padEnd(14)}: ERROR ${e.message.slice(0, 120)}`);
  }
}

console.log('\n=== 2. Guillotine (full Zig EVM) Canonical Benchmarks ===');
if (fs.existsSync(path.join(GUILLOTINE, 'bench/build.zig'))) {
  try {
    const out = runCmd('mise', ['exec', '--', 'zig', 'build', '--build-file', 'bench/build.zig', 'bench', '--', '--filter', 'snailtracer', '--iterations', '5', '--warmup', '1'], GUILLOTINE);
    console.log(out.trim());
  } catch (e) {
    console.log('  guillotine/snailtracer error:', (e.stderr || e.message).slice(0, 300));
  }
}

console.log('\n=== 3. ZEVM (guillotine-mini) EVM Execution Benchmarks ===');
try {
  const out = runCmd('zig', ['build', 'bench-evm-exec', '-Doptimize=ReleaseFast', '--', '--filter', 'evm/']);
  console.log(out.trim());
} catch (e) {
  console.log('  zevm/bench-evm-exec error:', (e.stderr || e.message).slice(0, 300));
}
