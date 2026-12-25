// testing_buildBlockV1 on the public listener: given transactions, the pool, and refusals.
// Not compared: a transaction for another chain. The Zig node builds a block with
// it that its own import then refuses; the port answers "Block building failed".
import { A, h, word, STORE, deployer, setCall } from "./common.js"
import { raw, KEYS } from "./tx.js"
export default async function (both, all) {
  await both("zevm_setTime", ["0x1"]); await both("evm_setAutomine", [false])
  const g = await both("eth_getBlockByNumber", ["latest", false]), t = Number(g.timestamp)
  const at = (x = {}) => ({ timestamp: h(t + 5), prevRandao: word(3), suggestedFeeRecipient: A[3], withdrawals: [{ index: "0x0", validatorIndex: "0x1", address: A[2], amount: "0x5" }], parentBeaconBlockRoot: word(7), ...x })
  const make = raw(2, KEYS[0], { nonce: 0, data: deployer(STORE), gas: 200000 }), pay = raw(0, KEYS[1], { nonce: 0, to: A[2], value: 7, gas: 21000 })
  const c = "0x5fbdb2315678afecb367f032d93f642f64180aa3"
  const build = (...p) => both("testing_buildBlockV1", p)
  const without = (k) => { const o = at(); delete o[k]; return o }
  for (const txs of [[], [make], [make, pay], [pay, make], [make, raw(1, KEYS[0], { nonce: 1, to: c, data: setCall(1, 5) })], [raw(2, KEYS[0], { nonce: 4, to: A[1], gas: 21000 })], ["0x"], ["0x02"], ["0x05c0"], [1], "x", null]) await build(g.hash, at(), txs, "0x")
  for (const x of ["0x01", "0x" + "11".repeat(32), "0x" + "11".repeat(33), "0x1", null]) await build(g.hash, at(), [pay], x)
  for (const k of ["timestamp", "prevRandao", "suggestedFeeRecipient", "withdrawals", "parentBeaconBlockRoot"]) { await build(g.hash, without(k), [], "0x"); await build(g.hash, at({ [k]: null }), [], "0x"); await build(g.hash, at({ [k]: "0x" }), [], "0x") }
  for (const x of [h(t), h(t - 1), h(t + 1000), "0xffffffffffffffff"]) await build(g.hash, at({ timestamp: x }), [], "0x")
  await build(word(1), at(), [], "0x"); await build("0x1", at(), [], "0x"); await build(g.hash, at(), []); await build(g.hash, at(), [], "0x", 1); await both("testing_buildBlockV1", {})
  await both("eth_sendRawTransaction", [make]); await both("eth_sendRawTransaction", [pay]); await both("eth_sendRawTransaction", [raw(2, KEYS[1], { nonce: 3, to: A[2], gas: 21000 })])
  await build(g.hash, at(), null, "0x")
  await both("evm_setNextBlockTimestamp", [h(t + 20)]); await both("evm_mine", [])
  const b = await both("eth_getBlockByNumber", ["latest", false])
  // On the new head, and beside it on the old one; neither changes the chain.
  for (const id of [b.hash, g.hash]) for (const txs of [null, [], [make], [raw(2, KEYS[0], { nonce: 1, to: c, data: setCall(1, 5) })]]) await build(id, at({ timestamp: h(t + 30) }), txs, "0x")
  await both("zevm_setBlockGasLimit", ["0x1000000"]); await build(b.hash, at({ timestamp: h(t + 30) }), [], "0x")
  await both("zevm_setBlockGasLimit", ["0x5000000"]); await build(b.hash, at({ timestamp: h(t + 30) }), [], "0x")
  await all(["eth_blockNumber", []], ["eth_getBlockByNumber", ["latest", true]], ["eth_getProof", [c, [word(1)], "latest"]], ["txpool_content", []], ["engine_exchangeCapabilities", [[]]], ["engine_newPayloadV1", []], ["zevm_lightSyncStatus", []])
}
