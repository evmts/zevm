import assert from 'node:assert/strict'
import { spawnSync } from 'node:child_process'
import { mkdtempSync, readFileSync, writeFileSync } from 'node:fs'
import { createRequire } from 'node:module'
import { tmpdir } from 'node:os'
import { join } from 'node:path'
import { test } from 'node:test'
import { pathToFileURL } from 'node:url'
import { glibcFloor, pretendMissing, versionNeeds, weaken } from '../tools/glibc-floor.mjs'

const addonPath = process.env.ZEVM_ADDON ?? createRequire(pathToFileURL(process.env.ZEVM_JS)).resolve('@evmts/zevm-linux-x64-gnu')
const addon = readFileSync(addonPath)
const file = join(mkdtempSync(join(tmpdir(), 'zevm-floor-')), 'zevm.node')
// Loads the addon, mines a block that writes state, reads it back.
function run(elf, env = {}) {
  writeFileSync(file, elf)
  return spawnSync(process.execPath, ['-e', `
    const z = require(${JSON.stringify(file)}), n = z.nodeCreate('{}')
    const rpc = (method, ...params) => JSON.parse(z.nodeRpc(n, JSON.stringify({ jsonrpc: '2.0', id: 1, method, params }))).result
    const [from] = rpc('eth_accounts')
    const to = rpc('eth_getTransactionReceipt', rpc('eth_sendTransaction', { from, data: '0x600a600c600039600a6000f3602a60005260206000f3' })).contractAddress
    console.log(Number(rpc('eth_call', { to }, 'latest')))`], { encoding: 'utf8', env: { ...process.env, ...env } })
}

test('published addon needs a newer glibc than Node 22 supports (2.28), only for weak gettid', () => {
  const needs = versionNeeds(addon)
  assert.equal(glibcFloor(needs), 'GLIBC_2.30')
  assert.deepEqual(needs.find((n) => n.version === 'GLIBC_2.30').symbols, [{ name: 'gettid', weak: true }])
})

test('without the fix, a libc lacking GLIBC_2.30 refuses the addon', () => {
  const result = run(pretendMissing(addon, 'GLIBC_2.30'))
  assert.notEqual(result.status, 0)
  assert.match(result.stderr, /version `GLIBC_9\.30' not found/)
})

test('with the fix, the same libc loads it and executes contracts', () => {
  const { elf, relaxed } = weaken(addon)
  assert.deepEqual(relaxed, ['GLIBC_2.28', 'GLIBC_2.30'])
  let old = elf
  for (const version of relaxed) old = pretendMissing(old, version)
  const result = run(old, { LD_DEBUG: 'bindings' })
  assert.equal(result.stdout.trim(), '42', result.stderr.slice(-500))
  const bound = (name) => new RegExp(`zevm\\.node \\[0\\] to .*normal symbol \`${name}'`).test(result.stderr)
  assert.ok(bound('getrandom') && !bound('gettid') && !bound('statx'))
  assert.equal(run(elf).stdout.trim(), '42') // unchanged on a current libc
})

test('needs with a strong user are never relaxed', () => {
  const missing = pretendMissing(weaken(addon).elf, 'GLIBC_2.27') // copy_file_range is strong
  const result = run(missing)
  assert.notEqual(result.status, 0)
  assert.match(result.stderr, /version `GLIBC_9\.27' not found/)
})

test('changes only the two flag fields', () => {
  const { elf } = weaken(addon)
  let changed = 0
  for (let i = 0; i < elf.length; i++) if (elf[i] !== addon[i]) changed++
  assert.equal(changed, 2)
})
