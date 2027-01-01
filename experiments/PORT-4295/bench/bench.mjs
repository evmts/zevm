// node bench/bench.mjs --host <zevm-cow-host> --zevm <path to @evmts/zevm/src/index.js>
//   [--slots 1000,50000,200000] [--tests 64] [--lanes 4] [--rounds 3] [--spin-gas 0]
// Every contender gets a fresh child process per round, in rotating order.
import { readFileSync, readdirSync } from 'node:fs'
import { spawnSync } from 'node:child_process'
import { createRequire } from 'node:module'
import { cpus } from 'node:os'
import { fileURLToPath, pathToFileURL } from 'node:url'
import { parseArgs } from 'node:util'
import { Worker } from 'node:worker_threads'
import { CowChain } from '../src/cow-chain.mjs'
import { isolatedTest, runAsync, runSync, setup } from './workload.mjs'

const { values: opt } = parseArgs({ options: {
  host: { type: 'string' }, zevm: { type: 'string' }, slots: { type: 'string', default: '1000,50000,200000' },
  tests: { type: 'string', default: '64' }, lanes: { type: 'string', default: '4' },
  rounds: { type: 'string', default: '3' }, 'spin-gas': { type: 'string', default: '0' },
  one: { type: 'string' },
} })
const tests = Number(opt.tests)
const spinGas = Number(opt['spin-gas'])
const zevm = pathToFileURL(opt.zevm).href
const range = Array.from({ length: tests }, (_, i) => i)

/** Unshared-weighted resident bytes of this process and all descendants. */
function pssMb() {
  const children = new Map()
  for (const pid of readdirSync('/proc').filter((d) => /^\d+$/.test(d))) {
    try {
      const ppid = readFileSync(`/proc/${pid}/stat`, 'utf8').split(') ')[1].split(' ')[1]
      children.set(ppid, [...(children.get(ppid) ?? []), pid])
    } catch {} // the process exited while we looked
  }
  let kb = 0
  const visit = (pid) => {
    try { kb += Number(/^Pss:\s+(\d+)/m.exec(readFileSync(`/proc/${pid}/smaps_rollup`, 'utf8'))[1]) } catch {}
    for (const child of children.get(pid) ?? []) visit(child)
  }
  visit(String(process.pid))
  return kb / 1024
}

const contenders = {
  // Today, one live state per node: isolate by rewinding.
  async 'snapshot-revert'(slots) {
    const { NativeNode } = await import(zevm)
    const node = new NativeNode({})
    const t0 = performance.now()
    runSync(node, setup(slots))
    const t1 = performance.now()
    const call = (method, params) => runSync(node, (function* () { return yield [method, params] })())
    const hashes = range.map((i) => {
      const id = call('evm_snapshot', [])
      const hash = runSync(node, isolatedTest(slots, i, spinGas))
      if (call('evm_revert', [id]) !== true) throw new Error('revert failed')
      return hash
    })
    return { setup: t1 - t0, run: performance.now() - t1, mb: pssMb(), hashes }
  },
  async 'worker-replicas'(slots, lanes) {
    const t0 = performance.now()
    const workers = Array.from({ length: lanes }, () =>
      new Worker(new URL('./replica-worker.mjs', import.meta.url), { workerData: { zevm, slots, spinGas } }))
    const next = (w) => new Promise((resolve, reject) => { w.once('message', resolve); w.once('error', reject) })
    await Promise.all(workers.map(next))
    const t1 = performance.now()
    const hashes = []
    await Promise.all(workers.map(async (w, lane) => {
      const reply = next(w)
      w.postMessage(range.filter((i) => i % lanes === lane))
      for (const [i, hash] of await reply) hashes[i] = hash
    }))
    const run = performance.now() - t1
    const mb = pssMb()
    await Promise.all(workers.map((w) => w.terminate()))
    return { setup: t1 - t0, run, mb, hashes }
  },
  async cow(slots, lanes) {
    const addonPath = createRequire(zevm).resolve('@evmts/zevm-linux-x64-gnu')
    const t0 = performance.now()
    const chain = await CowChain.create({ hostPath: opt.host, addonPath })
    await runAsync(chain, setup(slots))
    const t1 = performance.now()
    const results = await chain.each(range, (branch, i) => runAsync(branch, isolatedTest(slots, i, spinGas)), { lanes })
    const run = performance.now() - t1
    // Memory with `lanes` branches alive after one test each: the steady state of a run.
    const live = await Promise.all(range.slice(0, lanes).map(() => chain.branch()))
    await Promise.all(live.map((b, i) => runAsync(b, isolatedTest(slots, i, spinGas))))
    const mb = pssMb()
    for (const b of [...live, chain]) b.close()
    return { setup: t1 - t0, run, mb, hashes: results.map((r) => { if (r.reason) throw r.reason; return r.value }) }
  },
}

if (opt.one) {
  const [name, slots, lanes] = JSON.parse(opt.one)
  console.log(JSON.stringify(await contenders[name](slots, lanes)))
  process.exit(0)
}

const median = (xs) => xs.toSorted((a, b) => a - b)[Math.floor(xs.length / 2)]
const lanes = Number(opt.lanes)
const plan = [['snapshot-revert', 1], ['worker-replicas', lanes], ['cow', 1], ['cow', lanes]]
console.log(`node ${process.version}, ${cpus()[0].model} x${cpus().length}, ${tests} tests, ${opt.rounds} rounds, spin gas ${spinGas}`)
console.log('| slots | contender | setup ms | run ms (min-max) | ms/test | total ms | PSS MB |\n|--|--|--|--|--|--|--|')
for (const slots of opt.slots.split(',').map(Number)) {
  const samples = plan.map(() => [])
  let expected
  for (let round = 0; round < Number(opt.rounds); round++) {
    for (let k = 0; k < plan.length; k++) {
      const at = (k + round) % plan.length
      const [name, n] = plan[at]
      const child = spawnSync(process.execPath, [fileURLToPath(import.meta.url), ...process.argv.slice(2), '--one', JSON.stringify([name, slots, n])],
        { encoding: 'utf8', maxBuffer: 1 << 28 })
      if (child.status !== 0) throw new Error(`${name}: ${child.stderr}`)
      const sample = JSON.parse(child.stdout)
      const hashes = sample.hashes.join()
      expected ??= hashes
      if (hashes !== expected) throw new Error(`${name}/${n} produced different blocks`)
      if (new Set(sample.hashes).size !== tests) throw new Error('tests did not produce distinct blocks')
      samples[at].push(sample)
    }
  }
  plan.forEach(([name, n], at) => {
    const pick = (field) => median(samples[at].map((s) => s[field]))
    const runs = samples[at].map((s) => s.run)
    const total = median(samples[at].map((s) => s.setup + s.run))
    console.log(`| ${slots} | ${name} x${n} | ${pick('setup').toFixed(0)} | ${pick('run').toFixed(0)} (${Math.min(...runs).toFixed(0)}-${Math.max(...runs).toFixed(0)}) | ${(pick('run') / tests).toFixed(2)} | ${total.toFixed(0)} | ${pick('mb').toFixed(0)} |`)
  })
  console.log(`| ${slots} | all block hashes equal across contenders and rounds | | | | | |`)
}
