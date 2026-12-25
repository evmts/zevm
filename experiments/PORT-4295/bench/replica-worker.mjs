// Best design on the current stack: each worker thread rebuilds its own copy
// of the chain, then isolates tests with evm_snapshot / evm_revert.
import { parentPort, workerData } from 'node:worker_threads'
import { isolatedTest, runSync, setup } from './workload.mjs'

const { zevm, slots, spinGas } = workerData
const { NativeNode } = await import(zevm)
const node = new NativeNode({})
runSync(node, setup(slots))
parentPort.postMessage('ready')
parentPort.on('message', (tests) => {
  const call = (method, params) => runSync(node, (function* () { return yield [method, params] })())
  parentPort.postMessage(tests.map((i) => {
    const id = call('evm_snapshot', [])
    const hash = runSync(node, isolatedTest(slots, i, spinGas))
    if (call('evm_revert', [id]) !== true) throw new Error('revert failed')
    return [i, hash]
  }))
})
