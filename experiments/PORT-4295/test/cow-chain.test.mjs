// ZEVM_COW_HOST=<zevm-cow-host> ZEVM_JS=<@evmts/zevm/src/index.js> node --test test/
import assert from 'node:assert/strict'
import { spawn } from 'node:child_process'
import { readFileSync } from 'node:fs'
import { createRequire } from 'node:module'
import net from 'node:net'
import { test } from 'node:test'
import { setTimeout as sleep } from 'node:timers/promises'
import { pathToFileURL } from 'node:url'
import { LEDGER, SPINNER, SPINNER_CODE, isolatedTest, runAsync, runSync, setup } from '../bench/workload.mjs'
import { CowChain } from '../src/cow-chain.mjs'

const hostPath = process.env.ZEVM_COW_HOST
const zevmJs = process.env.ZEVM_JS
const addonPath = process.env.ZEVM_ADDON ?? createRequire(pathToFileURL(zevmJs)).resolve('@evmts/zevm-linux-x64-gnu')
const { NativeNode } = await import(pathToFileURL(zevmJs).href)
const A = '0x' + '11'.repeat(20)
const open = async (t, config) => {
  const chain = await CowChain.create({ hostPath, addonPath, config })
  t.after(() => chain.close())
  return chain
}
const balance = (c) => c.call('eth_getBalance', [A, 'latest'])
const alive = (pid) => { try { process.kill(pid, 0); return true } catch { return false } }
async function gone(pid, ms) {
  const end = performance.now() + ms
  while (alive(pid) && performance.now() < end) await sleep(10)
  return !alive(pid)
}
// Raises the gas cap so SPINNER_CODE runs far longer than any test waits.
const ENDLESS = [{ to: SPINNER, gas: '0xffffffffffff' }, 'latest']
async function armSpinner(c) {
  await c.call('anvil_setBlockGasLimit', ['0xffffffffffffff'])
  await c.call('anvil_setCode', [SPINNER, SPINNER_CODE])
}

test('raw replies match the in-process node byte for byte', async (t) => {
  const chain = await open(t, { chain_id: 1234 })
  const node = new NativeNode({ chainId: 1234 })
  t.after(() => node.close())
  const requests = [
    '{"jsonrpc":"2.0","id":1,"method":"eth_chainId"}',
    '{"jsonrpc":"2.0","id":"\u00e9\u4e16","method":"eth_accounts","params":[]}',
    '{"jsonrpc":"2.0","id":2,"method":"missing_method","params":[]}',
    '{',
    '{"jsonrpc":"2.0","method":"anvil_setBalance","params":["' + A + '","0x3"]}',
    '[{"jsonrpc":"2.0","id":3,"method":"eth_getBalance","params":["' + A + '","latest"]},{"jsonrpc":"2.0","id":4,"method":"eth_blockNumber"}]',
    '{"jsonrpc":"2.0","id":5,"method":"anvil_dumpState","params":[]}',
  ]
  for (const request of requests) assert.equal(await chain.rpc(request), node.rpc(request), request)
})

test('parent, siblings and grandchildren are live at once and isolated', async (t) => {
  const root = await open(t)
  await root.call('anvil_setBalance', [A, '0x1'])
  const left = await root.branch()
  const right = await root.branch()
  await left.call('anvil_setBalance', [A, '0x2'])
  const leaf = await left.branch()
  await Promise.all([
    root.call('anvil_setBalance', [A, '0x10']), left.call('anvil_setBalance', [A, '0x20']),
    leaf.call('anvil_setBalance', [A, '0x30']),
  ])
  assert.deepEqual(await Promise.all([root, left, right, leaf].map(balance)), ['0x10', '0x20', '0x1', '0x30'])
  assert.equal(new Set([root, left, right, leaf].map((c) => c.pid)).size, 4)
})

test('a branch reflects requests queued before it and none after', async (t) => {
  const root = await open(t)
  const sent = [root.call('anvil_setBalance', [A, '0x7']), root.branch(), root.call('anvil_setBalance', [A, '0x8'])]
  const [, branch] = await Promise.all(sent)
  assert.equal(await balance(branch), '0x7')
  assert.equal(await balance(root), '0x8')
})

test('branches outlive the root and can still branch', async (t) => {
  const root = await CowChain.create({ hostPath, addonPath })
  await root.call('anvil_setBalance', [A, '0x5'])
  const child = await root.branch()
  t.after(() => child.close())
  root.close()
  assert.ok(await gone(root.pid, 2000))
  await assert.rejects(root.call('eth_chainId'), { code: 'GONE' })
  const grandchild = await child.branch()
  t.after(() => grandchild.close())
  assert.equal(await balance(grandchild), '0x5')
})

test('block hashes equal the in-process node, for every branch', async (t) => {
  const slots = 3000
  const root = await open(t)
  await runAsync(root, setup(slots))
  const results = await root.each([0, 1, 2, 3, 4, 5, 6, 7], (b, i) => runAsync(b, isolatedTest(slots, i)), { lanes: 3 })
  for (const [i, { value }] of results.entries()) {
    const node = new NativeNode({})
    runSync(node, setup(slots))
    assert.equal(value, runSync(node, isolatedTest(slots, i)))
    node.close()
  }
  assert.equal(BigInt(await root.call('eth_getStorageAt', [LEDGER, '0x' + (slots + 9).toString(16), 'latest'])), 0n)
})

test('a deadline stops an endless eth_call; parent and siblings carry on', async (t) => {
  const root = await open(t)
  await armSpinner(root)
  const [stuck, sibling] = [await root.branch(), await root.branch()]
  const start = performance.now()
  await assert.rejects(stuck.call('eth_call', ENDLESS, { timeoutMs: 200 }), { code: 'DEADLINE' })
  const took = performance.now() - start
  assert.ok(took >= 199 && took < 1000, `${took} ms`)
  assert.ok(await gone(stuck.pid, 1000))
  assert.equal(await sibling.call('eth_chainId'), '0x7a69')
  assert.equal(await root.call('eth_chainId'), '0x7a69')
})

test('a request that finishes in time is unaffected by its deadline', async (t) => {
  const root = await open(t)
  for (let i = 0; i < 50; i++) await root.call('eth_chainId', [], { timeoutMs: 1000 })
  await sleep(1100)
  assert.equal(await root.call('eth_chainId'), '0x7a69')
})

test('a crashed branch rejects only its own callers', async (t) => {
  const root = await open(t)
  await armSpinner(root)
  const branch = await root.branch()
  const running = branch.call('eth_call', ENDLESS)
  setTimeout(() => process.kill(branch.pid, 'SIGSEGV'), 50)
  await assert.rejects(running, { code: 'GONE' })
  assert.equal(await root.call('eth_chainId'), '0x7a69')
})

test('no chain process survives its client, even mid-loop', async () => {
  const script = `
    import { CowChain } from ${JSON.stringify(new URL('../src/cow-chain.mjs', import.meta.url).href)}
    const c = await CowChain.create({ hostPath: ${JSON.stringify(hostPath)}, addonPath: ${JSON.stringify(addonPath)} })
    await c.call('anvil_setBlockGasLimit', ['0xffffffffffffff'])
    await c.call('anvil_setCode', ['${SPINNER}', '${SPINNER_CODE}'])
    const idle = await c.branch(), busy = await c.branch()
    busy.call('eth_call', ${JSON.stringify(ENDLESS)})
    console.log(JSON.stringify([c.pid, idle.pid, busy.pid]))
    setInterval(() => {}, 1000)`
  const client = spawn(process.execPath, ['--input-type=module', '-e', script], { stdio: ['ignore', 'pipe', 'inherit'] })
  const pids = JSON.parse(await new Promise((resolve) => client.stdout.once('data', resolve)))
  await sleep(100)
  assert.ok(pids.every(alive))
  client.kill('SIGKILL')
  for (const pid of pids) assert.ok(await gone(pid, 3000), `pid ${pid} leaked`)
})

test('refuses to branch while the node owns other threads', async (t) => {
  const root = await open(t)
  await root.call('evm_setIntervalMining', [1])
  await assert.rejects(root.branch(), { code: 'REFUSED', message: /threads/ })
  await root.call('evm_setIntervalMining', [0])
  assert.equal(await (await root.branch()).call('eth_chainId'), '0x7a69')
})

test('start-up failures are reported', async () => {
  await assert.rejects(CowChain.create({ hostPath, addonPath: '/nonexistent.node' }), { code: 'START', message: /cannot load addon/ })
  await assert.rejects(CowChain.create({ hostPath: '/nonexistent', addonPath }), { code: 'START' })
  await assert.rejects(CowChain.create({ hostPath, addonPath, config: { chain_id: 'x' } }), { code: 'START', message: /rejected the config/ })
  await assert.rejects(CowChain.create({ hostPath, addonPath, config: { datadir: '/x' } }), { code: 'START', message: /datadir/ })
})

test('a connection without the token is dropped', async (t) => {
  const root = await open(t)
  const env = readFileSync(`/proc/net/unix`, 'utf8').match(new RegExp(`@(zevm-cow-${process.pid}-[0-9a-f]+)`))
  const socket = net.connect(`\0${env[1]}`)
  socket.write(Buffer.from([8, 0, 0, 0, 72, 1, 0, 0, 0, 98, 97, 100, 33]))
  await new Promise((resolve) => socket.once('close', resolve))
  assert.equal(await root.call('eth_chainId'), '0x7a69')
})

test('control: today worker.terminate() cannot stop an endless call', async () => {
  const script = `
    import { Worker } from 'node:worker_threads'
    const w = new Worker(\`
      import('node:worker_threads').then(async ({ parentPort, workerData }) => {
        const { NativeNode } = await import(workerData)
        const n = new NativeNode({})
        const call = (method, params) => n.rpc(JSON.stringify({ jsonrpc: '2.0', id: 1, method, params }))
        call('anvil_setBlockGasLimit', ['0xffffffffffffff'])
        call('anvil_setCode', ['${SPINNER}', '${SPINNER_CODE}'])
        parentPort.postMessage('spinning')
        call('eth_call', ${JSON.stringify(ENDLESS)})
      })\`, { eval: true, workerData: ${JSON.stringify(pathToFileURL(zevmJs).href)} })
    w.once('message', () => setTimeout(async () => {
      const stopped = await Promise.race([w.terminate().then(() => true), new Promise((r) => setTimeout(r, 2000, false))])
      console.log(stopped)
      process.kill(process.pid, 'SIGKILL')
    }, 100))`
  const child = spawn(process.execPath, ['--input-type=module', '-e', script], { stdio: ['ignore', 'pipe', 'inherit'] })
  assert.equal(String(await new Promise((resolve) => {
    child.stdout.once('data', resolve)
    child.once('exit', () => resolve('exited early'))
  })).trim(), 'false')
})
