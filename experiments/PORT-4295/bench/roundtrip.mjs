// node bench/roundtrip.mjs <zevm-cow-host> <@evmts/zevm/src/index.js>
// What leaving the process costs: one trivial RPC, one branch, by state size.
import { createRequire } from 'node:module'
import { pathToFileURL } from 'node:url'
import { CowChain } from '../src/cow-chain.mjs'
import { runAsync, setup } from './workload.mjs'

const [hostPath, zevmJs] = process.argv.slice(2)
const addonPath = createRequire(pathToFileURL(zevmJs)).resolve('@evmts/zevm-linux-x64-gnu')
const { NativeNode } = await import(pathToFileURL(zevmJs).href)
const quantiles = (xs) => { xs.sort((a, b) => a - b); return `p50 ${xs[xs.length >> 1].toFixed(3)} ms, p99 ${xs[Math.floor(xs.length * 0.99)].toFixed(3)} ms` }
const request = '{"jsonrpc":"2.0","id":1,"method":"eth_chainId"}'
async function sample(n, fn) {
  const xs = []
  for (let i = 0; i < n; i++) { const t = performance.now(); await fn(); xs.push(performance.now() - t) }
  return quantiles(xs)
}
const node = new NativeNode({})
console.log('rpc in process   ', await sample(5000, () => node.rpc(request)))
for (const slots of [1000, 50_000, 200_000]) {
  const chain = await CowChain.create({ hostPath, addonPath })
  await runAsync(chain, setup(slots))
  if (slots === 1000) console.log('rpc to a chain   ', await sample(5000, () => chain.rpc(request)))
  console.log(`branch, ${String(slots).padStart(6)} slots`, await sample(200, async () => (await chain.branch()).close()))
  chain.close()
}
