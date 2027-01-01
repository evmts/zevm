// The task every contender runs: build one chain with a large contract, then
// run many isolated tests against it. Written once against `call(method, params)`
// so all contenders execute the same requests.
export const LEDGER = '0x00000000000000000000000000000000000c0de0'
// Hand-assembled: calldata (start, count); sets slot k = k + 1 for k in [start, start + count).
export const LEDGER_CODE = '0x5f356020355b8015601b57600190038181018060010190556005565b00'
export const SPINNER = '0x00000000000000000000000000000000000c0de1'
export const SPINNER_CODE = '0x5b600056' // for (;;) {}
const GAS = '0x1c9c380' // 30M
const SLOTS_PER_TX = 500
const T0 = 2_000_000_000 // fixed timestamps make block hashes comparable

const word = (n) => n.toString(16).padStart(64, '0')
const hex = (n) => '0x' + n.toString(16)
const write = (start, count) => '0x' + word(start) + word(count)

/** Yields so the same steps drive a synchronous node and an async chain. */
export function* setup(slots) {
  yield ['anvil_setCode', [LEDGER, LEDGER_CODE]]
  yield ['anvil_setCode', [SPINNER, SPINNER_CODE]]
  const [from] = yield ['eth_accounts', []]
  for (let start = 0, block = 0; start < slots; start += SLOTS_PER_TX, block++) {
    yield ['evm_setNextBlockTimestamp', [T0 + block * 12]]
    const data = write(start, Math.min(SLOTS_PER_TX, slots - start))
    const hash = yield ['eth_sendTransaction', [{ from, to: LEDGER, gas: GAS, data }]]
    const receipt = yield ['eth_getTransactionReceipt', [hash]]
    if (receipt?.status !== '0x1') throw new Error('setup transaction failed')
  }
}

/**
 * Test `i`: optionally burn `spinGas` in a read-only call, write 10 slots only
 * this test may see, and return the hash of the block it mined. That hash
 * commits to the state root and to every ancestor, so equal hashes mean equal
 * chains, and a leak from another test changes it.
 */
export function* isolatedTest(slots, i, spinGas = 0) {
  const [from] = yield ['eth_accounts', []]
  if (spinGas) yield ['eth_call', [{ from, to: SPINNER, gas: hex(spinGas) }, 'latest'], 'out of gas']
  yield ['evm_setNextBlockTimestamp', [T0 + 10 ** 7 + i]]
  const start = slots + i * 10
  const hash = yield ['eth_sendTransaction', [{ from, to: LEDGER, gas: GAS, data: write(start, 10) }]]
  const receipt = yield ['eth_getTransactionReceipt', [hash]]
  const mine = yield ['eth_getStorageAt', [LEDGER, hex(start + 9), 'latest']]
  const neighbour = yield ['eth_getStorageAt', [LEDGER, hex(start + 10), 'latest']]
  if (receipt.status !== '0x1' || BigInt(mine) !== BigInt(start + 10) || BigInt(neighbour) !== 0n) {
    throw new Error(`test ${i} saw wrong state`)
  }
  return receipt.blockHash
}

function unwrap(reply, [method, , expected]) {
  if (expected ? reply.error?.message !== expected : reply.error) {
    throw new Error(`${method}: ${JSON.stringify(reply.error ?? 'expected an error')}`)
  }
  return reply.result
}
const request = ([method, params]) => JSON.stringify({ jsonrpc: '2.0', id: 1, method, params })

export function runSync(node, steps) {
  let step = steps.next()
  while (!step.done) step = steps.next(unwrap(JSON.parse(node.rpc(request(step.value))), step.value))
  return step.value
}
export async function runAsync(chain, steps, options) {
  let step = steps.next()
  while (!step.done) step = steps.next(unwrap(JSON.parse(await chain.rpc(request(step.value), options)), step.value))
  return step.value
}
