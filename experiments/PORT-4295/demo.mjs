// node demo.mjs <zevm-cow-host> <zevm.node>
// One prepared chain, three futures of it live at the same time.
import { CowChain } from './src/cow-chain.mjs'
import { LEDGER, SPINNER, runAsync, setup } from './bench/workload.mjs'

const [hostPath, addonPath] = process.argv.slice(2)
const chain = await CowChain.create({ hostPath, addonPath })
await runAsync(chain, setup(50_000))
await chain.call('anvil_setBlockGasLimit', ['0xffffffffffffff'])

const start = performance.now()
const futures = await Promise.all([chain.branch(), chain.branch(), chain.branch()])
console.log(`3 live branches of a 50,000-slot chain in ${(performance.now() - start).toFixed(1)} ms`)

const outcomes = await Promise.allSettled([
  futures[0].call('anvil_setStorageAt', [LEDGER, '0x0', '0x' + 'aa'.repeat(32)]).then(() => futures[0].call('eth_getStorageAt', [LEDGER, '0x0', 'latest'])),
  futures[1].call('eth_getStorageAt', [LEDGER, '0x0', 'latest']),
  futures[2].call('eth_call', [{ to: SPINNER, gas: '0xffffffffffff' }, 'latest'], { timeoutMs: 250 }),
])
for (const [i, o] of outcomes.entries()) console.log(`future ${i}:`, o.value ?? `${o.reason.code}: ${o.reason.message}`)
console.log('original:', await chain.call('eth_getStorageAt', [LEDGER, '0x0', 'latest']))
for (const c of [...futures, chain]) c.close()
